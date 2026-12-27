import Foundation
import DiscRecording

public enum OpticalMediaKind: String, Sendable { case bdR, bdRE, dvd, cd, unknown }
public enum OpticalMediaState: String, Sendable { case blank, appendable, written, notReady, unknown }

public struct OpticalMedia: Sendable {
    public let kind: OpticalMediaKind
    public let state: OpticalMediaState
    public let freeBytes: Int64?
    public let capacityBytes: Int64?
    public init(kind: OpticalMediaKind, state: OpticalMediaState, freeBytes: Int64?, capacityBytes: Int64?) {
        self.kind = kind; self.state = state; self.freeBytes = freeBytes; self.capacityBytes = capacityBytes
    }
}

public struct OpticalWriter: Identifiable, Sendable {
    /// DiscRecording's stable IORegistry path, not the order in a changing device list.
    public let id: String
    public let name: String
    public let supportsBDR: Bool
    public let supportsBDRE: Bool
    public let media: OpticalMedia?
    public init(id: String, name: String, supportsBDR: Bool, supportsBDRE: Bool, media: OpticalMedia?) {
        self.id = id; self.name = name; self.supportsBDR = supportsBDR; self.supportsBDRE = supportsBDRE; self.media = media
    }
}

public struct BurnPreflight: Sendable {
    public let writer: OpticalWriter
    public let isoBytes: Int64
    public let ready: Bool
    public let message: String
    public init(writer: OpticalWriter, isoBytes: Int64, ready: Bool, message: String) {
        self.writer = writer; self.isoBytes = isoBytes; self.ready = ready; self.message = message
    }
}

public struct BurnDiagnostic: Sendable {
    public let message: String
    public let isError: Bool
    public let logURL: URL?
    public init(message: String, isError: Bool = false, logURL: URL? = nil) {
        self.message = message; self.isError = isError; self.logURL = logURL
    }
}

public struct BurnResult: Sendable {
    public let writerID: String
    public let isoSHA256: String
    public let logURL: URL
    public let verified: Bool
    public init(writerID: String, isoSHA256: String, logURL: URL, verified: Bool) {
        self.writerID = writerID; self.isoSHA256 = isoSHA256; self.logURL = logURL; self.verified = verified
    }
}

public struct BurnStatus: Sendable {
    public let canAttemptBurn: Bool
    public let message: String
    public init(canAttemptBurn: Bool, message: String) { self.canAttemptBurn = canAttemptBurn; self.message = message }
}

/// Native macOS optical writing. DiscRecording supplies capabilities and media
/// state. A device's DiscRecording registry path is retained as its identity.
public enum BurnService {
    private static let blockBytes: Int64 = 2_048

    public static func discoverWriters() async throws -> [OpticalWriter] {
        await Task.detached(priority: .utility) { nativeWriters() }.value
    }

    public static func status() async -> BurnStatus {
        do {
            let writers = try await discoverWriters()
            let ready = writers.filter { $0.supportsBDR || $0.supportsBDRE }.filter { writer in
                guard let m = writer.media, m.state == .blank, m.kind == .bdR || m.kind == .bdRE,
                      let free = m.freeBytes else { return false }
                return free > 0
            }
            if let first = ready.first {
                return BurnStatus(canAttemptBurn: true, message: "\(first.name): blank \(first.media!.kind.rawValue) media is ready. Select the writer and check ISO capacity before writing.")
            }
            if writers.isEmpty { return BurnStatus(canAttemptBurn: false, message: "No optical writer is connected.") }
            return BurnStatus(canAttemptBurn: false, message: "No connected Blu-ray writer has ready blank BD-R or BD-RE media.")
        } catch { return BurnStatus(canAttemptBurn: false, message: "Could not inspect optical writers: \(error.localizedDescription)") }
    }

    public static func preflight(iso: URL, writerID: String) async throws -> BurnPreflight {
        let bytes = try isoSize(iso)
        let writers = try await discoverWriters()
        guard let writer = selectedWriter(id: writerID, from: writers) else {
            throw StudioError.missingTool("The selected Blu-ray writer disconnected or changed identity. Check writers again.")
        }
        let result = evaluate(writer: writer, isoBytes: bytes)
        return BurnPreflight(writer: writer, isoBytes: bytes, ready: result.ready, message: result.message)
    }

    public static func burn(iso: URL, writerID: String, expectedSHA256: String? = nil,
                            progress: @escaping @Sendable (BurnDiagnostic) -> Void) async throws -> BurnResult {
        let lease = try OpticalWriterLease(writerID: writerID)
        let initial = try await preflight(iso: iso, writerID: writerID)
        guard initial.ready else { throw StudioError.invalidProject(initial.message) }
        let fingerprint = try SourceFingerprint.capture(iso)
        if let expectedSHA256, fingerprint.sha256 != expectedSHA256 {
            throw StudioError.invalidProject("The ISO no longer matches the export receipt. Export again before writing.")
        }
        let logURL = iso.deletingLastPathComponent().appendingPathComponent("burn.log")

        // Finish the expensive image identity check before the final, fast
        // writer/media requery so the selected IOService is checked at launch.
        guard try SourceFingerprint.capture(iso).sha256 == fingerprint.sha256 else {
            throw StudioError.invalidProject("The ISO changed immediately before writing. Export again.")
        }
        // Final identity/media/capacity check immediately before launching hdiutil.
        let final = try await preflight(iso: iso, writerID: writerID)
        guard final.ready, final.isoBytes == fingerprint.size else {
            throw StudioError.invalidProject("Writer or disc readiness changed before writing: \(final.message)")
        }
        let devices = DRDevice.devices().compactMap { $0 as? DRDevice }
        guard let device = devices.first(where: { Self.registryPath($0) == writerID }), device.isValid(),
              Self.registryPath(device) == writerID else {
            throw StudioError.missingTool("The selected writer disconnected before writing began.")
        }
        progress(BurnDiagnostic(message: "Writing to \(final.writer.name). Keep the writer connected; writing cannot be safely interrupted.", logURL: logURL))
        try lease.beginAttempt(attemptID: UUID(), isoSHA256: fingerprint.sha256)
        try await streamBurn(iso: iso, writerID: writerID, logURL: logURL, progress: progress)
        guard try SourceFingerprint.capture(iso).sha256 == fingerprint.sha256 else {
            throw StudioError.invalidProject("The ISO changed during writing; verification result cannot be trusted.")
        }
        progress(BurnDiagnostic(message: "The disc was written and hdiutil verification completed.", logURL: logURL))
        try lease.completeAttempt()
        return BurnResult(writerID: writerID, isoSHA256: fingerprint.sha256, logURL: logURL, verified: true)
    }

    /// Compatibility entry point for older CLI/UI callers. Requires a single
    /// unambiguous ready writer; selection-aware clients should call the overload above.
    public static func burn(iso: URL, progress: @escaping @Sendable (String) -> Void) async throws {
        let writers = try await discoverWriters().filter { $0.supportsBDR || $0.supportsBDRE }
        guard writers.count == 1, let id = writers.first?.id else {
            throw StudioError.invalidProject("Select one Blu-ray writer explicitly before writing.")
        }
        _ = try await burn(iso: iso, writerID: id) { progress($0.message) }
    }

    private static func isoSize(_ iso: URL) throws -> Int64 {
        guard iso.pathExtension.lowercased() == "iso" else { throw StudioError.invalidProject("Choose a Blu-ray ISO image.") }
        let attributes = try FileManager.default.attributesOfItem(atPath: iso.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let size = (attributes[.size] as? NSNumber)?.int64Value, size > 0,
              FileManager.default.isReadableFile(atPath: iso.path) else {
            throw StudioError.invalidProject("Choose a readable, nonempty Blu-ray ISO image.")
        }
        return size
    }

    static func evaluate(writer: OpticalWriter, isoBytes: Int64) -> (ready: Bool, message: String) {
        guard writer.supportsBDR || writer.supportsBDRE else { return (false, "\(writer.name) cannot write BD-R or BD-RE media.") }
        guard let media = writer.media else { return (false, "Insert a blank BD-R or BD-RE in \(writer.name).") }
        guard media.kind == .bdR || media.kind == .bdRE else { return (false, "\(writer.name) contains \(media.kind.rawValue) media; insert BD-R or BD-RE.") }
        let capability = media.kind == .bdR ? writer.supportsBDR : writer.supportsBDRE
        guard capability else { return (false, "\(writer.name) cannot write the inserted \(media.kind.rawValue) media.") }
        guard media.state == .blank else { return (false, "The inserted \(media.kind.rawValue) is not blank. No erase operation will be performed.") }
        guard let free = media.freeBytes, free > 0 else { return (false, "Available disc capacity could not be determined.") }
        guard isoBytes <= free else { return (false, "The ISO needs \(isoBytes) bytes; the disc has \(free) writable bytes.") }
        return (true, "\(writer.name) has blank \(media.kind.rawValue) media with enough capacity for this ISO.")
    }

    /// Pure rule evaluation used by clients rendering preflight summaries and by
    /// regression fixtures that do not have an optical drive attached.
    public static func assess(writer: OpticalWriter, isoBytes: Int64) -> BurnPreflight {
        let outcome = evaluate(writer: writer, isoBytes: isoBytes)
        return BurnPreflight(writer: writer, isoBytes: isoBytes, ready: outcome.ready, message: outcome.message)
    }

    static func selectedWriter(id: String, from writers: [OpticalWriter]) -> OpticalWriter? {
        writers.first { $0.id == id }
    }

    private static func nativeWriters() -> [OpticalWriter] {
        (DRDevice.devices() as? [DRDevice] ?? []).compactMap { device in
            guard let info = device.info() else { return nil }
            guard let path = info[kDRDeviceIORegistryEntryPathKey as String] as? String, !path.isEmpty else { return nil }
            let caps = info[kDRDeviceWriteCapabilitiesKey as String] as? [String: Any] ?? [:]
            let mediaInfo = device.status()?[kDRDeviceMediaInfoKey as String] as? [String: Any]
            let media: OpticalMedia? = mediaInfo.map { raw in
                let type = raw[kDRDeviceMediaTypeKey as String] as? String
                let kind: OpticalMediaKind
                if type == kDRDeviceMediaTypeBDR as String { kind = .bdR }
                else if type == kDRDeviceMediaTypeBDRE as String { kind = .bdRE }
                else if (raw[kDRDeviceMediaClassKey as String] as? String) == kDRDeviceMediaClassDVD as String { kind = .dvd }
                else if (raw[kDRDeviceMediaClassKey as String] as? String) == kDRDeviceMediaClassCD as String { kind = .cd }
                else { kind = .unknown }
                let blankFlag = (raw[kDRDeviceMediaIsBlankKey as String] as? NSNumber)?.boolValue
                let freeBlocks = (raw[kDRDeviceMediaBlocksFreeKey as String] as? NSNumber)?.int64Value
                let usedBlocks = (raw[kDRDeviceMediaBlocksUsedKey as String] as? NSNumber)?.int64Value
                let free = freeBlocks.map { $0 * Self.blockBytes }
                let capacity = (freeBlocks != nil && usedBlocks != nil) ? (freeBlocks! + usedBlocks!) * Self.blockBytes : nil
                let state: OpticalMediaState = blankFlag.map { $0 ? .blank : .written } ?? .unknown
                return OpticalMedia(kind: kind, state: state, freeBytes: free, capacityBytes: capacity)
            }
            let vendor = info[kDRDeviceVendorNameKey as String] as? String ?? ""
            let product = info[kDRDeviceProductNameKey as String] as? String ?? "Optical writer"
            let name = [vendor, product].filter { !$0.isEmpty }.joined(separator: " ")
            // Per-format DR write flags take precedence; generic support level is
            // intentionally ignored (some working USB writers report Unsupported).
            return OpticalWriter(id: path, name: name,
                supportsBDR: (caps[kDRDeviceCanWriteBDRKey as String] as? NSNumber)?.boolValue == true,
                supportsBDRE: (caps[kDRDeviceCanWriteBDREKey as String] as? NSNumber)?.boolValue == true,
                media: media)
        }
    }

    private static func registryPath(_ device: DRDevice) -> String? {
        device.info()?[kDRDeviceIORegistryEntryPathKey as String] as? String
    }

    /// Runs hdiutil with file-backed, incrementally tailed logs. It never sends
    /// an erase flag and never terminates the process on Swift task cancellation.
    @_spi(BurnTesting) public static func streamBurn(iso: URL, writerID: String, logURL: URL,
                           executable: URL = URL(fileURLWithPath: "/usr/bin/hdiutil"),
                           arguments: [String]? = nil,
                           progress: @escaping @Sendable (BurnDiagnostic) -> Void) async throws {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                do {
                    try? FileManager.default.removeItem(at: logURL)
                    FileManager.default.createFile(atPath: logURL.path, contents: nil)
                    let output = try FileHandle(forWritingTo: logURL)
                    let reader = try FileHandle(forReadingFrom: logURL)
                    let process = Process()
                    process.executableURL = executable
                    process.arguments = arguments ?? Self.burnArguments(iso: iso, writerID: writerID)
                    process.standardInput = FileHandle.nullDevice
                    process.standardOutput = output; process.standardError = output
                    try process.run()
                    var pending = Data()
                    func consumeAvailable() throws {
                        guard let data = try reader.read(upToCount: 65_536), !data.isEmpty else { return }
                        pending.append(data)
                        while let boundary = pending.firstIndex(where: { $0 == 10 || $0 == 13 }) {
                            let line = pending.prefix(through: boundary); pending.removeFirst(line.count)
                            if let text = String(data: line, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                                progress(BurnDiagnostic(message: text, logURL: logURL))
                            }
                        }
                    }
                    while process.isRunning { try consumeAvailable(); Thread.sleep(forTimeInterval: 0.1) }
                    process.waitUntilExit()
                    while let data = try reader.read(upToCount: 65_536), !data.isEmpty { pending.append(data) }
                    if let text = String(data: pending, encoding: .utf8), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        progress(BurnDiagnostic(message: text.trimmingCharacters(in: .whitespacesAndNewlines), logURL: logURL))
                    }
                    try? reader.close(); try? output.close()
                    guard process.terminationStatus == 0 else {
                        let detail = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
                        let message = "hdiutil failed (\(process.terminationStatus)). See \(logURL.path). \(detail.suffix(3000))"
                        progress(BurnDiagnostic(message: message, isError: true, logURL: logURL))
                        throw StudioError.processFailed(message)
                    }
                    continuation.resume()
                } catch {
                    let detail = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
                    progress(BurnDiagnostic(message: "hdiutil could not complete the disc write. See \(logURL.path). \(detail.suffix(3000))",
                                            isError: true, logURL: logURL))
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    @_spi(BurnTesting) public static func burnArguments(iso: URL, writerID: String) -> [String] {
        ["burn", "-device", writerID, "-speed", "2", "-verifyburn", "-forceclose", "-nosynth", "-noaddpmap", "-eject", iso.path]
    }
}
