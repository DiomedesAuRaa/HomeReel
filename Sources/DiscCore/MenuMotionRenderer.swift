import Foundation

public enum MenuMotionRenderer {
    public static let minimumDuration: Double = 3
    public static let maximumDuration: Double = 30

    public static func settings(_ appearance: MenuAppearance) throws -> (path: String, start: Double, duration: Double)? {
        guard let path = appearance.motionVideoPath, !path.isEmpty else { return nil }
        let start = appearance.motionStartSeconds ?? 0
        let duration = appearance.motionDurationSeconds ?? 8
        guard start.isFinite, start >= 0, duration.isFinite,
              duration >= minimumDuration, duration <= maximumDuration else {
            throw StudioError.invalidProject("Motion menu start must be nonnegative and duration must be 3–30 seconds.")
        }
        return (path, start, duration)
    }

    /// Renders a real, silent MP4 preview of the menu video with its shared foreground artwork.
    public static func renderPreview(page: MenuPage, project: StudioProject,
                                     thumbnails: [String: URL] = [:], ffmpeg: URL? = nil,
                                     ffprobe: URL? = nil, destination: URL) async throws -> URL {
        guard let appearance = project.menuAppearance,
              let motion = try settings(appearance) else {
            throw StudioError.invalidProject("Choose a motion video before creating a motion preview.")
        }
        let source = URL(fileURLWithPath: motion.path).standardizedFileURL
        guard FileManager.default.isReadableFile(atPath: source.path) else {
            throw StudioError.invalidProject("The motion menu video is missing. Relink it before previewing or exporting.")
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: source.path)
        guard let fileSize = (attributes[.size] as? NSNumber)?.int64Value, fileSize <= 2_000_000_000 else {
            throw StudioError.invalidProject("The motion menu video must be smaller than 2 GB.")
        }
        guard let ffmpeg = ffmpeg ?? ToolLocator.find("ffmpeg"),
              let ffprobe = ffprobe ?? ToolLocator.find("ffprobe") else {
            throw StudioError.missingTool("FFmpeg and ffprobe are required to render a motion menu preview.")
        }
        let info = try await inspect(source, ffprobe: ffprobe)
        guard motion.start + motion.duration <= info.duration + 0.001 else {
            throw StudioError.invalidProject("The motion menu clip does not extend through the selected start and duration.")
        }
        try validateVideoContract(info)
        let art = try await MenuRenderer.renderForeground(page: page, project: project, thumbnails: thumbnails)
        guard let overlay = art.foregroundPNG else { throw StudioError.processFailed("Menu foreground artwork was not generated.") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("homereel-motion-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let png = folder.appendingPathComponent("foreground.png")
        try overlay.write(to: png, options: .atomic)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let durationText = String(format: "%.6f", motion.duration)
        let startText = String(format: "%.6f", motion.start)
        let partial = destination.deletingLastPathComponent().appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).partial.mp4")
        defer { try? FileManager.default.removeItem(at: partial) }
        _ = try await ProcessRunner.run(ffmpeg, arguments: [
            "-hide_banner", "-nostdin", "-v", "error", "-y", "-ss", startText, "-threads", "2", "-i", source.path,
            "-loop", "1", "-framerate", "24000/1001", "-threads", "1", "-i", png.path,
            "-filter_complex_threads", "1", "-filter_complex",
            "[0:v:0]scale=1920:1080:force_original_aspect_ratio=increase,crop=1920:1080,fps=24000/1001,setsar=1,format=yuv420p[bg];[bg][1:v:0]overlay=shortest=1:format=auto,format=yuv420p[out]",
            "-map", "[out]", "-an", "-t", durationText,
            "-c:v", "libx264", "-preset", "ultrafast", "-crf", "20", "-threads", "2",
            "-pix_fmt", "yuv420p", "-color_primaries", "bt709", "-color_trc", "bt709",
            "-colorspace", "bt709", "-color_range", "tv", "-movflags", "+faststart", partial.path
        ])
        try Task.checkCancellation()
        guard FileManager.default.isReadableFile(atPath: partial.path) else {
            throw StudioError.processFailed("FFmpeg did not produce the motion menu preview.")
        }
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: partial, to: destination)
        return destination
    }

    static func validateVideoContract(_ info: VideoInfo) throws {
        guard info.width > 0, info.height > 0, info.width <= 7680, info.height <= 4320,
              Int64(info.width) * Int64(info.height) <= 33_177_600,
              info.duration.isFinite, info.duration > 0,
              info.fieldOrder == "progressive" else {
            throw StudioError.unsupported("Motion menu video must be readable progressive video.")
        }
        let highBitDepth = ["10", "12", "14", "16"].contains { info.pixelFormat.contains($0) }
        guard info.transfer == "bt709", info.primaries == "bt709", info.matrix == "bt709",
              info.range == "tv", !highBitDepth else {
            throw StudioError.unsupported("Motion menu video must be SDR BT.709, limited-range, 8-bit video. Convert it before using it as a menu background.")
        }
    }

    struct VideoInfo {
        let width: Int; let height: Int; let duration: Double; let fieldOrder: String
        let transfer: String; let primaries: String; let matrix: String; let range: String; let pixelFormat: String
    }

    static func inspect(_ url: URL, ffprobe: URL) async throws -> VideoInfo {
        let output = try await ProcessRunner.run(ffprobe, arguments: ["-v", "error", "-select_streams", "v:0",
            "-show_entries", "stream=width,height,duration,field_order,color_transfer,color_primaries,color_space,color_range,pix_fmt:format=duration",
            "-of", "json", url.path])
        guard let data = output.stdout.data(using: .utf8),
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let stream = (root["streams"] as? [[String: Any]])?.first,
              let width = stream["width"] as? Int, let height = stream["height"] as? Int,
              let format = root["format"] as? [String: Any],
              let duration = Double((stream["duration"] as? String) ?? (format["duration"] as? String ?? "")),
              duration.isFinite else {
            throw StudioError.unsupported("Could not read the motion menu video's format and duration.")
        }
        func value(_ key: String) -> String { stream[key] as? String ?? "unknown" }
        return VideoInfo(width: width, height: height, duration: duration, fieldOrder: value("field_order"),
            transfer: value("color_transfer"), primaries: value("color_primaries"), matrix: value("color_space"),
            range: value("color_range"), pixelFormat: value("pix_fmt"))
    }
}
