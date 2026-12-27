import Foundation
import DiscCore
import BacklogCore
import DiscRecording

@main struct VerifiedWriterChecks {
    static var assertions = 0
    static func check(_ condition: Bool, _ message: String) throws {
        assertions += 1
        if !condition { throw StudioError.processFailed("FAIL: " + message) }
    }
    static func rejects(_ body: () throws -> Void, _ message: String) throws {
        do { try body(); throw StudioError.processFailed("FAIL: " + message) }
        catch let error as StudioError where error.localizedDescription.hasPrefix("FAIL:") { throw error }
        catch { assertions += 1 }
    }
    static func main() async {
        do {
            let present = kDRDeviceMediaStateMediaPresent as String
            let stateKey = kDRDeviceMediaStateKey as String
            let infoKey = kDRDeviceMediaInfoKey as String
            let bsdKey = kDRDeviceMediaBSDNameKey as String
            try check(VerifiedDiscWriter.mediaBSDName(status: [stateKey: present, infoKey: [bsdKey: "disk7"]]) == "disk7", "read nested optical media BSD name")
            try check(VerifiedDiscWriter.mediaBSDName(status: [stateKey: present, bsdKey: "disk1", infoKey: [bsdKey: "/dev/disk7s1"]]) == "disk7s1", "nested selected media wins over unrelated root key")
            try check(VerifiedDiscWriter.mediaBSDName(status: [stateKey: present, bsdKey: "disk1"]) == nil, "root-only BSD name must not select another disk")
            try check(VerifiedDiscWriter.mediaBSDName(status: [stateKey: present, infoKey: [bsdKey: "../../disk1"]]) == nil, "malformed BSD device rejected")
            try check(VerifiedDiscWriter.mediaBSDName(status: [stateKey: present, infoKey: [bsdKey: "disk7\n"]]) == nil, "trailing newline rejected")
            try check(VerifiedDiscWriter.mediaBSDName(status: [infoKey: [bsdKey: "disk7"]]) == nil, "unavailable media must not be treated as mounted")
            let args = VerifiedDiscWriter.burnArguments(iso: URL(fileURLWithPath: "/test/image.iso"), writerID: "selected-writer")
            try check(args.contains("-noeject") && !args.contains("-eject"), "disc must remain inserted through content readback")
            try check(args.contains("-verifyburn") && !args.contains("-erase"), "keep tool verification without destructive media preparation")
            try check(args[args.firstIndex(of: "-speed")! + 1] == "2", "request conservative 2x writing")
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("homereel-writer-checks-\(UUID())")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let tree = root.appendingPathComponent("disc")
            try FileManager.default.createDirectory(at: tree.appendingPathComponent("BDMV/STREAM"), withIntermediateDirectories: true)
            let paths = ["BDMV/index.bdmv", "BDMV/STREAM/00001.m2ts"]
            var expected = [VerifiedFileEntry]()
            for path in paths {
                let url = tree.appendingPathComponent(path)
                try Data(path.utf8).write(to: url)
                let f = try SourceFingerprint.capture(url)
                expected.append(.init(path: path, size: f.size, sha256: f.sha256))
            }
            let observed = try VerifiedDiscWriter.verifyTree(root: tree, expected: expected)
            try check(observed == expected.sorted { $0.path < $1.path }, "full tree should match")
            let records = expected.map { RecordedFile(relativePath: $0.path, size: $0.size, sha256: $0.sha256) }
            try check(try VerifiedDiscWriter.treeSHA256(expected) == PreparedDiscJob.treeDigest(records), "tree digest contract")
            let extra = tree.appendingPathComponent("unexpected")
            try Data("extra".utf8).write(to: extra)
            try rejects({ _ = try VerifiedDiscWriter.verifyTree(root: tree, expected: expected) }, "extra file accepted")
            try FileManager.default.removeItem(at: extra)
            try Data("modified".utf8).write(to: tree.appendingPathComponent(paths[0]))
            try rejects({ _ = try VerifiedDiscWriter.verifyTree(root: tree, expected: expected) }, "changed file accepted")
            try Data(paths[0].utf8).write(to: tree.appendingPathComponent(paths[0]))
            let alias = tree.appendingPathComponent("alias")
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: tree.appendingPathComponent(paths[0]))
            let first = expected.first { $0.path == paths[0] }!
            let withAlias = expected + [VerifiedFileEntry(path: "alias", size: first.size, sha256: first.sha256)]
            try rejects({ _ = try VerifiedDiscWriter.verifyTree(root: tree, expected: withAlias) }, "symlink matching expected bytes accepted")
            try FileManager.default.removeItem(at: alias)
            let rootAlias = root.appendingPathComponent("disc-alias")
            try FileManager.default.createSymbolicLink(at: rootAlias, withDestinationURL: tree)
            try rejects({ _ = try VerifiedDiscWriter.verifyTree(root: rootAlias, expected: expected) }, "linked final readback root accepted")
            try rejects({ try VerifiedDiscWriter.validateManifest([.init(path: "../escape", size: 0, sha256: String(repeating: "a", count: 64))]) }, "traversal accepted")
            try check(VerifiedDiscWriter.isFiftyGBMedia(.init(kind: .bdR, state: .blank, freeBytes: 50_000_000_000, capacityBytes: 50_050_000_000)), "50GB fixture rejected")
            try check(!VerifiedDiscWriter.isFiftyGBMedia(.init(kind: .bdR, state: .blank, freeBytes: 25_000_000_000, capacityBytes: 25_000_000_000)), "25GB fixture accepted")
            try check(!VerifiedDiscWriter.isFiftyGBMedia(.init(kind: .bdR, state: .written, freeBytes: 50_000_000_000, capacityBytes: 50_000_000_000)), "written media accepted")
            try check(!VerifiedDiscWriter.isFiftyGBMedia(.init(kind: .bdR, state: .blank, freeBytes: 100_000_000_000, capacityBytes: 100_000_000_000)), "BDXL accepted")
            let locks = root.appendingPathComponent("locks")
            try check(OpticalWriterLease.readinessIssue(directory: locks) == nil, "unused writer must be available")
            do {
                let lease = try OpticalWriterLease(writerID: "synthetic-writer", directory: locks)
                try check(OpticalWriterLease.readinessIssue(directory: locks) != nil, "readiness must show an active owner")
                try rejects({ _ = try OpticalWriterLease(writerID: "synthetic-writer", directory: locks) }, "parallel writer owner accepted")
                try rejects({ _ = try OpticalWriterLease(writerID: "reconnected-writer", directory: locks) }, "writer reconnect bypassed global owner")
                try lease.beginAttempt(attemptID: UUID(), isoSHA256: String(repeating: "b", count: 64))
            }
            try rejects({ _ = try OpticalWriterLease(writerID: "synthetic-writer", directory: locks) }, "unresolved attempt automatically retried")
            try check(OpticalWriterLease.readinessIssue(directory: locks) != nil, "readiness must block an unresolved intent")
            let done = root.appendingPathComponent("child-completed")
            let log = root.appendingPathComponent("fake-command.log")
            do {
                try await VerifiedDiscWriter.runOwnedProcess(executable: URL(fileURLWithPath: "/bin/sh"),
                    arguments: ["-c", "sleep 0.2; /usr/bin/touch \"$1\"", "check", done.path], logURL: log,
                    progress: { _ in }, started: { _ in throw StudioError.processFailed("Injected durable-state failure") })
                throw StudioError.processFailed("FAIL: callback failure should return error")
            } catch {
                try check(FileManager.default.fileExists(atPath: done.path), "callback error orphaned running process")
            }
            print("PASS verified-writer filesystem, media, ownership, orphan-wait rules: \(assertions) assertions; no physical write")
        } catch { FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8)); exit(1) }
    }
}
