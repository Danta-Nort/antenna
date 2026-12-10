// SPDX-License-Identifier: AGPL-3.0-only
@file:OptIn(UnstableApi::class)

// Camera photos and videos with Android's own decoders (D-165, D-168): the `antenna/media` channel of the iPhone's and
// the Mac's Runner (ios/Runner/MediaShow.swift, MediaShowChannel.swift; the Dart side is lib/host/media_show.dart). The
// app bundles no decoder: ImageDecoder, MediaMetadataRetriever and Media3 use the phone's codecs.
//
// - `photo`: a display copy of a HEIC, HEIF, AVIF or any photo ImageDecoder opens: decoded at most `max` pixels on its
//   longer side (the decoder samples down, it never holds the full image), the orientation applied, in sRGB, as JPEG
//   without metadata; with the shown size and whether the photo carries an HDR gain map (Android 14 and later).
// - `video`: a video's first frame as its poster (MediaMetadataRetriever, the rotation applied), the same JPEG, with the
//   shown size, the length and whether the video is HDR (HLG or PQ transfer).
// - `compatible`: JPEG at full size with the original's EXIF (the orientation now in the pixels), or MP4 with H.264 and
//   AAC through Media3 Transformer, HDR tone-mapped to SDR. In its own folder under the cache's `antenna-compatible`.
// - `play` / `playStream`: Media3's player full screen (MediaPlayerActivity); a stream reads every byte through
//   `readRange` (D-166).
// - `saveToPhotos`: the original into the shared Pictures or Movies collection (MediaStore, the bytes unchanged, no
//   permission needed from Android 10 on); `share`: the system's share sheet through the app's FileProvider.
// Nothing here logs a path, a name or a picture.
package com.stillbyte.antenna

import android.content.ClipData
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.ColorSpace
import android.graphics.ImageDecoder
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import android.util.Size
import android.webkit.MimeTypeMap
import androidx.annotation.OptIn
import androidx.core.content.FileProvider
import androidx.exifinterface.media.ExifInterface
import androidx.media3.common.MediaItem
import androidx.media3.common.MimeTypes
import androidx.media3.common.util.UnstableApi
import androidx.media3.effect.Presentation
import androidx.media3.transformer.Composition
import androidx.media3.transformer.EditedMediaItem
import androidx.media3.transformer.EditedMediaItemSequence
import androidx.media3.transformer.Effects
import androidx.media3.transformer.ExportException
import androidx.media3.transformer.ExportResult
import androidx.media3.transformer.Transformer
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.UUID
import java.util.concurrent.CompletableFuture
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import kotlin.math.max
import kotlin.math.roundToInt

class AntennaMedia(private val app: Context, messenger: BinaryMessenger) {
  class Failure(val code: String, message: String) : Exception(message)

  private val channel = MethodChannel(messenger, "antenna/media")
  private val main = Handler(Looper.getMainLooper())
  private val work = Executors.newFixedThreadPool(2)

  init {
    instance = this
    channel.setMethodCallHandler { call, result -> handle(call, result) }
  }

  private fun handle(call: MethodCall, result: MethodChannel.Result) {
    when (call.method) {
      "photo" -> answer(result) { render(photo(file(call), max(call)), true) }
      "video" -> answer(result) { render(video(file(call), max(call)), false) }
      "compatible" -> compatible(file(call), result)
      "play" -> play(call, result, stream = false)
      "playStream" -> play(call, result, stream = true)
      "saveToPhotos" -> answer(result) { saveToPhotos(file(call)) }
      "share" -> answer(result) { share(file(call)) }
      "hevcMain10" -> answer(result) { hevcMain10() }
      else -> result.notImplemented()
    }
  }

  /** Runs [block] off the main thread and answers with its value or its failure's code. */
  private fun answer(result: MethodChannel.Result, block: () -> Any?) {
    work.execute {
      val r = try {
        Result.success(block())
      } catch (e: Throwable) {
        Result.failure(e)
      }
      main.post {
        r.fold({ result.success(it) }, { e ->
          when (e) {
            is Failure -> result.error(e.code, e.message, null)
            is OutOfMemoryError -> result.error("unreadable", "too large", null)
            else -> result.error("unreadable", e.javaClass.simpleName, null)
          }
        })
      }
    }
  }

  private fun file(call: MethodCall): File {
    val p = call.argument<String>("path")
    if (p == null || !p.startsWith("/")) throw Failure("unreadable", "no path")
    val f = File(p)
    if (!f.isFile) throw Failure("unreadable", "no such file")
    return f
  }

  /**
   * Whether a decoder on this phone declares HEVC Main 10, the profile of a camera's HDR video. Phones without one
   * (older ones, the emulator's software decoder) cannot draw such a video's frame; the live test asks so that it
   * expects `unsupported` there instead of a picture.
   */
  private fun hevcMain10(): Boolean =
    android.media.MediaCodecList(android.media.MediaCodecList.REGULAR_CODECS).codecInfos.any { info ->
      !info.isEncoder && info.supportedTypes.any { it.equals(MediaFormat.MIMETYPE_VIDEO_HEVC, ignoreCase = true) } &&
        info.getCapabilitiesForType(MediaFormat.MIMETYPE_VIDEO_HEVC).profileLevels.any {
          it.profile == android.media.MediaCodecInfo.CodecProfileLevel.HEVCProfileMain10
        }
    }

  private fun max(call: MethodCall): Int = (call.argument<Int>("max") ?: 1024).coerceIn(64, 8192)

  // Showing.

  data class Render(val jpeg: ByteArray, val width: Int, val height: Int, val durationMs: Long?, val hdr: Boolean)

  private fun render(r: Render, photo: Boolean): Map<String, Any?> = mapOf(
    "bytes" to r.jpeg,
    "width" to r.width,
    "height" to r.height,
    "durationMs" to if (photo) null else r.durationMs?.toInt(),
    "hdr" to r.hdr,
  )

  /** A display copy of the photo at [f], at most [maxSide] on its longer side. */
  fun photo(f: File, maxSide: Int): Render {
    var encoded = Size(0, 0)
    val bitmap = decode(f) { w, h ->
      encoded = Size(w, h)
      fit(w, h, maxSide)
    }
    // ImageDecoder applies the EXIF orientation: a turned picture comes back with its sides swapped.
    val turned = (bitmap.width > bitmap.height) != (encoded.width > encoded.height) && encoded.width != encoded.height
    val (w, h) = if (turned) encoded.height to encoded.width else encoded.width to encoded.height
    val hdr = Build.VERSION.SDK_INT >= 34 && bitmap.hasGainmap()
    return Render(jpeg(bitmap), w, h, null, hdr)
  }

  /** The first frame of the video at [f] as its poster, at most [maxSide] on its longer side. */
  fun video(f: File, maxSide: Int): Render {
    val r = MediaMetadataRetriever()
    try {
      r.setDataSource(f.path)
      val w0 = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)?.toIntOrNull() ?: 0
      val h0 = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)?.toIntOrNull() ?: 0
      if (w0 <= 0 || h0 <= 0) throw Failure("unsupported", "no video track")
      val rotation = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)?.toIntOrNull() ?: 0
      val (w, h) = if (rotation % 180 != 0) h0 to w0 else w0 to h0
      val duration = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull()
      val transfer = if (Build.VERSION.SDK_INT >= 30) {
        r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_COLOR_TRANSFER)?.toIntOrNull()
      } else {
        null
      }
      val hdr = transfer == MediaFormat.COLOR_TRANSFER_HLG || transfer == MediaFormat.COLOR_TRANSFER_ST2084
      val size = fit(w, h, maxSide)
      // The retriever turns the frame upright and, for HDR, maps it to SDR.
      val frame = r.getScaledFrameAtTime(0, MediaMetadataRetriever.OPTION_CLOSEST_SYNC, size.width, size.height)
        ?: throw Failure("unsupported", "no frame")
      return Render(jpeg(frame), w, h, duration, hdr)
    } catch (e: IllegalArgumentException) {
      throw Failure("unsupported", "not a video this phone can read")
    } catch (e: RuntimeException) {
      throw Failure("unsupported", "not a video this phone can read")
    } finally {
      r.release()
    }
  }

  // Compatible and smaller copies.

  private fun compatible(f: File, result: MethodChannel.Result) {
    val dir = freshFolder("antenna-compatible")
    val base = f.nameWithoutExtension.ifEmpty { "media" }
    if (isVideo(f)) {
      transcode(f, File(dir, "$base.mp4"), MimeTypes.VIDEO_H264, shortSide = null, keepHdr = false) { out, err ->
        if (out != null) result.success(out.path) else result.error("convert", err ?: "the video could not be converted", null)
      }
      return
    }
    answer(result) { recompress(f, File(dir, "$base.jpg"), maxSide = null, quality = 92).path }
  }

  /** A smaller copy for a send with Original off (D-159): JPEG 2,048 px, or HEVC 1080p. Its path, through [done]. */
  fun smaller(f: File, done: (String?, String?) -> Unit) {
    val dir = freshFolder("antenna-smaller")
    val base = f.nameWithoutExtension.ifEmpty { "media" }
    if (isVideo(f)) {
      transcode(f, File(dir, "$base.mp4"), MimeTypes.VIDEO_H265, shortSide = 1080, keepHdr = true) { out, err ->
        done(out?.path, err)
      }
      return
    }
    work.execute {
      val r = try {
        recompress(f, File(dir, "$base.jpg"), maxSide = 2048, quality = 85).path to null
      } catch (e: Throwable) {
        null to (e.message ?: e.javaClass.simpleName)
      }
      main.post { done(r.first, r.second) }
    }
  }

  /** The photo at [src] as JPEG at [dest] (at most [maxSide] when given), its EXIF kept and its orientation reset. */
  private fun recompress(src: File, dest: File, maxSide: Int?, quality: Int): File {
    val bitmap = decode(src) { w, h -> if (maxSide == null) Size(w, h) else fit(w, h, maxSide) }
    dest.outputStream().use { if (!bitmap.compress(Bitmap.CompressFormat.JPEG, quality, it)) throw Failure("convert", "encode") }
    copyExif(src, dest)
    return dest
  }

  /** Where and when it was taken stays with the copy, as on the iPhone; the orientation is in the pixels now. */
  private fun copyExif(src: File, dest: File) {
    try {
      val from = ExifInterface(src.path)
      val to = ExifInterface(dest.path)
      for (tag in EXIF_TAGS) from.getAttribute(tag)?.let { to.setAttribute(tag, it) }
      to.setAttribute(ExifInterface.TAG_ORIENTATION, ExifInterface.ORIENTATION_NORMAL.toString())
      to.saveAttributes()
    } catch (e: Exception) {
      // A photo without readable EXIF: the copy goes without it.
    }
  }

  /**
   * Media3 Transformer from [src] to [dest] with [video] (and AAC): [shortSide] scales down only, never up; HDR is kept
   * when [keepHdr] and the phone can encode it, otherwise tone-mapped to SDR (BT.709). [done] runs on the main thread.
   */
  private fun transcode(src: File, dest: File, video: String, shortSide: Int?, keepHdr: Boolean, done: (File?, String?) -> Unit) {
    main.post {
      val effects = mutableListOf<androidx.media3.common.Effect>()
      if (shortSide != null && sourceShortSide(src) > shortSide) effects.add(Presentation.createForShortSide(shortSide))
      val item = EditedMediaItem.Builder(MediaItem.fromUri(android.net.Uri.fromFile(src)))
        .setEffects(Effects(listOf(), effects))
        .build()
      fun run(hdrMode: Int, retry: Boolean) {
        val composition = Composition.Builder(EditedMediaItemSequence.Builder(listOf(item)).build())
          .setHdrMode(hdrMode)
          .build()
        val transformer = Transformer.Builder(app)
          .setVideoMimeType(video)
          .setAudioMimeType(MimeTypes.AUDIO_AAC)
          .addListener(object : Transformer.Listener {
            override fun onCompleted(composition: Composition, exportResult: ExportResult) = done(dest, null)

            override fun onError(composition: Composition, exportResult: ExportResult, exportException: ExportException) {
              dest.delete()
              if (retry) run(Composition.HDR_MODE_TONE_MAP_HDR_TO_SDR_USING_OPEN_GL, retry = false)
              else done(null, exportException.errorCodeName)
            }
          })
          .build()
        transformer.start(composition, dest.path)
      }
      if (keepHdr) run(Composition.HDR_MODE_KEEP_HDR, retry = true)
      else run(Composition.HDR_MODE_TONE_MAP_HDR_TO_SDR_USING_OPEN_GL, retry = false)
    }
  }

  private fun sourceShortSide(f: File): Int {
    val r = MediaMetadataRetriever()
    return try {
      r.setDataSource(f.path)
      val w = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)?.toIntOrNull() ?: 0
      val h = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)?.toIntOrNull() ?: 0
      minOf(w, h)
    } catch (e: Exception) {
      0
    } finally {
      r.release()
    }
  }

  // Playing.

  private fun play(call: MethodCall, result: MethodChannel.Result, stream: Boolean) {
    val screen = MainActivity.current.get()
    if (screen == null) {
      result.error("unreadable", "no screen", null)
      return
    }
    val intent = Intent(screen, MediaPlayerActivity::class.java)
      .putExtra(MediaPlayerActivity.EXTRA_TITLE, call.argument<String>("title") ?: "")
    if (stream) {
      val id = call.argument<String>("stream")
      val size = call.argument<Number>("size")?.toLong() ?: 0L
      val mime = call.argument<String>("mime") ?: ""
      if (id == null || size <= 0 || mime !in STREAM_TYPES) {
        result.error("unsupported", "not a stream of a QuickTime or MP4 video", null)
        return
      }
      intent.putExtra(MediaPlayerActivity.EXTRA_STREAM, id).putExtra(MediaPlayerActivity.EXTRA_SIZE, size)
        .putExtra(MediaPlayerActivity.EXTRA_MIME, mime)
    } else {
      val f = try {
        file(call)
      } catch (e: Failure) {
        result.error(e.code, e.message, null)
        return
      }
      intent.putExtra(MediaPlayerActivity.EXTRA_PATH, f.path)
    }
    screen.startActivity(intent)
    result.success(null)
  }

  /**
   * [length] bytes of [stream] from [offset], asked of the Dart side (the daemon's `file_range`: verified, decrypted
   * bytes, D-166). Blocks the player's loading thread, never the main one; `null` when they did not come.
   */
  fun readRange(stream: String, offset: Long, length: Int): ByteArray? {
    if (Looper.myLooper() == Looper.getMainLooper()) return null
    val f = CompletableFuture<ByteArray?>()
    main.post {
      channel.invokeMethod(
        "readRange",
        mapOf("stream" to stream, "offset" to offset, "len" to length),
        object : MethodChannel.Result {
          override fun success(r: Any?) {
            f.complete(r as? ByteArray)
          }

          override fun error(code: String, message: String?, details: Any?) {
            f.complete(null)
          }

          override fun notImplemented() {
            f.complete(null)
          }
        },
      )
    }
    return try {
      f.get(READ_WAIT_S, TimeUnit.SECONDS)
    } catch (e: Exception) {
      null
    }
  }

  fun streamClosed(stream: String) {
    main.post { channel.invokeMethod("streamClosed", mapOf("stream" to stream)) }
  }

  // Saving and sharing.

  /** The original into the phone's Pictures or Movies (Antenna folder), byte for byte. */
  private fun saveToPhotos(f: File) {
    val video = isVideo(f)
    val values = ContentValues().apply {
      put(MediaStore.MediaColumns.DISPLAY_NAME, f.name)
      put(MediaStore.MediaColumns.MIME_TYPE, mimeOf(f))
      put(
        MediaStore.MediaColumns.RELATIVE_PATH,
        (if (video) Environment.DIRECTORY_MOVIES else Environment.DIRECTORY_PICTURES) + "/Antenna",
      )
      put(MediaStore.MediaColumns.IS_PENDING, 1)
    }
    val collection = if (video) {
      MediaStore.Video.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
    } else {
      MediaStore.Images.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
    }
    val resolver = app.contentResolver
    val uri = resolver.insert(collection, values) ?: throw Failure("unreadable", "the gallery refused the file")
    try {
      resolver.openOutputStream(uri)?.use { out -> f.inputStream().use { it.copyTo(out) } }
        ?: throw Failure("unreadable", "cannot write")
      resolver.update(uri, ContentValues().apply { put(MediaStore.MediaColumns.IS_PENDING, 0) }, null, null)
    } catch (e: Exception) {
      resolver.delete(uri, null, null)
      throw if (e is Failure) e else Failure("unreadable", e.javaClass.simpleName)
    }
  }

  /** The system's share sheet with the file (read-only access for the app the person picks). */
  private fun share(f: File): Boolean {
    val screen = MainActivity.current.get() ?: throw Failure("unreadable", "no screen")
    val uri = FileProvider.getUriForFile(app, "${app.packageName}.files", f)
    val send = Intent(Intent.ACTION_SEND)
      .setType(mimeOf(f))
      .putExtra(Intent.EXTRA_STREAM, uri)
      .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
    send.clipData = ClipData.newRawUri(f.name, uri)
    main.post { screen.startActivity(Intent.createChooser(send, null).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)) }
    return true
  }

  // Helpers.

  private fun freshFolder(name: String): File {
    val parent = File(app.cacheDir, name)
    sweep(parent)
    val d = File(parent, UUID.randomUUID().toString())
    if (!d.mkdirs()) throw Failure("convert", "no folder")
    return d
  }

  companion object {
    @Volatile var instance: AntennaMedia? = null

    /** A photo larger than this is not decoded (a decompression bomb gets no picture), as on the iPhone. */
    const val MAX_PHOTO_PIXELS = 200_000_000L
    private const val READ_WAIT_S = 90L
    val STREAM_TYPES = setOf("video/quicktime", "video/mp4")

    private val EXIF_TAGS = listOf(
      ExifInterface.TAG_DATETIME, ExifInterface.TAG_DATETIME_ORIGINAL, ExifInterface.TAG_DATETIME_DIGITIZED,
      ExifInterface.TAG_OFFSET_TIME, ExifInterface.TAG_OFFSET_TIME_ORIGINAL, ExifInterface.TAG_MAKE,
      ExifInterface.TAG_MODEL, ExifInterface.TAG_GPS_LATITUDE, ExifInterface.TAG_GPS_LATITUDE_REF,
      ExifInterface.TAG_GPS_LONGITUDE, ExifInterface.TAG_GPS_LONGITUDE_REF, ExifInterface.TAG_GPS_ALTITUDE,
      ExifInterface.TAG_GPS_ALTITUDE_REF, ExifInterface.TAG_GPS_TIMESTAMP, ExifInterface.TAG_GPS_DATESTAMP,
      ExifInterface.TAG_LENS_MODEL, ExifInterface.TAG_F_NUMBER, ExifInterface.TAG_EXPOSURE_TIME,
      ExifInterface.TAG_PHOTOGRAPHIC_SENSITIVITY, ExifInterface.TAG_FOCAL_LENGTH,
    )

    /** The size [w]×[h] scaled down so its longer side is at most [maxSide]; never enlarged. */
    fun fit(w: Int, h: Int, maxSide: Int): Size {
      val longer = max(w, h)
      if (longer <= maxSide || longer <= 0) return Size(w, h)
      val s = maxSide.toDouble() / longer
      return Size(max(1, (w * s).roundToInt()), max(1, (h * s).roundToInt()))
    }

    /** The photo at [f] decoded in sRGB at the size [target] picks from its encoded size; refuses bombs. */
    fun decode(f: File, target: (Int, Int) -> Size): Bitmap {
      val source = ImageDecoder.createSource(f)
      return try {
        ImageDecoder.decodeBitmap(source) { decoder, info, _ ->
          val w = info.size.width
          val h = info.size.height
          if (w <= 0 || h <= 0 || w.toLong() * h > MAX_PHOTO_PIXELS) throw Failure("unreadable", "${w}x$h is too large")
          val t = target(w, h)
          decoder.setTargetSize(t.width, t.height)
          decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
          decoder.setTargetColorSpace(ColorSpace.get(ColorSpace.Named.SRGB))
        }
      } catch (e: ImageDecoder.DecodeException) {
        throw Failure("unsupported", "not a picture this phone can read")
      }
    }

    fun jpeg(b: Bitmap, quality: Int = 85): ByteArray {
      val out = ByteArrayOutputStream()
      if (!b.compress(Bitmap.CompressFormat.JPEG, quality, out)) throw Failure("unreadable", "encode")
      return out.toByteArray()
    }

    fun mimeOf(f: File): String {
      val ext = f.extension.lowercase()
      return when (ext) {
        "heic" -> "image/heic"
        "heif" -> "image/heif"
        "avif" -> "image/avif"
        "mov" -> "video/quicktime"
        else -> MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext) ?: "application/octet-stream"
      }
    }

    fun isVideo(f: File) = mimeOf(f).startsWith("video/")

    /** Copies of earlier picks and conversions (a video can be large) go after a day: by then each was used. */
    fun sweep(parent: File) {
      val cutoff = System.currentTimeMillis() - 24 * 3600 * 1000L
      parent.listFiles()?.forEach { if (it.lastModified() < cutoff) it.deleteRecursively() }
    }
  }
}
