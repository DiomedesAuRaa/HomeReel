import AppKit
import Foundation
import ImageIO

/// Shared bounded image preparation and slideshow video renderer.
public enum SlideshowRenderer {
    public static let maximumPhotos = 50
    public static let crossfadeDuration = 0.5
    public static let maximumPhotoDuration = 600.0
    public static let maximumImagePixels = 80_000_000

    /// Produces a profile-sized PNG using ImageIO downsampling before decoding into memory.
    public static func prepare(photo: SlideshowPhoto, fit: SlideshowFit, profile: OutputProfile,
                               destination: URL) throws -> URL {
        try Task.checkCancellation()
        let source = URL(fileURLWithPath: photo.sourcePath)
        guard FileManager.default.isReadableFile(atPath: source.path) else {
            throw StudioError.invalidProject("The photo “\(photo.name)” is missing. Relink it before exporting.")
        }
        guard let sourceImage = CGImageSourceCreateWithURL(source as CFURL, nil) else {
            throw StudioError.unsupported("Could not open photo “\(photo.name)”.")
        }
        let properties = CGImageSourceCopyPropertiesAtIndex(sourceImage, 0, nil) as? [CFString: Any]
        let width = (properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let height = (properties?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        guard width > 0, height > 0, width <= maximumImagePixels / height else {
            throw StudioError.unsupported("The photo “\(photo.name)” is invalid or exceeds the 80 megapixel safety limit.")
        }
        guard let image = CGImageSourceCreateThumbnailAtIndex(sourceImage, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: max(profile.width, profile.height),
                kCGImageSourceCreateThumbnailWithTransform: true
              ] as CFDictionary) else {
            throw StudioError.unsupported("Could not decode photo “\(photo.name)”.")
        }
        let canvas = NSSize(width: profile.width, height: profile.height)
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: profile.width, pixelsHigh: profile.height,
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
            throw StudioError.processFailed("Could not create a working image for photo “\(photo.name)”.")
        }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        NSColor.black.setFill(); NSRect(origin: .zero, size: canvas).fill()
        let iw = CGFloat(image.width), ih = CGFloat(image.height)
        let scale = fit == .fit ? min(canvas.width / iw, canvas.height / ih) : max(canvas.width / iw, canvas.height / ih)
        let rect = NSRect(x: (canvas.width - iw * scale) / 2, y: (canvas.height - ih * scale) / 2,
                          width: iw * scale, height: ih * scale)
        NSImage(cgImage: image, size: NSSize(width: iw, height: ih)).draw(in: rect)
        context.flushGraphics()
        guard let data = bitmap.representation(using: .png, properties: [:]) else {
            throw StudioError.processFailed("Could not prepare photo “\(photo.name)”.")
        }
        try data.write(to: destination, options: .atomic)
        return destination
    }

    /// Renders a complete slideshow into a temporary profile-sized H.264 source for the existing authoring path.
    public static func render(spec: SlideshowSpec, profile: OutputProfile, destination: URL,
                              progress: @escaping @Sendable (String) -> Void = { _ in }) async throws -> URL {
        try validate(spec)
        guard let ffmpeg = ToolLocator.find("ffmpeg") else { throw StudioError.missingTool("FFmpeg is required to render a slideshow.") }
        let workingDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("homereel-slideshow-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: workingDirectory, withIntermediateDirectories: true)
        var prepared = [URL]()
        do {
            for (index, photo) in spec.photos.enumerated() {
                try Task.checkCancellation()
                progress("Preparing photo \(index + 1)/\(spec.photos.count): \(photo.name)")
                let url = workingDirectory.appendingPathComponent(String(format: "photo-%03d.png", index))
                _ = try prepare(photo: photo, fit: spec.fit, profile: profile, destination: url)
                prepared.append(url)
            }
            var args = ["-v", "error", "-nostdin", "-y"]
            for (index, photo) in spec.photos.enumerated() {
                args += ["-loop", "1", "-framerate", profile.frameRateArgument,
                         "-t", String(photo.duration), "-i", prepared[index].path]
            }
            var graph = [String]()
            for index in spec.photos.indices {
                graph.append("[\(index):v]fps=\(profile.frameRateArgument),scale=in_range=pc:out_range=tv:out_color_matrix=bt709,format=yuv420p,settb=AVTB[v\(index)]")
            }
            let outputLabel: String
            if spec.photos.count == 1 { outputLabel = "v0" }
            else if spec.transition == .cut {
                graph.append(spec.photos.indices.map { "[v\($0)]" }.joined() + "concat=n=\(spec.photos.count):v=1:a=0[outv]")
                outputLabel = "outv"
            } else {
                var elapsed = spec.photos[0].duration
                var prior = "v0"
                for index in 1..<spec.photos.count {
                    let label = "x\(index)"
                    graph.append("[\(prior)][v\(index)]xfade=transition=fade:duration=\(crossfadeDuration):offset=\(max(0, elapsed - crossfadeDuration))[\(label)]")
                    elapsed += spec.photos[index].duration - crossfadeDuration
                    prior = label
                }
                outputLabel = prior
            }
            let total = spec.photos.reduce(0.0) { $0 + $1.duration } -
                (spec.transition == .crossfade ? Double(max(0, spec.photos.count - 1)) * crossfadeDuration : 0)
            if let soundtrack = spec.soundtrackPath {
                guard FileManager.default.isReadableFile(atPath: soundtrack) else {
                    throw StudioError.invalidProject("The slideshow soundtrack is missing. Relink it before exporting.")
                }
                args += ["-stream_loop", "-1", "-i", soundtrack]
            }
            args += ["-filter_complex_threads", "1", "-filter_complex", graph.joined(separator: ";"), "-map", "[\(outputLabel)]"]
            if spec.soundtrackPath != nil { args += ["-map", "\(spec.photos.count):a:0", "-af", "aresample=48000,apad"] }
            else { args += ["-an"] }
            args += ["-t", String(total), "-c:v", "libx264", "-preset", "ultrafast",
                     "-crf", "18", "-pix_fmt", "yuv420p", "-movflags", "+faststart", destination.path]
            progress("Rendering slideshow video…")
            _ = try await ProcessRunner.run(ffmpeg, arguments: args)
            try? FileManager.default.removeItem(at: workingDirectory)
            return destination
        } catch {
            try? FileManager.default.removeItem(at: workingDirectory)
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    public static func generatedChapters(for spec: SlideshowSpec) -> [Chapter] {
        zip(spec.photos, timelineStarts(of: spec)).map { photo, start in Chapter(name: photo.name, time: start) }
    }

    public static func timelineStarts(of spec: SlideshowSpec) -> [Double] {
        var time = 0.0
        return spec.photos.enumerated().map { index, photo in
            defer { time += photo.duration - (spec.transition == .crossfade && index < spec.photos.count - 1 ? crossfadeDuration : 0) }
            return time
        }
    }

    public static func duration(of spec: SlideshowSpec) -> Double {
        spec.photos.reduce(0) { $0 + $1.duration } -
            (spec.transition == .crossfade ? Double(max(0, spec.photos.count - 1)) * crossfadeDuration : 0)
    }

    public static func validate(_ spec: SlideshowSpec) throws {
        guard !spec.photos.isEmpty, spec.photos.count <= maximumPhotos else {
            throw StudioError.invalidProject("A slideshow must contain 1–50 photos.")
        }
        var ids = Set<UUID>(), paths = Set<String>(), total = 0.0
        for photo in spec.photos {
            guard ids.insert(photo.id).inserted, !photo.sourcePath.isEmpty,
                  !photo.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  photo.duration.isFinite, photo.duration >= 1, photo.duration <= maximumPhotoDuration else {
                throw StudioError.invalidProject("Each slideshow photo needs a unique ID, name, path, and duration from 1 to 600 seconds.")
            }
            paths.insert(URL(fileURLWithPath: photo.sourcePath).standardizedFileURL.path)
            total += photo.duration
        }
        guard paths.count == spec.photos.count else { throw StudioError.invalidProject("A slideshow cannot include the same photo more than once.") }
        total -= spec.transition == .crossfade ? Double(max(0, spec.photos.count - 1)) * crossfadeDuration : 0
        guard total.isFinite, total >= 1, total < 86400 else { throw StudioError.invalidProject("The slideshow duration must be under 24 hours.") }
    }
}
