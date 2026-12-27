import AppKit
import Foundation

private enum HomeReelIcon {
    static let canvas: CGFloat = 1024

    static func color(_ rgb: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(
            calibratedRed: CGFloat((rgb >> 16) & 0xff) / 255,
            green: CGFloat((rgb >> 8) & 0xff) / 255,
            blue: CGFloat(rgb & 0xff) / 255,
            alpha: alpha
        )
    }

    static func roundedRect(_ rect: NSRect, radius: CGFloat) -> NSBezierPath {
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
    }

    static func draw(in context: NSGraphicsContext) {
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        context.cgContext.setAllowsAntialiasing(true)
        context.cgContext.setShouldAntialias(true)

        NSColor.clear.setFill()
        NSRect(x: 0, y: 0, width: canvas, height: canvas).fill()

        let tile = roundedRect(NSRect(x: 32, y: 32, width: 960, height: 960), radius: 220)
        NSGradient(colors: [color(0x081427), color(0x0B2A3C), color(0x104352)])?
            .draw(in: tile, angle: 132)
        color(0x79D8D4, alpha: 0.22).setStroke()
        tile.lineWidth = 5
        tile.stroke()

        // Quiet light behind the metal disc gives the icon depth at small sizes.
        color(0x1A8391, alpha: 0.16).setFill()
        NSBezierPath(ovalIn: NSRect(x: 374, y: 258, width: 590, height: 590)).fill()

        drawDisc()
        drawFilmFrame()
    }

    private static func drawDisc() {
        let discRect = NSRect(x: 374, y: 238, width: 610, height: 610)
        let disc = NSBezierPath(ovalIn: discRect)
        NSGradient(colors: [color(0xBFEDE8), color(0x4AB7C1), color(0x17627D)])?
            .draw(in: disc, angle: 32)

        color(0xE8FFFB, alpha: 0.84).setStroke()
        disc.lineWidth = 10
        disc.stroke()

        let ringOne = NSBezierPath(ovalIn: NSRect(x: 419, y: 283, width: 520, height: 520))
        color(0xF4FFFA, alpha: 0.48).setStroke()
        ringOne.lineWidth = 4
        ringOne.stroke()

        let ringTwo = NSBezierPath(ovalIn: NSRect(x: 466, y: 330, width: 426, height: 426))
        color(0x123C57, alpha: 0.36).setStroke()
        ringTwo.lineWidth = 7
        ringTwo.stroke()

        // A broken highlight arc suggests a reflective optical surface.
        let arc = NSBezierPath()
        arc.appendArc(withCenter: NSPoint(x: 679, y: 543), radius: 267,
                      startAngle: 214, endAngle: 326, clockwise: false)
        color(0xFFF4D0, alpha: 0.82).setStroke()
        arc.lineWidth = 8
        arc.lineCapStyle = .round
        arc.stroke()

        let hub = NSBezierPath(ovalIn: NSRect(x: 595, y: 459, width: 168, height: 168))
        NSGradient(colors: [color(0xE5FAF3), color(0x65C8C7)])?.draw(in: hub, angle: 45)
        color(0xF6FFFC, alpha: 0.9).setStroke()
        hub.lineWidth = 5
        hub.stroke()

        color(0x09243A).setFill()
        NSBezierPath(ovalIn: NSRect(x: 651, y: 515, width: 56, height: 56)).fill()
    }

    private static func drawFilmFrame() {
        let frame = roundedRect(NSRect(x: 90, y: 278, width: 590, height: 468), radius: 72)
        NSGradient(colors: [color(0x52C8C3), color(0x187B91), color(0x0B405E)])?
            .draw(in: frame, angle: 90)
        color(0xB8F1E6, alpha: 0.9).setStroke()
        frame.lineWidth = 8
        frame.stroke()

        let screen = roundedRect(NSRect(x: 142, y: 342, width: 486, height: 340), radius: 38)
        NSGradient(colors: [color(0x102A43), color(0x081A30)])?.draw(in: screen, angle: 90)
        color(0x79D8D4, alpha: 0.55).setStroke()
        screen.lineWidth = 4
        screen.stroke()

        // Film perforations run along the frame's top and bottom rails.
        for x in stride(from: 137.0, through: 600.0, by: 78.0) {
            let top = roundedRect(NSRect(x: x, y: 704, width: 42, height: 20), radius: 8)
            let bottom = roundedRect(NSRect(x: x, y: 300, width: 42, height: 20), radius: 8)
            color(0x08283F, alpha: 0.72).setFill()
            top.fill()
            bottom.fill()
        }

        // The warm play mark is the brightest point and stays legible at 16 px.
        let play = NSBezierPath()
        play.move(to: NSPoint(x: 335, y: 423))
        play.line(to: NSPoint(x: 335, y: 601))
        play.line(to: NSPoint(x: 487, y: 512))
        play.close()
        NSGradient(colors: [color(0xFFE9A9), color(0xE7A84C)])?.draw(in: play, angle: 0)
        color(0xFFF4D2, alpha: 0.95).setStroke()
        play.lineWidth = 5
        play.lineJoinStyle = .round
        play.stroke()

        // Small gold cue on the lower edge ties the mark to the disc hub.
        let accent = NSBezierPath(roundedRect: NSRect(x: 150, y: 258, width: 178, height: 10),
                                  xRadius: 5, yRadius: 5)
        color(0xF0BD68, alpha: 0.9).setFill()
        accent.fill()
    }

    static func png(size: Int) throws -> Data {
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: size,
            pixelsHigh: size,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
            throw IconError.render("Could not allocate a (size)px icon canvas.")
        }
        context.cgContext.scaleBy(x: CGFloat(size) / canvas, y: CGFloat(size) / canvas)
        draw(in: context)
        guard let image = bitmap.representation(using: .png, properties: [:]) else {
            throw IconError.render("Could not encode a (size)px PNG.")
        }
        return image
    }

    static func writeIcons(to output: URL) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: output, withIntermediateDirectories: true)
        let masterURL = output.appendingPathComponent("HomeReel-1024.png")
        try png(size: 1024).write(to: masterURL, options: .atomic)

        let iconset = output.appendingPathComponent("HomeReel.iconset", isDirectory: true)
        if manager.fileExists(atPath: iconset.path) { try manager.removeItem(at: iconset) }
        try manager.createDirectory(at: iconset, withIntermediateDirectories: false)
        let entries: [(Int, String)] = [
            (16, "icon_16x16.png"), (32, "icon_16x16@2x.png"),
            (32, "icon_32x32.png"), (64, "icon_32x32@2x.png"),
            (128, "icon_128x128.png"), (256, "icon_128x128@2x.png"),
            (256, "icon_256x256.png"), (512, "icon_256x256@2x.png"),
            (512, "icon_512x512.png"), (1024, "icon_512x512@2x.png")
        ]
        for (size, filename) in entries {
            try png(size: size).write(to: iconset.appendingPathComponent(filename), options: .atomic)
        }

        let icns = output.appendingPathComponent("HomeReel.icns")
        if manager.fileExists(atPath: icns.path) { try manager.removeItem(at: icns) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
        process.arguments = ["-c", "icns", iconset.path, "-o", icns.path]
        process.standardInput = FileHandle.nullDevice
        let errors = Pipe()
        process.standardError = errors
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let detail = String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw IconError.render("iconutil could not create HomeReel.icns. \(detail)")
        }
    }
}

private enum IconError: Error, LocalizedError {
    case render(String)
    var errorDescription: String? {
        if case .render(let message) = self { return message }
        return "Icon generation failed."
    }
}

func outputDirectory(from arguments: [String]) throws -> URL {
    guard arguments.count <= 1 else {
        throw IconError.render("Usage: swift generate-icon.swift [output-directory]")
    }
    if let path = arguments.first {
        return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
    }
    return URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        .appendingPathComponent("assets/branding", isDirectory: true)
}

do {
    let output = try outputDirectory(from: Array(CommandLine.arguments.dropFirst()))
    try HomeReelIcon.writeIcons(to: output)
    print("Wrote transparent HomeReel PNG, iconset, and ICNS to \(output.path)")
} catch {
    FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
    exit(1)
}
