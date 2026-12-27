import Foundation
public struct BuildPlan: Equatable, Sendable {
    public var warnings: [String]
    public var estimatedBytes: Int64
    public var videoBitrate: Int
    public var totalDuration: Double
    public var profile: OutputProfile
    public var deinterlacePolicies: [UUID: SDDeinterlacePolicy]
}

public struct SDDeinterlacePolicy: Equatable, Sendable {
    public let fieldOrder: String
    public let inputMatrix: String
    public let assumedMatrix: Bool
    public let assumedRange: Bool
    public let standard: String
    public let width: Int
    public let height: Int
    public let frameRate: Double
    public let inputRange: String
    public var json: [String: Any] { ["version": "sd-bwdif-v2", "field_order": fieldOrder, "input_matrix": inputMatrix, "assumed_matrix": assumedMatrix, "assumed_range": assumedRange, "standard": standard, "width": width, "height": height, "frame_rate": frameRate, "input_range": inputRange] }
    public static func resolve(_ m: MediaMetadata) -> SDDeinterlacePolicy? {
        guard let order = m.fieldOrder, order == "tt" || order == "bb",
              ((m.width == 720 || m.width == 704) && (m.height == 480 || m.height == 576)),
              abs(m.width == 0 ? 0 : m.frameRate - (m.height == 480 ? 30000.0/1001 : 25)) < 0.02,
              m.rotation == 0,
              m.colorRange == nil || ["tv", "unknown", "unspecified"].contains(m.colorRange!) else { return nil }
        let matrix = m.colorSpace
        let normalized = (matrix == nil || matrix == "unknown" || matrix == "unspecified") ? "bt601" : matrix!
        guard ["smpte170m", "bt470bg", "bt601"].contains(normalized) else { return nil }
        return SDDeinterlacePolicy(fieldOrder: order, inputMatrix: normalized,
            assumedMatrix: matrix == nil || matrix == "unknown" || matrix == "unspecified",
            assumedRange: m.colorRange == nil || m.colorRange == "unknown" || m.colorRange == "unspecified",
            standard: m.height == 480 ? "ntsc" : "pal", width: m.width, height: m.height,
            frameRate: m.frameRate, inputRange: "tv")
    }
}
public enum BuildPlanner {
    public static let targetDiscBytes: Int64 = 25_000_000_000
    public static let reservedBytes: Int64 = 512_000_000
    public static let stereoPCMBitrate = 1_536_000
    public static let maximumVideoBitrate = 25_000_000
    public static let minimumVideoBitrate = 5_000_000
    public static func plan(project: StudioProject, checkFiles: Bool = true, menuMusicDurations: [String: Double] = [:]) throws -> BuildPlan {
        let targetDiscBytes = project.effectiveDiscCapacity.bytes
        func invalid(_ message: String) -> StudioError { .invalidProject(message) }
        guard project.schemaVersion == 1 else { throw invalid("Unsupported project version.") }
        guard !project.titles.isEmpty else { throw invalid("Add a video before exporting.") }
        guard project.titles.count <= 99 else { throw invalid("This alpha supports up to 99 videos per disc.") }
        guard !project.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw invalid("Give your disc a title.") }
        let menuPages = MenuGraph.make(project: project).pages
        if checkFiles, menuPages.contains(where: { MenuPageAssetsResolver.backgroundSource(pageID: $0.id, project: project) == nil }),
           let backgroundPath = project.menuAppearance?.backgroundImagePath {
            guard !backgroundPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  FileManager.default.isReadableFile(atPath: backgroundPath) else {
                throw invalid("The menu background is missing. Relink it before exporting.")
            }
        }
        if menuPages.contains(where: { project.menuPageAssets?.pages[$0.id]?.music == nil }),
           let music = project.menuAppearance?.musicPath {
            guard !music.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  FileManager.default.isReadableFile(atPath: music) else { throw invalid("The menu music is missing. Relink it before exporting.") }
        }
        var warnings = [String](), ids = Set<UUID>(), chapterIDs = Set<UUID>(), deinterlacePolicies = [UUID: SDDeinterlacePolicy]()
        var duration = 0.0
        for title in project.titles {
            guard ids.insert(title.id).inserted else { throw invalid("Duplicate video identifiers.") }
            guard !title.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw invalid("Each video needs a name.") }
            if let spec = title.slideshow {
                try SlideshowRenderer.validate(spec)
                if checkFiles {
                    for photo in spec.photos where !FileManager.default.isReadableFile(atPath: photo.sourcePath) {
                        throw invalid("Locate the missing photo “\(photo.name)”.")
                    }
                    if let path = spec.soundtrackPath, !FileManager.default.isReadableFile(atPath: path) {
                        throw invalid("The slideshow soundtrack is missing. Relink it before exporting.")
                    }
                }
                let slideshowDuration = SlideshowRenderer.duration(of: spec)
                let chapters = title.chapters.isEmpty ? SlideshowRenderer.generatedChapters(for: spec) : title.chapters
                guard slideshowDuration >= 0.1, slideshowDuration < 86400 else { throw invalid("Invalid slideshow duration for “\(title.name)”.") }
                try ChapterValidation.validate(title: VideoTitle(id: title.id, sourcePath: title.sourcePath,
                    name: title.name, metadata: MediaMetadata(duration: slideshowDuration, width: project.profile.width,
                    height: project.profile.height, frameRate: project.profile.frameRate, codec: "h264", hasAudio: spec.soundtrackPath != nil), chapters: chapters),
                    proposed: chapters, profile: project.profile)
                guard chapters.count <= 999 else { throw invalid("Too many chapters in “\(title.name)”.") }
                var previous = -1.0
                for chapter in chapters {
                    guard chapterIDs.insert(chapter.id).inserted, chapter.time > previous else {
                        throw invalid("Chapters in “\(title.name)” need distinct, increasing times.")
                    }
                    previous = chapter.time
                }
                duration += slideshowDuration
                continue
            }
            try ChapterValidation.validate(title: title, proposed: title.chapters, profile: project.profile)
            let m = title.metadata
            guard m.duration.isFinite, m.duration >= 0.1, m.duration < 86400 else { throw invalid("Invalid duration for “\(title.name)”.") }
            guard m.width > 0, m.height > 0, m.frameRate.isFinite, m.frameRate > 0 else { throw invalid("Invalid media metadata for “\(title.name)”.") }
            guard !title.sourcePath.isEmpty else { throw invalid("No source path for “\(title.name)”.") }
            if checkFiles && !FileManager.default.isReadableFile(atPath: title.sourcePath) { throw invalid("Locate the missing video “\(title.name)”.") }
            guard !m.isHDR else { throw StudioError.unsupported("“\(title.name)” is HDR. Export an SDR version first; tone mapping is not available yet.") }
            let sdPolicy = SDDeinterlacePolicy.resolve(m)
            if let order = m.fieldOrder, order != "progressive", order != "unknown", order != "unspecified" {
                guard let sdPolicy else { throw StudioError.unsupported("“\(title.name)” interlacing is outside the supported SD deinterlacing policy.") }
                deinterlacePolicies[title.id] = sdPolicy
                warnings.append("“\(title.name)” will be automatically deinterlaced from \(order == "tt" ? "top" : "bottom")-field-first SD to \(sdPolicy.standard == "ntsc" ? "59.94" : "50") frames/s and converted from BT.601 limited range to BT.709. Review the result.\(sdPolicy.assumedMatrix || sdPolicy.assumedRange ? " Untagged color/range are assumed." : "")")
            }
            if let matrix = m.colorSpace, !["bt709", "unknown", "unspecified"].contains(matrix), sdPolicy == nil {
                throw StudioError.unsupported("“\(title.name)” uses \(matrix) color. Convert to SDR Rec.709 first; this alpha does not verify that color conversion.")
            }
            if m.colorRange == "pc" || m.colorRange == "jpeg" {
                throw StudioError.unsupported("“\(title.name)” uses full-range video. Convert to video-range SDR Rec.709 before exporting.")
            }
            if project.profile == .hd1080i5994 {
                if (m.colorSpace == nil || m.colorSpace == "unknown" || m.colorSpace == "unspecified") {
                    guard sdPolicy != nil || (m.width >= 1280 && m.height >= 720) else { throw StudioError.unsupported("“\(title.name)” has untagged SD color; a verified color decision is required.") }
                    if sdPolicy == nil { warnings.append("“\(title.name)” has untagged color; BT.709 limited range is assumed. Review color and clipping before use.") }
                } else if m.colorRange == nil || m.colorRange == "unknown" || m.colorRange == "unspecified" {
                    if sdPolicy == nil { warnings.append("“\(title.name)” has untagged range; BT.709 limited range is assumed. Review color and clipping before use.") }
                }
                warnings.append("“\(title.name)” will use 1080i at 59.94 fields/s. Review motion, color and player compatibility.")
            }
            var previous = -1.0
            var frames = Set<Int>()
            for chapter in title.chapters {
                guard chapterIDs.insert(chapter.id).inserted, chapter.time.isFinite,
                      chapter.time >= 0, chapter.time < m.duration, chapter.time > previous else {
                    throw invalid("Chapters in “\(title.name)” need distinct, increasing times within the video.")
                }
                previous = chapter.time
                let frame = Int((chapter.time * project.profile.frameRate).rounded())
                guard frames.insert(frame).inserted,
                    !(chapter.time > 0 && frame == 0),
                    frame < Int(ceil(m.duration * project.profile.frameRate)) else {
                    throw invalid("Chapters in “\(title.name)” must land on distinct video frames, before the end.")
                }
            }
            guard title.chapters.count <= 999 else { throw invalid("Too many chapters in “\(title.name)”.") }
            duration += m.duration
            let effectiveRate = sdPolicy == nil ? m.frameRate : (sdPolicy!.standard == "ntsc" ? 60000.0 / 1001.0 : 50.0)
            if project.profile != .hd1080i5994 && abs(effectiveRate - project.profile.frameRate) > 0.02 {
                warnings.append("“\(title.name)” will be converted from \(String(format: "%.2f", effectiveRate)) to \(String(format: "%.3f", project.profile.frameRate)) fps. Review motion.")
            }
            let outputTemporalRate = project.profile == .hd1080i5994 ? project.profile.frameRate * 2 : project.profile.frameRate
            if sdPolicy != nil && abs(effectiveRate - outputTemporalRate) > 0.02 {
                warnings.append("“\(title.name)” will be deinterlaced to \(String(format: "%.2f", effectiveRate)) frames/s, then converted to the selected profile cadence; motion detail may be reduced.")
            }
            if m.width != project.profile.width || m.height != project.profile.height || m.rotation != 0 {
                warnings.append("“\(title.name)” will be fitted to \(project.profile.width) × \(project.profile.height), preserving its shape and rotation.")
            }
            if !m.hasAudio { warnings.append("“\(title.name)” has no audio; silence will be added.") }
        }
        // Full-song pages need more space than the former short loops. This is
        // an estimate; the final image size is also checked before publication.
        var menuBytes = 0.0
        for page in menuPages where MenuPageAssetsResolver.musicPath(pageID: page.id, project: project) != nil {
            let seconds = menuMusicDurations[page.id] ?? project.menuPageAssets?.pages[page.id]?.music?.durationSeconds ?? 60
            guard seconds.isFinite, seconds > 0, seconds <= 3601 else { throw invalid("Invalid menu music duration.") }
            let motion = MenuPageAssetsResolver.effectiveProject(pageID: page.id, project: project).menuAppearance?.motionVideoPath != nil
            menuBytes += seconds * Double((motion ? 12_000_000 : 2_000_000) + 640_000) / 8 * 1.04
        }
        let reserve = reservedBytes + Int64(ceil(menuBytes))
        let available = Double(targetDiscBytes - reserve) * 8 / duration / 1.04 - Double(stereoPCMBitrate)
        guard available.isFinite, available >= Double(minimumVideoBitrate) else { throw invalid("The videos are too long to fit on the selected disc at acceptable quality.") }
        let bitrate = Int(min(Double(maximumVideoBitrate), available).rounded(.down))
        let estimated = reserve + Int64(ceil(duration * Double(bitrate + stereoPCMBitrate) / 8 * 1.04))
        guard estimated <= targetDiscBytes else { throw invalid("The planned disc exceeds the selected capacity.") }
        return BuildPlan(warnings: warnings, estimatedBytes: estimated, videoBitrate: bitrate, totalDuration: duration, profile: project.profile, deinterlacePolicies: deinterlacePolicies)
    }
}
