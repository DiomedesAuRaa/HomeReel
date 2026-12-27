import Foundation
import SwiftUI
import AppKit
import Observation
import UniformTypeIdentifiers
import DiscCore
import BacklogCore

/// The prepared job is separate from the editable project and its recovery state.
/// Loading and checking never issue a physical write; only startConfirmedJob does.
@Observable @MainActor final class PreparedJobController {
    var job: PreparedDiscJob?
    var jobURL: URL?
    var writers = [OpticalWriter]()
    var selectedWriterID: String?
    var preflight: BurnPreflight?
    var checking = false
    var helperRunning = false
    var isoValidated = false
    var message = "Open a prepared disc job to review its sealed image and check a blank disc."
    var errorMessage: String?
    var helperLogURL: URL?
    var cleanupAudit: ISOImageCleanup.Audit?
    @ObservationIgnored private var validationToken = UUID()
    @ObservationIgnored private var process: Process?
    @ObservationIgnored private var processLog: FileHandle?
    @ObservationIgnored private var monitor: Task<Void, Never>?

    var hasActiveOperation: Bool { checking || helperRunning }
    var canStart: Bool {
        guard !hasActiveOperation, isoValidated, job?.status == .ready,
              let selectedWriterID, preflight?.writer.id == selectedWriterID,
              preflight?.ready == true else { return false }
        return true
    }
    var statusText: String {
        guard let job else { return "No prepared job loaded" }
        switch job.status {
        case .ready: return isoValidated ? "Sealed image checked" : "Sealed image needs checking"
        case .launchIntent: return "Write launch recorded"
        case .writing: return "Writing disc — keep the writer connected"
        case .verifying: return "macOS write verified — checking recorded files"
        case .completeAwaitingEject: return "Content verified — waiting for eject"
        case .complete: return "Disc completed and verified"
        case .uncertainWrite:
            return job.attempts.last?.toolVerifiedAt != nil
                ? "macOS write verified — extra checks incomplete; do not reburn this disc"
                : "Disc may already be recorded — review required; automatic retry is blocked"
        }
    }

    func chooseJob() {
        guard !hasActiveOperation else { return }
        let panel = NSOpenPanel()
        panel.title = "Open Prepared Disc Job"
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        load(url)
    }

    func load(_ url: URL) {
        guard !hasActiveOperation else { return }
        do {
            let loaded = try PreparedJobStore(jobURL: url).load()
            jobURL = url.standardizedFileURL; job = loaded
            cleanupAudit = loaded.status == .complete && loaded.attempts.last?.verification != nil
                ? ISOImageCleanup.validRemovalAudit(for: URL(fileURLWithPath: loaded.isoPath), expectedSHA256: loaded.isoSHA256) : nil
            validationToken = UUID(); isoValidated = false; preflight = nil
            errorMessage = nil
            message = loaded.status == .ready
                ? "Job loaded. Check the sealed image, selected writer and blank 50 GB disc before starting."
                : "This job already has a recorded write state. Refresh its status; it cannot be started again from this screen."
        } catch {
            errorMessage = "Could not open the prepared job: \(error.localizedDescription)"
        }
    }

    func selectWriter(_ id: String?) {
        guard !hasActiveOperation else { return }
        selectedWriterID = id
        preflight = nil
    }

    func refresh() {
        guard !hasActiveOperation, let url = jobURL else { return }
        checking = true; preflight = nil; isoValidated = false; errorMessage = nil
        let token = UUID(); validationToken = token
        message = "Checking the sealed image and available writer…"
        Task {
            defer { if validationToken == token { checking = false } }
            do {
                let stored = try PreparedJobStore(jobURL: url).load()
                if stored.status == .complete, stored.attempts.last?.verification != nil,
                   let audit = ISOImageCleanup.validRemovalAudit(for: URL(fileURLWithPath: stored.isoPath), expectedSHA256: stored.isoSHA256) {
                    let found = try await BurnService.discoverWriters()
                    guard validationToken == token, jobURL == url else { return }
                    job = stored; cleanupAudit = audit; writers = found
                    isoValidated = false; message = "Image removed after verified burn on \(audit.recordedAt.formatted(date: .abbreviated, time: .shortened)). The sealed job and verification receipt remain available."
                    return
                }
                let verified = try await Task.detached(priority: .utility) {
                    try PreparedJobStore(jobURL: url).verifyISO()
                }.value
                let found = try await BurnService.discoverWriters()
                guard validationToken == token, jobURL == url else { return }
                job = verified; isoValidated = true; writers = found
                if selectedWriterID == nil || !found.contains(where: { $0.id == selectedWriterID }) {
                    selectedWriterID = found.count == 1 ? found.first?.id : nil
                }
                guard verified.status == .ready else {
                    message = statusText; return
                }
                guard let writerID = selectedWriterID else {
                    message = found.isEmpty
                        ? "Image checked. Connect a Blu-ray writer, insert a blank 50 GB disc, then check again."
                        : "Image checked. Select a writer, then check it and the blank disc."
                    return
                }
                let result = try await VerifiedDiscWriter.preflight(iso: URL(fileURLWithPath: verified.isoPath), writerID: writerID)
                guard validationToken == token, jobURL == url, selectedWriterID == writerID,
                      job?.sealSHA256 == verified.sealSHA256 else { return }
                if let issue = OpticalWriterLease.readinessIssue() {
                    preflight = BurnPreflight(writer: result.writer, isoBytes: result.isoBytes, ready: false, message: issue)
                    message = issue
                } else { preflight = result; message = result.message }
            } catch {
                guard validationToken == token else { return }
                message = "The job is not ready to write."
                errorMessage = error.localizedDescription
            }
        }
    }

    func startConfirmedJob() {
        guard canStart, let url = jobURL, let reviewed = job, let writerID = selectedWriterID,
              let writer = writers.first(where: { $0.id == writerID }) else { return }
        let alert = NSAlert()
        alert.messageText = "Write \(reviewed.name) to this disc?"
        alert.informativeText = "Writer: \(writer.name)\nMedia: blank 50 GB Blu-ray\nMovies: \(reviewed.projectSnapshot.titles.count)\nImage: \(ByteCountFormatter.string(fromByteCount: reviewed.isoBytes, countStyle: .decimal))\nSHA-256: \(reviewed.isoSHA256)\n\nThis writes the loaded prepared job, then verifies its recorded files before ejecting. Writing cannot be cancelled once it starts."
        alert.addButton(withTitle: "Write & Verify Disc")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        // Repeat identity/media checks after the user-facing confirmation. The
        // helper repeats them under its own durable attempt and writer lease.
        checking = true; preflight = nil; errorMessage = nil
        let token = UUID(); validationToken = token
        message = "Rechecking the selected image and blank disc…"
        Task {
            defer { if validationToken == token { checking = false } }
            do {
                let current = try await Task.detached(priority: .utility) {
                    try PreparedJobStore(jobURL: url).verifyISO()
                }.value
                guard current.status == .ready, current.sealSHA256 == reviewed.sealSHA256,
                      current.isoSHA256 == reviewed.isoSHA256 else {
                    throw StudioError.invalidProject("This prepared job changed. Reload and review it before writing.")
                }
                let result = try await VerifiedDiscWriter.preflight(iso: URL(fileURLWithPath: current.isoPath), writerID: writerID)
                guard result.ready else { throw StudioError.invalidProject(result.message) }
                guard validationToken == token, jobURL == url, selectedWriterID == writerID else { return }
                try launchHelper(jobURL: url, writerID: writerID, deleteISO: UserDefaults.standard.bool(forKey: "deleteISOAfterVerifiedBurn"))
            } catch {
                errorMessage = "Disc writing was not started: \(error.localizedDescription)"
                message = "Check the job and disc again before starting."
            }
        }
    }

    private func launchHelper(jobURL: URL, writerID: String, deleteISO: Bool) throws {
        guard process == nil, !helperRunning else {
            throw StudioError.invalidProject("A prepared-disc operation is already running.")
        }
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/DiscWriteHelper")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else {
            throw StudioError.missingTool("The installed app is missing its disc-writing helper. Reinstall HomeReel before writing.")
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("HomeReel/PreparedJobs/LaunchLogs", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let log = base.appendingPathComponent("launch-\(UUID().uuidString).log")
        guard FileManager.default.createFile(atPath: log.path, contents: nil) else {
            throw StudioError.processFailed("Could not create the disc helper diagnostic log.")
        }
        let output = try FileHandle(forWritingTo: log)
        let child = Process()
        child.executableURL = helper
        guard let seal = job?.sealSHA256 else { throw StudioError.invalidProject("Reload the prepared job before writing.") }
        child.arguments = ["--job", jobURL.path, "--writer", writerID, "--expected-seal", seal]
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = output; child.standardError = output
        do { try child.run() }
        catch { try? output.close(); throw error }
        process = child; processLog = output; helperLogURL = log
        helperRunning = true; isoValidated = false
        message = "Disc helper is running. Keep the writer connected; the recorded disc will be checked before ejecting."
        // Holding Process is for observation only. No cancellation/termination is
        // sent on view dismissal, Task cancellation or application termination.
        monitor = Task { [weak self] in
            while child.isRunning {
                try? await Task.sleep(for: .seconds(1))
                guard let self else { return }
                self.reloadRunningStatus(from: jobURL)
            }
            child.waitUntilExit()
            guard let self else { return }
            try? self.processLog?.close(); self.processLog = nil
            self.process = nil; self.helperRunning = false; self.monitor = nil
            do {
                self.job = try PreparedJobStore(jobURL: jobURL).load()
                if self.job?.status == .complete {
                    self.message = "Disc completed. Its recorded contents were verified and a completion receipt was saved."
                    self.errorMessage = nil
                    if deleteISO, let completed = self.job, completed.attempts.last?.verification != nil {
                        self.checking = true
                        defer { self.checking = false }
                        do {
                            let image = URL(fileURLWithPath: completed.isoPath)
                            let hash = completed.isoSHA256
                            let audit = try await Task.detached(priority: .utility) {
                                try ISOImageCleanup.removeVerifiedImage(at: image, expectedSHA256: hash)
                            }.value
                            self.cleanupAudit = audit
                            self.message += " ISO removed; cleanup audit saved."
                        } catch {
                            let retained = FileManager.default.fileExists(atPath: completed.isoPath)
                            self.message += retained
                                ? " ISO retained; cleanup failed: \(error.localizedDescription)"
                                : " ISO was removed, but cleanup audit finalization failed: \(error.localizedDescription)"
                        }
                    }
                } else {
                    self.message = self.statusText
                    self.errorMessage = "The job did not record a completed write. Review the attempt diagnostics before using another blank disc."
                }
            } catch {
                self.message = "The helper stopped; completion could not be confirmed."
                self.errorMessage = "Do not retry this job until its saved attempt has been checked. \(error.localizedDescription)"
            }
        }
    }

    private func reloadRunningStatus(from url: URL) {
        guard jobURL == url else { return }
        if let current = try? PreparedJobStore(jobURL: url).load() {
            job = current; message = statusText
        }
    }
}

struct PreparedJobView: View {
    let controller: PreparedJobController
    let dismiss: () -> Void
    @AppStorage("deleteISOAfterVerifiedBurn") private var deleteISOAfterVerifiedBurn = false
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("Prepared disc", systemImage: "opticaldisc").font(.title.bold())
                Spacer()
                Button("Done", action: dismiss).disabled(controller.hasActiveOperation)
            }
            Text("Review a finished disc image, then insert a blank 50 GB Blu-ray. Opening a job or inserting a disc never starts writing.")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Button("Open Prepared Job…", systemImage: "folder") { controller.chooseJob() }
                    .disabled(controller.hasActiveOperation)
                if let url = controller.jobURL {
                    Text(url.lastPathComponent).font(.caption).foregroundStyle(.secondary)
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }.font(.caption)
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let job = controller.job {
                        Text(job.name).font(.title2.bold())
                        Label(controller.statusText, systemImage: job.status == .complete ? "checkmark.seal.fill" : "opticaldisc")
                            .foregroundStyle(job.status == .complete ? Color.green : Color.primary)
                        Text("50 GB Blu-ray · \(job.projectSnapshot.profile.displayName) · \(ByteCountFormatter.string(fromByteCount: job.isoBytes, countStyle: .decimal))")
                            .font(.callout).foregroundStyle(.secondary)
                        GroupBox("Movie order") {
                            VStack(alignment: .leading, spacing: 5) {
                                ForEach(Array(job.projectSnapshot.titles.enumerated()), id: \.element.id) { index, title in
                                    Text("\(index + 1). \(title.name)")
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }
                        GroupBox("Menus and music") {
                            VStack(alignment: .leading, spacing: 7) {
                                Text(job.projectSnapshot.menuAppearance?.layout.displayName ?? "Classic list")
                                ForEach(Array(job.artworkAudit.enumerated()), id: \.offset) { _, item in
                                    Text(item.detail).font(.caption)
                                }
                                if let music = job.musicAudit {
                                    Text("Music: \(URL(fileURLWithPath: music.sourcePath).lastPathComponent)")
                                    Text(music.detail).font(.caption).foregroundStyle(.secondary)
                                } else { Text("Silent menus").font(.caption).foregroundStyle(.secondary) }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }
                        Text("Image SHA-256: \(job.isoSHA256)").font(.caption.monospaced()).textSelection(.enabled)
                        if let audit = controller.cleanupAudit {
                            Label("ISO removed after verified burn · \(audit.recordedAt.formatted(date: .abbreviated, time: .shortened))", systemImage: "checkmark.seal")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Text("Readback manifest: \(job.expectedFiles.count) recorded files")
                            .font(.caption).foregroundStyle(.secondary)
                        if let attempt = job.attempts.last, let url = controller.jobURL {
                            let evidence = url.deletingLastPathComponent().appendingPathComponent("attempts/\(attempt.id.uuidString)", isDirectory: true)
                            Button("Show Write Evidence") { NSWorkspace.shared.activateFileViewerSelecting([evidence]) }
                                .font(.caption)
                        }
                        if !controller.writers.isEmpty {
                            Picker("Blu-ray writer", selection: Binding(get: { controller.selectedWriterID ?? "" }, set: { controller.selectWriter($0.isEmpty ? nil : $0) })) {
                                Text("Select a writer").tag("")
                                ForEach(controller.writers) { writer in Text(writer.name).tag(writer.id) }
                            }.disabled(controller.hasActiveOperation)
                        }
                        if let check = controller.preflight {
                            Label(check.message, systemImage: check.ready ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .font(.callout).foregroundStyle(check.ready ? Color.green : Color.orange)
                        }
                        Toggle("Delete ISO after a successful verified burn", isOn: $deleteISOAfterVerifiedBurn)
                            .font(.callout)
                        HStack {
                            Button("Check Image, Writer & Disc", systemImage: "checkmark.shield") { controller.refresh() }
                                .disabled(controller.hasActiveOperation)
                            Button("Start Prepared Disc…", systemImage: "opticaldisc") { controller.startConfirmedJob() }
                                .buttonStyle(.borderedProminent).disabled(!controller.canStart)
                        }
                        if controller.hasActiveOperation { ProgressView().controlSize(.small) }
                        Text(controller.message).font(.callout).textSelection(.enabled)
                        if let error = controller.errorMessage {
                            Label(error, systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(.orange).textSelection(.enabled)
                        }
                        if let log = controller.helperLogURL {
                            Button("Open Helper Log") { NSWorkspace.shared.open(log) }
                        }
                    } else {
                        ContentUnavailableView("No prepared job open", systemImage: "opticaldisc", description: Text("Choose a prepared-job JSON file. Its sealed movie list, menu assets and image are reviewed separately from the editable project."))
                        if let error = controller.errorMessage { Text(error).foregroundStyle(.orange).textSelection(.enabled) }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }.padding(24).frame(minWidth: 720, idealWidth: 820, minHeight: 580, idealHeight: 700)
            .interactiveDismissDisabled(controller.hasActiveOperation)
    }
}
