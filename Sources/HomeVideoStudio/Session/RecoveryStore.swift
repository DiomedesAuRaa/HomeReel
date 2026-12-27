import Foundation
import DiscCore

/// Durable snapshot of one editing session. `editingPayload` is opaque to this
/// library so UI-only draft types (including invalid raw text) survive crashes.
public struct RecoveryCheckpoint: Codable, Equatable, Sendable {
    public var project: StudioProject
    public var savedProject: StudioProject
    public var projectURL: String?
    public var editingPayload: Data?

    public init(project: StudioProject, savedProject: StudioProject, projectURL: String? = nil,
                editingPayload: Data? = nil) {
        self.project = project; self.savedProject = savedProject
        self.projectURL = projectURL; self.editingPayload = editingPayload
    }
}

public struct RecoveryOffer: Sendable {
    public let checkpoint: RecoveryCheckpoint
    public let recoveredFromPrevious: Bool
    public let generation: UInt64
    public init(checkpoint: RecoveryCheckpoint, recoveredFromPrevious: Bool, generation: UInt64 = 0) {
        self.checkpoint = checkpoint; self.recoveredFromPrevious = recoveredFromPrevious
        self.generation = generation
    }
}

public enum RecoveryStoreError: LocalizedError {
    case oversized, staleGeneration, unsupportedVersion(Int), invalidRecord(String)
    public var errorDescription: String? {
        switch self {
        case .oversized: return "The recovery snapshot is too large to store safely."
        case .staleGeneration: return "A newer recovery snapshot already exists."
        case .unsupportedVersion(let version): return "Recovery snapshot version \(version) is not supported; it has been preserved."
        case .invalidRecord(let message): return "The recovery snapshot is invalid: \(message)"
        }
    }
}

/// Synchronous and serialized because app termination callbacks must be able to
/// flush without starting an asynchronous task. Writes use atomic replacement.
public final class RecoveryStore: @unchecked Sendable {
    private struct Envelope: Codable {
        var formatVersion: Int
        var generation: UInt64
        var createdAt: Date
        var checkpoint: RecoveryCheckpoint
    }
    private let lock = NSLock()
    public let directory: URL
    public let maximumRecordBytes: Int
    private var lastGeneration: UInt64 = 0
    private var loadIssue: String?
    public var lastLoadIssue: String? { lock.lock(); defer { lock.unlock() }; return loadIssue }
    /// Highest snapshot generation observed or written by this store instance.
    /// Useful when no valid offer exists but the process must keep one monotonic counter.
    public var generationWatermark: UInt64 { lock.lock(); defer { lock.unlock() }; return lastGeneration }
    private let currentName = "current.json"
    private let previousName = "previous.json"
    private static let formatVersion = 1

    private static func isSupported(_ envelope: Envelope) -> Bool {
        guard envelope.formatVersion == formatVersion else { return false }
        do {
            try ProjectStructure.validate(envelope.checkpoint.project)
            try ProjectStructure.validate(envelope.checkpoint.savedProject)
            return true
        } catch { return false }
    }

    public static var defaultDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("HomeReel/Recovery", isDirectory: true)
    }

    public init(directory: URL = RecoveryStore.defaultDirectory, maximumRecordBytes: Int = 16 * 1024 * 1024) {
        self.directory = directory; self.maximumRecordBytes = maximumRecordBytes
    }

    public func save(_ checkpoint: RecoveryCheckpoint, generation: UInt64) throws {
        lock.lock(); defer { lock.unlock() }
        guard generation > lastGeneration else { throw RecoveryStoreError.staleGeneration }
        do {
            try ProjectStructure.validate(checkpoint.project)
            try ProjectStructure.validate(checkpoint.savedProject)
        } catch { throw RecoveryStoreError.invalidRecord(error.localizedDescription) }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(Envelope(formatVersion: Self.formatVersion, generation: generation,
                                               createdAt: Date(), checkpoint: checkpoint))
        guard data.count <= maximumRecordBytes else { throw RecoveryStoreError.oversized }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let current = directory.appendingPathComponent(currentName)
        let previous = directory.appendingPathComponent(previousName)
        // Keep a known-good prior record before the atomic current replacement.
        let currentAttributes = try? FileManager.default.attributesOfItem(atPath: current.path)
        let currentSize = currentAttributes?[.size] as? NSNumber
        if let currentSize, currentSize.intValue <= maximumRecordBytes,
           let old = try? Data(contentsOf: current, options: [.mappedIfSafe]) {
            if let priorEnvelope = try? JSONDecoder().decode(Envelope.self, from: old),
               Self.isSupported(priorEnvelope) {
                try old.write(to: previous, options: .atomic)
            } else {
                // Never destroy an unreadable or future-version record during a
                // later save; keep it for diagnostics or a newer app release.
                let preserved = directory.appendingPathComponent("preserved-\(UUID().uuidString).json")
                try old.write(to: preserved, options: .atomic)
            }
        } else if FileManager.default.fileExists(atPath: current.path) {
            let preserved = directory.appendingPathComponent("preserved-\(UUID().uuidString).json")
            try FileManager.default.copyItem(at: current, to: preserved)
        }
        try data.write(to: current, options: .atomic)
        lastGeneration = generation
    }

    public func load() -> RecoveryOffer? {
        lock.lock(); defer { lock.unlock() }
        loadIssue = nil
        var found = false
        for (name, fallback) in [(currentName, false), (previousName, true)] {
            let url = directory.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            found = true
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let size = attrs[.size] as? NSNumber, size.intValue <= maximumRecordBytes else {
                loadIssue = "A recovery file is too large to read safely; it was preserved."
                continue
            }
            guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]),
                  let envelope = try? JSONDecoder().decode(Envelope.self, from: data) else {
                loadIssue = "A recovery file is damaged; it was preserved."
                continue
            }
            lastGeneration = max(lastGeneration, envelope.generation)
            guard envelope.formatVersion == Self.formatVersion else {
                loadIssue = "A recovery file uses a newer format and was preserved."
                continue
            }
            guard Self.isSupported(envelope) else {
                loadIssue = "A recovery project is invalid or uses an unsupported version; it was preserved."
                continue
            }
            if fallback { loadIssue = "The newest recovery file was unusable; an earlier checkpoint is available." }
            return RecoveryOffer(checkpoint: envelope.checkpoint, recoveredFromPrevious: fallback,
                                 generation: envelope.generation)
        }
        if !found { loadIssue = nil }
        return nil
    }

    /// Explicit user decisions clear both slots. No later read can resurrect a snapshot.
    public func clear() throws {
        lock.lock(); defer { lock.unlock() }
        for name in [currentName, previousName] {
            let url = directory.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            let supported: Bool
            if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? NSNumber, size.intValue <= maximumRecordBytes,
               let data = try? Data(contentsOf: url, options: [.mappedIfSafe]),
               let envelope = try? JSONDecoder().decode(Envelope.self, from: data) {
                supported = Self.isSupported(envelope)
            } else { supported = false }
            if supported {
                try FileManager.default.removeItem(at: url)
            } else {
                // Preserve corrupt and future-format records even when the user
                // discards a session; never silently erase data this build can't read.
                let archived = directory.appendingPathComponent("preserved-\(UUID().uuidString).json")
                try FileManager.default.copyItem(at: url, to: archived)
                try FileManager.default.removeItem(at: url)
            }
        }
        // Retain the generation watermark so a debounced write already queued
        // before this explicit clear cannot recreate the discarded checkpoint.
    }
}
