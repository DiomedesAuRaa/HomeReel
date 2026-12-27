import AppKit
import CryptoKit
import Foundation

/// Source identity and, for generated media, its reproducible sample position and prepared copy.
public struct MenuAssetSource: Codable, Equatable, Sendable {
    public var sourcePath: String
    public var seconds: Double?
    public var preparedPath: String?
    public var durationSeconds: Double?
    public var gainPolicy: String?
    public var generated: Bool?
    public var sourceSHA256: String?
    public var preparedSHA256: String?
    public var slideshowFit: String?
    public init(sourcePath: String, seconds: Double? = nil, preparedPath: String? = nil,
                durationSeconds: Double? = nil, gainPolicy: String? = nil, generated: Bool? = nil,
                sourceSHA256: String? = nil, preparedSHA256: String? = nil, slideshowFit: String? = nil) {
        self.sourcePath = sourcePath; self.seconds = seconds; self.preparedPath = preparedPath
        self.durationSeconds = durationSeconds; self.gainPolicy = gainPolicy; self.generated = generated; self.sourceSHA256 = sourceSHA256; self.preparedSHA256 = preparedSHA256
        self.slideshowFit = slideshowFit
    }
    public var resolvedPath: String { preparedPath ?? sourcePath }
}

public struct MenuPageAssetAssignment: Codable, Equatable, Sendable {
    public var background: MenuAssetSource?
    public var music: MenuAssetSource?
    /// Keys are button IDs, not display labels.
    public var thumbnails: [String: MenuAssetSource]?
    public init(background: MenuAssetSource? = nil, music: MenuAssetSource? = nil,
                thumbnails: [String: MenuAssetSource]? = nil) {
        self.background = background; self.music = music; self.thumbnails = thumbnails
    }
}

public struct MenuPageAssets: Codable, Equatable, Sendable {
    public var seed: UInt64
    public var pages: [String: MenuPageAssetAssignment]
    public init(seed: UInt64, pages: [String: MenuPageAssetAssignment] = [:]) {
        self.seed = seed; self.pages = pages
    }
}

public enum MenuPageAssetsResolver {
    public static func backgroundSource(pageID: String, project: StudioProject) -> MenuAssetSource? {
        guard let source = project.menuPageAssets?.pages[pageID]?.background else { return nil }
        guard source.generated == true else { return source }
        if pageID.hasPrefix("title-") {
            guard let title = project.titles.first(where: { pageID.hasPrefix("title-\($0.id.uuidString)-") }),
                  title.slideshow == nil, title.sourcePath == source.sourcePath else { return nil }
        } else {
            guard project.titles.contains(where: { $0.slideshow == nil && $0.sourcePath == source.sourcePath }) else { return nil }
        }
        return source
    }
    public static func backgroundPath(pageID: String, project: StudioProject) -> String? {
        backgroundSource(pageID: pageID, project: project)?.resolvedPath ?? project.menuAppearance?.backgroundImagePath
    }
    public static func musicPath(pageID: String, project: StudioProject) -> String? {
        project.menuPageAssets?.pages[pageID]?.music?.resolvedPath ?? project.menuAppearance?.musicPath
    }
    public static func thumbnailURLs(pageID: String, project: StudioProject) -> [String: URL] {
        var result: [String: URL] = [:]
        let page = MenuGraph.make(project: project).page(id: pageID)
        for (button, source) in project.menuPageAssets?.pages[pageID]?.thumbnails ?? [:] {
            if source.generated == true {
                guard let button = page?.buttons.first(where: { $0.id == button }),
                      let (title, seconds) = MenuPageAssetsPreparer.thumbnailRequest(button, project: project) else { continue }
                let original: String
                if let slideshow = title.slideshow {
                    guard source.slideshowFit == slideshow.fit.rawValue else { continue }
                    let starts = SlideshowRenderer.timelineStarts(of: slideshow)
                    original = slideshow.photos[starts.lastIndex(where: { $0 <= seconds }) ?? 0].sourcePath
                } else { original = title.sourcePath }
                guard source.sourcePath == original, source.seconds == seconds else { continue }
            }
            result["\(pageID)/\(button)"] = URL(fileURLWithPath: source.resolvedPath)
        }
        return result
    }
    public static func effectiveProject(pageID: String, project: StudioProject) -> StudioProject {
        var result = project
        if backgroundSource(pageID: pageID, project: project) != nil {
            result.menuAppearance?.motionVideoPath = nil
            result.menuAppearance?.motionStartSeconds = nil
            result.menuAppearance?.motionDurationSeconds = nil
        }
        return result
    }
    public static func sourceURLs(project: StudioProject) -> [URL] {
        guard let assets = project.menuPageAssets else { return [] }
        let active = Set(MenuGraph.make(project: project).pages.map(\.id))
        return assets.pages.keys.filter { active.contains($0) }.sorted().flatMap { key -> [URL] in
            guard let assignment = assets.pages[key] else { return [] }
            let validThumbnails = thumbnailURLs(pageID: key, project: project)
            let sources = [backgroundSource(pageID: key, project: project), assignment.music].compactMap { $0 } +
                (assignment.thumbnails ?? [:]).keys.sorted().compactMap { validThumbnails["\(key)/\($0)"] == nil ? nil : assignment.thumbnails?[$0] }
            return sources.flatMap { source in
                [source.sourcePath, source.preparedPath].compactMap { $0 }.map { URL(fileURLWithPath: $0) }
            }
        }
    }
}

/// Explicit preparation is the only operation that chooses assets. Rendering never shuffles.
public enum MenuPageAssetsPreparer {
    private static let minimumMusicDuration: Double = 31
    // Keep prepared menu assets finite and practical to encode, including longer full-song tracks.
    private static let maximumMusicDuration: Double = 60 * 60
    public static func prepare(project: StudioProject, seed: UInt64, directory: URL,
        musicDirectory: URL,
        ffmpeg: URL? = ToolLocator.find("ffmpeg")) async throws -> StudioProject {
        guard let ffmpeg else { throw StudioError.missingTool("FFmpeg is required to prepare page assets.") }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let graph = MenuGraph.make(project: project)
        let music = try await musicCandidates(directory: musicDirectory, seed: seed)
        guard !music.isEmpty else { throw StudioError.invalidProject("No readable music tracks between 31 seconds and 1 hour were found in the selected folder. Choose another folder and try again.") }
        var pages: [String: MenuPageAssetAssignment] = [:]
        var originals: [String: SourceFingerprint] = [:]
        func captureOriginal(_ path: String) throws {
            if originals[path] == nil { originals[path] = try SourceFingerprint.capture(URL(fileURLWithPath: path)) }
        }
        func verifyOriginal(_ path: String) throws {
            guard let before = originals[path], try SourceFingerprint.capture(URL(fileURLWithPath: path)) == before else {
                throw StudioError.invalidProject("A page asset source changed during preparation. Prepare page assets again.")
            }
        }
        var thumbnailCount = 0
        for (index, page) in graph.pages.enumerated() {
            try Task.checkCancellation()
            var assignment = MenuPageAssetAssignment()
            let title = titleForPage(page, project: project, index: index)
            if let title, title.slideshow == nil {
                try captureOriginal(title.sourcePath)
                // Try bounded, distributed candidates; reject dark or nearly flat frames.
                let fractions = [0.18, 0.37, 0.58, 0.78, 0.91]
                for offset in 0..<fractions.count {
                    let fraction = fractions[(index + offset + Int(seed % UInt64(fractions.count))) % fractions.count]
                    let seconds = min(title.duration * fraction, max(0, title.duration - 1 / max(1, title.metadata.frameRate)))
                    let path = directory.appendingPathComponent("\(key(seed, page.id))-poster.png")
                    try await extractPoster(title: title, seconds: seconds, ffmpeg: ffmpeg, destination: path)
                    try verifyOriginal(title.sourcePath)
                    if usableFrame(path) {
                        assignment.background = .init(sourcePath: title.sourcePath, seconds: seconds, preparedPath: path.path, generated: true)
                        break
                    }
                }
            }
            if project.menuAppearance?.layout == .sceneGallery {
                var thumbnails: [String: MenuAssetSource] = [:]
                for button in page.buttons {
                    guard let (title, seconds) = thumbnailRequest(button, project: project) else { continue }
                    thumbnailCount += 1
                    guard thumbnailCount <= 500 else { throw StudioError.invalidProject("Scene Gallery supports up to 500 thumbnails.") }
                    let path = directory.appendingPathComponent("\(key(seed, page.id + "/" + button.id))-thumb.png")
                    let original: String
                    if let slideshow = title.slideshow {
                        let starts = SlideshowRenderer.timelineStarts(of: slideshow)
                        original = slideshow.photos[starts.lastIndex(where: { $0 <= seconds }) ?? 0].sourcePath
                    } else { original = title.sourcePath }
                    try captureOriginal(original)
                    _ = try await MenuThumbnailExtractor.extract(title: title, at: seconds, ffmpeg: ffmpeg, destination: path)
                    try verifyOriginal(original)
                    thumbnails[button.id] = .init(sourcePath: original, seconds: seconds, preparedPath: path.path, generated: true, slideshowFit: title.slideshow?.fit.rawValue)
                }
                if !thumbnails.isEmpty { assignment.thumbnails = thumbnails }
            }
            if !music.isEmpty {
                let source = music[index % music.count]
                let output = directory.appendingPathComponent("\(key(seed, page.id))-music.m4a")
                try captureOriginal(source.path)
                assignment.music = try await prepareMusic(source: source, destination: output, ffmpeg: ffmpeg)
                try verifyOriginal(source.path)

            }
            func seal(_ asset: inout MenuAssetSource?) throws {
                guard var value = asset else { return }
                try verifyOriginal(value.sourcePath)
                value.sourceSHA256 = originals[value.sourcePath]?.sha256
                if let path = value.preparedPath { value.preparedSHA256 = try SourceFingerprint.capture(URL(fileURLWithPath: path)).sha256 }
                asset = value
            }
            try seal(&assignment.background); try seal(&assignment.music)
            if var thumbs = assignment.thumbnails {
                for id in thumbs.keys.sorted() { var value = thumbs[id]; try seal(&value); thumbs[id] = value }
                assignment.thumbnails = thumbs
            }
            pages[page.id] = assignment
        }
        var result = project
        result.menuPageAssets = MenuPageAssets(seed: seed, pages: pages)
        return result
    }
    public static func prepareMusic(source: URL, destination: URL, ffmpeg: URL? = ToolLocator.find("ffmpeg")) async throws -> MenuAssetSource {
        guard let ffmpeg else { throw StudioError.missingTool("FFmpeg is required to prepare menu music.") }
        guard let ffprobe = ToolLocator.find("ffprobe") else { throw StudioError.missingTool("FFprobe is required to validate menu music duration.") }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let before = try SourceFingerprint.capture(source)
        let sourceDuration = try await audioDuration(source, ffprobe: ffprobe)
        guard sourceDuration.isFinite, sourceDuration > 0, sourceDuration <= maximumMusicDuration else {
            throw StudioError.invalidProject("Menu music must have a duration greater than zero and no longer than 1 hour.")
        }
        let fadeDuration = min(0.5, sourceDuration / 10)
        let fadeStart = max(0, sourceDuration - fadeDuration)
        let processingTimeout = min(1800, max(120, sourceDuration * 4))
        _ = try await boundedRun(ffmpeg, arguments: ["-hide_banner", "-nostdin", "-v", "error", "-y",
            "-i", source.path, "-vn", "-af",
            "volume=0.5,afade=t=in:st=0:d=\(fadeDuration),afade=t=out:st=\(fadeStart):d=\(fadeDuration)",
            "-c:a", "aac", "-b:a", "192k", "-threads", "1", destination.path], timeoutSeconds: processingTimeout)
        guard try SourceFingerprint.capture(source) == before else { throw StudioError.invalidProject("Music changed during preparation.") }
        let preparedDuration = try await audioDuration(destination, ffprobe: ffprobe)
        guard abs(preparedDuration - sourceDuration) <= max(1, sourceDuration * 0.01) else {
            throw StudioError.invalidProject("Prepared menu music duration does not match its source track.")
        }
        return .init(sourcePath: source.path, seconds: 0, preparedPath: destination.path,
                     durationSeconds: preparedDuration, gainPolicy: "full-song; volume=0.5; fade-in/out=0.5s at track boundaries", generated: true,
                     sourceSHA256: before.sha256, preparedSHA256: try SourceFingerprint.capture(destination).sha256)
    }
    private static func audioDuration(_ url: URL, ffprobe: URL) async throws -> Double {
        let probe = try await boundedRun(ffprobe, arguments: ["-v", "error", "-select_streams", "a:0",
            "-show_entries", "format=duration:stream=codec_type", "-of", "json", url.path])
        guard let data = probe.stdout.data(using: .utf8),
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let streams = root["streams"] as? [[String: Any]], streams.contains(where: { $0["codec_type"] as? String == "audio" }),
              let format = root["format"] as? [String: Any],
              let duration = Double(format["duration"] as? String ?? ""), duration.isFinite, duration > 0 else {
            throw StudioError.invalidProject("The selected music file has no readable audio duration.")
        }
        return duration
    }
    private static func boundedRun(_ executable: URL, arguments: [String], timeoutSeconds: Double = 60) async throws -> ProcessOutput {
        try await withThrowingTaskGroup(of: ProcessOutput.self) { group in
            group.addTask { try await ProcessRunner.run(executable, arguments: arguments) }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                throw StudioError.processFailed("Preparing a page asset timed out.")
            }
            defer { group.cancelAll() }
            guard let output = try await group.next() else { throw StudioError.processFailed("Could not prepare a page asset.") }
            return output
        }
    }
    private static func key(_ seed: UInt64, _ page: String) -> String {
        SHA256.hash(data: Data("\(seed):\(page)".utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }
    private static func titleForPage(_ page: MenuPage, project: StudioProject, index: Int) -> VideoTitle? {
        if page.id.hasPrefix("title-"), let title = project.titles.first(where: { page.id.hasPrefix("title-\($0.id.uuidString)-") }) { return title }
        guard !project.titles.isEmpty else { return nil }
        return project.titles[index % project.titles.count]
    }
    public static func thumbnailRequest(_ button: MenuButton, project: StudioProject) -> (VideoTitle, Double)? {
        switch button.action {
        case .playTitle(let id, let seconds):
            guard let title = project.titles.first(where: { $0.id == id }) else { return nil }
            return (title, button.id == "play" ? min(title.duration * 0.25, max(0, title.duration - 0.1)) : seconds)
        case .showPage:
            guard let id = UUID(uuidString: button.id), let title = project.titles.first(where: { $0.id == id }) else { return nil }
            return (title, min(title.duration * 0.25, max(0, title.duration - 0.1)))
        case .playAll: return nil
        }
    }
    private static func extractPoster(title: VideoTitle, seconds: Double, ffmpeg: URL, destination: URL) async throws {
        _ = try await boundedRun(ffmpeg, arguments: ["-hide_banner", "-nostdin", "-v", "error", "-y",
            "-ss", String(format: "%.6f", seconds), "-i", title.sourcePath, "-map", "0:V:0", "-frames:v", "1",
            "-vf", "scale=1920:1080:force_original_aspect_ratio=decrease", "-threads", "1", destination.path])
    }
    private static func usableFrame(_ url: URL) -> Bool {
        guard let image = NSImage(contentsOf: url), let data = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: data), bitmap.pixelsWide > 0, bitmap.pixelsHigh > 0 else { return false }
        var values: [Double] = []
        for y in 0..<12 { for x in 0..<20 {
            guard let c = bitmap.colorAt(x: x * (bitmap.pixelsWide - 1) / 19, y: y * (bitmap.pixelsHigh - 1) / 11)?.usingColorSpace(.deviceRGB) else { continue }
            values.append(Double(0.2126*c.redComponent + 0.7152*c.greenComponent + 0.0722*c.blueComponent))
        } }
        guard !values.isEmpty else { return false }
        let mean = values.reduce(0, +) / Double(values.count)
        let variance = values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count)
        return mean > 0.08 && variance > 0.004
    }
    private static func musicCandidates(directory: URL, seed: UInt64) async throws -> [URL] {
        guard let ffprobe = ToolLocator.find("ffprobe"),
              let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        let extensions: Set<String> = ["mp3", "m4a", "aac", "wav", "flac", "aiff", "aif", "ogg"]
        var candidates = [URL](); var seen = Set<String>(); var visited = 0
        while let url = enumerator.nextObject() as? URL, visited < 1000 {
            try Task.checkCancellation(); visited += 1
            let name = url.lastPathComponent.lowercased()
            guard extensions.contains(url.pathExtension.lowercased()), !name.contains(".part"),
                  (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            let canonical = url.resolvingSymlinksInPath().standardizedFileURL.path
            guard seen.insert(canonical).inserted else { continue }
            candidates.append(url)
        }
        candidates.sort { key(seed, $0.path) < key(seed, $1.path) }
        var result = [URL]()
        for url in candidates.prefix(10) {
            try Task.checkCancellation()
            do {
                let probe = try await boundedRun(ffprobe, arguments: ["-v", "error", "-select_streams", "a:0", "-show_entries", "format=duration:stream=codec_type", "-of", "json", url.path])
                if let data = probe.stdout.data(using: .utf8),
                   let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let streams = root["streams"] as? [[String: Any]], streams.contains(where: { $0["codec_type"] as? String == "audio" }),
                   let format = root["format"] as? [String: Any], let duration = Double(format["duration"] as? String ?? ""),
                   duration.isFinite, duration >= minimumMusicDuration, duration <= maximumMusicDuration { result.append(url) }
            } catch { if Task.isCancelled { throw CancellationError() } }
        }
        return result
    }
}
