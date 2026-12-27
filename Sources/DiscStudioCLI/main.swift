import Foundation
import DiscCore
import BacklogCore

private struct PreparationAudit: Decodable {
    let artwork: [AssetAudit]
    let music: AssetAudit?
}

@main struct DiscStudioCLI {
    static func main() async {
        do {
            try await execute(Array(CommandLine.arguments.dropFirst()))
        } catch is CancellationError {
            FileHandle.standardError.write(Data("Export cancelled.\n".utf8))
            exit(130)
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    static func execute(_ arguments: [String]) async throws {
        guard let command = arguments.first else { usage(); return }
        let args = Array(arguments.dropFirst())
        switch command {
        case "refresh-disc-design":
            guard args.count == 4 else { throw CLIError.arguments }
            var project = try ProjectStore.load(from: URL(fileURLWithPath: args[0]))
            let output = URL(fileURLWithPath: args[3]).standardizedFileURL
            guard !FileManager.default.fileExists(atPath: output.path) else {
                throw StudioError.invalidProject("Choose a new project path; the existing project will be preserved.")
            }
            let assetDirectory = URL(fileURLWithPath: args[2]).standardizedFileURL
            guard !FileManager.default.fileExists(atPath: assetDirectory.path) else {
                throw StudioError.invalidProject("Choose a new asset directory; existing menu assets will be preserved.")
            }
            for index in project.titles.indices where project.titles[index].slideshow == nil {
                let title = project.titles[index]
                project.titles[index].chapters = AutomaticChapters.generate(titleID: title.id,
                    duration: title.duration, frameRate: project.profile.frameRate)
            }
            let seed = project.id.uuidString.utf8.reduce(UInt64(1469598103934665603)) { ($0 ^ UInt64($1)) &* 1099511628211 }
            project = try await MenuPageAssetsPreparer.prepare(project: project, seed: seed,
                directory: assetDirectory,
                musicDirectory: URL(fileURLWithPath: args[1]).standardizedFileURL)
            try ProjectStore.save(project, to: output)
            print("Prepared percentage chapters and page assets: \(output.path)")
        case "job-status":
            guard args.count == 1 else { throw CLIError.arguments }
            let store = PreparedJobStore(jobURL: URL(fileURLWithPath: args[0]))
            let stored = try store.load()
            let removed = stored.status == .complete && stored.attempts.last?.verification != nil &&
                ISOImageCleanup.validRemovalAudit(for: URL(fileURLWithPath: stored.isoPath), expectedSHA256: stored.isoSHA256) != nil
            let job = removed ? stored : try store.verifyISO()
            print("\(job.name): \(job.status.rawValue) · \(job.isoBytes) bytes · 50 GB media required")
            print("Seal: \(job.sealSHA256)\nISO: \(job.isoSHA256)")
            if removed { print("ISO removed after verified burn; cleanup audit and write records retained.") }
        case "cleanup-job":
            guard args.count == 1 else { throw CLIError.arguments }
            let job = try PreparedJobStore(jobURL: URL(fileURLWithPath: args[0])).load()
            guard job.status == .complete, let proof = job.attempts.last?.verification,
                  proof.verifiedFiles == job.expectedFiles.count,
                  proof.expectedTreeSHA256 == proof.observedTreeSHA256 else {
                throw StudioError.invalidProject("Cleanup requires a completed job with full recorded-file verification.")
            }
            try ISOImageCleanup.removeVerifiedImage(at: URL(fileURLWithPath: job.isoPath), expectedSHA256: job.isoSHA256)
            print("Removed verified ISO for \(job.name). Job, verification evidence and cleanup audit retained.")
        case "seal-job":
            guard args.count == 5 else { throw CLIError.arguments }
            let projectURL = URL(fileURLWithPath: args[0]).standardizedFileURL
            let project = try ProjectStore.load(from: projectURL)
            let isoURL = URL(fileURLWithPath: args[1]).standardizedFileURL
            let fingerprint = try SourceFingerprint.capture(isoURL)
            let files = try JSONDecoder().decode([RecordedFile].self, from: Data(contentsOf: URL(fileURLWithPath: args[2])))
            let audit = try JSONDecoder().decode(PreparationAudit.self, from: Data(contentsOf: URL(fileURLWithPath: args[3])))
            let sources = try project.titles.map { try SourceFingerprint.capture(URL(fileURLWithPath: $0.sourcePath)) }
            let job = try PreparedDiscJob(name: project.name, projectPath: projectURL.path, projectSnapshot: project,
                isoPath: isoURL.path, isoSHA256: fingerprint.sha256, isoBytes: fingerprint.size, expectedFiles: files,
                sourceFingerprints: sources, artworkAudit: audit.artwork, musicAudit: audit.music)
            let store = PreparedJobStore(jobURL: URL(fileURLWithPath: args[4]).standardizedFileURL)
            try store.create(job)
            _ = try store.verifyISO()
            print("Prepared: \(store.jobURL.path)\nSeal: \(job.sealSHA256)\nNo physical write requested.")
        case "probe":
            guard args.count == 1 else { usage(); throw CLIError.arguments }
            let metadata = try await MediaProbe.inspect(URL(fileURLWithPath: args[0]))
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            print(String(data: try encoder.encode(metadata), encoding: .utf8)!)
        case "burner-status":
            let status = await BurnService.status()
            print(status.canAttemptBurn ? "Optical writer detected" : "No writer ready")
            print(status.message)
        case "motion-preview":
            guard args.count == 2 else { throw CLIError.arguments }
            let project = try ProjectStore.load(from: URL(fileURLWithPath: args[0]))
            guard let page = MenuGraph.make(project: project).pages.first else {
                throw StudioError.invalidProject("Add a title before previewing a motion menu.")
            }
            let output = URL(fileURLWithPath: args[1]).standardizedFileURL
            guard output.pathExtension.lowercased() == "mp4", !FileManager.default.fileExists(atPath: output.path) else {
                throw StudioError.invalidProject("Choose a new .mp4 path for the motion preview.")
            }
            _ = try await MenuMotionRenderer.renderPreview(page: page, project: project, destination: output)
            print("Rendered: \(output.path)")
        case "slideshow-preview":
            guard args.count == 3, let index = Int(args[1]), index > 0 else { throw CLIError.arguments }
            let project = try ProjectStore.load(from: URL(fileURLWithPath: args[0]))
            guard project.titles.indices.contains(index - 1), let spec = project.titles[index - 1].slideshow else {
                throw StudioError.invalidProject("Choose a slideshow title number from this project.")
            }
            let output = URL(fileURLWithPath: args[2]).standardizedFileURL
            guard output.pathExtension.lowercased() == "mp4", !FileManager.default.fileExists(atPath: output.path) else {
                throw StudioError.invalidProject("Choose a new .mp4 path for the slideshow preview.")
            }
            _ = try await SlideshowRenderer.render(spec: spec, profile: project.profile, destination: output) { print($0) }
            print("Rendered: \(output.path)")
        case "writers":
            let writers = try await BurnService.discoverWriters()
            let rows: [[String: Any]] = writers.map { writer in
                var row: [String: Any] = ["id": writer.id, "name": writer.name,
                    "supportsBDR": writer.supportsBDR, "supportsBDRE": writer.supportsBDRE]
                if let media = writer.media {
                    var values: [String: Any] = ["kind": media.kind.rawValue, "state": media.state.rawValue]
                    if let free = media.freeBytes { values["freeBytes"] = free }
                    if let capacity = media.capacityBytes { values["capacityBytes"] = capacity }
                    row["media"] = values
                }
                return row
            }
            let data = try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys])
            print(String(decoding: data, as: UTF8.self))
        case "create":
            guard args.count >= 2 else { usage(); throw CLIError.arguments }
            let destination = URL(fileURLWithPath: args[0]).standardizedFileURL
            guard !FileManager.default.fileExists(atPath: destination.path) else {
                throw StudioError.invalidProject("A file already exists at \(destination.path). Choose a new project path.")
            }
            var project = StudioProject(name: destination.deletingPathExtension().lastPathComponent)
            for path in args.dropFirst() {
                let url = URL(fileURLWithPath: path).standardizedFileURL
                let metadata = try await MediaProbe.inspect(url)
                project.titles.append(VideoTitle(sourcePath: url.path,
                    name: url.deletingPathExtension().lastPathComponent, metadata: metadata,
                    chapters: [Chapter(name: "Beginning", time: 0)]))
            }
            if let fps = project.titles.first?.metadata.frameRate {
                if abs(fps - 50) < 0.1 || abs(fps - 25) < 0.1 {
                    project.profile = .hd720p50
                } else if fps > 29 {
                    project.profile = .hd720p5994
                } else if abs(fps - 24) < 0.001 {
                    project.profile = .hd1080p24
                }
            }
            for index in project.titles.indices {
                let title = project.titles[index]
                project.titles[index].chapters = AutomaticChapters.generate(titleID: title.id,
                    duration: title.duration, frameRate: project.profile.frameRate)
            }
            try ProjectStore.save(project, to: destination)
            print("Created \(destination.path)")
        case "plan", "validate":
            guard args.count == 1 else { usage(); throw CLIError.arguments }
            let project = try ProjectStore.load(from: URL(fileURLWithPath: args[0]))
            let plan = try BuildPlanner.plan(project: project)
            print("\(project.name): \(project.titles.count) videos, \(timecode(plan.totalDuration))")
            print("Output: \(plan.profile.displayName)")
            print("Estimated data: \(ByteCountFormatter.string(fromByteCount: plan.estimatedBytes, countStyle: .decimal))")
            print("Video bitrate: \(plan.videoBitrate / 1_000_000) Mbps")
            for warning in plan.warnings { print("Note: \(warning)") }
            print("Project structure is valid. Physical-player compatibility is unverified.")
        case "menu":
            guard args.count == 1 else { usage(); throw CLIError.arguments }
            let project = try ProjectStore.load(from: URL(fileURLWithPath: args[0]))
            _ = try BuildPlanner.plan(project: project)
            let graph = MenuGraph.make(project: project)
            for page in graph.pages {
                print("[\(page.id)] \(page.title)")
                for button in page.buttons {
                    let target: String
                    switch button.action {
                    case .playAll: target = "play all"
                    case .playTitle(let id, let seconds): target = "title \(id) at \(seconds)s"
                    case .showPage(let id): target = "page \(id)"
                    }
                    print("  \(button.label) → \(target)")
                }
            }
        case "export", "cancel-export":
            guard args.count == 2 else { usage(); throw CLIError.arguments }
            let project = try ProjectStore.load(from: URL(fileURLWithPath: args[0]))
            let export = Task { try await AuthoringEngine.export(project: project,
                destination: URL(fileURLWithPath: args[1])) { message in print(message) } }
            if command == "cancel-export" {
                try await Task.sleep(nanoseconds: 800_000_000)
                export.cancel()
                do { _ = try await export.value; throw StudioError.processFailed("Export finished before cancellation could be tested.") }
                catch is CancellationError { print("Cancellation acknowledged."); return }
            }
            let output = try await export.value
            print("Exported: \(output.path)")
            print("Inspect the authored disc independently before burning. Standalone-player compatibility remains unverified.")
        case "help", "--help", "-h":
            usage()
        default:
            usage()
            throw CLIError.arguments
        }
    }

    static func usage() {
        print("""
        HomeReel — local authoring tools
        discstudio probe VIDEO
        discstudio burner-status
        discstudio writers
        discstudio refresh-disc-design INPUT.homedisc MUSIC_DIRECTORY NEW_ASSET_DIRECTORY NEW_PROJECT.homedisc
        discstudio seal-job PROJECT.homedisc ISO FILE_MANIFEST.json ASSET_AUDIT.json NEW_JOB.json
        discstudio job-status JOB.json
        discstudio cleanup-job COMPLETED_JOB.json
        discstudio slideshow-preview PROJECT.homedisc TITLE_NUMBER NEW_PREVIEW.mp4
        discstudio motion-preview PROJECT.homedisc NEW_PREVIEW.mp4
        discstudio create PROJECT.homedisc VIDEO [VIDEO ...]
        discstudio plan PROJECT.homedisc
        discstudio validate PROJECT.homedisc
        discstudio menu PROJECT.homedisc
        discstudio export PROJECT.homedisc DESTINATION_DIRECTORY
        """)
    }

    enum CLIError: LocalizedError {
        case arguments
        var errorDescription: String? { "Invalid command arguments. See usage above." }
    }
}
