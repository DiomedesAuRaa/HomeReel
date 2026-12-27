import AppKit
import Foundation
import ImageIO

public struct MenuButtonPlacement: Codable, Equatable, Sendable {
    public let buttonID: String
    public let x: Int
    public let y: Int
    public let width: Int
    public let height: Int
    public init(buttonID: String, x: Int, y: Int, width: Int, height: Int) {
        self.buttonID = buttonID; self.x = x; self.y = y
        self.width = width; self.height = height
    }
}

public struct MenuButtonArtwork: Equatable, Sendable {
    public let buttonID: String
    public let x: Int
    public let y: Int
    public let width: Int
    public let height: Int
    public let selectionPNG: Data
}

public struct MenuArtwork: Equatable, Sendable {
    public let backgroundPNG: Data
    public let buttons: [MenuButtonArtwork]
    public let foregroundPNG: Data?
}

/// Shared menu layout and artwork for the interactive preview and BD-J-free HDMV export.
public enum MenuRenderer {
    public static let canvasWidth = 1920
    public static let canvasHeight = 1080

    public static func thumbnailKey(page: MenuPage, button: MenuButton) -> String {
        "\(page.id)/\(button.id)"
    }

    public static func layout(page: MenuPage, project: StudioProject) -> [MenuButtonPlacement] {
        let appearance = project.menuAppearance
        guard appearance?.layout == .sceneGallery else {
            return page.buttons.enumerated().map { index, button in
                MenuButtonPlacement(buttonID: button.id, x: 120, y: 246 + index * 76,
                                    width: 1680, height: 64)
            }
        }
        if appearance?.featuredHome == true, page.id == "home" {
            return page.buttons.enumerated().map { index, button in
                if index == 0 {
                    return MenuButtonPlacement(buttonID: button.id, x: 520, y: 220, width: 880, height: 430)
                }
                if index <= 4 {
                    return MenuButtonPlacement(buttonID: button.id, x: 104 + (index - 1) * 436,
                                               y: 704, width: 404, height: 245)
                }
                return MenuButtonPlacement(buttonID: button.id, x: 700, y: 971, width: 520, height: 56)
            }
        }
        let tileIDs = Set(page.buttons.filter { isGalleryTile($0) }.map(\.id))
        var tileIndex = 0
        var navIndex = 0
        return page.buttons.map { button in
            if tileIDs.contains(button.id) {
                let column = tileIndex % 3, row = tileIndex / 3
                tileIndex += 1
                return MenuButtonPlacement(buttonID: button.id, x: 120 + column * 580,
                    y: 270 + row * 300, width: 520, height: 250)
            }
            defer { navIndex += 1 }
            return MenuButtonPlacement(buttonID: button.id, x: 120 + (navIndex % 3) * 580,
                y: 900 + (navIndex / 3) * 72, width: 520, height: 56)
        }
    }

    public static func render(page: MenuPage, project: StudioProject,
                              thumbnails: [String: URL] = [:]) async throws -> MenuArtwork {
        try await Task.detached(priority: .userInitiated) {
            try renderSynchronously(page: page, project: project, thumbnails: thumbnails, motionOverlay: false)
        }.value
    }

    /// Transparent text and thumbnail layer for motion-menu compositing. Uses the poster's exact geometry.
    public static func renderForeground(page: MenuPage, project: StudioProject,
                                        thumbnails: [String: URL] = [:]) async throws -> MenuArtwork {
        try await Task.detached(priority: .userInitiated) {
            try renderSynchronously(page: page, project: project, thumbnails: thumbnails, motionOverlay: true)
        }.value
    }

    private static func renderSynchronously(page: MenuPage, project: StudioProject,
                                            thumbnails: [String: URL], motionOverlay: Bool) throws -> MenuArtwork {
        let placements = layout(page: page, project: project)
        let placementByID = Dictionary(uniqueKeysWithValues: placements.map { ($0.buttonID, $0) })
        let size = NSSize(width: canvasWidth, height: canvasHeight)
        let background = try bitmap(size: size) {
            if motionOverlay {
                NSColor.black.withAlphaComponent(0.48).setFill()
                NSRect(origin: .zero, size: size).fill()
            } else if let path = MenuPageAssetsResolver.backgroundPath(pageID: page.id, project: project) {
                let image = try boundedBackground(path: path)
                draw(image: image, in: NSRect(origin: .zero, size: size), clippedTo: size)
                NSColor.black.withAlphaComponent(0.60).setFill()
                NSRect(origin: .zero, size: size).fill()
            } else {
                let colors = legacyColors(project.theme)
                NSGradient(colors: colors)?.draw(in: NSRect(origin: .zero, size: size), angle: 35)
            }
            let textColor = NSColor.white
            drawText(project.name.uppercased(), in: NSRect(x: 140, y: 950, width: 1640, height: 40),
                     size: 22, project: project, color: textColor, weight: .medium)
            drawText(page.title, in: NSRect(x: 136, y: 850, width: 1640, height: 90),
                     size: 58, project: project, color: textColor, weight: .semibold)
            let gallery = project.menuAppearance?.layout == .sceneGallery
            for button in page.buttons {
                guard let place = placementByID[button.id] else { continue }
                let rect = cocoaRect(place)
                let isTile = gallery && isGalleryTile(button)
                if isTile, let url = MenuPageAssetsResolver.thumbnailURLs(pageID: page.id, project: project)[thumbnailKey(page: page, button: button)] ?? thumbnails[thumbnailKey(page: page, button: button)],
                   let image = try? boundedBackground(path: url.path) {
                    draw(image: image, in: rect, clippedTo: size)
                    NSColor.black.withAlphaComponent(0.68).setFill()
                    NSRect(x: rect.minX, y: rect.minY, width: rect.width, height: min(72, rect.height)).fill()
                } else if isTile {
                    accentColor(project).withAlphaComponent(0.24).setFill(); rect.fill()
                }
                let labelHeight: CGFloat = isTile ? 52 : 48
                let labelRect: NSRect
                if isTile {
                    labelRect = NSRect(x: rect.minX + 22, y: rect.minY + 10,
                                       width: max(1, rect.width - 44), height: labelHeight)
                } else if project.menuAppearance == nil {
                    labelRect = NSRect(x: 154, y: canvasHeight - place.y - 50,
                                       width: 1580, height: 44)
                } else {
                    labelRect = NSRect(x: rect.minX + 22,
                        y: rect.minY + (rect.height - labelHeight) / 2,
                        width: max(1, rect.width - 44), height: labelHeight)
                }
                drawText(button.label, in: labelRect, size: isTile ? 27 : 30,
                         project: project, color: .white, weight: .medium)
            }
        }
        var renderedButtons = [MenuButtonArtwork]()
        for place in placements {
            let selection = try bitmap(size: NSSize(width: place.width, height: place.height)) {
                let rect = NSRect(x: 2, y: 2, width: CGFloat(place.width - 4), height: CGFloat(place.height - 4))
                let radius: CGFloat = project.menuAppearance == nil ? 12 : 14
                let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
                accentColor(project).withAlphaComponent(project.menuAppearance == nil ? 0.18 : 0.17).setFill(); path.fill()
                accentColor(project).setStroke(); path.lineWidth = place.height > 100 ? 5 : 3; path.stroke()
            }
            renderedButtons.append(MenuButtonArtwork(buttonID: place.buttonID, x: place.x, y: place.y,
                width: place.width, height: place.height, selectionPNG: selection))
        }
        return MenuArtwork(backgroundPNG: background, buttons: renderedButtons,
                           foregroundPNG: motionOverlay ? background : nil)
    }

    private static func isGalleryTile(_ button: MenuButton) -> Bool {
        switch button.action {
        case .playTitle: return true
        case .showPage:
            return UUID(uuidString: button.id) != nil
        case .playAll: return false
        }
    }

    private static func cocoaRect(_ place: MenuButtonPlacement) -> NSRect {
        NSRect(x: place.x, y: canvasHeight - place.y - place.height,
               width: place.width, height: place.height)
    }

    private static func bitmap(size: NSSize, draw: () throws -> Void) throws -> Data {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width),
            pixelsHigh: Int(size.height), bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0),
            let context = NSGraphicsContext(bitmapImageRep: rep) else {
            throw StudioError.processFailed("Could not create menu artwork.")
        }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        NSColor.clear.setFill(); NSRect(origin: .zero, size: size).fill()
        try draw()
        context.flushGraphics()
        guard let data = rep.representation(using: .png, properties: [:]) else {
            throw StudioError.processFailed("Could not encode menu artwork.")
        }
        return data
    }

    private static func boundedBackground(path: String) throws -> NSImage {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let bytes = (attrs[.size] as? NSNumber)?.int64Value, bytes <= 64 * 1024 * 1024 else {
            throw StudioError.invalidProject("The menu background image must be smaller than 64 MB.")
        }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, Int64(width) * Int64(height) <= 60_000_000 else {
            throw StudioError.invalidProject("The menu background image must decode to at most 60 megapixels.")
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 3840
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw StudioError.invalidProject("Could not decode the menu background image.")
        }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }

    private static func draw(image: NSImage, in rect: NSRect, clippedTo canvas: NSSize) {
        let source = image.size
        let scale = max(rect.width / max(1, source.width), rect.height / max(1, source.height))
        let width = source.width * scale, height = source.height * scale
        let drawRect = NSRect(x: rect.midX - width / 2, y: rect.midY - height / 2,
                              width: width, height: height)
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: rect).addClip()
        NSBezierPath(rect: NSRect(origin: .zero, size: canvas)).addClip()
        image.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1,
                   respectFlipped: false, hints: nil)
        NSGraphicsContext.restoreGraphicsState()
    }

    private static func drawText(_ value: String, in rect: NSRect, size: CGFloat,
                                 project: StudioProject, color: NSColor,
                                 weight: NSFont.Weight) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let baseFont = NSFont.systemFont(ofSize: size,
                                         weight: project.menuAppearance == nil ? .medium : weight)
        let design: NSFontDescriptor.SystemDesign = project.menuAppearance?.titleFont == .serif ? .serif : .default
        let font = baseFont.fontDescriptor.withDesign(design).flatMap { NSFont(descriptor: $0, size: size) } ?? baseFont
        (value as NSString).draw(in: rect, withAttributes: [
            .font: font, .foregroundColor: color, .paragraphStyle: paragraph
        ])
    }

    private static func legacyColors(_ theme: MenuTheme) -> [NSColor] {
        switch theme {
        case .midnight: return [.init(calibratedRed: 0.04, green: 0.08, blue: 0.16, alpha: 1), .init(calibratedRed: 0.12, green: 0.25, blue: 0.36, alpha: 1)]
        case .forest: return [.init(calibratedRed: 0.04, green: 0.15, blue: 0.12, alpha: 1), .init(calibratedRed: 0.12, green: 0.32, blue: 0.24, alpha: 1)]
        case .paper: return [.init(calibratedRed: 0.23, green: 0.19, blue: 0.15, alpha: 1), .init(calibratedRed: 0.5, green: 0.4, blue: 0.29, alpha: 1)]
        }
    }

    private static func accentColor(_ project: StudioProject) -> NSColor {
        switch project.menuAppearance?.accent ?? .gold {
        case .gold: return .init(calibratedRed: 1, green: 0.8, blue: 0.4, alpha: 1)
        case .teal: return .init(calibratedRed: 0.18, green: 0.82, blue: 0.76, alpha: 1)
        case .coral: return .init(calibratedRed: 1, green: 0.42, blue: 0.38, alpha: 1)
        case .blue: return .init(calibratedRed: 0.35, green: 0.62, blue: 1, alpha: 1)
        }
    }
}

public enum MenuThumbnailExtractor {
    public static func extract(title: VideoTitle, at seconds: Double, ffmpeg: URL? = nil,
                               destination: URL) async throws -> URL {
        guard seconds.isFinite, seconds >= 0, seconds < title.duration else {
            throw StudioError.invalidProject("Thumbnail time is outside “\(title.name)”.")
        }
        if let spec = title.slideshow {
            try SlideshowRenderer.validate(spec)
            let starts = SlideshowRenderer.timelineStarts(of: spec)
            let photoIndex = starts.lastIndex(where: { $0 <= seconds }) ?? 0
            let photo = spec.photos[photoIndex]
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            return try SlideshowRenderer.prepare(photo: photo, fit: spec.fit, profile: .hd720p50,
                                                 destination: destination)
        }
        guard let ffmpeg else { throw StudioError.missingTool("FFmpeg is required to extract a video thumbnail.") }
        let source = URL(fileURLWithPath: title.sourcePath).resolvingSymlinksInPath().standardizedFileURL
        let output = destination.resolvingSymlinksInPath().standardizedFileURL
        guard source != output else { throw StudioError.invalidProject("A thumbnail cannot overwrite its source video.") }
        let inputFPS = title.metadata.frameRate.isFinite && title.metadata.frameRate > 0
            ? title.metadata.frameRate : 24
        let latestFrame = max(0, title.duration - 1 / inputFPS)
        let extractionTime = min(seconds, latestFrame)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        _ = try await ProcessRunner.run(ffmpeg, arguments: [
            "-hide_banner", "-nostdin", "-v", "error", "-y",
            "-ss", String(format: "%.6f", extractionTime), "-i", source.path,
            "-map", "0:V:0", "-frames:v", "1",
            "-vf", "scale=480:270:force_original_aspect_ratio=increase,crop=480:270,format=rgb24",
            "-threads", "1", "-f", "image2", destination.path
        ])
        guard FileManager.default.isReadableFile(atPath: destination.path) else {
            throw StudioError.processFailed("Could not extract a scene thumbnail from “\(title.name)”.")
        }
        return destination
    }
}
