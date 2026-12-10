// SPDX-License-Identifier: AGPL-3.0-only
// What a file of a chat is and how the chat shows it, the native app's one media classifier (as lib/state/media.dart
// is the Flutter app's, T-27): a photo, a video, a voice message, a video circle or any other file, decided here and
// only here, for both sides of a send, so the same photo can never be a picture in one place and a file row in another.
// By the core's record of a sent file (`media_kind`, D-222), then the type this device's check found in its bytes,
// then the sender's, then the name when nobody typed it. Pure: no UI, no I/O.
//
// `MediaItem` is what one bubble shows (`MediaBubbleContent`): one photo, an album of any count, a video, a file card,
// a voice message or a video circle. Its size is reserved from the metadata (the contact's description or a group
// file's fields), so the chat never jumps when the picture arrives.

import Foundation

/// What a file is, by its content.
enum MediaClass: Sendable {
    /// A still picture: PNG, JPEG, GIF, WebP, BMP, TIFF.
    case picture
    /// A camera photo in an ISO-BMFF container (HEIC, HEIF, AVIF): only the OS decodes it (D-159, D-165).
    case cameraPhoto
    case video
    case audio
    case text
    case other

    var isPhoto: Bool { self == .picture || self == .cameraPhoto }
}

enum MediaRules {
    /// The check's types of camera photos and videos.
    static let cameraPhotoMimes: Set<String> = ["image/heic", "image/heif", "image/avif"]
    static let cameraVideoMimes: Set<String> = ["video/quicktime", "video/mp4"]
    /// A voice message's type.
    static let voiceMime = "audio/mp4"
    /// Photos sent one after another within this time join one album.
    static let albumGapMs: Int64 = 2 * 60 * 1000
    /// The most photos in one album: one pick of the system's picker (D-228).
    static let albumMax = 100
    /// The most tiles an album's bubble draws; a larger one shows "+N" over the last.
    static let albumShown = 9
    /// The loudness samples a voice message's waveform has.
    static let waveformSamples = 64
    /// The longest video circle.
    static let circleMaxMs: Int64 = 60_000
    /// The check's labels that say the container was not parsed whole: such a file is never decoded here.
    static let unverifiedLabels: Set<String> = ["malformed_media", "media_unverified"]

    static func classOf(mime: String?) -> MediaClass? {
        guard let m = mime?.lowercased(), !m.isEmpty else { return nil }
        if cameraPhotoMimes.contains(m) { return .cameraPhoto }
        if m.hasPrefix("image/svg") { return .text }
        if m.hasPrefix("image/") { return .picture }
        if m.hasPrefix("video/") { return .video }
        if m.hasPrefix("audio/") { return .audio }
        if m.hasPrefix("text/") || ["application/json", "application/xml", "application/x-yaml", "application/toml"]
            .contains(m)
        {
            return .text
        }
        return nil
    }

    /// What a [name] alone suggests: only for a file nobody typed by its bytes.
    static func classOf(name: String) -> MediaClass {
        switch (name as NSString).pathExtension.lowercased() {
        case "heic", "heif", "avif": return .cameraPhoto
        case "png", "jpg", "jpeg", "jfif", "gif", "webp", "bmp", "tif", "tiff": return .picture
        case "mov", "mp4", "m4v": return .video
        case "m4a", "mp3", "aac", "wav", "caf", "opus", "ogg": return .audio
        case "txt", "md", "csv", "json", "yaml", "yml", "xml", "html", "swift", "rs", "py", "js", "ts", "log", "svg":
            return .text
        default: return .other
        }
    }

    /// `circle-20261203-174512.mp4`: a video message's name (D-213).
    static func isCircleName(_ name: String) -> Bool {
        let n = name.lowercased()
        return n.hasPrefix("circle-") && n.hasSuffix(".mp4") && !n.contains("/")
    }

    static func stamp(_ t: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f.string(from: t)
    }

    /// The name a voice message is sent under: `voice-20261201-174512.m4a`.
    static func voiceFileName(_ t: Date = Date()) -> String { "voice-\(stamp(t)).m4a" }

    /// The name a video circle is sent under: `circle-20261203-174512.mp4`.
    static func circleFileName(_ t: Date = Date()) -> String { "circle-\(stamp(t)).mp4" }

    /// The waveform of a take: [levels] (0…1) cut into [samples] spans, each its loudest moment, scaled so the
    /// loudest span is 255. Silence is all zeros; an empty take is `[0]`.
    static func waveform(_ levels: [Double], samples: Int = waveformSamples) -> [Int] {
        if levels.isEmpty || samples < 1 { return [0] }
        let n = min(samples, levels.count)
        var peaks = [Double](repeating: 0, count: n)
        for (i, l) in levels.enumerated() {
            let b = i * n / levels.count
            let v = l.isNaN ? 0 : min(1, max(0, l))
            if v > peaks[b] { peaks[b] = v }
        }
        let top = peaks.max() ?? 0
        if top <= 0 { return [Int](repeating: 0, count: n) }
        return peaks.map { min(255, max(0, Int(($0 / top * 255).rounded()))) }
    }

    /// The calm shape drawn when nobody described a voice message's loudness (D-218): the same for the same [seed].
    static func neutralWaveform(_ seed: String, samples: Int = waveformSamples) -> [Int] {
        var h: UInt32 = 0x811c_9dc5
        for c in seed.utf16 { h = (h ^ UInt32(c)) &* 0x0100_0193 }
        let phase = Double(h % 628) / 100
        return (0..<samples).map { i in
            let v = 128 + 40 * sin(Double(i) * 0.55 + phase) + 22 * sin(Double(i) * 1.7 + 2 * phase)
            return min(190, max(85, Int(v.rounded())))
        }
    }

    /// [waveform] (0…255) spread or squeezed to [bars] values 0…1 for drawing.
    static func bars(_ waveform: [Int], count bars: Int) -> [Double] {
        guard bars > 0 else { return [] }
        guard !waveform.isEmpty else { return [Double](repeating: 0, count: bars) }
        return (0..<bars).map { b in
            let from = b * waveform.count / bars
            let to = max(from + 1, (b + 1) * waveform.count / bars)
            return Double(waveform[from..<min(to, waveform.count)].max() ?? 0) / 255
        }
    }

    /// How an album of [n] is laid out: the number of photos in each row, top to bottom (lib/state/media.dart).
    static func albumRows(_ n: Int) -> [Int] {
        if n <= 0 { return [] }
        if n <= 2 { return [n] }
        if n == 3 { return [1, 2] }
        if n == 4 { return [2, 2] }
        let threes = n / 3
        switch n % 3 {
        case 0: return [Int](repeating: 3, count: threes)
        case 1: return [2, 2] + [Int](repeating: 3, count: threes - 1)
        default: return [2] + [Int](repeating: 3, count: threes)
        }
    }

    static func sizeText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static func durationText(ms: Int64) -> String {
        let s = Int((Double(ms) / 1000).rounded())
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

/// One file of a chat, as the media views need it.
struct MediaFile: Identifiable, Hashable, Sendable {
    var id: String
    /// The history message that offered it (the chat's message id).
    var messageId: String?
    var outgoing: Bool
    var name: String
    var size: Int64
    /// This device's check's type for a received file; the sender's (or the record's) for a sent one.
    var mime: String?
    var senderMime: String
    var state: String
    var verdict: String?
    var labels: [String]
    /// `photo`, `video`, `voice`, from the core's record of a sent file (D-222).
    var mediaKind: String?
    var width: Int?
    var height: Int?
    var durationMs: Int64?
    var hasPoster: Bool
    var waveform: [Int]?
    var transcript: FileTranscript?
    /// The saved original (received and accepted) or the local copy (sent), absolute.
    var savedPath: String?
    var fetchOnTap: Bool
    var held: FileHeld?
    var withdrawal: String?
    var reason: String?
    var createdMs: Int64
    var contact: String
    var linkId: String
    /// The sender may show it inline: a contact at trust level 3 or above, or a person kept Normal or closer (D-165).
    /// The chat sets it from the contact; a received camera file is decoded only when this is on.
    var trusted: Bool = false

    init(_ f: FileInfo, trusted: Bool = false) {
        id = f.id
        messageId = f.messageId
        outgoing = !f.incoming
        name = f.savedAs ?? f.name
        size = f.size
        mime = f.mime
        senderMime = f.senderMime
        state = f.state
        verdict = f.verdict
        labels = (f.labels ?? []) + (f.findings ?? []).map(\.code)
        mediaKind = f.mediaKind
        if let m = f.media, m.width > 0, m.height > 0 {
            width = m.width
            height = m.height
        }
        durationMs = f.media?.durationMs
        hasPoster = f.media?.poster ?? false
        waveform = f.media?.waveform
        transcript = f.media?.transcript
        savedPath = f.savedPath
        fetchOnTap = f.fetchOnTap ?? false
        held = f.held
        withdrawal = f.withdrawal
        reason = f.reason
        createdMs = f.createdMs
        contact = f.contact
        linkId = f.linkId
        self.trusted = trusted
    }

    /// A group message's file (D-172): its record, when there is one, is an ordinary file with this id.
    init(group m: GroupMessageView, file g: GroupFileView, record: FileInfo?) {
        self.init(
            record
                ?? FileInfo(
                    id: g.id, contact: m.contact ?? "", linkId: g.linkId ?? "", direction: m.own ? "out" : "in",
                    name: m.fileName ?? g.id, size: g.size, senderMime: g.senderMime, senderVerdict: "",
                    state: m.own ? "sent" : "offered", blake3: "", messageId: m.id, createdMs: m.ts))
        messageId = m.id
        if let w = g.width, let h = g.height, w > 0, h > 0 {
            width = w
            height = h
        }
        if durationMs == nil { durationMs = g.durationMs }
    }

    /// A file the daemon keeps no record of any more, from its history line (CONTROL §14): `file: <name> (<size>
    /// bytes, <mime>, blake3 <hex>)`; `nil` for any other text.
    init?(historyLine text: String, messageId: String, outgoing: Bool, ts: Int64, state: String) {
        guard text.hasPrefix("file: "), text.hasSuffix(")"), let open = text.range(of: " (", options: .backwards)
        else { return nil }
        let inner = text[open.upperBound..<text.index(before: text.endIndex)].components(separatedBy: ", ")
        guard inner.count == 3, inner[0].hasSuffix(" bytes"), let size = Int64(inner[0].dropLast(6)) else {
            return nil
        }
        id = messageId
        self.messageId = messageId
        self.outgoing = outgoing
        name = String(text[text.index(text.startIndex, offsetBy: 6)..<open.lowerBound])
        self.size = size
        senderMime = inner[1]
        self.state = state
        labels = []
        hasPoster = false
        fetchOnTap = false
        createdMs = ts
        contact = ""
        linkId = ""
    }

    /// What it is: the core's record of a sent file, then this device's check (unless it failed), then the sender's
    /// type, then its name.
    var mediaClass: MediaClass {
        switch mediaKind {
        case "photo": return MediaRules.cameraPhotoMimes.contains((mime ?? senderMime).lowercased()) ? .cameraPhoto : .picture
        case "video": return .video
        case "voice": return .audio
        default: break
        }
        if verdict != "failed", let own = MediaRules.classOf(mime: mime) { return own }
        // Before this device's check the sender's word shapes the placeholder, never what is decoded
        if let claimed = MediaRules.classOf(mime: senderMime) { return claimed }
        return MediaRules.classOf(name: name)
    }

    var isPhoto: Bool { mediaClass.isPhoto }

    var isVoice: Bool {
        if let k = mediaKind { return k == "voice" }
        if !outgoing {
            if let m = mime { return m == MediaRules.voiceMime }
            return waveform != nil
        }
        if let m = mime ?? (senderMime.isEmpty ? nil : senderMime) { return m == MediaRules.voiceMime }
        return name.lowercased().hasSuffix(".m4a")
    }

    /// A video message (D-213): a video by content, a circle's name, and square when its size is known.
    var isCircle: Bool {
        guard mediaClass == .video, MediaRules.isCircleName(name) else { return false }
        guard let w = width, let h = height, w > 0, h > 0 else { return true }
        return w == h
    }

    var withdrawn: Bool { state == "withdrawn" }

    /// A received file's check passed whole: clean, no unverified container.
    var checkedClean: Bool {
        verdict == "clean" && !labels.contains(where: MediaRules.unverifiedLabels.contains)
    }

    /// The D-165 gate for a received camera file: saved here, from a trusted sender, checked clean. Own files always.
    var mayDecodeOriginal: Bool {
        if outgoing { return savedPath != nil }
        return trusted && state == "accepted" && savedPath != nil && checkedClean
    }

    /// The shown aspect ratio (width / height), from the metadata; 4:3 when nobody said.
    var aspect: CGFloat {
        guard let w = width, let h = height, w > 0, h > 0 else { return isCircle ? 1 : 4.0 / 3.0 }
        return CGFloat(w) / CGFloat(h)
    }

    /// Joins the album [self] ends: both photos, the same side, close in time.
    func joins(_ next: MediaFile) -> Bool {
        isPhoto && next.isPhoto && outgoing == next.outgoing && abs(next.createdMs - createdMs) <= MediaRules.albumGapMs
    }
}

/// What one bubble shows.
enum MediaItem: Identifiable, Hashable, Sendable {
    case photo(MediaFile)
    case album([MediaFile])
    case video(MediaFile)
    case file(MediaFile)
    case voice(MediaFile)
    case circle(MediaFile)

    var id: String {
        switch self {
        case .photo(let f), .video(let f), .file(let f), .voice(let f), .circle(let f): return f.id
        case .album(let fs): return fs.first?.id ?? "album"
        }
    }

    /// Every file of the bubble, in order.
    var files: [MediaFile] {
        switch self {
        case .photo(let f), .video(let f), .file(let f), .voice(let f), .circle(let f): return [f]
        case .album(let fs): return fs
        }
    }

    var outgoing: Bool { files.first?.outgoing ?? false }

    /// The bubble for one file. A withdrawn, refused or held file is its card, whatever it is.
    static func of(_ f: MediaFile) -> MediaItem {
        if f.withdrawn || f.held != nil || f.state == "refused" || f.state == "rejected" || f.state == "blocked" {
            return .file(f)
        }
        if f.isVoice { return .voice(f) }
        if f.isCircle { return .circle(f) }
        switch f.mediaClass {
        case .picture, .cameraPhoto: return .photo(f)
        case .video: return .video(f)
        default: return .file(f)
        }
    }

    /// The bubbles of a run of files in chat order: photos one after another (same side, within two minutes, at most
    /// one picker's worth) form one album; everything else is its own bubble.
    static func grouping(_ files: [MediaFile]) -> [MediaItem] {
        var out: [MediaItem] = []
        var run: [MediaFile] = []
        func flush() {
            if run.count == 1 { out.append(.photo(run[0])) } else if run.count > 1 { out.append(.album(run)) }
            run = []
        }
        for f in files {
            let item = of(f)
            if case .photo = item {
                if let last = run.last, last.joins(f), run.count < MediaRules.albumMax {
                    run.append(f)
                } else {
                    flush()
                    run = [f]
                }
            } else {
                flush()
                out.append(item)
            }
        }
        flush()
        return out
    }
}
