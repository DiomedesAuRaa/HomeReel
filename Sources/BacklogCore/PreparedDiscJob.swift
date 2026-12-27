import Foundation
import CryptoKit
import DiscCore

public enum PreparedJobStatus: String, Codable, Sendable {
    case ready, launchIntent, writing, verifying, completeAwaitingEject, complete, uncertainWrite
}
public enum RequiredDiscMedia: String, Codable, Sendable { case bd50 }
public enum WriteStage: String, Codable, Sendable {
    case launchIntent, writing, verifying, contentVerified, ejectDone, uncertainWrite
}

public struct RecordedFile: Codable, Equatable, Sendable {
    public var relativePath: String
    public var size: Int64
    public var sha256: String
    public init(relativePath: String, size: Int64, sha256: String) {
        self.relativePath = relativePath; self.size = size; self.sha256 = sha256
    }
}
public struct AssetAudit: Codable, Equatable, Sendable {
    public var sourcePath: String
    public var preparedPath: String
    public var sha256: String
    public var sourceSeconds: Double?
    public var detail: String
    public init(sourcePath: String, preparedPath: String, sha256: String,
                sourceSeconds: Double? = nil, detail: String = "") {
        self.sourcePath = sourcePath; self.preparedPath = preparedPath; self.sha256 = sha256
        self.sourceSeconds = sourceSeconds; self.detail = detail
    }
}
public struct DiscVerification: Codable, Equatable, Sendable {
    public var writerID: String
    public var mountedDevice: String
    public var verifiedFiles: Int
    public var expectedTreeSHA256: String
    public var observedTreeSHA256: String
    public var verifiedAt: Date
    public init(writerID: String, mountedDevice: String, verifiedFiles: Int,
                expectedTreeSHA256: String, observedTreeSHA256: String, verifiedAt: Date = Date()) {
        self.writerID = writerID; self.mountedDevice = mountedDevice; self.verifiedFiles = verifiedFiles
        self.expectedTreeSHA256 = expectedTreeSHA256; self.observedTreeSHA256 = observedTreeSHA256
        self.verifiedAt = verifiedAt
    }
}
public struct WriteAttempt: Codable, Equatable, Sendable {
    public var id: UUID
    public var writerID: String
    public var stage: WriteStage
    public var createdAt: Date
    public var updatedAt: Date
    public var note: String?
    public var verification: DiscVerification?
    public var toolVerifiedAt: Date? = nil
    public init(id: UUID = UUID(), writerID: String, stage: WriteStage = .launchIntent,
                createdAt: Date = Date(), updatedAt: Date = Date(), note: String? = nil,
                verification: DiscVerification? = nil) {
        self.id = id; self.writerID = writerID; self.stage = stage
        self.createdAt = createdAt; self.updatedAt = updatedAt; self.note = note; self.verification = verification
    }
}

/// A content-sealed disc plus its durable physical-write state. The content seal
/// deliberately excludes attempt state so a write cannot silently change content.
public struct PreparedDiscJob: Codable, Equatable, Sendable {
    public var formatVersion: Int = 1
    public var id: UUID
    public var revision: UInt64 = 0
    public var status: PreparedJobStatus = .ready
    public var name: String
    public var projectPath: String
    public var projectSnapshot: StudioProject
    public var isoPath: String
    public var isoSHA256: String
    public var isoBytes: Int64
    public var expectedFiles: [RecordedFile]
    public var sourceFingerprints: [SourceFingerprint]
    public var artworkAudit: [AssetAudit]
    public var musicAudit: AssetAudit?
    public var requiredMedia: RequiredDiscMedia = .bd50
    public var createdAt: Date
    public var sealSHA256: String
    public var attempts: [WriteAttempt] = []

    public init(id: UUID = UUID(), name: String, projectPath: String, projectSnapshot: StudioProject,
                isoPath: String, isoSHA256: String, isoBytes: Int64, expectedFiles: [RecordedFile],
                sourceFingerprints: [SourceFingerprint] = [], artworkAudit: [AssetAudit] = [],
                musicAudit: AssetAudit? = nil, createdAt: Date = Date()) throws {
        self.id = id; self.name = name; self.projectPath = projectPath; self.projectSnapshot = projectSnapshot
        self.isoPath = isoPath; self.isoSHA256 = isoSHA256; self.isoBytes = isoBytes
        self.expectedFiles = expectedFiles; self.sourceFingerprints = sourceFingerprints
        self.artworkAudit = artworkAudit; self.musicAudit = musicAudit; self.createdAt = createdAt
        self.sealSHA256 = ""
        self.sealSHA256 = try contentDigest()
        try validate()
    }

    private struct Content: Encodable {
        let formatVersion: Int; let id: UUID; let name: String; let projectPath: String
        let projectSnapshot: StudioProject; let isoPath: String; let isoSHA256: String; let isoBytes: Int64
        let expectedFiles: [RecordedFile]; let sourceFingerprints: [SourceFingerprint]
        let artworkAudit: [AssetAudit]; let musicAudit: AssetAudit?; let requiredMedia: RequiredDiscMedia; let createdAt: Date
    }
    public func contentDigest() throws -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let content = Content(formatVersion: formatVersion, id: id, name: name, projectPath: projectPath,
            projectSnapshot: projectSnapshot, isoPath: isoPath, isoSHA256: isoSHA256, isoBytes: isoBytes,
            expectedFiles: expectedFiles, sourceFingerprints: sourceFingerprints,
            artworkAudit: artworkAudit, musicAudit: musicAudit, requiredMedia: requiredMedia, createdAt: createdAt)
        return SHA256.hash(data: try encoder.encode(content)).map { String(format: "%02x", $0) }.joined()
    }
    public static func isSHA256(_ value: String) -> Bool {
        value.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    public static func treeDigest(_ files: [RecordedFile]) throws -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(files.sorted { $0.relativePath < $1.relativePath })
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    public func expectedTreeSHA256() throws -> String { try Self.treeDigest(expectedFiles) }
    public static func isSafeRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty, path.utf8.count <= 4096, !path.hasPrefix("/"), !path.hasSuffix("/"),
              !path.contains("\\"), !path.contains("\0") else { return false }
        return path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && $0 != "." && $0 != ".."
        }
    }
    public static func isAbsolutePath(_ path: String) -> Bool {
        path.hasPrefix("/") && !path.contains("\0") && URL(fileURLWithPath: path).standardizedFileURL.path == path
    }
    public func validate() throws {
        func invalid(_ message: String) -> PreparedJobError { .invalid(message) }
        guard formatVersion == 1 else { throw PreparedJobError.unsupportedVersion(formatVersion) }
        guard revision <= 5 else { throw invalid("Invalid prepared-job revision.") }
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name.utf8.count <= 4096,
              Self.isAbsolutePath(projectPath), Self.isAbsolutePath(isoPath),
              Self.isSHA256(isoSHA256), isoBytes > 0, isoBytes <= 50_000_000_000,
              createdAt.timeIntervalSince1970.isFinite else { throw invalid("Invalid job identity or ISO metadata.") }
        try ProjectStructure.validate(projectSnapshot)
        guard !projectSnapshot.titles.isEmpty, expectedFiles.count > 0, expectedFiles.count <= 100_000 else {
            throw invalid("A prepared job must contain a project and recorded-file manifest.")
        }
        var seen = Set<String>()
        for file in expectedFiles {
            guard Self.isSafeRelativePath(file.relativePath), file.size >= 0, Self.isSHA256(file.sha256),
                  seen.insert(file.relativePath.precomposedStringWithCanonicalMapping.lowercased()).inserted else {
                throw invalid("Unsafe, duplicate or invalid recorded-file path.")
            }
        }
        guard expectedFiles.contains(where: { $0.relativePath == "BDMV/index.bdmv" }),
              expectedFiles.contains(where: { $0.relativePath.hasPrefix("BDMV/STREAM/") && $0.relativePath.hasSuffix(".m2ts") }) else {
            throw invalid("The recorded-file manifest is not a Blu-ray movie filesystem.")
        }
        for fingerprint in sourceFingerprints {
            guard Self.isAbsolutePath(fingerprint.path), fingerprint.size >= 0,
                  Self.isSHA256(fingerprint.sha256), fingerprint.modifiedAt.timeIntervalSince1970.isFinite else {
                throw invalid("Invalid source provenance.")
            }
        }
        for audit in artworkAudit + (musicAudit.map { [$0] } ?? []) {
            guard Self.isAbsolutePath(audit.sourcePath), Self.isAbsolutePath(audit.preparedPath), Self.isSHA256(audit.sha256),
                  audit.sourceSeconds.map({ $0.isFinite && $0 >= 0 }) ?? true,
                  audit.detail.utf8.count <= 16_384 else { throw invalid("Invalid creative-asset provenance.") }
        }
        guard Self.isSHA256(sealSHA256), sealSHA256 == (try contentDigest()) else {
            throw invalid("The prepared job content changed after sealing.")
        }
        guard attempts.count <= 1 else { throw invalid("Only one physical attempt is supported for this first-disc job.") }
        if status == .ready {
            guard attempts.isEmpty, revision == 0 else { throw invalid("A previously attempted job cannot become ready again.") }
        } else {
            guard revision > 0, let attempt = attempts.last, !attempt.writerID.isEmpty,
                  attempt.writerID.utf8.count <= 16_384,
                  attempt.createdAt.timeIntervalSince1970.isFinite, attempt.updatedAt.timeIntervalSince1970.isFinite,
                  attempt.updatedAt >= attempt.createdAt,
                  attempt.note.map({ $0.utf8.count <= 16_384 }) ?? true,
                  Self.status(for: attempt.stage) == status else { throw invalid("Invalid write-attempt state.") }
            if [.contentVerified, .ejectDone].contains(attempt.stage) {
                guard let verification = attempt.verification,
                      verification.writerID == attempt.writerID, !verification.mountedDevice.isEmpty,
                      verification.verifiedFiles == expectedFiles.count,
                      Self.isSHA256(verification.expectedTreeSHA256),
                      verification.expectedTreeSHA256 == (try expectedTreeSHA256()),
                      verification.expectedTreeSHA256 == verification.observedTreeSHA256,
                      verification.verifiedAt.timeIntervalSince1970.isFinite else {
                    throw invalid("Content verification evidence is missing or inconsistent.")
                }
            }
        }
    }
    public static func status(for stage: WriteStage) -> PreparedJobStatus {
        switch stage {
        case .launchIntent: return .launchIntent
        case .writing: return .writing
        case .verifying: return .verifying
        case .contentVerified: return .completeAwaitingEject
        case .ejectDone: return .complete
        case .uncertainWrite: return .uncertainWrite
        }
    }
}
public enum PreparedJobError: LocalizedError {
    case invalid(String), unsupportedVersion(Int), busy, missing, tooLarge, alreadyExists, transition(String), io(String)
    public var errorDescription: String? {
        switch self {
        case .invalid(let message), .transition(let message): return message
        case .unsupportedVersion(let version): return "Prepared job format \(version) is unsupported; it was preserved."
        case .busy: return "This prepared job is already owned by another process."
        case .missing: return "The prepared job record is missing."
        case .tooLarge: return "The prepared job record is too large to load safely."
        case .alreadyExists: return "A prepared job already exists at this location."
        case .io(let message): return "Prepared job storage failed: \(message)"
        }
    }
}
