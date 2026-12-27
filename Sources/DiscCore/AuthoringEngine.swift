import Foundation

public enum AuthoringEngine {
    public static func export(project: StudioProject, destination: URL,
        progress: @escaping @Sendable (String) -> Void) async throws -> URL {
        try await exportReceipt(project: project, destination: destination, progress: progress).isoURL
    }
    public static func exportReceipt(project: StudioProject, destination: URL,
        progress: @escaping @Sendable (String) -> Void) async throws -> ExportReceipt {
        try ProjectStructure.validate(project)
        progress("Checking source identity…")
        let currentPages = MenuGraph.make(project: project).pages
        if currentPages.contains(where: { MenuPageAssetsResolver.backgroundSource(pageID: $0.id, project: project) == nil }),
           let path = project.menuAppearance?.backgroundImagePath,
           !FileManager.default.isReadableFile(atPath: path) {
            throw StudioError.invalidProject("The menu background is missing. Relink it before exporting.")
        }
        if currentPages.contains(where: { MenuPageAssetsResolver.effectiveProject(pageID: $0.id, project: project).menuAppearance?.motionVideoPath != nil }),
           let appearance = project.menuAppearance, let motion = try MenuMotionRenderer.settings(appearance) {
            let url = URL(fileURLWithPath: motion.path).standardizedFileURL
            guard FileManager.default.isReadableFile(atPath: url.path) else {
                throw StudioError.invalidProject("The motion menu video is missing. Relink it before exporting.")
            }
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard let bytes = (attributes[.size] as? NSNumber)?.int64Value, bytes <= 2_000_000_000 else {
                throw StudioError.invalidProject("The motion menu video must be smaller than 2 GB.")
            }
            guard let ffprobe = ToolLocator.find("ffprobe") else { throw StudioError.missingTool("ffprobe is required to check the motion menu video.") }
            let info = try await MenuMotionRenderer.inspect(url, ffprobe: ffprobe)
            try MenuMotionRenderer.validateVideoContract(info)
            guard motion.start + motion.duration <= info.duration + 0.001 else {
                throw StudioError.invalidProject("The motion menu clip does not extend through the selected start and duration.")
            }
        }
        var musicDurations = [String: Double](), durationCache = [String: Double]()
        for page in currentPages {
            let asset = project.menuPageAssets?.pages[page.id]?.music
            let legacy = asset?.generated == true && asset?.durationSeconds == 30 && asset?.gainPolicy == "volume=0.5; fade-in/out=0.5s"
            guard let path = legacy ? asset?.sourcePath : MenuPageAssetsResolver.musicPath(pageID: page.id, project: project) else { continue }
            let seconds: Double
            if let cached = durationCache[path] { seconds = cached }
            else { seconds = try await validateMenuMusic(path); durationCache[path] = seconds }
            musicDurations[page.id] = seconds
        }
        var expectedAssetHashes: [String: String] = [:]
        for page in currentPages {
            guard let assignment = project.menuPageAssets?.pages[page.id] else { continue }
            let thumbnails = MenuPageAssetsResolver.thumbnailURLs(pageID: page.id, project: project)
            let assets = [MenuPageAssetsResolver.backgroundSource(pageID: page.id, project: project), assignment.music].compactMap { $0 } + (assignment.thumbnails ?? [:]).compactMap { key, value in
                thumbnails["\(page.id)/\(key)"] == nil ? nil : value
            }
            for asset in assets {
                for (path, expected) in [(asset.sourcePath, asset.sourceSHA256), (asset.preparedPath ?? "", asset.preparedSHA256)] {
                    guard let expected else { continue }
                    let canonical = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
                    guard expectedAssetHashes[canonical].map({ $0 == expected }) ?? true else {
                        throw StudioError.invalidProject("Conflicting page asset identities. Prepare page assets again.")
                    }
                    expectedAssetHashes[canonical] = expected
                }
            }
        }
        let sources = sourceURLs(project)
        let before = try sources.map { try SourceFingerprint.capture($0) }
        let captured = Dictionary(grouping: before, by: \.path)
        for (path, expected) in expectedAssetHashes {
            guard let records = captured[path], records.allSatisfy({ $0.sha256 == expected }) else {
                throw StudioError.invalidProject("A prepared page asset or its source changed. Prepare page assets again.")
            }
        }
        let iso = try await generate(project: project, menuMusicDurations: musicDurations, destination: destination, progress: progress)
        do {
            let after = try sources.map { try SourceFingerprint.capture($0) }
            guard before == after else { throw StudioError.invalidProject("A source video changed during export. Export again from stable source files.") }
            let authored = try ProjectStore.load(from: iso.deletingLastPathComponent().appendingPathComponent("project.homedisc"))
            let receipt = ExportReceipt(isoURL: iso, isoSHA256: try SourceFingerprint.capture(iso).sha256,
                projectSnapshot: project, authoredProject: authored, sourceFingerprints: after)
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(receipt).write(to: iso.deletingLastPathComponent().appendingPathComponent("export-receipt.json"), options: .atomic)
            return receipt
        } catch {
            try? FileManager.default.moveItem(at: iso, to: iso.deletingLastPathComponent().appendingPathComponent("disc.unverified.iso"))
            throw error
        }
    }

    private static func sourceURLs(_ project: StudioProject) -> [URL] {
        let videos = project.titles.filter { $0.slideshow == nil }.map { URL(fileURLWithPath: $0.sourcePath) }
        let photos = project.titles.flatMap { $0.slideshow?.photos.map { URL(fileURLWithPath: $0.sourcePath) } ?? [] }
        let music = project.titles.compactMap { $0.slideshow?.soundtrackPath }.map { URL(fileURLWithPath: $0) }
        let pages = MenuGraph.make(project: project).pages
        let menuMusic = pages.contains { project.menuPageAssets?.pages[$0.id]?.music == nil } ? project.menuAppearance?.musicPath.map { URL(fileURLWithPath: $0) } : nil
        let background = pages.contains { MenuPageAssetsResolver.backgroundSource(pageID: $0.id, project: project) == nil } ? project.menuAppearance?.backgroundImagePath.map { URL(fileURLWithPath: $0) } : nil
        let motion = pages.contains { MenuPageAssetsResolver.effectiveProject(pageID: $0.id, project: project).menuAppearance?.motionVideoPath != nil } ? project.menuAppearance?.motionVideoPath.map { URL(fileURLWithPath: $0) } : nil
        return videos + photos + music + (menuMusic.map { [$0] } ?? []) + (background.map { [$0] } ?? []) + (motion.map { [$0] } ?? []) + MenuPageAssetsResolver.sourceURLs(project: project)
    }

    private static func validateMenuMusic(_ path: String) async throws -> Double {
        guard FileManager.default.isReadableFile(atPath: path) else {
            throw StudioError.invalidProject("The menu music is missing. Relink it before exporting.")
        }
        guard let ffprobe = ToolLocator.find("ffprobe") else { throw StudioError.missingTool("ffprobe is required to check menu music.") }
        let result = try await ProcessRunner.run(ffprobe, arguments: ["-v", "error", "-show_streams", "-show_format", "-of", "json", path])
        guard let data = result.stdout.data(using: .utf8),
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let streams = root["streams"] as? [[String: Any]],
              streams.contains(where: { ($0["codec_type"] as? String) == "audio" }),
              let format = root["format"] as? [String: Any],
              let duration = Double(format["duration"] as? String ?? ""), duration.isFinite, duration > 0 else {
            throw StudioError.unsupported("The selected menu music has no readable audio stream.")
        }
        guard duration <= 3601 else { throw StudioError.invalidProject("Choose a menu music track of one hour or less.") }
        guard let ffmpeg = ToolLocator.find("ffmpeg") else { throw StudioError.missingTool("FFmpeg is required to compile menu music.") }
        let encoders = try await ProcessRunner.run(ffmpeg, arguments: ["-hide_banner", "-encoders"])
        guard encoders.stdout.contains(" ac3 ") || encoders.stderr.contains(" ac3 ") else {
            throw StudioError.missingTool("This FFmpeg build does not include the AC-3 encoder required for menu music.")
        }
        return duration
    }
    private static func generate(project: StudioProject, menuMusicDurations: [String: Double], destination: URL,
        progress: @escaping @Sendable (String) -> Void) async throws -> URL {
        progress("Checking authoring setup…")
        let runtime = try await RuntimePreflight.check()
        progress("Preparing slideshow videos…")
        var project = project
        let originalProject = project
        var generated = [URL]()
        defer { generated.forEach { try? FileManager.default.removeItem(at: $0) } }
        var preparedSlideshowPhotos = [UUID: [URL]]()
        for index in project.titles.indices {
            guard let spec = project.titles[index].slideshow else { continue }
            try SlideshowRenderer.validate(spec)
            var prepared = [URL]()
            for (photoIndex, photo) in spec.photos.enumerated() {
                try Task.checkCancellation()
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("homereel-photo-\(UUID().uuidString).png")
                progress("Preparing slideshow photo \(photoIndex + 1)/\(spec.photos.count): \(photo.name)")
                _ = try SlideshowRenderer.prepare(photo: photo, fit: spec.fit, profile: project.profile, destination: url)
                generated.append(url); prepared.append(url)
            }
            preparedSlideshowPhotos[project.titles[index].id] = prepared
            project.titles[index].sourcePath = prepared[0].path
            project.titles[index].metadata = MediaMetadata(duration: SlideshowRenderer.duration(of: spec),
                width: project.profile.width, height: project.profile.height, frameRate: project.profile.frameRate,
                codec: "h264", hasAudio: spec.soundtrackPath != nil)
            if project.titles[index].chapters.isEmpty {
                project.titles[index].chapters = SlideshowRenderer.generatedChapters(for: spec)
            }
        }
        progress("Rechecking source videos…")
        for index in project.titles.indices {
            if project.titles[index].slideshow == nil {
                project.titles[index].metadata = try await MediaProbe.inspect(URL(fileURLWithPath: project.titles[index].sourcePath))
            }
        }
        let plan = try BuildPlanner.plan(project: project, menuMusicDurations: menuMusicDurations)
        let ffmpeg = URL(fileURLWithPath: runtime.ffmpegPath)
        let python = URL(fileURLWithPath: runtime.pythonPath)
        let packages = URL(fileURLWithPath: runtime.packagePath)
        guard let script = Bundle.module.url(forResource: "authoring", withExtension: "py") else {
            throw StudioError.missingTool("Authoring resource is missing.")
        }
        let fm = FileManager.default
        var directory: ObjCBool = false
        guard fm.fileExists(atPath: destination.path, isDirectory: &directory), directory.boolValue else {
            throw StudioError.invalidProject("Choose an existing folder for the export.")
        }
        let attributes = try fm.attributesOfFileSystem(forPath: destination.path)
        let free = (attributes[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
        guard free > plan.estimatedBytes * 3 else { throw StudioError.invalidProject("Allow at least \(ByteCountFormatter.string(fromByteCount: plan.estimatedBytes * 3, countStyle: .decimal)) free for encoding and the disc image.") }
        let output = destination.appendingPathComponent("Home Video Disc-\(UUID().uuidString.prefix(8))")
        try fm.createDirectory(at: output, withIntermediateDirectories: false)
        let artwork = output.appendingPathComponent("artwork")
        try fm.createDirectory(at: artwork, withIntermediateDirectories: false)
        progress("Preparing menus…")
        var fullSongOverrides = [String: String]()
        var preparedSongs = [String: String]()
        // Earlier releases prepared only 30 seconds. Recover the whole track
        // into this export, preserving the editor's original assets and receipt identity.
        for pageID in MenuGraph.make(project: project).pages.map(\.id) {
            guard let music = project.menuPageAssets?.pages[pageID]?.music,
                  music.generated == true, music.durationSeconds == 30,
                  music.gainPolicy == "volume=0.5; fade-in/out=0.5s" else { continue }
            if let path = preparedSongs[music.sourcePath] {
                fullSongOverrides[pageID] = path
                continue
            }
            progress("Preparing full menu song…")
            let prepared = try await MenuPageAssetsPreparer.prepareMusic(
                source: URL(fileURLWithPath: music.sourcePath),
                destination: artwork.appendingPathComponent("full-song-\(UUID().uuidString).m4a"), ffmpeg: ffmpeg)
            fullSongOverrides[pageID] = prepared.resolvedPath
            preparedSongs[music.sourcePath] = prepared.resolvedPath
        }
        let graph = MenuGraph.make(project: project)
        let pages = Dictionary(uniqueKeysWithValues: graph.pages.enumerated().map { ($0.element.id, "page\($0.offset)") })
        let indexes = Dictionary(uniqueKeysWithValues: project.titles.enumerated().map { ($0.element.id, $0.offset + 1) })
        let times = Dictionary(uniqueKeysWithValues: project.titles.map { ($0.id, Array(Set([0.0] + $0.chapters.map(\.time))).sorted()) })
        var thumbnails = [String: URL]()
        if project.menuAppearance?.layout == .sceneGallery {
            let requests = graph.pages.flatMap { page in
                page.buttons.compactMap { button -> (MenuPage, MenuButton, VideoTitle, Double)? in
                    guard MenuPageAssetsResolver.thumbnailURLs(pageID: page.id, project: project)[MenuRenderer.thumbnailKey(page: page, button: button)] == nil,
                          let (title, at) = thumbnailRequest(page: page, button: button, project: project) else { return nil }
                    return (page, button, title, at)
                }
            }
            let uniqueFrames = Set(requests.map { request in
                let fps = request.2.metadata.frameRate.isFinite && request.2.metadata.frameRate > 0
                    ? request.2.metadata.frameRate : 24
                let at = min(request.3, max(0, request.2.duration - 1 / fps))
                return "\(request.2.id.uuidString):\(Int((at * fps).rounded()))"
            })
            guard uniqueFrames.count <= 500 else {
                throw StudioError.invalidProject("Scene Gallery supports up to 500 distinct thumbnails. Reduce the number of scenes or use Classic List.")
            }
            var extracted = [String: URL]()
            for (index, request) in requests.enumerated() {
                try Task.checkCancellation()
                let (page, button, title, at) = request
                let fps = title.metadata.frameRate.isFinite && title.metadata.frameRate > 0 ? title.metadata.frameRate : 24
                let safeTime = min(at, max(0, title.duration - 1 / fps))
                let frameKey = "\(title.id.uuidString):\(Int((safeTime * fps).rounded()))"
                let url: URL
                if let cached = extracted[frameKey] { url = cached }
                else {
                    let path = artwork.appendingPathComponent(String(format: "thumb-%04d.png", extracted.count))
                    progress("Extracting scene thumbnail \(index + 1)/\(requests.count): \(title.name)")
                    url = try await MenuThumbnailExtractor.extract(title: title, at: safeTime,
                                                                   ffmpeg: ffmpeg, destination: path)
                    extracted[frameKey] = url
                }
                thumbnails[MenuRenderer.thumbnailKey(page: page, button: button)] = url
            }
        }
        var menus = [[String: Any]]()
        for page in graph.pages {
            try Task.checkCancellation()
            let pageID = pages[page.id]!
            let background = artwork.appendingPathComponent("\(pageID).png")
            let pageThumbnails = Dictionary(uniqueKeysWithValues: page.buttons.compactMap { button in
                thumbnails[MenuRenderer.thumbnailKey(page: page, button: button)].map {
                    (MenuRenderer.thumbnailKey(page: page, button: button), $0)
                }
            })
            let rendered = try await MenuRenderer.render(page: page, project: project, thumbnails: pageThumbnails)
            try rendered.backgroundPNG.write(to: background, options: .atomic)
            var motionVideo: URL?
            let pageProject = MenuPageAssetsResolver.effectiveProject(pageID: page.id, project: project)
            if let appearance = pageProject.menuAppearance, try MenuMotionRenderer.settings(appearance) != nil {
                let path = artwork.appendingPathComponent("\(pageID)-motion.mp4")
                motionVideo = try await MenuMotionRenderer.renderPreview(page: page, project: pageProject,
                    thumbnails: pageThumbnails, ffmpeg: ffmpeg, ffprobe: URL(fileURLWithPath: runtime.ffprobePath), destination: path)
                let foregroundArtwork = try await MenuRenderer.renderForeground(page: page, project: project, thumbnails: pageThumbnails)
                if let foreground = foregroundArtwork.foregroundPNG {
                    try foreground.write(to: artwork.appendingPathComponent("\(pageID)-foreground.png"), options: .atomic)
                }
            }
            var buttons = [[String: Any]]()
            for (i, button) in page.buttons.enumerated() {
                let highlight = artwork.appendingPathComponent("\(pageID)-\(i).png")
                guard let placement = rendered.buttons.first(where: { $0.buttonID == button.id }) else {
                    throw StudioError.processFailed("Menu renderer omitted button \(button.id).")
                }
                try placement.selectionPNG.write(to: highlight, options: .atomic)
                let action: String
                switch button.action {
                case .playAll: action = "playlist:play_all"
                case .showPage(let id):
                    let target = pages[id]!
                    let loops = project.menuAppearance?.motionVideoPath != nil || graph.pages.contains { MenuPageAssetsResolver.musicPath(pageID: $0.id, project: project) != nil }
                    action = loops ? "menu:\(target):b0" : "menu:\(target)"
                case .playTitle(let id, let seconds):
                    let chapter = times[id]!.firstIndex(of: seconds)!
                    action = seconds == 0 ? "title:\(indexes[id]!)" : "chapter:\(indexes[id]!):\(chapter+1)"
                }
                buttons.append(["id": "b\(i)", "x": placement.x, "y": placement.y,
                    "selected": highlight.path, "action": action,
                    "nav": ["up": "b\((i + page.buttons.count - 1) % page.buttons.count)",
                            "down": "b\((i + 1) % page.buttons.count)",
                            "left": "b\((i + page.buttons.count - 1) % page.buttons.count)",
                            "right": "b\((i + 1) % page.buttons.count)"]])
            }
            var menu: [String: Any] = ["id": pageID, "background": background.path, "buttons": buttons]
            if let motionVideo, let appearance = pageProject.menuAppearance,
               let motion = try MenuMotionRenderer.settings(appearance) {
                menu["motion"] = motionVideo.path
                menu["motionSeconds"] = motion.duration
            }
            if let music = fullSongOverrides[page.id] ?? MenuPageAssetsResolver.musicPath(pageID: page.id, project: project) { menu["music"] = music }
            menus.append(menu)
        }
        let titles: [[String: Any]] = project.titles.map { title in
            var row: [String: Any] = ["source": title.sourcePath, "name": title.name, "id": title.id.uuidString,
                "chapters": times[title.id]!, "duration": title.duration, "has_audio": title.metadata.hasAudio]
            if let policy = plan.deinterlacePolicies[title.id] { row["deinterlace"] = policy.json }
            if let spec = title.slideshow, let prepared = preparedSlideshowPhotos[title.id] {
                var slide: [String: Any] = ["transition": spec.transition.rawValue,
                    "photos": zip(spec.photos, prepared).map { photo, url in
                        ["prepared": url.path, "duration": photo.duration] as [String: Any]
                    }]
                if let soundtrack = spec.soundtrackPath { slide["soundtrack"] = soundtrack }
                slide["photoStarts"] = SlideshowRenderer.timelineStarts(of: spec)
                slide["duration"] = SlideshowRenderer.duration(of: spec)
                row["slideshow"] = slide
            }
            return row
        }
        let model: [String: Any] = ["name": project.name, "titles": titles, "menus": menus,
            "first_menu": pages["home"]!, "end_behavior": project.endBehavior.rawValue,
            "profile": project.profile.rawValue, "width": project.profile.width, "height": project.profile.height,
            "fps": project.profile.frameRateArgument, "bitrate": plan.videoBitrate,
            "targetBytes": project.effectiveDiscCapacity.bytes,
            "cache": destination.appendingPathComponent(".homevideostudio-cache").path]
        let manifest = output.appendingPathComponent("disc.json")
        try JSONSerialization.data(withJSONObject: model, options: [.prettyPrinted, .sortedKeys]).write(to: manifest)
        var authoredProject = project
        for index in authoredProject.titles.indices where authoredProject.titles[index].slideshow != nil {
            authoredProject.titles[index].sourcePath = originalProject.titles[index].sourcePath
        }
        try ProjectStore.save(authoredProject, to: output.appendingPathComponent("project.homedisc"))
        let log = output.appendingPathComponent("progress.txt")
        let monitor = Task.detached {
            var last = ""
            while !Task.isCancelled {
                if let value = try? String(contentsOf: log, encoding: .utf8).split(separator: "\n").last.map(String.init), value != last {
                    last = value; progress(value)
                }
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
        }
        defer { monitor.cancel() }
        do {
            // Bundled modules are signed resources; imports must never replace bytecode there.
            let result = try await ProcessRunner.run(python, arguments: [
                "-B", script.path, "--project", manifest.path, "--output", output.path,
                "--packages", packages.path, "--ffmpeg", ffmpeg.path
            ])
            try result.stdout.write(to: output.appendingPathComponent("build.log"), atomically: true, encoding: .utf8)
            progress("Export complete. Hardware playback still needs testing.")
            return output.appendingPathComponent("disc.iso")
        } catch {
            let description = Task.isCancelled ? "Cancelled" : error.localizedDescription
            try? description.write(to: output.appendingPathComponent("failure.txt"), atomically: true, encoding: .utf8)
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
    }

    private static func thumbnailRequest(page: MenuPage, button: MenuButton,
                                         project: StudioProject) -> (VideoTitle, Double)? {
        guard project.menuAppearance?.layout == .sceneGallery else { return nil }
        switch button.action {
        case .playTitle(let titleID, let seconds):
            guard let title = project.titles.first(where: { $0.id == titleID }) else { return nil }
            if button.id == "play" && seconds == 0 {
                return (title, min(title.duration * 0.25, max(0, title.duration - 0.1)))
            }
            return (title, seconds)
        case .showPage:
            guard let titleID = UUID(uuidString: button.id),
                  let title = project.titles.first(where: { $0.id == titleID }) else { return nil }
            return (title, min(title.duration * 0.25, max(0, title.duration - 0.1)))
        case .playAll:
            return nil
        }
    }
}
