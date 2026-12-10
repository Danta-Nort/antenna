// SPDX-License-Identifier: AGPL-3.0-only
@file:OptIn(UnstableApi::class)

// The system-style full-screen player for a contact's video (D-165, D-166, D-168): Media3's ExoPlayer with its own
// controls, over the phone's decoders (HEVC, HDR shown as HDR where the screen can).
//
// - A saved original plays from its file.
// - A video that is still arriving (D-166) plays through [StreamSource]: Media3 asks for byte ranges in the order it
//   needs them (the head, the index at the end of a camera file, then the samples and wherever the person seeks), and
//   every byte comes from AntennaMedia.readRange, that is the daemon's `file_range`: verified, decrypted ranges after
//   the video's index passed the daemon's check. Nothing of the file is written to disk for the player, and no other
//   source (no network, no cache) is used.
package com.stillbyte.antenna

import android.net.Uri
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.BaseDataSource
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSourceException
import androidx.media3.datasource.DataSpec
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.ProgressiveMediaSource
import androidx.media3.ui.PlayerView
import java.io.IOException

class MediaPlayerActivity : ComponentActivity() {
  private var player: ExoPlayer? = null
  private var stream: String? = null

  override fun onCreate(savedInstanceState: Bundle?) {
    super.onCreate(savedInstanceState)
    val view = PlayerView(this)
    setContentView(view)
    title = intent.getStringExtra(EXTRA_TITLE) ?: ""
    val p = ExoPlayer.Builder(this).build()
    // Tests never play sound through the device (the owner's rule for every app of ours).
    if (AntennaApp.testsMuted) p.volume = 0f
    view.player = p
    player = p
    val path = intent.getStringExtra(EXTRA_PATH)
    val id = intent.getStringExtra(EXTRA_STREAM)
    when {
      path != null -> p.setMediaItem(MediaItem.fromUri(Uri.fromFile(java.io.File(path))))
      id != null -> {
        val size = intent.getLongExtra(EXTRA_SIZE, 0)
        val mime = intent.getStringExtra(EXTRA_MIME) ?: ""
        val media = AntennaMedia.instance
        if (size <= 0 || media == null) {
          finish()
          return
        }
        stream = id
        val item = MediaItem.Builder().setUri(Uri.parse("antenna-stream://video/$id")).setMimeType(mime).build()
        val factory = DataSource.Factory { StreamSource(size) { offset, len -> media.readRange(id, offset, len) } }
        p.setMediaSource(ProgressiveMediaSource.Factory(factory).createMediaSource(item))
      }
      else -> {
        finish()
        return
      }
    }
    p.prepare()
    p.playWhenReady = true
  }

  override fun onStop() {
    super.onStop()
    player?.pause()
  }

  override fun onDestroy() {
    player?.release()
    player = null
    stream?.let { AntennaMedia.instance?.streamClosed(it) }
    super.onDestroy()
  }

  /**
   * A [DataSource] over a video of [size] bytes whose every byte comes from [read] (offset, length → bytes, or `null`
   * when they did not come), asked for in pieces of at most [PIECE]. A range that does not come fails the read, which
   * the player shows as its own error; it never falls back to another source.
   */
  class StreamSource(private val size: Long, private val read: (Long, Int) -> ByteArray?) : BaseDataSource(false) {
    private var uri: Uri? = null
    private var pos = 0L
    private var end = 0L
    private var piece = ByteArray(0)
    private var pieceAt = -1L

    override fun open(dataSpec: DataSpec): Long {
      uri = dataSpec.uri
      transferInitializing(dataSpec)
      if (dataSpec.position > size) throw DataSourceException(PlaybackException.ERROR_CODE_IO_READ_POSITION_OUT_OF_RANGE)
      pos = dataSpec.position
      end = if (dataSpec.length == C.LENGTH_UNSET.toLong()) size else minOf(size, pos + dataSpec.length)
      transferStarted(dataSpec)
      return end - pos
    }

    override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
      if (length == 0) return 0
      if (pos >= end) return C.RESULT_END_OF_INPUT
      if (pieceAt < 0 || pos < pieceAt || pos >= pieceAt + piece.size) {
        val n = minOf(PIECE.toLong(), end - pos).toInt()
        val got = read(pos, n)
        if (got == null || got.isEmpty() || got.size > n) throw IOException("the range did not arrive")
        piece = got
        pieceAt = pos
      }
      val i = (pos - pieceAt).toInt()
      val n = minOf(length.toLong(), (piece.size - i).toLong(), end - pos).toInt()
      System.arraycopy(piece, i, buffer, offset, n)
      pos += n
      bytesTransferred(n)
      return n
    }

    override fun getUri(): Uri? = uri

    override fun close() {
      if (uri != null) {
        uri = null
        transferEnded()
      }
    }

    companion object {
      /** The most bytes asked for at once, as on the iPhone. */
      const val PIECE = 512 * 1024
    }
  }

  companion object {
    const val EXTRA_PATH = "path"
    const val EXTRA_STREAM = "stream"
    const val EXTRA_SIZE = "size"
    const val EXTRA_MIME = "mime"
    const val EXTRA_TITLE = "title"
  }
}
