import Foundation
import DiscCore

@main struct PageAssetTests {
    static func main() async throws {
        let legacy = StudioProject(name: "Legacy", menuAppearance: MenuAppearance(backgroundImagePath: "/global.png", musicPath: "/global.m4a"))
        let encoded = try JSONEncoder().encode(legacy)
        let decoded = try JSONDecoder().decode(StudioProject.self, from: encoded)
        precondition(decoded == legacy && decoded.menuPageAssets == nil)
        precondition(MenuPageAssetsResolver.backgroundPath(pageID: "home", project: decoded) == "/global.png")
        precondition(MenuPageAssetsResolver.musicPath(pageID: "home", project: decoded) == "/global.m4a")
        var project = legacy
        project.menuPageAssets = MenuPageAssets(seed: 42, pages: ["home": MenuPageAssetAssignment(
            background: MenuAssetSource(sourcePath: "/movie.mov", seconds: 4, preparedPath: "/poster.png"),
            music: MenuAssetSource(sourcePath: "/track.mp3", seconds: 0, preparedPath: "/loop.m4a"),
            thumbnails: ["play": MenuAssetSource(sourcePath: "/movie.mov", seconds: 8, preparedPath: "/thumb.png")])])
        let restored = try JSONDecoder().decode(StudioProject.self, from: JSONEncoder().encode(project))
        precondition(restored == project)
        precondition(MenuPageAssetsResolver.backgroundPath(pageID: "home", project: restored) == "/poster.png")
        precondition(MenuPageAssetsResolver.musicPath(pageID: "home", project: restored) == "/loop.m4a")
        precondition(MenuPageAssetsResolver.backgroundPath(pageID: "other", project: restored) == "/global.png")
        precondition(MenuPageAssetsResolver.thumbnailURLs(pageID: "home", project: restored)["home/play"]?.path == "/thumb.png")
        let paths = Set(MenuPageAssetsResolver.sourceURLs(project: restored).map(\.path))
        precondition(paths == Set(["/movie.mov", "/poster.png", "/track.mp3", "/loop.m4a", "/thumb.png"]))
        // Missing optional schema fields continue to decode and remain omitted on encode.
        let object = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
        precondition(object["menuPageAssets"] == nil)
        let chapter = Chapter(name: "Halfway", time: 10)
        let title = VideoTitle(sourcePath: "/movie.mov", name: "Movie",
            metadata: MediaMetadata(duration: 20, width: 1920, height: 1080, frameRate: 24, codec: "h264", hasAudio: true), chapters: [chapter])
        var scenes = StudioProject(name: "Scenes", titles: [title], menuAppearance: MenuAppearance(layout: .sceneGallery,
            motionVideoPath: "/missing-motion.mov", motionStartSeconds: 0, motionDurationSeconds: 10))
        let pageID = "title-\(title.id.uuidString)-0"
        let tileKey = "\(pageID)/\(chapter.id.uuidString)"
        scenes.menuPageAssets = MenuPageAssets(seed: 9, pages: [
            pageID: MenuPageAssetAssignment(background: MenuAssetSource(sourcePath: title.sourcePath, seconds: 3, preparedPath: "/poster.png", generated: true),

                thumbnails: [chapter.id.uuidString: MenuAssetSource(sourcePath: title.sourcePath, seconds: 10, preparedPath: "/generated.png", generated: true)]),
            "home": MenuPageAssetAssignment(background: MenuAssetSource(sourcePath: title.sourcePath, seconds: 4, preparedPath: "/home-poster.png", generated: true)),
            "deleted-page": MenuPageAssetAssignment(background: MenuAssetSource(sourcePath: "/orphan.png"))
        ])
        precondition(MenuPageAssetsResolver.thumbnailURLs(pageID: pageID, project: scenes)[tileKey]?.path == "/generated.png")
        precondition(!MenuPageAssetsResolver.sourceURLs(project: scenes).map(\.path).contains("/orphan.png"))
        precondition(MenuPageAssetsResolver.effectiveProject(pageID: pageID, project: scenes).menuAppearance?.motionVideoPath == nil)
        precondition(MenuPageAssetsResolver.effectiveProject(pageID: "home", project: scenes).menuAppearance?.motionVideoPath == nil)
        precondition(MenuPageAssetsResolver.effectiveProject(pageID: "videos-0", project: scenes).menuAppearance?.motionVideoPath == "/missing-motion.mov")
        var changed = scenes
        changed.titles[0].chapters[0].time = 11
        precondition(MenuPageAssetsResolver.thumbnailURLs(pageID: pageID, project: changed)[tileKey] == nil)
        precondition(!MenuPageAssetsResolver.sourceURLs(project: changed).map(\.path).contains("/generated.png"))
        changed = scenes
        changed.titles[0].sourcePath = "/replacement.mov"
        precondition(MenuPageAssetsResolver.thumbnailURLs(pageID: pageID, project: changed)[tileKey] == nil)
        precondition(MenuPageAssetsResolver.backgroundSource(pageID: pageID, project: changed) == nil)
        precondition(MenuPageAssetsResolver.backgroundSource(pageID: "home", project: changed) == nil)
        precondition(!MenuPageAssetsResolver.sourceURLs(project: changed).map(\.path).contains("/poster.png"))
        precondition(MenuPageAssetsResolver.effectiveProject(pageID: pageID, project: changed).menuAppearance?.motionVideoPath == "/missing-motion.mov")
        changed = scenes
        changed.titles.removeAll()
        precondition(MenuPageAssetsResolver.backgroundSource(pageID: "home", project: changed) == nil)
        precondition(!MenuPageAssetsResolver.sourceURLs(project: changed).map(\.path).contains("/home-poster.png"))

        var slides = scenes
        slides.titles[0].slideshow = SlideshowSpec(photos: [SlideshowPhoto(sourcePath: "/photo.png", name: "Photo", duration: 40)], fit: .fit)
        slides.menuPageAssets?.pages[pageID]?.thumbnails?[chapter.id.uuidString] = MenuAssetSource(sourcePath: "/photo.png", seconds: 10, preparedPath: "/fit-thumb.png", generated: true, slideshowFit: "fit")
        precondition(MenuPageAssetsResolver.thumbnailURLs(pageID: pageID, project: slides)[tileKey]?.path == "/fit-thumb.png")
        slides.titles[0].slideshow?.fit = .fill
        precondition(MenuPageAssetsResolver.thumbnailURLs(pageID: pageID, project: slides)[tileKey] == nil)

        // Verify prepared bytes against their recorded identity before the authoring tools run.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("source")
        let prepared = folder.appendingPathComponent("prepared")
        try Data("original".utf8).write(to: source)
        try Data("prepared".utf8).write(to: prepared)
        let sourceHash = try SourceFingerprint.capture(source).sha256
        let preparedHash = try SourceFingerprint.capture(prepared).sha256
        var tampered = StudioProject(name: "Tamper", menuAppearance: MenuAppearance(motionVideoPath: "/missing-motion.mov", motionStartSeconds: 0, motionDurationSeconds: 10))
        tampered.menuPageAssets = MenuPageAssets(seed: 2, pages: ["home": MenuPageAssetAssignment(background:
            MenuAssetSource(sourcePath: source.path, preparedPath: prepared.path,
                            sourceSHA256: sourceHash, preparedSHA256: preparedHash))])
        try Data("altered".utf8).write(to: prepared)
        do {
            _ = try await AuthoringEngine.exportReceipt(project: tampered, destination: folder, progress: { _ in })
            preconditionFailure("Tampered prepared asset must fail before authoring")
        } catch {
            precondition(error.localizedDescription.contains("changed"), "Unexpected error: \(error)")
        }
        let movie = VideoTitle(sourcePath: source.path, name: "Movie", metadata: MediaMetadata(duration: 40, width: 1280, height: 720, frameRate: 24, codec: "h264", hasAudio: true))
        var overridden = StudioProject(name: "Overrides", titles: [movie], menuAppearance: MenuAppearance(backgroundImagePath: "/missing-old-background", musicPath: "/missing-old-music"))
        overridden.menuPageAssets = MenuPageAssets(seed: 1, pages: Dictionary(uniqueKeysWithValues: MenuGraph.make(project: overridden).pages.map {
            ($0.id, MenuPageAssetAssignment(background: MenuAssetSource(sourcePath: prepared.path), music: MenuAssetSource(sourcePath: prepared.path)))
        }))
        let overridePlan = try BuildPlanner.plan(project: overridden)
        precondition(overridePlan.estimatedBytes > 0)
        overridden.menuPageAssets?.pages.removeValue(forKey: "home")
        do { _ = try BuildPlanner.plan(project: overridden); preconditionFailure("Active missing fallback should block export") }
        catch { precondition(error.localizedDescription.contains("missing")) }
        let withLongMusic = try BuildPlanner.plan(project: legacyProjectForMusic(movie: movie, path: prepared.path), checkFiles: false,
            menuMusicDurations: ["home": 300])
        let withShortMusic = try BuildPlanner.plan(project: legacyProjectForMusic(movie: movie, path: prepared.path), checkFiles: false,
            menuMusicDurations: ["home": 30])
        precondition(withLongMusic.estimatedBytes > withShortMusic.estimatedBytes)
        print("Page asset schema, resolution, tamper, and full-song capacity checks passed")
    }
    static func legacyProjectForMusic(movie: VideoTitle, path: String) -> StudioProject {
        StudioProject(name: "Music", titles: [movie], menuAppearance: MenuAppearance(musicPath: path))
    }
}
