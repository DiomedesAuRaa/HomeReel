import Foundation
import DiscCore

/// Small launch-time pointer to the last project and its editing preferences.
/// The receipt is usable only while its complete project snapshot still matches.
public struct ResumeCheckpoint: Codable, Equatable, Sendable {
    public var projectURL: String?
    public var projectSnapshot: StudioProject
    public var section: Int
    public var automaticPreparation: Bool
    public var automaticCapacity: Bool
    public var exportReceiptURL: String?
    public var preparedJobURL: String?

    public init(projectURL: String?, projectSnapshot: StudioProject, section: Int,
                automaticPreparation: Bool, automaticCapacity: Bool, exportReceiptURL: String? = nil,
                preparedJobURL: String? = nil) {
        self.projectURL = projectURL
        self.projectSnapshot = projectSnapshot
        self.section = min(max(section, 0), 2)
        self.automaticPreparation = automaticPreparation
        self.automaticCapacity = automaticCapacity
        self.exportReceiptURL = exportReceiptURL
        self.preparedJobURL = preparedJobURL
    }

    public func receiptURL(matching project: StudioProject) -> URL? {
        guard projectSnapshot == project, let exportReceiptURL else { return nil }
        return URL(fileURLWithPath: exportReceiptURL)
    }
}

/// A bounded, atomic app-support record. Invalid or future data is left intact.
public final class ResumeStore: @unchecked Sendable {
    private struct Envelope: Codable { var version: Int; var checkpoint: ResumeCheckpoint }
    private let lock = NSLock()
    public let fileURL: URL
    public let maximumRecordBytes: Int
    private static let version = 1

    public static var defaultURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("HomeReel/Recovery/resume.json")
    }

    public init(fileURL: URL = ResumeStore.defaultURL, maximumRecordBytes: Int = 4 * 1024 * 1024) {
        self.fileURL = fileURL
        self.maximumRecordBytes = max(1, maximumRecordBytes)
    }

    public func save(_ checkpoint: ResumeCheckpoint) throws {
        lock.lock(); defer { lock.unlock() }
        if FileManager.default.fileExists(atPath: fileURL.path) {
            guard let existing = boundedExistingRecord(), existing.version == Self.version else {
                throw StoreError.preservedRecord
            }
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(Envelope(version: Self.version, checkpoint: checkpoint))
        guard data.count <= maximumRecordBytes else { throw StoreError.oversized }
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: fileURL, options: .atomic)
    }

    public func load() -> ResumeCheckpoint? {
        lock.lock(); defer { lock.unlock() }
        guard let envelope = boundedExistingRecord(),
              envelope.version == Self.version else { return nil }
        return envelope.checkpoint
    }

    private func boundedExistingRecord() -> Envelope? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber, size.intValue >= 0,
              size.intValue <= maximumRecordBytes,
              let data = try? Data(contentsOf: fileURL, options: [.mappedIfSafe]),
              data.count <= maximumRecordBytes,
              let envelope = try? JSONDecoder().decode(Envelope.self, from: data) else { return nil }
        return envelope
    }

    private enum StoreError: LocalizedError {
        case oversized, preservedRecord
        var errorDescription: String? {
            switch self {
            case .oversized: return "The session resume record is too large to store safely."
            case .preservedRecord: return "An unreadable or unsupported session resume record was preserved."
            }
        }
    }
}
