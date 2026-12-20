import XCTest
@testable import FleetCore

/// Camera photos, document scans and voice notes: the pure rules behind the
/// composer's capture flows (names, limits, sizes, transcript placement).
final class CapturedAttachmentRulesTests: XCTestCase {

    private let utc = TimeZone(identifier: "UTC")!
    /// 2026-12-20 14:03:07 UTC.
    private let moment = Date(timeIntervalSince1970: 1_797_775_387)

    // MARK: - File names

    func testCapturedFileNamesCarryTheTimeAndTheRightExtension() {
        XCTAssertEqual(CapturedAttachmentRules.photoFilename(at: moment, timeZone: utc), "photo-20261220-140307.jpg")
        XCTAssertEqual(CapturedAttachmentRules.scanFilename(at: moment, timeZone: utc), "scan-20261220-140307.pdf")
        XCTAssertEqual(CapturedAttachmentRules.voiceNoteFilename(at: moment, timeZone: utc), "voice-note-20261220-140307.m4a")
    }

    func testFileNamesUseTheGivenTimeZone() {
        let chicago = TimeZone(identifier: "America/Chicago")!
        XCTAssertEqual(CapturedAttachmentRules.photoFilename(at: moment, timeZone: chicago), "photo-20261220-080307.jpg")
    }

    /// Each capture routes down the same staging path as a picked file of
    /// that kind, so the names must survive the composer's sanitizer and land
    /// on the right gateway method (image, PDF, or plain file).
    func testCapturedNamesRouteToTheMatchingGatewayPath() {
        let photo = CapturedAttachmentRules.photoFilename(at: moment, timeZone: utc)
        let scan = CapturedAttachmentRules.scanFilename(at: moment, timeZone: utc)
        let note = CapturedAttachmentRules.voiceNoteFilename(at: moment, timeZone: utc)
        for name in [photo, scan, note] {
            XCTAssertEqual(AttachmentStagingRules.sanitizedFilename(name), name)
        }
        XCTAssertTrue(AttachmentStagingRules.imageExtensions.contains((photo as NSString).pathExtension))
        XCTAssertEqual((scan as NSString).pathExtension, "pdf")
        XCTAssertFalse(AttachmentStagingRules.imageExtensions.contains((note as NSString).pathExtension))
        XCTAssertEqual(CapturedAttachmentRules.voiceNoteMIME, "audio/mp4")
    }

    // MARK: - Scan page limit

    func testScanKeepsEveryPageUpToTheGatewayLimit() {
        XCTAssertEqual(CapturedAttachmentRules.scanMaxPages, 25)
        let one = CapturedAttachmentRules.scanPages(captured: 1)
        XCTAssertEqual(one.kept, 1)
        XCTAssertEqual(one.leftOut, 0)
        let full = CapturedAttachmentRules.scanPages(captured: 25)
        XCTAssertEqual(full.kept, 25)
        XCTAssertEqual(full.leftOut, 0)
        XCTAssertNil(CapturedAttachmentRules.scanLimitNotice(captured: 25))
    }

    func testLongScanKeepsTheFirstPagesAndSaysSo() {
        let pages = CapturedAttachmentRules.scanPages(captured: 31)
        XCTAssertEqual(pages.kept, 25)
        XCTAssertEqual(pages.leftOut, 6)
        let notice = CapturedAttachmentRules.scanLimitNotice(captured: 31)
        XCTAssertNotNil(notice)
        XCTAssertTrue(notice?.contains("first 25 of 31 pages") ?? false)
    }

    func testEmptyOrNegativeScanCountsKeepNothing() {
        XCTAssertEqual(CapturedAttachmentRules.scanPages(captured: 0).kept, 0)
        XCTAssertEqual(CapturedAttachmentRules.scanPages(captured: -3).kept, 0)
        XCTAssertEqual(CapturedAttachmentRules.scanPages(captured: -3).leftOut, 0)
        XCTAssertNil(CapturedAttachmentRules.scanLimitNotice(captured: 0))
    }

    // MARK: - Image sizing

    func testScaledSizeFitsTheLongSideAndKeepsTheShape() {
        let landscape = CapturedAttachmentRules.scaledSize(width: 4032, height: 3024, maxLongSide: 2048)
        XCTAssertEqual(landscape.width, 2048)
        XCTAssertEqual(landscape.height, 1536)
        let portrait = CapturedAttachmentRules.scaledSize(width: 3024, height: 4032, maxLongSide: 2048)
        XCTAssertEqual(portrait.width, 1536)
        XCTAssertEqual(portrait.height, 2048)
    }

    func testScaledSizeNeverScalesUpOrBreaksOnOddInput() {
        let small = CapturedAttachmentRules.scaledSize(width: 800, height: 600, maxLongSide: 2048)
        XCTAssertEqual(small.width, 800)
        XCTAssertEqual(small.height, 600)
        let zero = CapturedAttachmentRules.scaledSize(width: 0, height: 600, maxLongSide: 2048)
        XCTAssertEqual(zero.width, 0)
        XCTAssertEqual(zero.height, 600)
        let sliver = CapturedAttachmentRules.scaledSize(width: 10_000, height: 1, maxLongSide: 2048)
        XCTAssertEqual(sliver.width, 2048)
        XCTAssertEqual(sliver.height, 1, "a side never rounds down to zero")
    }

    // MARK: - Voice note transcript and timer

    func testTranscriptFollowsWhatWasAlreadyTyped() {
        XCTAssertEqual(
            CapturedAttachmentRules.composerText(appendingTranscript: " check the deploy logs ", to: ""),
            "check the deploy logs")
        XCTAssertEqual(
            CapturedAttachmentRules.composerText(appendingTranscript: "check the deploy logs", to: "Context: "),
            "Context:\ncheck the deploy logs")
    }

    func testMissingTranscriptLeavesTheDraftAlone() {
        XCTAssertEqual(CapturedAttachmentRules.composerText(appendingTranscript: nil, to: "keep me "), "keep me ")
        XCTAssertEqual(CapturedAttachmentRules.composerText(appendingTranscript: "   ", to: "keep me"), "keep me")
    }

    func testVoiceNoteLimitAndTimerLabel() {
        XCTAssertEqual(CapturedAttachmentRules.voiceNoteMaxDuration, 300)
        XCTAssertEqual(CapturedAttachmentRules.elapsedLabel(0), "0:00")
        XCTAssertEqual(CapturedAttachmentRules.elapsedLabel(65.9), "1:05")
        XCTAssertEqual(CapturedAttachmentRules.elapsedLabel(300), "5:00")
        XCTAssertEqual(CapturedAttachmentRules.elapsedLabel(-4), "0:00")
    }

    // MARK: - Fail-closed recorder

    func testUnsupportedRecorderFailsHonestly() async {
        let recorder = UnsupportedVoiceNoteRecorder()
        let status = await recorder.requestAuthorization()
        XCTAssertEqual(status, .undetermined)
        do {
            try await recorder.startRecording()
            XCTFail("an unwired recorder must not pretend to record")
        } catch {
            XCTAssertEqual(error as? VoiceError, .unsupported)
        }
        do {
            _ = try await recorder.finishRecording()
            XCTFail("an unwired recorder must not return a clip")
        } catch {
            XCTAssertEqual(error as? VoiceError, .unsupported)
        }
    }
}
