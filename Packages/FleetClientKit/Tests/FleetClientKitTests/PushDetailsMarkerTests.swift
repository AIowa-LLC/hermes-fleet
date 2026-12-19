import XCTest
@testable import FleetClientKit

final class PushDetailsMarkerTests: XCTestCase {
    private var tempBase: URL!

    override func setUpWithError() throws {
        tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-marker-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempBase)
    }

    private func marker() -> PushDetailsMarker {
        PushDetailsMarker(container: FleetSharedContainer(
            backing: .appContainerFallback,
            directoryURL: tempBase.appendingPathComponent(FleetSharedContainer.directoryName)))
    }

    func testMarkerStartsAbsent() {
        XCTAssertFalse(marker().isAllowed)
    }

    func testSetAllowedWritesAnEmptyMarkerAndRemovesIt() throws {
        let marker = marker()
        try marker.setAllowed(true)
        XCTAssertTrue(marker.isAllowed)
        XCTAssertEqual(try Data(contentsOf: marker.fileURL), Data(), "the marker holds no content")
        try marker.setAllowed(true)
        XCTAssertTrue(marker.isAllowed, "writing twice keeps it")
        try marker.setAllowed(false)
        XCTAssertFalse(marker.isAllowed)
        try marker.setAllowed(false)
        XCTAssertFalse(marker.isAllowed, "removing twice is fine")
    }

    func testMarkerLivesInTheSharedDirectory() {
        let marker = marker()
        XCTAssertEqual(marker.fileURL.lastPathComponent, "push-details-allowed.v1")
        XCTAssertEqual(marker.fileURL.deletingLastPathComponent().lastPathComponent,
                       FleetSharedContainer.directoryName)
    }
}
