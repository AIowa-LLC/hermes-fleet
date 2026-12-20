import Foundation
import AVFoundation
import Speech
import FleetCore

/// The concrete voice-note recorder: microphone capture to a short AAC file
/// with `AVAudioRecorder`, then an on-device transcript with the Speech
/// framework. Injected as the FleetCore `VoiceNoteRecording` seam.
///
/// Unlike dictation (`SpeechVoiceIO`), a voice note is an attachment: the
/// recorded audio is sent to the user's own gateway when they send the note,
/// through the normal `file.attach` path. Transcription still runs only on
/// the device and never falls back to Apple's servers. The temporary file is
/// deleted as soon as its bytes are read, or when the note is cancelled.
public final class AudioVoiceNoteRecorder: VoiceNoteRecording, @unchecked Sendable {

    // All mutable state is guarded by `lock` and touched only through the
    // synchronous helpers below.
    private let lock = NSLock()
    private var recorder: AVAudioRecorder?
    private var fileURL: URL?
    private var startedAt: Date?

    public init() {}

    // MARK: - Sync state helpers

    private func store(_ recorder: AVAudioRecorder?, url: URL?) {
        lock.lock(); defer { lock.unlock() }
        self.recorder = recorder
        self.fileURL = url
        self.startedAt = recorder == nil ? nil : Date()
    }

    private func takeRecording() -> (AVAudioRecorder?, URL?, Date?) {
        lock.lock(); defer { lock.unlock() }
        let taken = (recorder, fileURL, startedAt)
        recorder = nil
        fileURL = nil
        startedAt = nil
        return taken
    }

    private func isRecording() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return recorder != nil
    }

    // MARK: - Authorization

    /// The microphone decides; speech recognition is asked for too, but a
    /// "no" there only means the note arrives without a transcript.
    public func requestAuthorization() async -> VoiceAuthorization {
        if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
            _ = await withCheckedContinuation { (continuation: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
                SFSpeechRecognizer.requestAuthorization { status in
                    continuation.resume(returning: status)
                }
            }
        }
        switch AVAudioSession.sharedInstance().recordPermission {
        case .granted:
            return .authorized
        case .denied:
            return .denied
        case .undetermined:
            let granted = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                AVAudioSession.sharedInstance().requestRecordPermission { granted in
                    continuation.resume(returning: granted)
                }
            }
            return granted ? .authorized : .denied
        @unknown default:
            return .denied
        }
    }

    // MARK: - Recording

    public func startRecording() async throws {
        guard !isRecording() else { throw VoiceError.alreadyListening }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(
                .playAndRecord, mode: .default,
                options: [.duckOthers, .defaultToSpeaker, .allowBluetooth])
            try session.setActive(true, options: [])
        } catch {
            throw VoiceError.captureFailed("audio session: \(Self.nonSecret(error))")
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice-note-\(UUID().uuidString)")
            .appendingPathExtension("m4a")
        // Mono AAC at 32 kbps: clear speech, about 240 KB a minute.
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 22_050,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 32_000,
            AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue,
        ]
        let recorder: AVAudioRecorder
        do {
            recorder = try AVAudioRecorder(url: url, settings: settings)
        } catch {
            releaseSession()
            throw VoiceError.captureFailed("recorder: \(Self.nonSecret(error))")
        }
        // The recorder stops itself at the length limit; the sheet's timer
        // stops at the same point, and finishing reads whatever was kept.
        guard recorder.record(forDuration: CapturedAttachmentRules.voiceNoteMaxDuration) else {
            try? FileManager.default.removeItem(at: url)
            releaseSession()
            throw VoiceError.captureFailed("the microphone did not start")
        }
        store(recorder, url: url)
    }

    public func finishRecording() async throws -> VoiceNoteClip {
        let (recorder, url, startedAt) = takeRecording()
        guard let recorder, let url else { throw VoiceError.captureFailed("nothing was recording") }
        // `currentTime` reads 0 once the recorder stopped itself at the
        // limit, so the length comes from the wall clock, capped there.
        let duration = min(
            Date().timeIntervalSince(startedAt ?? Date()),
            CapturedAttachmentRules.voiceNoteMaxDuration)
        recorder.stop()
        releaseSession()
        defer { try? FileManager.default.removeItem(at: url) }
        let audio: Data
        do {
            audio = try Data(contentsOf: url)
        } catch {
            throw VoiceError.captureFailed("the recording could not be read")
        }
        let transcript = await Self.transcribeOnDevice(url: url)
        return VoiceNoteClip(audio: audio, duration: duration, transcript: transcript)
    }

    public func cancelRecording() async {
        let (recorder, url, _) = takeRecording()
        recorder?.stop()
        recorder?.deleteRecording()
        if let url { try? FileManager.default.removeItem(at: url) }
        releaseSession()
    }

    private func releaseSession() {
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    // MARK: - On-device transcript

    /// Transcribe the file on the device, or nil when speech recognition is
    /// off, the language has no on-device model, or nothing was understood.
    private static func transcribeOnDevice(url: URL) async -> String? {
        guard SFSpeechRecognizer.authorizationStatus() == .authorized,
              let recognizer = SFSpeechRecognizer(locale: Locale.current) ?? SFSpeechRecognizer(),
              recognizer.isAvailable,
              recognizer.supportsOnDeviceRecognition else { return nil }
        let request = SFSpeechURLRecognitionRequest(url: url)
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        request.addsPunctuation = true
        let once = TranscriptOnce()
        return await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            once.arm(continuation)
            let task = recognizer.recognitionTask(with: request) { result, error in
                if let result, result.isFinal {
                    let text = result.bestTranscription.formattedString
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    once.resume(text.isEmpty ? nil : text)
                } else if error != nil {
                    once.resume(nil)
                }
            }
            once.hold(task)
            // A recognizer that never answers must not hold the note back.
            Task {
                try? await Task.sleep(for: .seconds(30))
                once.cancelTask()
                once.resume(nil)
            }
        }
    }

    private static func nonSecret(_ error: any Error) -> String {
        let nsError = error as NSError
        return "\(nsError.domain) \(nsError.code)"
    }
}

/// Resumes the transcript continuation exactly once (result, error or
/// timeout, whichever comes first) and keeps the recognition task alive
/// until then.
private final class TranscriptOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<String?, Never>?
    private var task: SFSpeechRecognitionTask?

    func arm(_ continuation: CheckedContinuation<String?, Never>) {
        lock.lock(); defer { lock.unlock() }
        self.continuation = continuation
    }

    func hold(_ task: SFSpeechRecognitionTask) {
        lock.lock(); defer { lock.unlock() }
        self.task = task
    }

    func cancelTask() {
        lock.lock(); defer { lock.unlock() }
        task?.cancel()
    }

    func resume(_ text: String?) {
        lock.lock(); defer { lock.unlock() }
        guard let continuation else { return }
        self.continuation = nil
        task = nil
        continuation.resume(returning: text)
    }
}
