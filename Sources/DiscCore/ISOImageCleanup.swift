import Foundation
import Darwin

/// Hash guarded, opt-in deletion for the one ISO just verified by a burn.
public enum ISOImageCleanup {
    public static let cleanupEnabledByDefault = false
    public struct Audit: Codable, Equatable, Sendable {
        public enum Outcome: String, Codable, Sendable { case retained, authorized, removed }
        public let imagePath: String
        public let expectedSHA256: String
        public let recordedAt: Date
        public let outcome: Outcome
        public let detail: String
    }

    public enum Error: Swift.Error, LocalizedError {
        case notISO, unsafeFile, hashMismatch
        public var errorDescription: String? {
            switch self {
            case .notISO: return "Cleanup only accepts an .iso image."
            case .unsafeFile: return "The image must be a regular, non-symlink file."
            case .hashMismatch: return "The ISO SHA-256 no longer matches the verified image. It was retained."
            }
        }
    }

    public static func auditURL(for image: URL) -> URL {
        image.appendingPathExtension("cleanup.json")
    }

    /// Deletes only after a full SHA-256 check. Call only after verified completion.
    @discardableResult
    public static func removeVerifiedImage(at image: URL, expectedSHA256: String, date: Date = Date(),
                                           leaseDirectory: URL? = nil) throws -> Audit {
        let lease = try OpticalWriterLease(writerID: "iso-cleanup", directory: leaseDirectory)
        defer { withExtendedLifetime(lease) {} }
        guard image.pathExtension.lowercased() == "iso" else { throw Error.notISO }
        try requireRegularNonSymlink(image)
        let before = try FileManager.default.attributesOfItem(atPath: image.path)
        let actual = try SourceFingerprint.capture(image).sha256
        guard actual.caseInsensitiveCompare(expectedSHA256) == .orderedSame else { throw Error.hashMismatch }
        try requireRegularNonSymlink(image)
        let after = try FileManager.default.attributesOfItem(atPath: image.path)
        for key in [FileAttributeKey.systemFileNumber, .systemNumber, .size, .modificationDate] {
            guard (before[key] as? NSObject) == (after[key] as? NSObject) else { throw Error.unsafeFile }
        }
        var audit = Audit(imagePath: image.standardizedFileURL.path, expectedSHA256: expectedSHA256,
                          recordedAt: date, outcome: .authorized, detail: "Hash matched; cleanup authorized after verification. Image absence confirms removal.")
        try write(audit, for: image)
        try FileManager.default.removeItem(at: image)
        audit = Audit(imagePath: image.standardizedFileURL.path, expectedSHA256: expectedSHA256,
                      recordedAt: date, outcome: .removed, detail: "Removed after verified burn.")
        // The durable authorization plus image absence also records a removal
        // if the final audit update is interrupted after unlinking the ISO.
        try? write(audit, for: image)
        return audit
    }

    public static func validRemovalAudit(for image: URL, expectedSHA256: String) -> Audit? {
        let url = auditURL(for: image)
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber, size.intValue <= 65_536,
              let data = try? Data(contentsOf: url), let audit = try? decoder.decode(Audit.self, from: data),
              (audit.outcome == .removed || audit.outcome == .authorized), audit.imagePath == image.standardizedFileURL.path,
              audit.expectedSHA256.caseInsensitiveCompare(expectedSHA256) == .orderedSame,
              !FileManager.default.fileExists(atPath: image.path) else { return nil }
        return audit
    }

    private static func requireRegularNonSymlink(_ image: URL) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: image.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular else { throw Error.unsafeFile }
    }

    private static func write(_ audit: Audit, for image: URL) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]; encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(audit).write(to: auditURL(for: image), options: .atomic)
        let file = try FileHandle(forWritingTo: auditURL(for: image))
        defer { try? file.close() }
        try file.synchronize()
        let directory = Darwin.open(image.deletingLastPathComponent().path, O_RDONLY)
        guard directory >= 0 else { throw Error.unsafeFile }
        defer { Darwin.close(directory) }
        guard Darwin.fsync(directory) == 0 else { throw Error.unsafeFile }
    }
}
