import Foundation

public struct Chapter: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var time: Double
    public init(id: UUID = UUID(), name: String, time: Double) {
        self.id = id; self.name = name; self.time = time
    }
}

public struct MediaMetadata: Codable, Equatable, Sendable {
    public var duration: Double
    public var width: Int
    public var height: Int
    public var frameRate: Double
    public var codec: String
    public var hasAudio: Bool
    public var isHDR: Bool
    public var rotation: Int
    public var fieldOrder: String?
    public var colorSpace: String?
    public var colorRange: String?
    public init(duration: Double, width: Int, height: Int, frameRate: Double,
                codec: String, hasAudio: Bool, isHDR: Bool = false, rotation: Int = 0,
                fieldOrder: String? = nil, colorSpace: String? = nil, colorRange: String? = nil) {
        self.duration = duration; self.width = width; self.height = height
        self.frameRate = frameRate; self.codec = codec; self.hasAudio = hasAudio
        self.isHDR = isHDR; self.rotation = rotation
        self.fieldOrder = fieldOrder; self.colorSpace = colorSpace; self.colorRange = colorRange
    }
}

public enum SlideshowFit: String, Codable, CaseIterable, Identifiable, Sendable {
    case fit, fill
    public var id: String { rawValue }
}

public enum SlideshowTransition: String, Codable, CaseIterable, Identifiable, Sendable {
    case cut, crossfade
    public var id: String { rawValue }
}

public struct SlideshowPhoto: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var sourcePath: String
    public var name: String
    public var duration: Double
    public init(id: UUID = UUID(), sourcePath: String, name: String, duration: Double = 5) {
        self.id = id; self.sourcePath = sourcePath; self.name = name; self.duration = duration
    }
}

/// Photo order and timing are stored in the project; the referenced originals are never rewritten.
public struct SlideshowSpec: Codable, Equatable, Sendable {
    public var photos: [SlideshowPhoto]
    public var fit: SlideshowFit
    public var transition: SlideshowTransition
    public var soundtrackPath: String?
    public init(photos: [SlideshowPhoto], fit: SlideshowFit = .fit,
                transition: SlideshowTransition = .cut, soundtrackPath: String? = nil) {
        self.photos = photos; self.fit = fit; self.transition = transition; self.soundtrackPath = soundtrackPath
    }
}

public struct VideoTitle: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var sourcePath: String
    public var name: String
    public var metadata: MediaMetadata
    public var chapters: [Chapter]
    public var slideshow: SlideshowSpec?
    public init(id: UUID = UUID(), sourcePath: String, name: String,
                metadata: MediaMetadata, chapters: [Chapter] = [], slideshow: SlideshowSpec? = nil) {
        self.id = id; self.sourcePath = sourcePath; self.name = name
        self.metadata = metadata; self.chapters = chapters; self.slideshow = slideshow
    }
    public var duration: Double { metadata.duration }
}

public enum MenuTheme: String, Codable, CaseIterable, Identifiable, Sendable {
    case midnight, paper, forest
    public var id: String { rawValue }
    public var displayName: String { rawValue.capitalized }
}

public enum MenuLayoutStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case classic, sceneGallery
    public var id: String { rawValue }
    public var displayName: String { self == .classic ? "Classic list" : "Scene gallery" }
}

public enum MenuAccent: String, Codable, CaseIterable, Identifiable, Sendable {
    case gold, teal, coral, blue
    public var id: String { rawValue }
    public var displayName: String { rawValue.capitalized }
}

public enum MenuTitleFont: String, Codable, CaseIterable, Identifiable, Sendable {
    case modern, serif
    public var id: String { rawValue }
    public var displayName: String { self == .modern ? "Modern" : "Serif" }
}

/// Optional menu customization. A nil value preserves the original schema-1 menu design.
public struct MenuAppearance: Codable, Equatable, Sendable {
    public var layout: MenuLayoutStyle
    public var backgroundImagePath: String?
    public var accent: MenuAccent
    public var titleFont: MenuTitleFont
    public var musicPath: String?
    public var motionVideoPath: String?
    public var motionStartSeconds: Double?
    public var motionDurationSeconds: Double?
    public var roomTours: Bool?
    public var featuredHome: Bool?
    public init(layout: MenuLayoutStyle = .classic, backgroundImagePath: String? = nil,
                accent: MenuAccent = .gold, titleFont: MenuTitleFont = .modern,
                musicPath: String? = nil, motionVideoPath: String? = nil,
                motionStartSeconds: Double? = nil, motionDurationSeconds: Double? = nil,
                roomTours: Bool? = nil, featuredHome: Bool? = nil) {
        self.layout = layout; self.backgroundImagePath = backgroundImagePath
        self.accent = accent; self.titleFont = titleFont; self.musicPath = musicPath
        self.motionVideoPath = motionVideoPath; self.motionStartSeconds = motionStartSeconds
        self.motionDurationSeconds = motionDurationSeconds
        self.roomTours = roomTours
        self.featuredHome = featuredHome
    }
}

public enum EndBehavior: String, Codable, CaseIterable, Identifiable, Sendable {
    case returnToMenu, nextTitle
    public var id: String { rawValue }
    public var displayName: String {
        self == .returnToMenu ? "Return to menu" : "Play next video"
    }
}

public enum OutputProfile: String, Codable, CaseIterable, Identifiable, Sendable {
    case hd1080p23976, hd1080p24, hd1080i5994, hd720p5994, hd720p50
    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .hd1080p23976: return "1080p · 23.976 fps"
        case .hd1080p24: return "1080p · 24 fps"
        case .hd1080i5994: return "1080i · 59.94 fields/s"
        case .hd720p5994: return "720p · 59.94 fps"
        case .hd720p50: return "720p · 50 fps"
        }
    }
    public var width: Int {
        switch self { case .hd1080p23976, .hd1080p24, .hd1080i5994: return 1920; default: return 1280 }
    }
    public var height: Int { width == 1920 ? 1080 : 720 }
    public var frameRate: Double {
        switch self {
        case .hd1080p23976: return 24000.0 / 1001.0
        case .hd1080p24: return 24
        case .hd1080i5994: return 30000.0 / 1001.0
        case .hd720p5994: return 60000.0 / 1001.0
        case .hd720p50: return 50
        }
    }
    public var frameRateArgument: String {
        switch self {
        case .hd1080p23976: return "24000/1001"
        case .hd1080p24: return "24"
        case .hd1080i5994: return "30000/1001"
        case .hd720p5994: return "60000/1001"
        case .hd720p50: return "50"
        }
    }
}

public enum DiscCapacity: String, Codable, CaseIterable, Sendable {
    case bd25, bd50
    public var bytes: Int64 { self == .bd50 ? 50_000_000_000 : 25_000_000_000 }
}

public struct StudioProject: Codable, Identifiable, Equatable, Sendable {
    public var schemaVersion: Int = 1
    public var id: UUID
    public var name: String
    public var titles: [VideoTitle]
    public var theme: MenuTheme
    public var menuAppearance: MenuAppearance?
    public var menuPageAssets: MenuPageAssets?
    public var endBehavior: EndBehavior
    public var profile: OutputProfile
    public var discCapacity: DiscCapacity?
    public var effectiveDiscCapacity: DiscCapacity { discCapacity ?? .bd25 }
    public init(id: UUID = UUID(), name: String = "Family memories", titles: [VideoTitle] = [],
                theme: MenuTheme = .midnight, endBehavior: EndBehavior = .returnToMenu,
                profile: OutputProfile = .hd1080p23976, menuAppearance: MenuAppearance? = nil,
                discCapacity: DiscCapacity? = .bd50, menuPageAssets: MenuPageAssets? = nil) {
        self.id = id; self.name = name; self.titles = titles
        self.theme = theme; self.menuAppearance = menuAppearance
        self.endBehavior = endBehavior; self.profile = profile
        self.discCapacity = discCapacity; self.menuPageAssets = menuPageAssets
    }
}

public enum StudioError: LocalizedError, Sendable {
    case invalidProject(String), missingTool(String), processFailed(String), unsupported(String)
    public var errorDescription: String? {
        switch self {
        case .invalidProject(let s), .missingTool(let s), .processFailed(let s), .unsupported(let s): return s
        }
    }
}

public enum ProjectStore {
    public static func load(from url: URL) throws -> StudioProject {
        let project = try JSONDecoder().decode(StudioProject.self, from: Data(contentsOf: url))
        guard project.schemaVersion == 1 else {
            throw StudioError.unsupported("This project uses schema \(project.schemaVersion). This version supports schema 1.")
        }
        try ProjectStructure.validate(project)
        return project
    }
    public static func save(_ project: StudioProject, to url: URL) throws {
        try ProjectStructure.validate(project)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(project).write(to: url, options: .atomic)
    }
}

public func timecode(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0, seconds < Double(Int64.max) else { return "--:--" }
    let total = Int64(seconds.rounded(.down))
    return String(format: "%02lld:%02lld:%02lld", total / 3600, (total / 60) % 60, total % 60)
}

/// Intrinsic document checks only. Missing files, HDR, and an empty title list
/// remain editable; export readiness is a separate BuildPlanner responsibility.
public enum ProjectStructure {
    public static func validate(_ project: StudioProject) throws {
        guard project.schemaVersion == 1 else { throw StudioError.unsupported("Unsupported project version.") }
        guard project.titles.count <= 10_000 else { throw StudioError.invalidProject("This project contains too many videos to open safely.") }
        if let path = project.menuAppearance?.musicPath {
            guard !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw StudioError.invalidProject("Choose a menu music file or clear the menu music setting.")
            }
        }
        if let assets = project.menuPageAssets {
            guard assets.pages.count <= 50_000 else { throw StudioError.invalidProject("Too many page asset assignments.") }
            for (pageID, page) in assets.pages {
                guard !pageID.isEmpty, (page.thumbnails?.count ?? 0) <= 500 else {
                    throw StudioError.invalidProject("The saved page asset assignments are invalid.")
                }
                let sources = [page.background, page.music].compactMap { $0 } + Array((page.thumbnails ?? [:]).values)
                for source in sources {
                    guard !source.sourcePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          source.preparedPath.map({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) ?? true,
                          source.seconds.map({ $0.isFinite && $0 >= 0 }) ?? true,
                          source.durationSeconds.map({ $0.isFinite && $0 > 0 && $0 <= 3601 }) ?? true else {
                        throw StudioError.invalidProject("A page asset has an invalid source or sample time.")
                    }
                }
            }
        }
        var titleIDs = Set<UUID>(), chapterIDs = Set<UUID>()
        for title in project.titles {
            guard titleIDs.insert(title.id).inserted else { throw StudioError.invalidProject("The saved project contains duplicate video identifiers.") }
            let titleDuration: Double
            if let slideshow = title.slideshow {
                try SlideshowRenderer.validate(slideshow)
                guard !title.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw StudioError.invalidProject("Each slideshow needs a title.")
                }
                titleDuration = SlideshowRenderer.duration(of: slideshow)
            } else {
                let media = title.metadata
                guard media.duration.isFinite, media.duration > 0, media.duration < Double(Int64.max),
                      media.frameRate.isFinite, media.frameRate > 0, media.frameRate <= 1000,
                      media.width > 0, media.height > 0 else {
                    throw StudioError.invalidProject("The saved metadata for “\(title.name)” is invalid. Re-import that video from a valid project.")
                }
                titleDuration = media.duration
            }
            guard title.chapters.count <= 10_000 else { throw StudioError.invalidProject("Too many saved chapters in “\(title.name)”.") }
            var times = Set<Double>()
            for chapter in title.chapters {
                guard chapterIDs.insert(chapter.id).inserted, chapter.time.isFinite,
                      chapter.time >= 0, chapter.time < titleDuration,
                      times.insert(chapter.time).inserted else {
                    throw StudioError.invalidProject("The saved chapters in “\(title.name)” contain invalid times or duplicate identifiers.")
                }
            }
        }
    }
}
