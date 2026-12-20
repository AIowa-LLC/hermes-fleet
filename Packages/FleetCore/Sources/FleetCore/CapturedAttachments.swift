import Foundation

/// Attachments the user makes on the spot from the composer's Add menu: a
/// photo from the camera, a document scan, or a voice note. Each one ends up
/// as ordinary bytes staged through `AttachmentStagingProviding`, exactly like
/// a picked photo or file, so the gateway wire is unchanged:
/// - a camera photo is a JPEG and goes through `image.attach_bytes`;
/// - a document scan is a PDF and goes through `pdf.attach`;
/// - a voice note is an AAC `.m4a` file and goes through `file.attach`, so
///   the agent gets an `@file:` ref to the recording.
///
/// A voice note is also transcribed on the device, and the transcript lands
/// in the composer for the user to read and edit before sending. The audio
/// leaves the device only when the user sends a voice note they recorded.

/// One finished voice-note recording.
public struct VoiceNoteClip: Equatable, Sendable {
    /// The recorded audio (AAC in an MPEG-4 container, `.m4a`).
    public let audio: Data
    /// How long the recording runs, in seconds.
    public let duration: TimeInterval
    /// On-device transcript, or nil when the device could not transcribe it
    /// (speech recognition denied, unsupported language, or no speech heard).
    public let transcript: String?

    public init(audio: Data, duration: TimeInterval, transcript: String?) {
        self.audio = audio
        self.duration = duration
        self.transcript = transcript
    }
}

/// Seam for recording a voice note. Lives in FleetCore so FleetUI never
/// imports AVFoundation or Speech; the concrete recorder is injected at the
/// composition root and tests inject scripted doubles.
public protocol VoiceNoteRecording: Sendable {
    /// Ask for the microphone (and speech recognition, which only improves
    /// the note with a transcript). `.authorized` means recording can start.
    func requestAuthorization() async -> VoiceAuthorization
    /// Start recording. Throws `VoiceError` when the audio session or the
    /// recorder cannot start.
    func startRecording() async throws
    /// Stop recording and return the clip (transcribed on the device when
    /// possible). Throws when nothing usable was recorded.
    func finishRecording() async throws -> VoiceNoteClip
    /// Stop recording and throw the audio away.
    func cancelRecording() async
}

/// Fail-closed default when no recorder is wired: every call fails honestly
/// and the Add menu hides Voice Note.
public struct UnsupportedVoiceNoteRecorder: VoiceNoteRecording {
    public init() {}
    public func requestAuthorization() async -> VoiceAuthorization { .undetermined }
    public func startRecording() async throws { throw VoiceError.unsupported }
    public func finishRecording() async throws -> VoiceNoteClip { throw VoiceError.unsupported }
    public func cancelRecording() async {}
}

/// Pure rules shared by the capture flows (names, limits, sizes, and how a
/// voice-note transcript joins the composer draft). Testable without a
/// camera, a scanner or a microphone.
public enum CapturedAttachmentRules {

    /// MIME type sent with a voice note's bytes.
    public static let voiceNoteMIME = "audio/mp4"

    /// The longest voice note the recorder keeps, in seconds. Five minutes of
    /// mono AAC at 32 kbps is about 1.2 MB, far under the 10 MB client cap.
    public static let voiceNoteMaxDuration: TimeInterval = 300

    /// Pages per scanned PDF. The gateway renders at most 25 pages per
    /// `pdf.attach` call (server cap), so a longer scan keeps its first 25.
    public static let scanMaxPages = 25

    /// Longest side, in pixels, of a camera photo before it is sent. Large
    /// enough to read a whiteboard or a label, small enough to keep vision
    /// tokens and upload time down.
    public static let photoMaxLongSide = 2048

    /// Longest side, in pixels, of one scanned page inside the PDF.
    public static let scanPageMaxLongSide = 1700

    /// JPEG quality for a camera photo.
    public static let photoJPEGQuality = 0.8

    /// JPEG quality for one scanned page.
    public static let scanPageJPEGQuality = 0.6

    /// File name for a camera photo, for example `photo-20261220-140307.jpg`.
    public static func photoFilename(at date: Date, timeZone: TimeZone = .current) -> String {
        "photo-\(stamp(date, timeZone: timeZone)).jpg"
    }

    /// File name for a document scan, for example `scan-20261220-140307.pdf`.
    public static func scanFilename(at date: Date, timeZone: TimeZone = .current) -> String {
        "scan-\(stamp(date, timeZone: timeZone)).pdf"
    }

    /// File name for a voice note, for example `voice-note-20261220-140307.m4a`.
    public static func voiceNoteFilename(at date: Date, timeZone: TimeZone = .current) -> String {
        "voice-note-\(stamp(date, timeZone: timeZone)).m4a"
    }

    /// How many scanned pages go into the PDF and how many are left out.
    public static func scanPages(captured count: Int) -> (kept: Int, leftOut: Int) {
        let captured = max(0, count)
        let kept = min(captured, scanMaxPages)
        return (kept, captured - kept)
    }

    /// The note shown when a scan had more pages than one PDF can carry, or
    /// nil when every page fits.
    public static func scanLimitNotice(captured count: Int) -> String? {
        let pages = scanPages(captured: count)
        guard pages.leftOut > 0 else { return nil }
        return "Attached the first \(pages.kept) of \(count) pages. Hermes reads up to \(scanMaxPages) pages per PDF, so scan the rest as a second document."
    }

    /// Pixel size that fits `maxLongSide` on its longer side, keeping the
    /// aspect ratio. Never scales up; a degenerate size comes back unchanged.
    public static func scaledSize(width: Int, height: Int, maxLongSide: Int) -> (width: Int, height: Int) {
        guard width > 0, height > 0, maxLongSide > 0 else { return (width, height) }
        let longSide = max(width, height)
        guard longSide > maxLongSide else { return (width, height) }
        let scale = Double(maxLongSide) / Double(longSide)
        let scaledWidth = max(1, Int((Double(width) * scale).rounded()))
        let scaledHeight = max(1, Int((Double(height) * scale).rounded()))
        return (scaledWidth, scaledHeight)
    }

    /// Add a voice-note transcript to the composer draft. The transcript goes
    /// on its own line after anything already typed; an empty or missing
    /// transcript leaves the draft as it was.
    public static func composerText(appendingTranscript transcript: String?, to draft: String) -> String {
        let spoken = (transcript ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spoken.isEmpty else { return draft }
        let typed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        return typed.isEmpty ? spoken : typed + "\n" + spoken
    }

    /// Recording time as the voice-note sheet shows it, for example `1:05`.
    public static func elapsedLabel(_ seconds: TimeInterval) -> String {
        let whole = max(0, Int(seconds.rounded(.down)))
        return String(format: "%d:%02d", whole / 60, whole % 60)
    }

    private static func stamp(_ date: Date, timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(
            format: "%04d%02d%02d-%02d%02d%02d",
            parts.year ?? 0, parts.month ?? 0, parts.day ?? 0,
            parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0)
    }
}
