import Foundation
import DiscCore
import BacklogCore

@main struct BacklogChecks {
    static var assertions = 0
    static func check(_ value: @autoclosure () throws -> Bool, _ message: String) throws {
        assertions += 1
        if try !value() { throw Failure(message: message) }
    }
    static func rejects(_ label: String, _ body: () throws -> Void) throws {
        assertions += 1
        do { try body() } catch { return }
        throw Failure(message: "Expected rejection: \(label)")
    }
    struct Failure: Error, CustomStringConvertible { let message: String; var description: String { message } }
    static func main() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("homereel-job-checks-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let iso = folder.appendingPathComponent("disc.iso")
        try Data(repeating: 42, count: 4096).write(to: iso)
        let fingerprint = try SourceFingerprint.capture(iso)
        let project = StudioProject(name: "2023", titles: [VideoTitle(sourcePath: "/offline/source.mp4", name: "January",
            metadata: MediaMetadata(duration: 10, width: 1280, height: 720, frameRate: 29.97, codec: "h264", hasAudio: true))])
        var legacyObject = try JSONSerialization.jsonObject(with: JSONEncoder().encode(project)) as! [String: Any]
        legacyObject.removeValue(forKey: "discCapacity")
        let legacy = try JSONDecoder().decode(StudioProject.self, from: JSONSerialization.data(withJSONObject: legacyObject))
        try check(legacy.discCapacity == nil && legacy.effectiveDiscCapacity == .bd25, "legacy project defaults to 25 GB")
        var fifty = project; fifty.discCapacity = .bd50
        try check(try JSONDecoder().decode(StudioProject.self, from: JSONEncoder().encode(fifty)) == fifty, "50 GB project round trip")
        var long25 = project; long25.titles[0].metadata.duration = 10_800
        var long50 = long25; long50.discCapacity = .bd50
        let plan25 = try BuildPlanner.plan(project: long25, checkFiles: false)
        let plan50 = try BuildPlanner.plan(project: long50, checkFiles: false)
        try check(plan50.videoBitrate > plan25.videoBitrate, "50 GB preserves more bitrate for long projects")
        try check(plan25.estimatedBytes <= DiscCapacity.bd25.bytes && plan50.estimatedBytes <= DiscCapacity.bd50.bytes,
                  "both capacity plans respect their limits")
        try check(plan50.estimatedBytes > DiscCapacity.bd25.bytes, "50 GB planner can use capacity above 25 GB")
        let files = [RecordedFile(relativePath: "BDMV/index.bdmv", size: 10, sha256: String(repeating: "a", count: 64)),
                     RecordedFile(relativePath: "BDMV/STREAM/00001.m2ts", size: 2048, sha256: String(repeating: "b", count: 64))]
        let job = try PreparedDiscJob(name: "First disc 2023", projectPath: folder.appendingPathComponent("2023.homedisc").path,
            projectSnapshot: project, isoPath: iso.path, isoSHA256: fingerprint.sha256, isoBytes: fingerprint.size,
            expectedFiles: files)
        try check(try job.contentDigest() == job.sealSHA256, "content seal")
        try check(try PreparedDiscJob.treeDigest(files) == PreparedDiscJob.treeDigest(Array(files.reversed())), "tree digest order independent")
        let store = PreparedJobStore(jobURL: folder.appendingPathComponent("job.json"))
        try store.create(job)
        try check(try store.verifyISO() == job, "sealed ISO works with original NAS source absent")
        try rejects("create overwrite") { try store.create(job) }
        let lease = try store.acquireLease()
        try rejects("second process lease") { _ = try store.acquireLease() }
        try rejects("reviewed seal binding") {
            _ = try lease.beginAttempt(writerID: "writer-A", expectedSealSHA256: String(repeating: "c", count: 64))
        }
        try check(try store.load().status == .ready, "wrong reviewed seal cannot publish an intent")
        let active = try lease.beginAttempt(writerID: "writer-A")
        try check(active.status == .launchIntent && active.revision == 1, "intent durable before side effect")
        let id = active.attempts[0].id
        try rejects("duplicate start") { _ = try lease.beginAttempt(writerID: "writer-A") }
        try rejects("skip write") { _ = try lease.advance(attemptID: id, to: .contentVerified) }
        _ = try lease.advance(attemptID: id, to: .writing)
        _ = try lease.advance(attemptID: id, to: .verifying)
        let toolChecked = try lease.load()
        try check(toolChecked.attempts.last?.toolVerifiedAt != nil, "tool verification evidence must survive store reload")
        try rejects("unproven content verification") { _ = try lease.advance(attemptID: id, to: .contentVerified) }
        let tree = try job.expectedTreeSHA256()
        let proof = DiscVerification(writerID: "writer-A", mountedDevice: "/dev/disk99", verifiedFiles: files.count,
            expectedTreeSHA256: tree, observedTreeSHA256: tree)
        var wrongProof = proof; wrongProof.writerID = "another-writer"
        try rejects("wrong selected drive proof") {
            _ = try lease.advance(attemptID: id, to: .contentVerified, verification: wrongProof)
        }
        _ = try lease.advance(attemptID: id, to: .contentVerified, verification: proof)
        try check(try store.load().status == .completeAwaitingEject, "receipt commits before eject")
        try rejects("verified job cannot become uncertain/retry") { _ = try lease.advance(attemptID: id, to: .uncertainWrite) }
        _ = try lease.advance(attemptID: id, to: .ejectDone)
        try check(try store.load().status == .complete, "complete")
        try rejects("completed job duplicate") { _ = try lease.beginAttempt(writerID: "writer-A") }
        lease.release()
        try rejects("released lease") { _ = try lease.load() }
        let reacquired = try store.acquireLease(); reacquired.release()

        var tampered = job; tampered.name = "Changed"
        try rejects("tampered content seal") { try tampered.validate() }
        var traversal = job; traversal.expectedFiles[0].relativePath = "../BDMV/index.bdmv"
        traversal.sealSHA256 = try traversal.contentDigest()
        try rejects("manifest traversal") { try traversal.validate() }
        var duplicate = job; duplicate.expectedFiles.append(files[0]); duplicate.sealSHA256 = try duplicate.contentDigest()
        try rejects("duplicate manifest") { try duplicate.validate() }
        var future = job; future.formatVersion = 99
        try rejects("future version") { try future.validate() }
        try Data("bad".utf8).write(to: store.jobURL)
        try rejects("corrupt current cannot resurrect previous ready") { _ = try store.load() }
        try check(FileManager.default.fileExists(atPath: store.jobURL.path + ".previous"), "previous retained")
        let oversizedURL = folder.appendingPathComponent("oversize.json")
        try Data(repeating: 0, count: 128).write(to: oversizedURL)
        try rejects("bounded reads") { _ = try PreparedJobStore(jobURL: oversizedURL, maximumRecordBytes: 64).load() }
        let uncertain = PreparedJobStore(jobURL: folder.appendingPathComponent("uncertain.json")); try uncertain.create(job)
        let uncertainLease = try uncertain.acquireLease(); let started = try uncertainLease.beginAttempt(writerID: "writer-A")
        _ = try uncertainLease.advance(attemptID: started.attempts[0].id, to: .uncertainWrite, note: "Simulated ambiguous launch")
        let unverified = try uncertainLease.load()
        try check(unverified.attempts.last?.toolVerifiedAt == nil, "ambiguous launch must not claim a verified recording")
        uncertainLease.release()
        let resumed = try uncertain.acquireLease()
        try rejects("uncertain cannot restart") { _ = try resumed.beginAttempt(writerID: "writer-A") }; resumed.release()
        let altered = PreparedJobStore(jobURL: folder.appendingPathComponent("altered.json")); try altered.create(job)
        try Data(repeating: 43, count: 4096).write(to: iso)
        try rejects("same-size changed ISO") { _ = try altered.verifyISO() }
        // Durable event exists but current snapshot was rolled back: fail closed.
        let interrupted = PreparedJobStore(jobURL: folder.appendingPathComponent("interrupted.json")); try interrupted.create(job)
        let old = try Data(contentsOf: interrupted.jobURL)
        let held = try interrupted.acquireLease(); _ = try held.beginAttempt(writerID: "writer-A"); held.release()
        try old.write(to: interrupted.jobURL)
        try rejects("event newer than current cannot start") { _ = try interrupted.load() }
        print("PASS prepared job seal, offline validation, durable transitions, locks, corruption and interrupted publication")
        print("\(assertions) assertions, 0 failures")
    }
}
