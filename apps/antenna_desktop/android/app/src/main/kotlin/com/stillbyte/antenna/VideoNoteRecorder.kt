// SPDX-License-Identifier: AGPL-3.0-only
// One video message take on Android (D-213; the channel is AntennaVideoNote.kt, the arithmetic VideoNoteMath.kt), with
// the platform's own media stack and no library: Camera2 fills a SurfaceTexture (an external GL texture); GLES 2 draws
// the upright centre square of each frame into the H.264 encoder's input surface (720 × 720, MediaCodec) and into the
// window's live picture (a Flutter texture's surface); AudioRecord feeds an AAC encoder; MediaMuxer writes the MPEG-4
// file once both formats are known. Both encoders are stamped on the monotonic clock, the file starts at the first
// sample of either kind, and the first written picture is stamped at that start (as on the iPhone).
//
// Threads: camera callbacks, frames, the GL context, the video encoder's callbacks and the end of the take run on one
// handler thread ([h]); the microphone and its encoder on [audioThread]; the muxer is shared under its own lock.
//
// A camera taken away (a call, another app, the app sent to the background: CameraDevice's onDisconnected or onError)
// ends the take by itself: the camera is let go at once, never retried, and what was recorded is finished as a whole
// file and reported (`ended`). A microphone that fails or is taken leaves the picture recording, with silence or no
// sound track.
package com.stillbyte.antenna

import android.content.Context
import android.graphics.SurfaceTexture
import android.hardware.camera2.CameraCaptureSession
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraDevice
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CaptureRequest
import android.hardware.camera2.CaptureResult
import android.hardware.camera2.TotalCaptureResult
import android.hardware.camera2.params.OutputConfiguration
import android.hardware.camera2.params.SessionConfiguration
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.AudioTimestamp
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.media.MediaMuxer
import android.media.MediaRecorder
import android.opengl.EGL14
import android.opengl.EGLConfig
import android.opengl.EGLContext
import android.opengl.EGLDisplay
import android.opengl.EGLExt
import android.opengl.EGLSurface
import android.opengl.GLES11Ext
import android.opengl.GLES20
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.SystemClock
import android.util.Log
import android.util.Range
import android.view.Surface
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executor
import java.util.concurrent.TimeUnit

class VideoNoteRecorder(private val context: Context, private val file: File, front: Boolean) {
  /** The take ended by itself (the longest take, the camera taken away): its length; the file is whole. */
  @Volatile var onEnded: ((Int) -> Unit)? = null

  /** The camera in use (tests take it away to check a call's takeover). */
  @Volatile var cameraId: String? = null
    private set

  @Volatile var front = front
    private set

  private val thread = HandlerThread("antenna-videonote").apply { start() }
  private val h = Handler(thread.looper)
  private val onThread = Executor { h.post(it) }
  private val cameras = context.getSystemService(CameraManager::class.java)
  private val side = VideoNoteMath.SIDE

  private val timeline = VideoNoteMath.Timeline()
  private val warm = VideoNoteMath.WarmUp()
  private val ending = VideoNoteMath.Ending(::finishFile)
  private val mux = Mux()

  // ---- GL (on h)
  private var eglDisplay: EGLDisplay = EGL14.EGL_NO_DISPLAY
  private var eglContext: EGLContext = EGL14.EGL_NO_CONTEXT
  private var eglConfig: EGLConfig? = null
  private var pbuffer: EGLSurface = EGL14.EGL_NO_SURFACE
  private var encoderEgl: EGLSurface = EGL14.EGL_NO_SURFACE
  private var previewEgl: EGLSurface = EGL14.EGL_NO_SURFACE
  private var previewWindow: Surface? = null
  private var program = 0
  private var texture = 0
  private var cameraTexture: SurfaceTexture? = null
  private var cameraSurface: Surface? = null
  private val stMatrix = FloatArray(16)
  private val quad = ByteBuffer.allocateDirect(16 * 4).order(ByteOrder.nativeOrder()).asFloatBuffer().apply {
    put(floatArrayOf(-1f, -1f, 0f, 0f, 1f, -1f, 1f, 0f, -1f, 1f, 0f, 1f, 1f, 1f, 1f, 1f))
  }
  private var pixels: ByteBuffer? = null

  // ---- the camera (on h)
  private var cam: Cam? = null
  private var sensorOrientation = 90
  private var realtimeStamps = false
  private var bufferW = 1280
  private var bufferH = 720
  private var orientationLogged = false
  @Volatile private var adjusting = false

  // ---- the encoders
  private var video: MediaCodec? = null
  private var encoderInput: Surface? = null
  private var audio: MediaCodec? = null
  private var mic: AudioRecord? = null
  private var audioThread: Thread? = null
  @Volatile private var audioStop = false
  private var videoDone = false
  @Volatile private var audioDone = false
  private var whenEncoded: (() -> Unit)? = null
  private var focus: AudioFocusRequest? = null

  private val limit = Runnable { byItself("the longest take") }

  // ---- control

  /** Starts on the front camera (the back one if there is none, or [front] was false); [done] gets an error or null. */
  fun start(done: (String?, Boolean) -> Unit) {
    h.post {
      val once = Once { err: String? -> done(err, this.front) }
      try {
        file.parentFile?.mkdirs()
        file.delete()
        setUpVideoEncoder()
        setUpGl()
        setUpAudio()
      } catch (e: Exception) {
        Log.w(TAG, "circle: not recording: $e")
        ending.cancelled()
        teardown()
        file.delete()
        once(e.javaClass.simpleName)
        return@post
      }
      openCamera(this.front) { err ->
        if (err != null) {
          ending.cancelled()
          closeCamera {
            teardown()
            file.delete()
            once(err)
          }
        } else {
          startAudio()
          h.postDelayed(limit, VideoNoteMath.MAX_MS + 2_000)
          once(null)
        }
      }
    }
  }

  /** The other camera, without stopping the file; [done] says whether it is the front one. */
  fun flip(done: (Boolean) -> Unit) {
    post {
      val other = cam?.let { pickCamera(!front, exact = true) }
      if (ending.finishing || other == null) return@post done(front)
      val was = front
      closeCamera {
        warm.reset()
        openCamera(!was) { err ->
          if (err == null) return@openCamera done(front)
          Log.w(TAG, "circle: flip: $err")
          // Back to the camera it had; if even that is gone, the take ends with what it has
          openCamera(was) { again ->
            if (again != null) byItself("no camera after a flip")
            done(front)
          }
        }
      }
    }
  }

  /** Stops; [done] gets the length once the file is whole (0: nothing was recorded, no file). */
  fun stop(done: (Int) -> Unit) = post { ending.finish(done) }

  /** Stops and deletes the file. */
  fun cancel(done: () -> Unit) = post {
    ending.finish {
      file.delete()
      done()
    }
  }

  /**
   * The window's live picture goes to [surface] (null: none for now). Returns once the old one is no longer drawn into,
   * as a Flutter surface's cleanup requires.
   */
  fun setPreview(surface: Surface?) {
    if (Thread.currentThread() === thread) return usePreview(surface)
    val latch = CountDownLatch(1)
    if (!h.post {
        usePreview(surface)
        latch.countDown()
      }
    ) return
    latch.await(1, TimeUnit.SECONDS)
  }

  private fun post(block: () -> Unit) {
    // Once the take is over its thread has quit: answer from here, nothing else runs any more
    if (!h.post(block)) block()
  }

  private fun byItself(why: String) {
    if (ending.finishing) return
    Log.i(TAG, "circle: the take ended by itself: $why")
    ending.byItself { ms -> onEnded?.invoke(ms) }
  }

  // ---- the camera

  /** One opened (or opening) camera; its callbacks are ignored once another has replaced it. */
  private inner class Cam(val id: String, val opened: (String?) -> Unit) : CameraDevice.StateCallback() {
    var device: CameraDevice? = null
    var session: CameraCaptureSession? = null
    var afterClose: (() -> Unit)? = null
    var ready = false
    var gone = false
    private val reply = Once(opened)

    override fun onOpened(d: CameraDevice) {
      device = d
      if (cam !== this) {
        d.close()
        return
      }
      try {
        configure(this, d)
      } catch (e: Exception) {
        lost("configure: ${e.javaClass.simpleName}")
      }
    }

    override fun onDisconnected(d: CameraDevice) {
      device = d
      lost("disconnected")
    }

    override fun onError(d: CameraDevice, error: Int) {
      device = d
      lost("error $error")
    }

    override fun onClosed(d: CameraDevice) {
      gone = true
      val then = afterClose
      afterClose = null
      then?.invoke()
    }

    fun answer(err: String?) {
      ready = err == null
      reply(err)
    }

    /**
     * Taken away (a call, another app, the app in the background) or failed: let go at once and never retry against
     * whoever has it; a take that was recording ends by itself with what it has.
     */
    fun lost(why: String) {
      val current = cam === this
      Log.i(TAG, "circle: camera $id $why")
      if (current) cam = null
      try {
        session?.close()
      } catch (_: Exception) {
      }
      try {
        device?.close()
      } catch (_: Exception) {
      }
      if (!ready) {
        answer("camera $why")
      } else if (current) {
        byItself("the camera was taken ($why)")
      }
    }
  }

  private fun pickCamera(wantFront: Boolean, exact: Boolean = false): String? {
    val facing = if (wantFront) CameraCharacteristics.LENS_FACING_FRONT else CameraCharacteristics.LENS_FACING_BACK
    val ids = try {
      cameras.cameraIdList.toList()
    } catch (_: Exception) {
      return null
    }
    fun facingOf(id: String) = try {
      cameras.getCameraCharacteristics(id).get(CameraCharacteristics.LENS_FACING)
    } catch (_: Exception) {
      null
    }
    return ids.firstOrNull { facingOf(it) == facing } ?: if (exact) null else ids.firstOrNull()
  }

  private fun openCamera(wantFront: Boolean, opened: (String?) -> Unit) {
    if (ending.finishing) return opened("finished")
    val id = pickCamera(wantFront) ?: return opened("no camera")
    val ch = try {
      cameras.getCameraCharacteristics(id)
    } catch (e: Exception) {
      return opened("no camera: ${e.javaClass.simpleName}")
    }
    front = ch.get(CameraCharacteristics.LENS_FACING) == CameraCharacteristics.LENS_FACING_FRONT
    sensorOrientation = ch.get(CameraCharacteristics.SENSOR_ORIENTATION) ?: 90
    realtimeStamps = ch.get(CameraCharacteristics.SENSOR_INFO_TIMESTAMP_SOURCE) ==
      CameraCharacteristics.SENSOR_INFO_TIMESTAMP_SOURCE_REALTIME
    val map = ch.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP)
    val sizes = map?.getOutputSizes(SurfaceTexture::class.java)?.map { it.width to it.height } ?: emptyList()
    val (w, hgt) = VideoNoteMath.streamSize(sizes) ?: (1280 to 720)
    bufferW = w
    bufferH = hgt
    cameraTexture?.setDefaultBufferSize(w, hgt)
    orientationLogged = false
    cameraId = id
    val c = Cam(id) { err -> opened(err) }
    cam = c
    try {
      cameras.openCamera(id, onThread, c)
    } catch (e: Exception) {
      // SecurityException (no permission), CameraAccessException (disabled, in use, too many open)
      cam = null
      c.answer("open: ${e.javaClass.simpleName}")
    }
  }

  private fun configure(c: Cam, d: CameraDevice) {
    val target = cameraSurface ?: return c.answer("no surface")
    val ch = cameras.getCameraCharacteristics(c.id)
    val fps = VideoNoteMath.fpsRange(
      ch.get(CameraCharacteristics.CONTROL_AE_AVAILABLE_TARGET_FPS_RANGES)?.map { it.lower to it.upper } ?: emptyList(),
    )
    // Frames as the sensor gives them: the system's rotate-and-crop (for apps in a compatibility mode on large
    // screens) would turn them by the display, which the arithmetic here already does from SENSOR_ORIENTATION
    val noRotateCrop = Build.VERSION.SDK_INT >= 31 &&
      ch.get(CameraCharacteristics.SCALER_AVAILABLE_ROTATE_AND_CROP_MODES)
        ?.contains(CameraCharacteristics.SCALER_ROTATE_AND_CROP_NONE) == true
    val config = SessionConfiguration(
      SessionConfiguration.SESSION_REGULAR, listOf(OutputConfiguration(target)), onThread,
      object : CameraCaptureSession.StateCallback() {
        override fun onConfigured(s: CameraCaptureSession) {
          c.session = s
          if (cam !== c) {
            s.close()
            return
          }
          try {
            val req = d.createCaptureRequest(CameraDevice.TEMPLATE_RECORD).apply {
              addTarget(target)
              set(CaptureRequest.CONTROL_MODE, CaptureRequest.CONTROL_MODE_AUTO)
              fps?.let { set(CaptureRequest.CONTROL_AE_TARGET_FPS_RANGE, Range(it.first, it.second)) }
              if (noRotateCrop && Build.VERSION.SDK_INT >= 31) {
                set(CaptureRequest.SCALER_ROTATE_AND_CROP, CameraCharacteristics.SCALER_ROTATE_AND_CROP_NONE)
              }
            }
            s.setRepeatingRequest(req.build(), exposure, h)
            c.answer(null)
          } catch (e: Exception) {
            c.lost("request: ${e.javaClass.simpleName}")
          }
        }

        override fun onConfigureFailed(s: CameraCaptureSession) {
          c.lost("configure failed")
        }
      },
    )
    d.createCaptureSession(config)
  }

  /** The camera says its exposure is still searching (a warm-up sign, as the iPhone's isAdjustingExposure). */
  private val exposure = object : CameraCaptureSession.CaptureCallback() {
    override fun onCaptureCompleted(s: CameraCaptureSession, r: CaptureRequest, result: TotalCaptureResult) {
      adjusting = result.get(CaptureResult.CONTROL_AE_STATE) == CaptureResult.CONTROL_AE_STATE_SEARCHING
    }
  }

  /** Lets the camera go; [then] runs once it is closed (or at once if there is none). */
  private fun closeCamera(then: (() -> Unit)?) {
    val c = cam
    cam = null
    if (c == null || c.gone || c.device == null) {
      then?.invoke()
      return
    }
    val once = then?.let { t -> Once<Unit> { t() } }
    c.afterClose = once?.let { o -> { o(Unit) } }
    try {
      c.session?.close()
    } catch (_: Exception) {
    }
    try {
      c.device?.close()
    } catch (_: Exception) {
    }
    // A camera whose close never reports must not hold the take
    if (once != null) h.postDelayed({ once(Unit) }, 1_000)
  }

  // ---- GL and the picture

  private fun setUpGl() {
    eglDisplay = EGL14.eglGetDisplay(EGL14.EGL_DEFAULT_DISPLAY)
    val v = IntArray(2)
    check(EGL14.eglInitialize(eglDisplay, v, 0, v, 1)) { "eglInitialize" }
    val attrs = intArrayOf(
      EGL14.EGL_RED_SIZE, 8, EGL14.EGL_GREEN_SIZE, 8, EGL14.EGL_BLUE_SIZE, 8, EGL14.EGL_ALPHA_SIZE, 8,
      EGL14.EGL_RENDERABLE_TYPE, EGL14.EGL_OPENGL_ES2_BIT,
      EGL14.EGL_SURFACE_TYPE, EGL14.EGL_WINDOW_BIT or EGL14.EGL_PBUFFER_BIT,
      EGL_RECORDABLE_ANDROID, 1, EGL14.EGL_NONE,
    )
    val configs = arrayOfNulls<EGLConfig>(1)
    val n = IntArray(1)
    check(EGL14.eglChooseConfig(eglDisplay, attrs, 0, configs, 0, 1, n, 0) && n[0] > 0) { "eglChooseConfig" }
    eglConfig = configs[0]
    eglContext = EGL14.eglCreateContext(
      eglDisplay, eglConfig, EGL14.EGL_NO_CONTEXT, intArrayOf(EGL14.EGL_CONTEXT_CLIENT_VERSION, 2, EGL14.EGL_NONE), 0,
    )
    check(eglContext != EGL14.EGL_NO_CONTEXT) { "eglCreateContext" }
    pbuffer = EGL14.eglCreatePbufferSurface(
      eglDisplay, eglConfig, intArrayOf(EGL14.EGL_WIDTH, 1, EGL14.EGL_HEIGHT, 1, EGL14.EGL_NONE), 0,
    )
    encoderEgl = EGL14.eglCreateWindowSurface(eglDisplay, eglConfig, encoderInput, intArrayOf(EGL14.EGL_NONE), 0)
    check(encoderEgl != EGL14.EGL_NO_SURFACE) { "encoder surface" }
    check(EGL14.eglMakeCurrent(eglDisplay, encoderEgl, encoderEgl, eglContext)) { "eglMakeCurrent" }
    program = makeProgram()
    val t = IntArray(1)
    GLES20.glGenTextures(1, t, 0)
    texture = t[0]
    GLES20.glBindTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, texture)
    GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_MIN_FILTER, GLES20.GL_LINEAR)
    GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_MAG_FILTER, GLES20.GL_LINEAR)
    GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_WRAP_S, GLES20.GL_CLAMP_TO_EDGE)
    GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_WRAP_T, GLES20.GL_CLAMP_TO_EDGE)
    val st = SurfaceTexture(texture)
    st.setDefaultBufferSize(bufferW, bufferH)
    st.setOnFrameAvailableListener({ frame() }, h)
    cameraTexture = st
    cameraSurface = Surface(st)
    previewWindow?.let { attachPreview(it) }
  }

  private fun makeProgram(): Int {
    fun shader(type: Int, src: String): Int {
      val s = GLES20.glCreateShader(type)
      GLES20.glShaderSource(s, src)
      GLES20.glCompileShader(s)
      val ok = IntArray(1)
      GLES20.glGetShaderiv(s, GLES20.GL_COMPILE_STATUS, ok, 0)
      check(ok[0] != 0) { "shader: ${GLES20.glGetShaderInfoLog(s)}" }
      return s
    }
    val p = GLES20.glCreateProgram()
    GLES20.glAttachShader(p, shader(GLES20.GL_VERTEX_SHADER, VERTEX))
    GLES20.glAttachShader(p, shader(GLES20.GL_FRAGMENT_SHADER, FRAGMENT))
    GLES20.glLinkProgram(p)
    val ok = IntArray(1)
    GLES20.glGetProgramiv(p, GLES20.GL_LINK_STATUS, ok, 0)
    check(ok[0] != 0) { "program: ${GLES20.glGetProgramInfoLog(p)}" }
    return p
  }

  private fun usePreview(surface: Surface?) {
    if (surface === previewWindow && (surface == null || previewEgl != EGL14.EGL_NO_SURFACE)) return
    dropPreview()
    previewWindow = surface
    if (surface != null && eglContext != EGL14.EGL_NO_CONTEXT) attachPreview(surface)
  }

  private fun attachPreview(surface: Surface) {
    previewEgl = try {
      EGL14.eglCreateWindowSurface(eglDisplay, eglConfig, surface, intArrayOf(EGL14.EGL_NONE), 0)
    } catch (e: Exception) {
      Log.w(TAG, "circle: preview surface: $e")
      EGL14.EGL_NO_SURFACE
    }
  }

  private fun dropPreview() {
    if (previewEgl != EGL14.EGL_NO_SURFACE) {
      EGL14.eglMakeCurrent(eglDisplay, pbuffer, pbuffer, eglContext)
      EGL14.eglDestroySurface(eglDisplay, previewEgl)
      previewEgl = EGL14.EGL_NO_SURFACE
    }
  }

  private fun draw(m: FloatArray) {
    GLES20.glViewport(0, 0, side, side)
    GLES20.glUseProgram(program)
    val pos = GLES20.glGetAttribLocation(program, "aPos")
    val uv = GLES20.glGetAttribLocation(program, "aUv")
    quad.position(0)
    GLES20.glVertexAttribPointer(pos, 2, GLES20.GL_FLOAT, false, 16, quad)
    GLES20.glEnableVertexAttribArray(pos)
    quad.position(2)
    GLES20.glVertexAttribPointer(uv, 2, GLES20.GL_FLOAT, false, 16, quad)
    GLES20.glEnableVertexAttribArray(uv)
    GLES20.glUniformMatrix4fv(GLES20.glGetUniformLocation(program, "uTex"), 1, false, m, 0)
    GLES20.glActiveTexture(GLES20.GL_TEXTURE0)
    GLES20.glBindTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, texture)
    GLES20.glDrawArrays(GLES20.GL_TRIANGLE_STRIP, 0, 4)
  }

  /** The mean brightness (0…255) of what was just drawn, from a sparse grid as on the iPhone. */
  private fun meanBrightness(): Double {
    val buf = pixels ?: ByteBuffer.allocateDirect(side * side * 4).also { pixels = it }
    buf.clear()
    GLES20.glReadPixels(0, 0, side, side, GLES20.GL_RGBA, GLES20.GL_UNSIGNED_BYTE, buf)
    var sum = 0.0
    var n = 0
    for (y in side / 32 until side step side / 16) for (x in side / 32 until side step side / 16) {
      val o = (y * side + x) * 4
      sum += 0.299 * (buf.get(o).toInt() and 255) + 0.587 * (buf.get(o + 1).toInt() and 255) +
        0.114 * (buf.get(o + 2).toInt() and 255)
      n++
    }
    return if (n == 0) 255.0 else sum / n
  }

  /** A camera frame: drawn into the file (once the camera has warmed up) and into the live picture. */
  private fun frame() {
    val st = cameraTexture ?: return
    if (encoderEgl == EGL14.EGL_NO_SURFACE) return
    EGL14.eglMakeCurrent(eglDisplay, encoderEgl, encoderEgl, eglContext)
    try {
      st.updateTexImage()
    } catch (e: Exception) {
      return
    }
    if (ending.finishing) return
    st.getTransformMatrix(stMatrix)
    val now = System.nanoTime()
    val t = VideoNoteMath.cameraToMono(
      st.timestamp, realtimeStamps, SystemClock.elapsedRealtimeNanos() - now, now,
    )
    timeline.begin(t)
    if (timeline.atLimit(t)) return byItself("the longest take")
    val m = VideoNoteMath.texMatrix(stMatrix, sensorOrientation, bufferW, bufferH)
    if (!orientationLogged) {
      orientationLogged = true
      Log.i(
        TAG,
        "circle: ${if (front) "front" else "back"} camera $cameraId ${bufferW}x$bufferH, sensor $sensorOrientation, " +
          "stream ${VideoNoteMath.streamReading(stMatrix)}${if (VideoNoteMath.mirrored(stMatrix)) " mirrored" else ""}",
      )
    }
    draw(m)
    var write = true
    if (warm.warming) write = warm.frame(t, meanBrightness(), adjusting)
    if (write) {
      EGLExt.eglPresentationTimeANDROID(eglDisplay, encoderEgl, timeline.video(t))
      EGL14.eglSwapBuffers(eglDisplay, encoderEgl)
    }
    if (previewEgl != EGL14.EGL_NO_SURFACE) {
      if (EGL14.eglMakeCurrent(eglDisplay, previewEgl, previewEgl, eglContext)) {
        draw(m)
        if (!EGL14.eglSwapBuffers(eglDisplay, previewEgl)) {
          // The window's surface went away under us (it is handed a new one through setPreview)
          dropPreview()
        }
      } else {
        dropPreview()
      }
    }
  }

  // ---- the encoders

  private fun setUpVideoEncoder() {
    val choice = RecordCodecs.choose(RecordCodecs.onDevice().filter { it.mime == RecordCodecs.AVC }, side, side)
    val codec = choice?.let { MediaCodec.createByCodecName(it.name) }
      ?: MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
    fun format(high: Int?) = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, side, side).apply {
      setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface)
      setInteger(MediaFormat.KEY_BIT_RATE, VideoNoteMath.VIDEO_BIT_RATE)
      setInteger(MediaFormat.KEY_BITRATE_MODE, MediaCodecInfo.EncoderCapabilities.BITRATE_MODE_VBR)
      setInteger(MediaFormat.KEY_FRAME_RATE, VideoNoteMath.FPS)
      setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 2)
      setInteger(MediaFormat.KEY_PRIORITY, 0)
      if (high != null) {
        setInteger(MediaFormat.KEY_PROFILE, MediaCodecInfo.CodecProfileLevel.AVCProfileHigh)
        setInteger(MediaFormat.KEY_LEVEL, high)
      }
    }
    codec.setCallback(
      object : MediaCodec.Callback() {
        override fun onInputBufferAvailable(c: MediaCodec, index: Int) {}

        override fun onOutputBufferAvailable(c: MediaCodec, index: Int, info: MediaCodec.BufferInfo) {
          try {
            val buf = c.getOutputBuffer(index)
            if (buf != null && info.size > 0 && info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG == 0) {
              mux.write(VIDEO, buf, info)
            }
            c.releaseOutputBuffer(index, false)
          } catch (e: Exception) {
            Log.w(TAG, "circle: video output: $e")
          }
          if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) {
            videoDone = true
            encoded()
          }
        }

        override fun onOutputFormatChanged(c: MediaCodec, format: MediaFormat) {
          mux.video(format)
        }

        override fun onError(c: MediaCodec, e: MediaCodec.CodecException) {
          Log.w(TAG, "circle: video encoder: ${e.diagnosticInfo}")
          videoDone = true
          if (ending.finishing) encoded() else byItself("the video encoder failed")
        }
      },
      h,
    )
    try {
      codec.configure(format(choice?.avcHighLevel), null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
    } catch (e: Exception) {
      if (choice?.avcHighLevel == null) throw e
      // Declared but refused for this size: the encoder's own profile
      codec.reset()
      codec.configure(format(null), null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
    }
    encoderInput = codec.createInputSurface()
    codec.start()
    video = codec
    Log.i(TAG, "circle: encoder ${codec.name}${if (choice?.avcHighLevel != null) " High" else ""}")
  }

  /** The microphone and its AAC encoder; none (the picture records alone) when the microphone cannot be had. */
  private fun setUpAudio() {
    val rate = VideoNoteMath.AUDIO_RATE
    val min = AudioRecord.getMinBufferSize(rate, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
    val rec = try {
      AudioRecord(
        MediaRecorder.AudioSource.CAMCORDER, rate, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT,
        maxOf(min, 0) * 2 + rate / 2,
      )
    } catch (e: Exception) {
      Log.w(TAG, "circle: no microphone: $e")
      null
    }
    if (rec == null || rec.state != AudioRecord.STATE_INITIALIZED) {
      rec?.release()
      Log.w(TAG, "circle: no microphone; the picture records alone")
      mux.audioGone()
      audioDone = true
      return
    }
    val enc = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_AAC)
    enc.configure(
      MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_AAC, rate, 1).apply {
        setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC)
        setInteger(MediaFormat.KEY_BIT_RATE, VideoNoteMath.AUDIO_BIT_RATE)
        setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 16_384)
      },
      null, null, MediaCodec.CONFIGURE_FLAG_ENCODE,
    )
    enc.start()
    mic = rec
    audio = enc
  }

  private fun startAudio() {
    val rec = mic ?: return
    val enc = audio ?: return
    // Other apps' sound pauses while a take records, as on the iPhone; nothing here depends on getting it
    val am = context.getSystemService(AudioManager::class.java)
    try {
      val f = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_EXCLUSIVE)
        .setAudioAttributes(
          AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA)
            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build(),
        )
        .setOnAudioFocusChangeListener({ }, h)
        .build()
      am?.requestAudioFocus(f)
      focus = f
    } catch (_: Exception) {
    }
    audioThread = Thread({ audioLoop(rec, enc) }, "antenna-videonote-audio").apply { start() }
  }

  private fun audioLoop(rec: AudioRecord, enc: MediaCodec) {
    val rate = VideoNoteMath.AUDIO_RATE
    val info = MediaCodec.BufferInfo()
    var frames = 0L
    var base: Long? = null
    var last = 0L
    try {
      rec.startRecording()
      while (!audioStop) {
        val i = enc.dequeueInputBuffer(10_000)
        if (i >= 0) {
          val buf = enc.getInputBuffer(i)!!
          buf.clear()
          val n = rec.read(buf, minOf(buf.capacity(), 2_048))
          if (n > 0) {
            val b = base ?: run {
              val ts = AudioTimestamp()
              val v = if (rec.getTimestamp(ts, AudioTimestamp.TIMEBASE_MONOTONIC) == AudioRecord.SUCCESS) {
                VideoNoteMath.audioBase(ts.nanoTime, ts.framePosition, rate)
              } else {
                // This read's end is now
                System.nanoTime() - (n / 2).toLong() * 1_000_000_000L / rate
              }
              base = v
              v
            }
            val t = VideoNoteMath.audioPts(b, frames, rate)
            frames += n / 2
            timeline.begin(t)
            last = t / 1_000
            enc.queueInputBuffer(i, 0, n, last, 0)
          } else {
            enc.queueInputBuffer(i, 0, 0, last, 0)
            if (n < 0) {
              // The microphone failed or was taken (ERROR_DEAD_OBJECT and the like): the picture goes on
              Log.w(TAG, "circle: microphone read $n; the rest is silent")
              break
            }
          }
        }
        drainAudio(enc, info, false)
      }
    } catch (e: Exception) {
      Log.w(TAG, "circle: microphone: $e")
    }
    try {
      rec.stop()
    } catch (_: Exception) {
    }
    try {
      var queued = false
      val until = System.nanoTime() + 1_000_000_000L
      while (!queued && System.nanoTime() < until) {
        val i = enc.dequeueInputBuffer(10_000)
        if (i >= 0) {
          enc.queueInputBuffer(i, 0, 0, last, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
          queued = true
        } else {
          drainAudio(enc, info, false)
        }
      }
      if (queued) drainAudio(enc, info, true)
    } catch (e: Exception) {
      Log.w(TAG, "circle: microphone end: $e")
    }
    if (!mux.hasAudio()) mux.audioGone()
    audioDone = true
    h.post { encoded() }
  }

  private fun drainAudio(enc: MediaCodec, info: MediaCodec.BufferInfo, toEnd: Boolean) {
    val until = System.nanoTime() + 1_000_000_000L
    while (true) {
      val o = enc.dequeueOutputBuffer(info, if (toEnd) 10_000 else 0)
      when {
        o == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> mux.audio(enc.outputFormat)
        o >= 0 -> {
          val buf = enc.getOutputBuffer(o)
          if (buf != null && info.size > 0 && info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG == 0) {
            mux.write(AUDIO, buf, info)
          }
          enc.releaseOutputBuffer(o, false)
          if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) return
        }
        o == MediaCodec.INFO_TRY_AGAIN_LATER -> if (!toEnd || System.nanoTime() > until) return
      }
    }
  }

  // ---- the end

  /** Finishes the file and hands over its length (0 and no file when no picture was written). */
  private fun finishFile(complete: (Int) -> Unit) {
    h.removeCallbacks(limit)
    closeCamera {
      audioStop = true
      if (timeline.lastVideo == null) {
        // Let go while the camera still warmed up: no picture, no file (too short to send anyway)
        audioThread?.join(1_500)
        teardown()
        file.delete()
        complete(0)
        thread.quitSafely()
        return@closeCamera
      }
      whenEncoded = {
        whenEncoded = null
        val ok = mux.stop()
        val ms = if (ok) timeline.durationMs() else 0
        teardown()
        if (!ok) file.delete()
        Log.i(TAG, "circle: take finished, ${ms} ms${if (ok) "" else ", no file"}")
        complete(ms)
        thread.quitSafely()
      }
      try {
        video?.signalEndOfInputStream()
      } catch (e: Exception) {
        videoDone = true
      }
      // An encoder that never reports its end must not hold the take
      h.postDelayed({
        videoDone = true
        audioDone = true
        encoded()
      }, 3_000)
      encoded()
    }
  }

  private fun encoded() {
    if (videoDone && audioDone) whenEncoded?.invoke()
  }

  /** Everything let go: the camera's surface, the encoders, the microphone, GL. */
  private fun teardown() {
    audioStop = true
    audioThread?.let { if (it !== Thread.currentThread()) it.join(1_500) }
    audioThread = null
    focus?.let { f -> context.getSystemService(AudioManager::class.java)?.abandonAudioFocusRequest(f) }
    focus = null
    try {
      mic?.release()
    } catch (_: Exception) {
    }
    mic = null
    for (c in listOfNotNull(video, audio)) {
      try {
        c.stop()
      } catch (_: Exception) {
      }
      try {
        c.release()
      } catch (_: Exception) {
      }
    }
    video = null
    audio = null
    mux.release()
    cameraTexture?.setOnFrameAvailableListener(null)
    cameraSurface?.release()
    cameraSurface = null
    cameraTexture?.release()
    cameraTexture = null
    if (eglDisplay != EGL14.EGL_NO_DISPLAY) {
      EGL14.eglMakeCurrent(eglDisplay, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_CONTEXT)
      for (s in listOf(encoderEgl, previewEgl, pbuffer)) {
        if (s != EGL14.EGL_NO_SURFACE) EGL14.eglDestroySurface(eglDisplay, s)
      }
      if (eglContext != EGL14.EGL_NO_CONTEXT) EGL14.eglDestroyContext(eglDisplay, eglContext)
      EGL14.eglReleaseThread()
      EGL14.eglTerminate(eglDisplay)
    }
    encoderEgl = EGL14.EGL_NO_SURFACE
    previewEgl = EGL14.EGL_NO_SURFACE
    pbuffer = EGL14.EGL_NO_SURFACE
    eglContext = EGL14.EGL_NO_CONTEXT
    eglDisplay = EGL14.EGL_NO_DISPLAY
    previewWindow = null
    encoderInput?.release()
    encoderInput = null
  }

  /** The MPEG-4 file: started once the picture's format (and the sound's, if there is sound) is known. */
  private inner class Mux {
    private var muxer: MediaMuxer? = null
    private var videoTrack = -1
    private var audioTrack = -1
    private var withAudio = true
    private var started = false
    private val waiting = ArrayList<Triple<Int, ByteArray, MediaCodec.BufferInfo>>()

    @Synchronized fun video(f: MediaFormat) {
      if (started || videoTrack >= 0) return
      videoTrack = open().addTrack(f)
      begin()
    }

    @Synchronized fun audio(f: MediaFormat) {
      if (started || audioTrack >= 0 || !withAudio) return
      audioTrack = open().addTrack(f)
      begin()
    }

    @Synchronized fun hasAudio() = audioTrack >= 0

    @Synchronized fun audioGone() {
      withAudio = false
      begin()
    }

    private fun open(): MediaMuxer = muxer ?: MediaMuxer(file.path, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
      .also { muxer = it }

    private fun begin() {
      if (started || videoTrack < 0 || (withAudio && audioTrack < 0)) return
      open().start()
      started = true
      for ((kind, bytes, info) in waiting) put(kind, ByteBuffer.wrap(bytes), info)
      waiting.clear()
    }

    /** A sample stamped on the monotonic clock (microseconds), written at its place in the file. */
    @Synchronized fun write(kind: Int, buf: ByteBuffer, info: MediaCodec.BufferInfo) {
      val us = timeline.fileUs(info.presentationTimeUs * 1_000)
      if (us < 0) return
      val at = MediaCodec.BufferInfo().apply { set(0, info.size, us, info.flags) }
      if (started) {
        buf.position(info.offset)
        buf.limit(info.offset + info.size)
        put(kind, buf, at)
        return
      }
      if (kind == AUDIO && !withAudio) return
      val bytes = ByteArray(info.size)
      buf.position(info.offset)
      buf.get(bytes, 0, info.size)
      waiting.add(Triple(kind, bytes, at))
    }

    private fun put(kind: Int, buf: ByteBuffer, info: MediaCodec.BufferInfo) {
      val track = if (kind == VIDEO) videoTrack else audioTrack
      if (track < 0) return
      try {
        muxer?.writeSampleData(track, buf, info)
      } catch (e: Exception) {
        Log.w(TAG, "circle: mux: $e")
      }
    }

    /** The file is complete; false when it never started or failed. */
    @Synchronized fun stop(): Boolean {
      val m = muxer ?: return false
      val ok = started && try {
        m.stop()
        true
      } catch (e: Exception) {
        Log.w(TAG, "circle: mux stop: $e")
        false
      }
      started = false
      release()
      return ok
    }

    @Synchronized fun release() {
      try {
        muxer?.release()
      } catch (_: Exception) {
      }
      muxer = null
      waiting.clear()
    }
  }

  /** A callback answered once. */
  private class Once<T>(private val f: (T) -> Unit) {
    private var done = false

    operator fun invoke(v: T) {
      if (done) return
      done = true
      f(v)
    }
  }

  companion object {
    private const val TAG = "AntennaVideoNote"
    private const val EGL_RECORDABLE_ANDROID = 0x3142
    private const val VIDEO = 0
    private const val AUDIO = 1

    private const val VERTEX = """
      uniform mat4 uTex;
      attribute vec4 aPos;
      attribute vec4 aUv;
      varying vec2 vUv;
      void main() {
        gl_Position = aPos;
        vUv = (uTex * aUv).xy;
      }
    """

    private const val FRAGMENT = """
      #extension GL_OES_EGL_image_external : require
      precision mediump float;
      varying vec2 vUv;
      uniform samplerExternalOES sTex;
      void main() {
        gl_FragColor = texture2D(sTex, vUv);
      }
    """
  }
}
