import Foundation

public struct VerifiedBurnRecord: Codable, Equatable, Sendable {
    public let version: Int
    public let verifiedAt: Date
    public let isoSHA256: String
    public let writerID: String

    public init(verifiedAt: Date, isoSHA256: String, writerID: String) {
        self.version = 1
        self.verifiedAt = verifiedAt
        self.isoSHA256 = isoSHA256.lowercased()
        self.writerID = writerID
    }
}

/// Bounded index of user-created exports and durable verified-burn sidecars.
public final class PreparedExportLibrary: @unchecked Sendable {
    private struct Registry: Codable { var version: Int; var receiptURLs: [String] }
    private let lock = NSLock()
    public let directory: URL
    public let maximumRegistryBytes: Int
    public let maximumEntries: Int
    private let registryName = "exports.json"
    private static let recordVersion = 1

    public static var defaultDirectory: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return support.appendingPathComponent("HomeReel/Library", isDirectory: true)
    }

    public init(directory: URL = PreparedExportLibrary.defaultDirectory,
                maximumRegistryBytes: Int = 4 * 1024 * 1024, maximumEntries: Int = 500) {
        self.directory = directory
        self.maximumRegistryBytes = max(1, maximumRegistryBytes)
        self.maximumEntries = min(max(1, maximumEntries), 500)
    }

    public static func completionURL(for receiptURL: URL) -> URL {
        receiptURL.deletingLastPathComponent()
            .appendingPathComponent(receiptURL.lastPathComponent + ".verified-burn.json")
    }

    public func receiptURLs() -> [URL] {
        lock.lock(); defer { lock.unlock() }
        guard let registry = readRegistry() else { return [] }
        return registry.receiptURLs.map { URL(fileURLWithPath: $0) }
    }

    public func register(receiptURL: URL) throws {
        lock.lock(); defer { lock.unlock() }
        guard receiptURL.isFileURL else { throw LibraryError.invalidURL }
        var registry = try loadRegistryForMutation()
        let path = receiptURL.standardizedFileURL.path
        guard !registry.receiptURLs.contains(path) else { return }
        guard registry.receiptURLs.count < maximumEntries else { throw LibraryError.tooManyEntries }
        registry.receiptURLs.append(path)
        try writeRegistry(registry)
    }

    public func recordVerifiedBurn(receiptURL: URL, isoSHA256: String, writerID: String) throws {
        lock.lock(); defer { lock.unlock() }
        guard receiptURL.isFileURL, Self.isSHA256(isoSHA256),
              !writerID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              writerID.utf8.count <= 512 else { throw LibraryError.invalidCompletion }
        let url = Self.completionURL(for: receiptURL)
        if FileManager.default.fileExists(atPath: url.path), readCompletion(at: url) == nil {
            throw LibraryError.preservedRecord(url)
        }
        let record = VerifiedBurnRecord(verifiedAt: Date(), isoSHA256: isoSHA256, writerID: writerID)
        try write(record, to: url)
    }

    public func completionMatches(receiptURL: URL, isoSHA256: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard Self.isSHA256(isoSHA256),
              let record = readCompletion(at: Self.completionURL(for: receiptURL)) else { return false }
        return record.isoSHA256 == isoSHA256.lowercased()
    }

    public func completionRecord(receiptURL: URL) -> VerifiedBurnRecord? {
        lock.lock(); defer { lock.unlock() }
        return readCompletion(at: Self.completionURL(for: receiptURL))
    }

    private func readRegistry() -> Registry? {
        let url = directory.appendingPathComponent(registryName)
        guard let data = boundedData(at: url, limit: maximumRegistryBytes),
              let registry = try? JSONDecoder().decode(Registry.self, from: data),
              registry.version == Self.recordVersion, registry.receiptURLs.count <= maximumEntries,
              registry.receiptURLs.allSatisfy({ $0.hasPrefix("/") && !$0.contains("\0") && $0.utf8.count <= 4096 }) else { return nil }
        return registry
    }

    private func loadRegistryForMutation() throws -> Registry {
        let url = directory.appendingPathComponent(registryName)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return Registry(version: Self.recordVersion, receiptURLs: [])
        }
        guard let registry = readRegistry() else { throw LibraryError.preservedRecord(url) }
        return registry
    }

    private func writeRegistry(_ registry: Registry) throws {
        let url = directory.appendingPathComponent(registryName)
        try write(registry, to: url)
    }

    private func write<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let data = try encoder.encode(value)
        guard data.count <= maximumRegistryBytes else { throw LibraryError.oversized }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    private func readCompletion(at url: URL) -> VerifiedBurnRecord? {
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .millisecondsSince1970
        guard let data = boundedData(at: url, limit: maximumRegistryBytes),
              let record = try? decoder.decode(VerifiedBurnRecord.self, from: data),
              record.version == Self.recordVersion, record.verifiedAt.timeIntervalSince1970.isFinite,
              Self.isSHA256(record.isoSHA256), !record.writerID.isEmpty,
              record.writerID.utf8.count <= 512 else { return nil }
        return record
    }

    private func boundedData(at url: URL, limit: Int) -> Data? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let size = attrs[.size] as? NSNumber, size.intValue >= 0, size.intValue <= limit,
              let data = try? Data(contentsOf: url, options: [.mappedIfSafe]), data.count <= limit else { return nil }
        return data
    }

    private static func isSHA256(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) || (65...70).contains($0) }
    }

    private enum LibraryError: LocalizedError {
        case invalidURL, invalidCompletion, tooManyEntries, oversized, preservedRecord(URL)
        var errorDescription: String? {
            switch self {
            case .invalidURL: return "An export receipt must use a file URL."
            case .invalidCompletion: return "The verified burn record is invalid."
            case .tooManyEntries: return "The export library has reached its entry limit."
            case .oversized: return "The export library record exceeds its safe size limit."
            case .preservedRecord(let url): return "An unreadable or unsupported record was preserved at \(url.path)."
            }
        }
    }
}
