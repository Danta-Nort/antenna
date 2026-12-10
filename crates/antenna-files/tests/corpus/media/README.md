# Photo, video and voice fixtures (D-159, D-165)

Small files made for these tests, dedicated to the public domain (CC0-1.0, `REUSE.toml`). They stand in for what an
iPhone's camera writes in its "High Efficiency" mode, made with Apple's own encoders on macOS 27.2 (2026-11-16): the
picture is FFmpeg's `testsrc2` pattern, the sound a 440 Hz tone, the place the Royal Observatory, Greenwich.

| File | What | Made with | Size | SHA-256 |
| --- | --- | --- | --- | --- |
| `photo.heic` | HEIC still image, 2016×1512, 8-bit, brands `heic` / `mif1 MiPr miaf MiHB heic`, HEVC tiles in a grid, EXIF with GPS (51.4779 N, 0.0015 W) and `DateTimeOriginal` | ImageIO `CGImageDestination` (`public.heic`, quality 0.5) from `ffmpeg -f lavfi -i testsrc2=size=2016x1512 -frames:v 1` | 76,301 bytes | `72cf32b93475ad765320a0d6bf202a58f63849505417554da5f3759dda04e05f` |
| `poster.jpg` | JPEG, 320×240, the photo made small with its EXIF and GPS kept: a poster as a sender describes a photo with (`media/0`, D-165) | `sips -s format jpeg -s formatOptions 70 -Z 320 photo.heic --out poster.jpg` (macOS 27.2) | 10,893 bytes | `9d283557fc6b26b51eeafa4412e69044ffa584ff74572aef7f4069db5979633f` |
| `video-hdr.mov` | QuickTime movie (`qt  `), 2 s, HEVC Main 10 (`hvc1`, 10-bit 4:2:0) in BT.2020 with HLG (`arib-std-b67`), AAC 48 kHz, a location tag (`+51.4779-000.0015/`); `moov` after `mdat`, as a camera writes it | FFmpeg 9.0.2 with Apple's VideoToolbox encoder (`hevc_videotoolbox`, `-profile:v main10`, the colour set with `setparams` and `-color_*`) | 457,031 bytes | `21a29603add8e80d919639170a45722374ccd6bf2f7afa10b35947d70d12df43` |
| `circle.mp4` | MPEG-4 (`isom` / `isom iso2 avc1 mp41`), 1 s, H.264 High 720×720 (square) 30 fps, AAC-LC mono 44.1 kHz, `moov` before `mdat`: a video message as the iPhone app records one (D-213), named `circle-….mp4` when sent | `ffmpeg -f lavfi -i testsrc2=size=720x720:rate=30 -f lavfi -i sine=frequency=440:sample_rate=44100 -t 1 -c:v libx264 -profile:v high -pix_fmt yuv420p -b:v 400k -c:a aac -ac 1 -b:a 64k -movflags +faststart -map_metadata -1 -fflags +bitexact` (FFmpeg N-128544, 2026-12-03) | 60,234 bytes | `85b92c73ba25f05c0b2244c3b3f81887b94143007c224d8477a687f517230a6e` |
| `voice.m4a` | MPEG-4 audio (`M4A ` / `M4A mp42 isom`), 2 s, AAC-LC mono 24 kHz at 32 kbit/s, `moov` before `mdat`: what the iPhone app records as a voice message (D-165) | `afconvert -f m4af -d aac -b 32000 -c 1 -s 1` (Apple's AAC encoder, macOS 27.2.1, 2026-12-01) over `ffmpeg -f lavfi -i sine=frequency=440:sample_rate=24000 -t 2 -ac 1` | 9,569 bytes | `82b23637bc3037b32e4504f82a97d78fd122a9e46f25886fcf06ec2d8d6cdc24` |
| `stts-count.m4a` | MPEG-4 audio (`M4A `), a voice message's movie box whose time-to-sample table (`stts`) claims 1,986,622,208 entries of 8 bytes in a box of 24 bytes: a parser that sizes its table by the count asks for 15.9 GB. Refused before `mp4parse` runs (`src/media_tables.rs`) | Found by fuzzing the media check; not a camera's file | 1,901 bytes | `58500e8dd13b6706e38ab594978940614c904049aa7ad344d23b2378c8be5f7b` |

Dolby Vision needs Apple's camera pipeline (no encoder outside it writes the RPU and the `dvvC` box), so HLG stands in
for HDR here; the container check does not read the coded data either way.

Used by `src/media.rs` (the camera's files parse; cut short, they do not), `src/photo_items.rs` (the photo's items pass;
one retyped as JPEG 2000 does not, D-226), `tools/media-show-check.sh` (the out-of-process thumbnails),
`src/in_process.rs` (the phone's check passes them by structure with no preview) and `crates/antenna-cli/tests/media.rs`
(sent between two real daemons, they arrive with the same SHA-256, name and size; the poster reaches the contact only as
the JPEG its check rebuilt).

The commands, on a Mac with FFmpeg in `~/.local/bin`:

```sh
ffmpeg -f lavfi -i testsrc2=size=2016x1512 -frames:v 1 pattern.png
swift heic.swift   # CGImageDestinationCreateWithURL(…, UTType.heic, …) with kCGImageDestinationLossyCompressionQuality 0.5,
                   # kCGImagePropertyGPSDictionary {Latitude 51.4779 N, Longitude 0.0015 W}, Exif DateTimeOriginal
ffmpeg -f lavfi -i testsrc2=size=1280x720:rate=30 -f lavfi -i sine=frequency=440:sample_rate=48000 -t 2 \
  -vf "format=p010le,setparams=color_primaries=bt2020:color_trc=arib-std-b67:colorspace=bt2020nc:range=tv" \
  -c:v hevc_videotoolbox -profile:v main10 -b:v 1500k -tag:v hvc1 \
  -color_primaries bt2020 -color_trc arib-std-b67 -colorspace bt2020nc -color_range tv \
  -c:a aac -b:a 96k -metadata location="+51.4779-000.0015/" -metadata creation_time=2026-11-16T12:00:00Z video-hdr.mov
```
