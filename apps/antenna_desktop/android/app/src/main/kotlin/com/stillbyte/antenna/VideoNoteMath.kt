// SPDX-License-Identifier: AGPL-3.0-only
// The arithmetic of a video message on Android (D-213; the recorder is AntennaVideoNote.kt): which way the camera's
// frames are turned, the centre square, the camera's size and frame rate, the clocks, the warm-up and the end of a take.
// Pure Kotlin, no Android classes, so VideoNoteTest checks it on the JVM without a camera (the iPhone once recorded
// sideways circles from a fixed rotation, TROUBLESHOOTING "A circle records sideways": here nothing is fixed).
package com.stillbyte.antenna

import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

object VideoNoteMath {
  /** The side of the square file. */
  const val SIDE = 720

  /** The longest take (lib/state/media.dart `videoNoteMaxMs`). */
  const val MAX_MS = 60_000L

  /** About 2 Mbit/s for the picture, as the iPhone's file. */
  const val VIDEO_BIT_RATE = 2_000_000

  /** AAC mono, 44.1 kHz (every Android microphone has it), 64 kbit/s, as the iPhone's file. */
  const val AUDIO_RATE = 44_100
  const val AUDIO_BIT_RATE = 64_000

  const val FPS = 30

  // ---- Orientation and the square

  /** A 2 × 2 integer matrix, row-major: (a b; c d). Only signed permutations (quarter turns and mirrors) occur here. */
  data class M2(val a: Int, val b: Int, val c: Int, val d: Int) {
    operator fun times(o: M2) = M2(a * o.a + b * o.c, a * o.b + b * o.d, c * o.a + d * o.c, c * o.b + d * o.d)

    /** The inverse of a signed permutation is its transpose. */
    fun t() = M2(a, c, b, d)

    val det get() = a * d - b * c
  }

  private val I2 = M2(1, 0, 0, 1)

  /** Down is +y (image rows): a quarter turn counter-clockwise as seen, (x, y) → (y, −x). */
  private val CCW90 = M2(0, 1, -1, 0)

  /**
   * How a picture upright in the phone's natural (portrait) orientation reads the camera's buffer: from a point of the
   * upright picture to the buffer's point, both centred with y down. SENSOR_ORIENTATION is the clockwise angle that turns
   * the buffer upright, the same for the front and the back camera when the picture is not mirrored (the file never
   * is), so the reading turns the other way by that angle.
   */
  fun uprightReading(sensorOrientation: Int): M2 {
    var m = I2
    repeat(((sensorOrientation % 360 + 360) % 360) / 90) { m = m * CCW90 }
    return m
  }

  /**
   * What a SurfaceTexture's transform matrix (column-major 4 × 4, `getTransformMatrix`) already does to the buffer, as a
   * reading like [uprightReading]: Android turns (and, for the front camera, mirrors) a preview stream itself, a
   * phone's HAL may not, and the matrix always flips rows for GL. Its entries are scaled by the buffer's crop, so only
   * their signs count.
   */
  fun streamReading(st: FloatArray): M2 {
    val big = maxOf(abs(st[0]), abs(st[4]), abs(st[1]), abs(st[5])) / 2
    fun s(x: Float) = if (abs(x) < big) 0 else if (x > 0) 1 else -1
    // (s, t) from (u, v): rows s and t, columns u and v; times the y flip between GL's v (up) and image rows (down)
    val g = M2(s(st[0]), s(st[4]), s(st[1]), s(st[5]))
    return g * M2(1, 0, 0, -1)
  }

  /** The stream's own matrix mirrors (the front camera's preview on Android, before API 33's mirror mode). */
  fun mirrored(st: FloatArray) = streamReading(st).det < 0

  /**
   * The texture matrix (column-major 4 × 4) a quad over the whole square file uses: the camera's [st] matrix after a
   * correction that turns the picture upright for [sensorOrientation] whatever the stream already did, undoes any
   * mirror, and cuts the centre square of a [width] × [height] buffer.
   */
  fun texMatrix(st: FloatArray, sensorOrientation: Int, width: Int, height: Int): FloatArray {
    val a = streamReading(st)
    val want = uprightReading(sensorOrientation)
    val side = min(width, height).toDouble()
    val sx = side / width
    val sy = side / height
    // out (u, v) → centred, y down: o = D (out − ½); buffer b = S want o; the stream's input m = aᵀ b; (u, v) = D m + ½
    val r = a.t() * want
    // L = D · aᵀ · S · want · D, with S between aᵀ and want: write aᵀ·S as a 2 × 2 of doubles
    val at = a.t()
    val atS = doubleArrayOf(at.a * sx, at.b * sy, at.c * sx, at.d * sy)
    val l0 = doubleArrayOf(
      atS[0] * want.a + atS[1] * want.c, atS[0] * want.b + atS[1] * want.d,
      atS[2] * want.a + atS[3] * want.c, atS[2] * want.b + atS[3] * want.d,
    )
    // D on both sides flips the sign of the off-diagonal entries
    val l = doubleArrayOf(l0[0], -l0[1], -l0[2], l0[3])
    check(r.det != 0)
    val tx = 0.5 - (l[0] * 0.5 + l[1] * 0.5)
    val ty = 0.5 - (l[2] * 0.5 + l[3] * 0.5)
    val c = floatArrayOf(
      l[0].toFloat(), l[2].toFloat(), 0f, 0f,
      l[1].toFloat(), l[3].toFloat(), 0f, 0f,
      0f, 0f, 1f, 0f,
      tx.toFloat(), ty.toFloat(), 0f, 1f,
    )
    return mul(st, c)
  }

  /** Column-major 4 × 4 product a · b. */
  fun mul(a: FloatArray, b: FloatArray): FloatArray {
    val out = FloatArray(16)
    for (col in 0 until 4) for (row in 0 until 4) {
      var s = 0f
      for (k in 0 until 4) s += a[k * 4 + row] * b[col * 4 + k]
      out[col * 4 + row] = s
    }
    return out
  }

  /** (s, t) for (u, v) through a column-major texture matrix. */
  fun apply(m: FloatArray, u: Float, v: Float) =
    Pair(m[0] * u + m[4] * v + m[12], m[1] * u + m[5] * v + m[13])

  // ---- The camera's size and frame rate

  /**
   * The camera stream for a [SIDE] square: the smallest size whose short side is at least [SIDE] (a phone's 1280 × 720,
   * not its 4K), the 16:9 one among equals (the iPhone's 720p), else the largest there is.
   */
  fun streamSize(sizes: List<Pair<Int, Int>>): Pair<Int, Int>? {
    if (sizes.isEmpty()) return null
    val enough = sizes.filter { min(it.first, it.second) >= SIDE && max(it.first, it.second) <= 1920 }
    if (enough.isNotEmpty()) {
      return enough.minWith(
        compareBy<Pair<Int, Int>> { it.first.toLong() * it.second }
          .thenBy { abs(max(it.first, it.second) * 9 - min(it.first, it.second) * 16) },
      )
    }
    return sizes.maxBy { it.first.toLong() * it.second }
  }

  /** The auto-exposure range for 30 frames a second: a fixed 30 if offered, else the widest that tops out at 30. */
  fun fpsRange(ranges: List<Pair<Int, Int>>): Pair<Int, Int>? =
    ranges.firstOrNull { it.first == FPS && it.second == FPS }
      ?: ranges.filter { it.second == FPS }.maxByOrNull { it.first }
      ?: ranges.filter { it.second >= FPS }.minByOrNull { it.second }

  // ---- Clocks (nanoseconds of the monotonic clock, System.nanoTime)

  /**
   * A camera frame's timestamp on the monotonic clock. [realtime]: the camera stamps with elapsedRealtimeNanos
   * (SENSOR_INFO_TIMESTAMP_SOURCE_REALTIME), [realtimeMinusMono] apart from it. A stamp more than a second from [now]
   * (a camera with its own clock) is replaced by [now].
   */
  fun cameraToMono(ts: Long, realtime: Boolean, realtimeMinusMono: Long, now: Long): Long {
    val t = if (realtime) ts - realtimeMinusMono else ts
    return if (abs(t - now) > 1_000_000_000L) now else t
  }

  /** The microphone's frame 0 on the monotonic clock from an AudioTimestamp (frame [frame] at [nano]). */
  fun audioBase(nano: Long, frame: Long, rate: Int): Long = nano - frame * 1_000_000_000L / rate

  /** The time of the microphone's frame [frames]. */
  fun audioPts(base: Long, frames: Long, rate: Int): Long = base + frames * 1_000_000_000L / rate

  // ---- The warm-up

  /**
   * A camera warms up (its first frames, and the other camera's after a flip): its first frames are black, and its
   * exposure then climbs for a moment. As on the iPhone (AntennaVideoNote.swift), its frames are not written while
   * still near black, while their brightness still climbs fast, or while the camera says its exposure is still
   * searching, for at most [maxNs] from the first one; a dark room is recorded as it is after that. The first written
   * picture is stamped at the file's start and covers the warm-up.
   */
  class WarmUp(private val maxNs: Long = 600_000_000L, private val darkMean: Double = 12.0) {
    var warming = true
      private set
    private var from: Long? = null
    private val seen = ArrayDeque<Double>()

    /** True when the frame at [t] (brightness [mean], 0…255) may be written. */
    fun frame(t: Long, mean: Double, adjusting: Boolean): Boolean {
      if (!warming) return true
      val start = from ?: t.also { from = it }
      val climbing = seen.size >= 3 && mean > seen[seen.size - 3] * 1.15 + 1
      seen.addLast(mean)
      if (seen.size > 4) seen.removeFirst()
      if (t - start < maxNs && (mean < darkMean || climbing || seen.size < 3 || adjusting)) return false
      warming = false
      return true
    }

    /** Another camera: warm up again. */
    fun reset() {
      warming = true
      from = null
      seen.clear()
    }
  }

  // ---- One take's timeline

  /**
   * The file's timeline on the monotonic clock: it starts at the first sample of either kind (the microphone is usually
   * up before the camera; what is said from the first moment is kept), the first picture is stamped at that start, the
   * later ones at their own time (never backwards), and the take is at its longest [MAX_MS] after the start.
   */
  class Timeline {
    var start: Long? = null
      private set
    var lastVideo: Long? = null
      private set

    /** The file starts at [t] if nothing has come before. Its start. */
    @Synchronized
    fun begin(t: Long): Long = start ?: t.also { start = it }

    /** The presentation time of a picture of [t] about to be written, and it is noted as written. */
    @Synchronized
    fun video(t: Long): Long {
      val s = begin(t)
      val last = lastVideo
      val pts = if (last == null) s else max(t, last + 1_000L)
      lastVideo = pts
      return pts
    }

    /** The take's length so far: up to the last picture. */
    @Synchronized
    fun durationMs(): Int {
      val s = start ?: return 0
      val l = lastVideo ?: return 0
      return ((l - s) / 1_000_000L).toInt().coerceAtLeast(0)
    }

    /** A sample of [t] is at or past the longest take. */
    @Synchronized
    fun atLimit(t: Long): Boolean {
      val s = start ?: return false
      return t - s >= MAX_MS * 1_000_000L
    }

    /** Microseconds into the file for a sample of [t] (negative: before the file, dropped). */
    @Synchronized
    fun fileUs(t: Long): Long = (t - (start ?: t)) / 1_000L
  }

  // ---- The end of a take

  /**
   * How a take ends, once: by `stop` (the person), or by itself (the longest take, or the camera taken away: a call,
   * another app, the app sent to the background). [run] finishes the file and hands over its length; every caller is
   * told that length, the take is finished only once, and an end by itself is reported (`ended`) only when nothing had
   * ended it already. Not thread-safe: the recorder calls it on its own thread.
   */
  class Ending(private val run: (complete: (Int) -> Unit) -> Unit) {
    var finishing = false
      private set
    var finished = false
      private set
    private var ms = 0
    private val waiters = mutableListOf<(Int) -> Unit>()

    /** Finish (if not yet) and tell [done] the length once the file is whole. */
    fun finish(done: (Int) -> Unit) {
      if (finished) {
        done(ms)
        return
      }
      waiters.add(done)
      if (finishing) return
      finishing = true
      run { got ->
        if (!finished) {
          ms = got
          finished = true
          val all = waiters.toList()
          waiters.clear()
          for (w in all) w(got)
        }
      }
    }

    /** The take ended by itself: finished, and [report] told the length, unless something ended it first. */
    fun byItself(report: (Int) -> Unit) {
      if (finishing) return
      finish(report)
    }

    /** Thrown away: nothing is reported, the waiters hear 0. */
    fun cancelled() {
      finishing = true
      if (finished) return
      finished = true
      ms = 0
      val all = waiters.toList()
      waiters.clear()
      for (w in all) w(0)
    }
  }
}
