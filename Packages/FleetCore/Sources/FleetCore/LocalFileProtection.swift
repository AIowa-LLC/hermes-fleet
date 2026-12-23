import Foundation
import OSLog

/// Applies iOS Data Protection and backup exclusion to privacy-bearing local
/// files and directories. Failures from the best-effort path are logged with
/// no URL, contents, or error message; callers choose the right availability
/// policy for their store.
public enum LocalFileProtection {
    public struct Attributes: Sendable, Equatable {
        public let backupExcluded: Bool?
        public let protectionClass: String?

        public init(backupExcluded: Bool?, protectionClass: String?) {
            self.backupExcluded = backupExcluded
            self.protectionClass = protectionClass
        }

        /// A missing or different class cannot confirm the requested iOS
        /// protection level. Physical-device acceptance still checks the
        /// exact on-disk attribute for each required file family.
        public var isProtected: Bool {
            guard backupExcluded == true else { return false }
            #if os(iOS)
            return protectionClass == FileProtectionType.complete.rawValue
            #else
            return true
            #endif
        }
    }

    /// Safe-to-report detail for a failed attribute operation. Roles are
    /// caller-supplied labels, never paths; the underlying message is omitted.
    public struct Failure: Error, Sendable, Equatable {
        public let role: String
        public let errorType: String

        public init(role: String, error: Error) {
            self.role = role
            self.errorType = String(describing: type(of: error))
        }

        public var diagnosticsDetail: String {
            "local file protection could not be applied (\(role), \(errorType))"
        }
    }

    private static let logger = Logger(
        subsystem: "com.aiowa.hermesfleet",
        category: "LocalFileProtection"
    )

    /// Apply `.complete` Data Protection on iOS and backup exclusion on all
    /// supported platforms. Throws so a caller can fail closed where needed.
    public static func apply(to url: URL) throws {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)

        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
        #endif
    }

    /// Best-effort path for availability-sensitive stores. The caller can
    /// preserve service availability while tests and read-back checks expose
    /// missing attributes.
    @discardableResult
    public static func applyBestEffort(to url: URL) -> Bool {
        applyBestEffortReportingFailure(to: url, role: "local-file") == nil
    }

    /// Apply protection and return a redacted record instead of throwing.
    @discardableResult
    public static func applyBestEffortReportingFailure(to url: URL, role: String) -> Failure? {
        do {
            try apply(to: url)
            return nil
        } catch {
            let failure = Failure(role: role, error: error)
            logger.error("\(failure.diagnosticsDetail, privacy: .private)")
            return failure
        }
    }

    /// Best-effort application to existing files, preserving each closed role
    /// so callers can add failures to the in-app diagnostics ring.
    public static func applyBestEffort(to entries: [(role: String, url: URL)]) -> [Failure] {
        entries.compactMap { entry in
            guard FileManager.default.fileExists(atPath: entry.url.path) else { return nil }
            return applyBestEffortReportingFailure(to: entry.url, role: entry.role)
        }
    }

    /// Read back attributes without treating an unavailable platform value as
    /// proof. iOS device tests can assert the exact class; macOS host tests
    /// still verify backup exclusion and persistence behavior.
    public static func read(from url: URL) -> Attributes {
        // Rebuild from the filesystem path so the read cannot inherit resource
        // values cached on the caller's URL instance.
        var freshURL = URL(fileURLWithPath: url.path, isDirectory: url.hasDirectoryPath)
        freshURL.removeAllCachedResourceValues()
        let values = try? freshURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
        // URLFileProtection and FileProtectionType use different raw strings
        // for Complete. Read the same attribute type used by apply(to:).
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        #if targetEnvironment(simulator) || !os(iOS)
        // Simulator may expose only the URL representation, not a file attribute.
        let protectionClass = (attributes?[.protectionKey] as? FileProtectionType)?.rawValue
            ?? (try? freshURL.resourceValues(forKeys: [.fileProtectionKey]))?.fileProtection?.rawValue
        #else
        let protectionClass = (attributes?[.protectionKey] as? FileProtectionType)?.rawValue
        #endif
        #if os(iOS) && !targetEnvironment(simulator)
        // The macOS backupd xattr is not an iOS API. Read the same public
        // resource key we wrote. A missing value remains unverified.
        let excluded = values?.isExcludedFromBackup
        #else
        let excluded = onDiskBackupExclusion(atPath: url.path) ?? values?.isExcludedFromBackup
        #endif
        return Attributes(backupExcluded: excluded, protectionClass: protectionClass)
    }

    /// The extended attribute Foundation writes for `isExcludedFromBackup`.
    static let backupExclusionAttribute = "com.apple.metadata:com_apple_backup_excludeItem"

    /// Backup exclusion read straight from the file's extended attributes.
    /// Foundation can answer `isExcludedFromBackup` from a resource-value
    /// cache that outlives a fresh `URL` for the same path, so a read right
    /// after a change could report the old value. The attribute itself is the
    /// on-disk truth. Nil when the attribute can't be read (the caller falls
    /// back to the resource value).
    static func onDiskBackupExclusion(atPath path: String) -> Bool? {
        #if canImport(Darwin)
        let size = getxattr(path, backupExclusionAttribute, nil, 0, 0, 0)
        if size >= 0 { return true }
        return errno == ENOATTR ? false : nil
        #else
        return nil
        #endif
    }
}
