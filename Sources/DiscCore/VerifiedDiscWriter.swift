import Foundation
import Darwin
import CryptoKit
import DiscRecording
import DiskArbitration

@_silgen_name("flock") private func verifiedWriterFlock(_ descriptor: Int32, _ operation: Int32) -> Int32

/// Shared by the supervised single-disc route and the first-job helper.
/// A leftover intent is deliberately NOT inferred safe from an absent PID.
public final class OpticalWriterLease {
    public let markerURL: URL
    public let writerID: String
    private var descriptor: Int32 = -1
    private var activeAttempt: UUID?
    /// Readiness check only; it never starts or clears an attempt.
    public static func readinessIssue(directory: URL? = nil) -> String? {
        do {
            let lease = try OpticalWriterLease(writerID: "readiness-check", directory: directory)
            withExtendedLifetime(lease) {}
            return nil
        } catch { return error.localizedDescription }
    }
    public init(writerID: String, directory: URL? = nil) throws {
        self.writerID = writerID
        let root = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HomeReel/WriterLocks", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                              attributes: [.posixPermissions: 0o700])
        let key = "global-optical-writer"
        markerURL = root.appendingPathComponent(key + ".intent.json")
        descriptor = Darwin.open(root.appendingPathComponent(key + ".lock").path, O_CREAT | O_RDWR, 0o600)
        guard descriptor >= 0 else { throw StudioError.processFailed("Could not open the writer ownership lock.") }
        guard verifiedWriterFlock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(descriptor); descriptor = -1
            throw StudioError.invalidProject("Another HomeReel process owns this writer. Wait for it to finish.")
        }
        guard !FileManager.default.fileExists(atPath: markerURL.path) else {
            verifiedWriterFlock(descriptor, LOCK_UN); Darwin.close(descriptor); descriptor = -1
            throw StudioError.invalidProject("This writer has an unresolved write attempt. Reconcile it before using another blank. Evidence: \(markerURL.path)")
        }
    }
    deinit { if descriptor >= 0 { verifiedWriterFlock(descriptor, LOCK_UN); Darwin.close(descriptor) } }
    public func beginAttempt(attemptID: UUID, isoSHA256: String) throws {
        guard activeAttempt == nil else { throw StudioError.invalidProject("A writer attempt is already active.") }
        let data = try JSONSerialization.data(withJSONObject: ["attemptID": attemptID.uuidString,
            "isoSHA256": isoSHA256, "writerID": writerID, "helperPID": ProcessInfo.processInfo.processIdentifier,
            "createdAt": ISO8601DateFormatter().string(from: Date())], options: [.sortedKeys])
        try WriterEvidence.write(data, to: markerURL)
        activeAttempt = attemptID
    }
    public func completeAttempt() throws {
        guard activeAttempt != nil else { return }
        try FileManager.default.removeItem(at: markerURL)
        try WriterEvidence.syncDirectory(markerURL.deletingLastPathComponent())
        activeAttempt = nil
    }
}

public struct VerifiedFileEntry: Codable, Equatable, Sendable {
    public var path: String
    public var size: Int64
    public var sha256: String
    enum CodingKeys: String, CodingKey { case path = "relativePath", size, sha256 }
    public init(path: String, size: Int64, sha256: String) { self.path = path; self.size = size; self.sha256 = sha256 }
}
public struct VerifiedWriteRequest: Sendable {
    public let isoURL: URL
    public let isoSHA256: String
    public let isoBytes: Int64
    public let writerID: String
    public let expectedFiles: [VerifiedFileEntry]
    public let attemptDirectory: URL
    public let attemptID: UUID
    public init(isoURL: URL, isoSHA256: String, isoBytes: Int64, writerID: String,
                expectedFiles: [VerifiedFileEntry], attemptDirectory: URL, attemptID: UUID = UUID()) {
        self.isoURL = isoURL; self.isoSHA256 = isoSHA256; self.isoBytes = isoBytes; self.writerID = writerID
        self.expectedFiles = expectedFiles; self.attemptDirectory = attemptDirectory; self.attemptID = attemptID
    }
}
public struct VerifiedDiscReadback: Codable, Equatable, Sendable {
    public let mountedDevice: String
    public let volumePath: String
    public let filesVerified: Int
    public let expectedTreeSHA256: String
    public let observedTreeSHA256: String
    public init(mountedDevice: String, volumePath: String, filesVerified: Int,
                expectedTreeSHA256: String, observedTreeSHA256: String) {
        self.mountedDevice = mountedDevice; self.volumePath = volumePath; self.filesVerified = filesVerified
        self.expectedTreeSHA256 = expectedTreeSHA256; self.observedTreeSHA256 = observedTreeSHA256
    }
}
public enum VerifiedWriteStage: Sendable {
    case launchIntent, writing(Int32), verifying, contentVerified(VerifiedDiscReadback), ejected
}
public struct VerifiedWriteReceipt: Codable, Sendable {
    public let attemptID: UUID
    public let writerID: String
    public let isoSHA256: String
    public let logPath: String
    public let readback: VerifiedDiscReadback
    public let verifiedAt: Date
}

public enum VerifiedDiscWriter {
    /// hdiutil ejects by default; explicitly retain the disc for independent readback.
    public static func burnArguments(iso: URL, writerID: String) -> [String] {
        ["burn", "-device", writerID, "-speed", "2", "-verifyburn", "-noeject", "-forceclose", "-nosynth", "-noaddpmap", iso.path]
    }
    /// Nominal dual-layer classification is independent of ISO fit. The known
    /// 50.05 GB writer/media result falls within this conservative class range.
    public static func isFiftyGBMedia(_ media: OpticalMedia?) -> Bool {
        guard let media, media.kind == .bdR || media.kind == .bdRE,
              media.state == .blank, let total = media.capacityBytes,
              (45_000_000_000...55_000_000_000).contains(total) else { return false }
        return true
    }
    public static func preflight(iso: URL, writerID: String) async throws -> BurnPreflight {
        let result = try await BurnService.preflight(iso: iso, writerID: writerID)
        guard result.ready else { return result }
        guard isFiftyGBMedia(result.writer.media) else {
            return BurnPreflight(writer: result.writer, isoBytes: result.isoBytes, ready: false,
                message: "This prepared job requires blank 50 GB BD-R/BD-RE media with known capacity. Smaller, BDXL, or unknown-capacity media is not accepted.")
        }
        return result
    }
    public static func validateManifest(_ files: [VerifiedFileEntry]) throws {
        guard !files.isEmpty, files.count <= 100_000 else { throw StudioError.invalidProject("The recorded-file manifest is empty or too large.") }
        var paths = Set<String>()
        for entry in files {
            let components = entry.path.split(separator: "/", omittingEmptySubsequences: false)
            guard !entry.path.hasPrefix("/"), !entry.path.contains("\\"), !entry.path.contains("\0"),
                  components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
                  paths.insert(entry.path).inserted, entry.size >= 0,
                  entry.sha256.count == 64, entry.sha256.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else {
                throw StudioError.invalidProject("The recorded-file manifest has unsafe paths or invalid identities.")
            }
        }
    }
    public static func treeSHA256(_ files: [VerifiedFileEntry]) throws -> String {
        let sorted = files.sorted { $0.path < $1.path }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return SHA256.hash(data: try encoder.encode(sorted)).map { String(format: "%02x", $0) }.joined()
    }
    /// Public pure filesystem verifier supports fake-media tests. Physical
    /// calls must additionally bind this root to the selected optical drive.
    public static func verifyTree(root: URL, expected: [VerifiedFileEntry]) throws -> [VerifiedFileEntry] {
        try validateManifest(expected)
        let fm = FileManager.default
        let inputRoot = root.standardizedFileURL
        guard (try fm.attributesOfItem(atPath: inputRoot.path)[.type] as? FileAttributeType) == .typeDirectory else {
            throw StudioError.invalidProject("The readback root must be a real mounted directory.")
        }
        // macOS temporary roots may be /var while enumeration yields /private/var.
        // Resolve ancestor aliases once, after rejecting a linked final root.
        let root = inputRoot.resolvingSymlinksInPath().standardizedFileURL
        let rootPath = root.path.hasSuffix("/") ? String(root.path.dropLast()) : root.path
        var enumerationError: Error?
        guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                                              options: [], errorHandler: { _, error in enumerationError = error; return false }) else {
            throw StudioError.processFailed("Could not enumerate the recorded disc.")
        }
        var actual = [VerifiedFileEntry]()
        for case let url as URL in enumerator {
            let attributes = try fm.attributesOfItem(atPath: url.path)
            let type = attributes[.type] as? FileAttributeType
            if type == .typeDirectory { continue }
            let canonicalPath = url.resolvingSymlinksInPath().standardizedFileURL.path
            guard type == .typeRegular, canonicalPath.hasPrefix(rootPath + "/") else {
                throw StudioError.invalidProject("The recorded disc contains an unsupported or linked path: \(url.path).")
            }
            let relative = String(canonicalPath.dropFirst(rootPath.count + 1))
            let fingerprint = try SourceFingerprint.capture(url)
            actual.append(VerifiedFileEntry(path: relative, size: fingerprint.size, sha256: fingerprint.sha256))
        }
        if let error = enumerationError { throw error }
        let sorted = actual.sorted { $0.path < $1.path }
        guard sorted == expected.sorted(by: { $0.path < $1.path }) else {
            throw StudioError.invalidProject("Disc readback did not match every recorded path, size, and SHA-256. Keep this disc for diagnosis; no next write will start.")
        }
        return sorted
    }
    public static func run(request: VerifiedWriteRequest,
                           progress: @escaping @Sendable (BurnDiagnostic) -> Void,
                           stage: @escaping @Sendable (VerifiedWriteStage) throws -> Void) async throws -> VerifiedWriteReceipt {
        try validateManifest(request.expectedFiles)
        let ownership = try OpticalWriterLease(writerID: request.writerID)
        let original = try SourceFingerprint.capture(request.isoURL)
        guard original.size == request.isoBytes, original.sha256 == request.isoSHA256 else {
            throw StudioError.invalidProject("The prepared ISO no longer matches its sealed job.")
        }
        let initial = try await preflight(iso: request.isoURL, writerID: request.writerID)
        guard initial.ready else { throw StudioError.invalidProject(initial.message) }
        try FileManager.default.createDirectory(at: request.attemptDirectory, withIntermediateDirectories: true)
        let logURL = request.attemptDirectory.appendingPathComponent("burn.log")
        // No physical operation occurs before BOTH global intent and job intent.
        try ownership.beginAttempt(attemptID: request.attemptID, isoSHA256: request.isoSHA256)
        try stage(.launchIntent)
        let final = try await preflight(iso: request.isoURL, writerID: request.writerID)
        guard final.ready, final.isoBytes == original.size else {
            throw StudioError.invalidProject("Media changed before writing. The attempt remains unresolved; no write was requested.")
        }
        progress(BurnDiagnostic(message: "Writing prepared job to \(final.writer.name). Do not disconnect the writer.", logURL: logURL))
        try await runOwnedProcess(executable: URL(fileURLWithPath: "/usr/bin/hdiutil"),
            arguments: burnArguments(iso: request.isoURL, writerID: request.writerID),
            logURL: logURL, progress: progress, started: { try stage(.writing($0)) })
        try stage(.verifying)
        let after = try SourceFingerprint.capture(request.isoURL)
        guard after.size == original.size, after.sha256 == original.sha256 else {
            throw StudioError.invalidProject("ISO changed during writing; this attempt is uncertain.")
        }
        let mounted = try await waitForSelectedMount(writerID: request.writerID)
        progress(BurnDiagnostic(message: "Reading back all \(request.expectedFiles.count) recorded files from \(mounted.device).", logURL: logURL))
        let observed = try verifyTree(root: mounted.volume, expected: request.expectedFiles)
        // Re-query device mapping after reading; a removed/replaced mount cannot
        // be promoted to a successful physical receipt.
        let current = try selectedMount(writerID: request.writerID)
        guard current?.device == mounted.device, current?.volume == mounted.volume else {
            throw StudioError.invalidProject("The selected disc changed during readback.")
        }
        let readback = VerifiedDiscReadback(mountedDevice: mounted.device, volumePath: mounted.volume.path,
            filesVerified: observed.count, expectedTreeSHA256: try treeSHA256(request.expectedFiles),
            observedTreeSHA256: try treeSHA256(observed))
        let receipt = VerifiedWriteReceipt(attemptID: request.attemptID, writerID: request.writerID,
            isoSHA256: request.isoSHA256, logPath: logURL.path, readback: readback, verifiedAt: Date())
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try WriterEvidence.write(try encoder.encode(receipt), to: request.attemptDirectory.appendingPathComponent("physical-receipt.json"))
        try stage(.contentVerified(readback))
        // Eject only after content evidence and caller's durable state transition.
        let beforeEject = try selectedMount(writerID: request.writerID)
        guard beforeEject?.device == mounted.device, beforeEject?.volume == mounted.volume else {
            throw StudioError.invalidProject("The selected optical medium changed before eject; verified evidence is retained.")
        }
        _ = try await ProcessRunner.run(URL(fileURLWithPath: "/usr/sbin/diskutil"), arguments: ["eject", "/dev/" + mounted.device])
        try await waitForNoMedium(writerID: request.writerID)
        try stage(.ejected)
        try ownership.completeAttempt()
        progress(BurnDiagnostic(message: "Disc written, every file verified, and disc ejected.", logURL: logURL))
        return receipt
    }
    /// A diagnostic read failure must not orphan the writer or release its lock.
    /// This function waits for actual child exit even if a stage callback throws.
    public static func runOwnedProcess(executable: URL, arguments: [String], logURL: URL,
        progress: @escaping @Sendable (BurnDiagnostic) -> Void,
        started: @escaping @Sendable (Int32) throws -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .utility).async {
                var startedError: Error?
                do {
                    guard !FileManager.default.fileExists(atPath: logURL.path),
                          FileManager.default.createFile(atPath: logURL.path, contents: nil) else {
                        throw StudioError.processFailed("Could not create the unique write log.")
                    }
                    let output = try FileHandle(forWritingTo: logURL)
                    defer { try? output.close() }
                    let reader = try? FileHandle(forReadingFrom: logURL)
                    defer { try? reader?.close() }
                    let child = Process(); child.executableURL = executable; child.arguments = arguments
                    child.standardInput = FileHandle.nullDevice; child.standardOutput = output; child.standardError = output
                    try child.run()
                    do { try started(child.processIdentifier) } catch { startedError = error }
                    while child.isRunning {
                        if let data = try? reader?.read(upToCount: 65_536), !data.isEmpty,
                           let line = String(data: data, encoding: .utf8) {
                            progress(BurnDiagnostic(message: line.trimmingCharacters(in: .whitespacesAndNewlines), logURL: logURL))
                        }
                        Thread.sleep(forTimeInterval: 0.1)
                    }
                    child.waitUntilExit()
                    if let error = startedError { throw error }
                    guard child.terminationStatus == 0 else {
                        throw StudioError.processFailed("The writer command failed (\(child.terminationStatus)); preserve this disc and attempt evidence: \(logURL.path)")
                    }
                    continuation.resume()
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
    private struct Mount { let device: String; let volume: URL }
    private static func device(writerID: String) -> DRDevice? {
        (DRDevice.devices() as? [DRDevice] ?? []).first {
            $0.isValid() && ($0.info()?[kDRDeviceIORegistryEntryPathKey as String] as? String) == writerID
        }
    }
    /// DiscRecording places the media BSD name in MediaInfo, not the root status.
    public static func mediaBSDName(status: [AnyHashable: Any]) -> String? {
        guard status[kDRDeviceMediaStateKey as String] as? String == kDRDeviceMediaStateMediaPresent as String,
              let info = status[kDRDeviceMediaInfoKey as String] as? [String: Any],
              let raw = info[kDRDeviceMediaBSDNameKey as String] as? String else { return nil }
        let name = raw.hasPrefix("/dev/") ? String(raw.dropFirst(5)) : raw
        guard name.count <= 64, name.range(of: "^disk[0-9]+(?:s[0-9]+)*\\z", options: .regularExpression) != nil else { return nil }
        return name
    }
    private static func selectedMount(writerID: String) throws -> Mount? {
        guard let device = device(writerID: writerID), let status = device.status(),
              let normalized = mediaBSDName(status: status),
              let session = DASessionCreate(kCFAllocatorDefault) else { return nil }
        guard let selected = DADiskCreateFromBSDName(kCFAllocatorDefault, session, "/dev/" + normalized),
              let selectedWhole = DADiskCopyWholeDisk(selected), let selectedName = DADiskGetBSDName(selectedWhole) else { return nil }
        let wholeName = String(cString: selectedName)
        for volume in FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: []) ?? [] {
            guard let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, volume as CFURL),
                  let whole = DADiskCopyWholeDisk(disk), let name = DADiskGetBSDName(whole),
                  String(cString: name) == wholeName else { continue }
            return Mount(device: wholeName, volume: volume.standardizedFileURL)
        }
        return nil
    }
    private static func waitForSelectedMount(writerID: String) async throws -> Mount {
        for _ in 0..<120 {
            if let mounted = try selectedMount(writerID: writerID) { return mounted }
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
        throw StudioError.invalidProject("macOS completed and verified the write, but the disc did not mount within 120 seconds for the additional file check. Keep the recorded disc; do not burn it again.")
    }
    private static func waitForNoMedium(writerID: String) async throws {
        for _ in 0..<30 {
            guard let device = device(writerID: writerID), let status = device.status(),
                  let state = status[kDRDeviceMediaStateKey as String] as? String else {
                throw StudioError.invalidProject("The writer disconnected during eject. Completion is retained; reconcile before another write.")
            }
            if state == kDRDeviceMediaStateNone as String { return }
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
        throw StudioError.invalidProject("Disc ejection/removal could not be confirmed. Completion evidence is retained.")
    }
}

private enum WriterEvidence {
    static func write(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: [.atomic])
        let fd = Darwin.open(url.path, O_RDONLY)
        guard fd >= 0 else { throw StudioError.processFailed("Could not synchronize writer evidence.") }
        defer { Darwin.close(fd) }
        guard fsync(fd) == 0 else { throw StudioError.processFailed("Could not synchronize writer evidence.") }
        try syncDirectory(url.deletingLastPathComponent())
    }
    static func syncDirectory(_ url: URL) throws {
        let fd = Darwin.open(url.path, O_RDONLY)
        guard fd >= 0 else { throw StudioError.processFailed("Could not synchronize writer evidence directory.") }
        defer { Darwin.close(fd) }
        guard fsync(fd) == 0 else { throw StudioError.processFailed("Could not synchronize writer evidence directory.") }
    }
}
