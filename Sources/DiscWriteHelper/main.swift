import Foundation
import DiscCore
import BacklogCore

@main struct DiscWriteHelper {
    static func main() async {
        do { try await execute() }
        catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
    static func execute() async throws {
        var jobPath: String?, writerID: String?, expectedSeal: String?, checkOnly = false
        let args = Array(CommandLine.arguments.dropFirst())
        var index = 0
        while index < args.count {
            switch args[index] {
            case "--job":
                index += 1; guard index < args.count else { throw arguments() }; jobPath = args[index]
            case "--writer":
                index += 1; guard index < args.count else { throw arguments() }; writerID = args[index]
            case "--expected-seal":
                index += 1; guard index < args.count else { throw arguments() }; expectedSeal = args[index]
            case "--check": checkOnly = true
            default: throw arguments()
            }
            index += 1
        }
        guard let jobPath, let writerID, let expectedSeal, !writerID.isEmpty else { throw arguments() }
        let jobURL = URL(fileURLWithPath: jobPath).standardizedFileURL
        let store = PreparedJobStore(jobURL: jobURL)
        let lease = try store.acquireLease()
        let job = try lease.load()
        guard job.sealSHA256 == expectedSeal else { throw StudioError.invalidProject("The prepared job changed after it was reviewed. Reload and review before writing.") }
        guard job.status == .ready else {
            throw StudioError.invalidProject("This prepared job is \(job.status.rawValue), so a new physical write cannot start. Reconcile its prior attempt first.")
        }
        let isoURL = URL(fileURLWithPath: job.isoPath)
        let actual = try SourceFingerprint.capture(isoURL)
        guard actual.size == job.isoBytes, actual.sha256 == job.isoSHA256 else {
            throw StudioError.invalidProject("The ISO does not match this sealed job.")
        }
        let preflight = try await VerifiedDiscWriter.preflight(iso: isoURL, writerID: writerID)
        guard preflight.ready else { throw StudioError.invalidProject(preflight.message) }
        if let issue = OpticalWriterLease.readinessIssue() { throw StudioError.invalidProject(issue) }
        if checkOnly { print("Ready: \(job.name). ISO identity, selected writer and blank 50 GB media passed. No write requested."); return }
        let attemptID = UUID()
        let directory = jobURL.deletingLastPathComponent().appendingPathComponent("attempts", isDirectory: true)
            .appendingPathComponent(attemptID.uuidString, isDirectory: true)
        let request = VerifiedWriteRequest(isoURL: isoURL, isoSHA256: job.isoSHA256, isoBytes: job.isoBytes,
            writerID: writerID, expectedFiles: job.expectedFiles.map {
                VerifiedFileEntry(path: $0.relativePath, size: $0.size, sha256: $0.sha256)
            }, attemptDirectory: directory, attemptID: attemptID)
        do {
            let result = try await VerifiedDiscWriter.run(request: request, progress: {
                print($0.message); fflush(stdout)
            }, stage: { stage in
                switch stage {
                case .launchIntent:
                    _ = try lease.beginAttempt(writerID: writerID, attemptID: attemptID, expectedSealSHA256: expectedSeal, expectedJobID: job.id)
                case .writing(let pid):
                    _ = try lease.advance(attemptID: attemptID, to: .writing, note: "hdiutil PID \(pid); log \(directory.appendingPathComponent("burn.log").path)")
                case .verifying:
                    _ = try lease.advance(attemptID: attemptID, to: .verifying, note: "Tool verification passed; independently reading the selected optical disc.")
                case .contentVerified(let readback):
                    let verification = DiscVerification(writerID: writerID, mountedDevice: readback.mountedDevice,
                        verifiedFiles: readback.filesVerified, expectedTreeSHA256: readback.expectedTreeSHA256,
                        observedTreeSHA256: readback.observedTreeSHA256)
                    _ = try lease.advance(attemptID: attemptID, to: .contentVerified,
                        note: "Physical receipt: \(directory.appendingPathComponent("physical-receipt.json").path)", verification: verification)
                case .ejected:
                    _ = try lease.advance(attemptID: attemptID, to: .ejectDone, note: "Connected selected writer reported no medium after eject.")
                }
            })
            print("Complete: \(job.name). \(result.readback.filesVerified) files matched; physical receipt and completed job state are saved.")
        } catch {
            // If content was verified, preserve that completion evidence and
            // await eject reconciliation rather than demoting to unknown data.
            if let current = try? lease.load(), current.attempts.last?.id == attemptID,
               [.launchIntent, .writing, .verifying].contains(current.status) {
                _ = try? lease.advance(attemptID: attemptID, to: .uncertainWrite, note: error.localizedDescription)
            }
            throw error
        }
    }
    static func arguments() -> StudioError {
        .invalidProject("Usage: DiscWriteHelper --job PREPARED_JOB.json --writer IOREGISTRY_ID --expected-seal SHA256 [--check]. --check never writes a disc.")
    }
}
