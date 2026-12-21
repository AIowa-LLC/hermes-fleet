import Foundation
import XCTest
@testable import FleetCore

final class LocalFileProtectionTests: XCTestCase {
    func testApplyAndReadBackPreserveBackupExclusion() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-protection-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("cache.json")
        try Data("fixture".utf8).write(to: file)

        try LocalFileProtection.apply(to: file)

        XCTAssertEqual(LocalFileProtection.read(from: file).backupExcluded, true)
        #if os(iOS) && !targetEnvironment(simulator)
        XCTAssertEqual(LocalFileProtection.read(from: file).protectionClass,
                       FileProtectionType.complete.rawValue)
        #endif
    }

    func testReadBackRefreshesCachedResourceValues() throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-protection-readback-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("fixture".utf8).write(to: file)

        #if canImport(Darwin)
        // Set and clear the exclusion attribute directly. On a macOS host,
        // `isExcludedFromBackup` written through Foundation can land on disk
        // a moment later, so a change made right after `apply` was sometimes
        // undone and this check failed now and then in CI. `apply` itself is
        // covered by `testApplyAndReadBackPreserveBackupExclusion`.
        let attribute = LocalFileProtection.backupExclusionAttribute
        let marker = Array("com.apple.backupd".utf8)
        XCTAssertEqual(setxattr(file.path, attribute, marker, marker.count, 0, 0), 0)
        XCTAssertEqual(LocalFileProtection.read(from: file).backupExcluded, true)
        // Warm Foundation's resource-value cache while the file is excluded.
        _ = try? file.resourceValues(forKeys: [.isExcludedFromBackupKey])

        XCTAssertEqual(removexattr(file.path, attribute, 0), 0)

        // The read-back must report the disk, not a cached `true`.
        XCTAssertEqual(LocalFileProtection.read(from: file).backupExcluded, false)
        #else
        try LocalFileProtection.apply(to: file)
        var other = file
        var values = URLResourceValues()
        values.isExcludedFromBackup = false
        try other.setResourceValues(values)
        XCTAssertEqual(LocalFileProtection.read(from: file).backupExcluded, false)
        #endif
    }

    func testFailedBestEffortReportsRoleAndErrorTypeWithoutPath() {
        let privatePathMarker = "private-path-\(UUID().uuidString)"
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent(privatePathMarker, isDirectory: true)
            .appendingPathComponent("missing.json")
        let failure = LocalFileProtection.applyBestEffortReportingFailure(
            to: missing, role: "bridged-rooms")

        XCTAssertEqual(failure?.role, "bridged-rooms")
        XCTAssertFalse(failure?.errorType.isEmpty ?? true)
        XCTAssertFalse(failure?.diagnosticsDetail.contains(privatePathMarker) ?? true)
        XCTAssertFalse(failure?.diagnosticsDetail.contains(missing.path) ?? true)
    }
}
