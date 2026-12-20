import SwiftUI
import UIKit
import VisionKit
import FleetCore

/// The composer's on-the-spot attachments: Take Photo, Scan Document and
/// Voice Note in the Add menu. Each capture turns into ordinary bytes and is
/// staged through `ConversationViewModel.stageAttachment`, the same path a
/// picked photo or file takes, so the chip, preview and send are unchanged.
///
/// Nothing captured here is written to the photo library or kept on disk:
/// the camera and scanner hand back images in memory, and the voice note's
/// temporary file is deleted by the recorder once its bytes are read.

// MARK: - Availability

/// Whether this device can capture each kind (the Add menu hides the rest).
enum AttachmentCaptureAvailability {
    /// A camera exists (false in the Simulator).
    @MainActor static var canTakePhoto: Bool {
        UIImagePickerController.isSourceTypeAvailable(.camera)
    }

    /// VisionKit's document camera runs on this device.
    @MainActor static var canScanDocuments: Bool {
        VNDocumentCameraViewController.isSupported
    }
}

// MARK: - Encoding

/// Turns captured images into the bytes the gateway takes: a JPEG photo, or
/// one PDF with a page per scan.
@MainActor
enum CapturedAttachmentEncoder {

    /// A camera photo as a JPEG, scaled to fit `photoMaxLongSide`.
    static func photoJPEG(_ image: UIImage) -> Data? {
        scaled(image, maxLongSide: CapturedAttachmentRules.photoMaxLongSide)
            .jpegData(compressionQuality: CapturedAttachmentRules.photoJPEGQuality)
    }

    /// Scanned pages as one PDF, one page per image at the image's own shape.
    /// Only the first `scanMaxPages` pages are written.
    static func scanPDF(_ pages: [UIImage]) -> Data? {
        let kept = CapturedAttachmentRules.scanPages(captured: pages.count).kept
        guard kept > 0 else { return nil }
        let pageImages: [(UIImage, CGRect)] = pages.prefix(kept).compactMap { page in
            let fitted = scaled(page, maxLongSide: CapturedAttachmentRules.scanPageMaxLongSide)
            // Re-encode each page as JPEG so the PDF stays small.
            guard let jpeg = fitted.jpegData(compressionQuality: CapturedAttachmentRules.scanPageJPEGQuality),
                  let compressed = UIImage(data: jpeg) else { return nil }
            return (compressed, CGRect(origin: .zero, size: fitted.size))
        }
        guard let first = pageImages.first else { return nil }
        let renderer = UIGraphicsPDFRenderer(bounds: first.1)
        return renderer.pdfData { context in
            for (image, bounds) in pageImages {
                context.beginPage(withBounds: bounds, pageInfo: [:])
                image.draw(in: bounds)
            }
        }
    }

    /// The image redrawn to fit `maxLongSide` points at scale 1, so the pixel
    /// size is the rule's size. Smaller images come back as they are.
    private static func scaled(_ image: UIImage, maxLongSide: Int) -> UIImage {
        let pixelWidth = Int((image.size.width * image.scale).rounded())
        let pixelHeight = Int((image.size.height * image.scale).rounded())
        let target = CapturedAttachmentRules.scaledSize(
            width: pixelWidth, height: pixelHeight, maxLongSide: maxLongSide)
        let size = CGSize(width: target.width, height: target.height)
        guard size.width > 0, size.height > 0 else { return image }
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }
}

// MARK: - Camera

/// The system camera, photo only. Hands back the captured image, or nil when
/// the user cancels. The image is never saved to the photo library.
struct CameraCaptureView: UIViewControllerRepresentable {
    let onFinish: (UIImage?) -> Void

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.mediaTypes = ["public.image"]
        picker.cameraCaptureMode = .photo
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish) }

    @MainActor
    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let onFinish: (UIImage?) -> Void
        init(onFinish: @escaping (UIImage?) -> Void) { self.onFinish = onFinish }

        func imagePickerController(
            _ picker: UIImagePickerController,
            didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
        ) {
            onFinish(info[.originalImage] as? UIImage)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            onFinish(nil)
        }
    }
}

// MARK: - Document scanner

/// VisionKit's document camera (edge detection, perspective fix, multiple
/// pages). Hands back the scanned pages; an empty list means cancelled.
struct DocumentScannerView: UIViewControllerRepresentable {
    /// Pages, or an empty list on cancel; the error is non-nil when the
    /// scanner itself failed.
    let onFinish: ([UIImage], (any Error)?) -> Void

    func makeUIViewController(context: Context) -> VNDocumentCameraViewController {
        let scanner = VNDocumentCameraViewController()
        scanner.delegate = context.coordinator
        return scanner
    }

    func updateUIViewController(_ uiViewController: VNDocumentCameraViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish) }

    /// `@preconcurrency`: VisionKit's delegate protocol carries no actor
    /// annotation, but the scanner calls it on the main thread.
    @MainActor
    final class Coordinator: NSObject, @preconcurrency VNDocumentCameraViewControllerDelegate {
        let onFinish: ([UIImage], (any Error)?) -> Void
        init(onFinish: @escaping ([UIImage], (any Error)?) -> Void) { self.onFinish = onFinish }

        func documentCameraViewController(
            _ controller: VNDocumentCameraViewController,
            didFinishWith scan: VNDocumentCameraScan
        ) {
            let pages = (0..<scan.pageCount).map { scan.imageOfPage(at: $0) }
            onFinish(pages, nil)
        }

        func documentCameraViewControllerDidCancel(_ controller: VNDocumentCameraViewController) {
            onFinish([], nil)
        }

        func documentCameraViewController(
            _ controller: VNDocumentCameraViewController,
            didFailWithError error: any Error
        ) {
            onFinish([], error)
        }
    }
}

// MARK: - Voice note

/// The voice-note recorder sheet: a running timer while recording, then
/// Attach (stop, transcribe on the device, stage the audio) or Cancel.
struct VoiceNoteSheet: View {
    let model: ConversationViewModel
    /// Called with the on-device transcript (nil when there is none) once the
    /// note has been attached or attaching failed; the composer adds it.
    let onAttached: (String?) -> Void
    @Environment(\.fleetTheme) private var theme
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: FleetTheme.spacingLg) {
            Text("Voice Note")
                .font(.headline)
                .foregroundStyle(theme.textPrimary)

            TimelineView(.periodic(from: .now, by: 0.5)) { context in
                Text(CapturedAttachmentRules.elapsedLabel(elapsed(at: context.date)))
                    .font(.system(.largeTitle, design: .rounded, weight: .semibold).monospacedDigit())
                    .foregroundStyle(theme.textPrimary)
                    .accessibilityLabel(timerAccessibilityLabel(at: context.date))
            }
            .accessibilityIdentifier("fleet.conversation.voiceNote.timer")

            Text(statusLine)
                .font(.footnote)
                .foregroundStyle(theme.textSecondary)
                .multilineTextAlignment(.center)

            HStack(spacing: FleetTheme.spacingMd) {
                Button("Cancel", role: .cancel) {
                    Task {
                        await model.cancelVoiceNote()
                        dismiss()
                    }
                }
                .buttonStyle(.bordered)
                .disabled(model.voiceNotePhase == .finishing)
                .accessibilityIdentifier("fleet.conversation.voiceNote.cancel")

                Button {
                    Task {
                        let transcript = await model.finishVoiceNote()
                        onAttached(transcript)
                        dismiss()
                    }
                } label: {
                    if model.voiceNotePhase == .finishing {
                        ProgressView()
                    } else {
                        Label("Attach", systemImage: "paperclip")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!isRecording)
                .accessibilityIdentifier("fleet.conversation.voiceNote.attach")
            }
        }
        .padding(FleetTheme.spacingXl)
        .presentationDetents([.height(280)])
        .interactiveDismissDisabled(true)
        .task {
            // Recording starts as the sheet opens; a refusal (no microphone
            // access, voice input busy) shows in the composer banner.
            if model.voiceNotePhase == .idle {
                let started = await model.startVoiceNote()
                if !started { dismiss() }
            }
        }
        .onDisappear {
            // Leaving any other way discards an unfinished note.
            if isRecording {
                Task { await model.cancelVoiceNote() }
            }
        }
    }

    private var isRecording: Bool {
        if case .recording = model.voiceNotePhase { return true }
        return false
    }

    private var statusLine: String {
        switch model.voiceNotePhase {
        case .idle:
            return "Starting the microphone…"
        case .recording:
            return "Recording. The audio is attached to your next message, with a transcript made on this iPhone. Up to 5 minutes."
        case .finishing:
            return "Transcribing on this iPhone and attaching…"
        }
    }

    private func elapsed(at date: Date) -> TimeInterval {
        guard case .recording(let startedAt) = model.voiceNotePhase else { return 0 }
        return min(date.timeIntervalSince(startedAt), CapturedAttachmentRules.voiceNoteMaxDuration)
    }

    private func timerAccessibilityLabel(at date: Date) -> String {
        let seconds = Int(elapsed(at: date))
        return "Recording time \(seconds / 60) minutes \(seconds % 60) seconds"
    }
}
