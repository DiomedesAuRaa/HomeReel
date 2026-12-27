import Foundation

public enum ToolLocator {
    /// A packaged runtime is authoritative when present. Development overrides
    /// can select individual executables explicitly.
    public static var bundledRuntime: URL? {
        guard let root = Bundle.main.resourceURL?.appendingPathComponent("runtime", isDirectory: true),
              FileManager.default.fileExists(atPath: root.path) else { return nil }
        return root
    }

    public static func find(_ name: String) -> URL? {
        let overrideKey = ["ffmpeg": "DISCSTUDIO_FFMPEG", "ffprobe": "DISCSTUDIO_FFPROBE",
                           "python3": "DISCSTUDIO_PYTHON"][name]
        if let key = overrideKey, let path = ProcessInfo.processInfo.environment[key] {
            let url = URL(fileURLWithPath: path)
            return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
        }
        if let runtime = bundledRuntime, ["python3", "ffmpeg", "ffprobe"].contains(name) {
            let url = runtime.appendingPathComponent("bin", isDirectory: true).appendingPathComponent(name)
            return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
        }
        let paths = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
            + ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
        return paths.map { URL(fileURLWithPath: $0).appendingPathComponent(name) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }
}

public struct ProcessOutput: Sendable {
    public var stdout: String
    public var stderr: String
}

private final class RunningProcess: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false
    func launch(_ value: Process) throws {
        lock.lock(); defer { lock.unlock() }
        if cancelled { throw CancellationError() }
        process = value
        try value.run()
    }
    func cancel() {
        lock.lock(); defer { lock.unlock() }
        cancelled = true
        if let process, process.isRunning { process.terminate() }
    }
    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }
}

/// Uses files for subprocess output so verbose tools cannot deadlock full pipes.
public enum ProcessRunner {
    public static func run(_ executable: URL, arguments: [String], currentDirectory: URL? = nil) async throws -> ProcessOutput {
        let running = RunningProcess()
        return try await withTaskCancellationHandler(operation: {
            let result = try await Task.detached(priority: .utility) {
                try Task.checkCancellation()
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: folder) }
                let outURL = folder.appendingPathComponent("stdout")
                let errURL = folder.appendingPathComponent("stderr")
                FileManager.default.createFile(atPath: outURL.path, contents: nil)
                FileManager.default.createFile(atPath: errURL.path, contents: nil)
                let out = try FileHandle(forWritingTo: outURL)
                let err = try FileHandle(forWritingTo: errURL)
                defer { try? out.close(); try? err.close() }
                let process = Process()
                process.executableURL = executable; process.arguments = arguments
                process.currentDirectoryURL = currentDirectory
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = out; process.standardError = err
                try running.launch(process)
                process.waitUntilExit()
                if running.isCancelled { throw CancellationError() }
                let stdout = (try? String(contentsOf: outURL, encoding: .utf8)) ?? ""
                let stderr = (try? String(contentsOf: errURL, encoding: .utf8)) ?? ""
                guard process.terminationStatus == 0 else {
                    throw StudioError.processFailed("\(executable.lastPathComponent) failed (\(process.terminationStatus)).\n\(stderr.suffix(6000))")
                }
                return ProcessOutput(stdout: stdout, stderr: stderr)
            }.value
            try Task.checkCancellation()
            return result
        }, onCancel: { running.cancel() })
    }
}

public enum MediaProbe {
    public static func inspect(_ url: URL) async throws -> MediaMetadata {
        guard let ffprobe = ToolLocator.find("ffprobe") else {
            throw StudioError.missingTool("ffprobe was not found. Install FFmpeg to import videos.")
        }
        let output = try await ProcessRunner.run(ffprobe, arguments: [
            "-v", "error", "-show_format", "-show_streams", "-of", "json", url.path
        ])
        guard let data = output.stdout.data(using: .utf8),
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let streams = root["streams"] as? [[String: Any]],
              let video = streams.first(where: {
                  ($0["codec_type"] as? String) == "video"
                  && (($0["disposition"] as? [String: Any])?["attached_pic"] as? Int ?? 0) == 0
              }) else {
            throw StudioError.unsupported("No playable video stream was found in \(url.lastPathComponent).")
        }
        func double(_ value: Any?) -> Double? {
            if let text = value as? String { return Double(text) }
            return (value as? NSNumber)?.doubleValue
        }
        func rational(_ value: Any?) -> Double? {
            guard let text = value as? String else { return nil }
            let parts = text.split(separator: "/").compactMap { Double($0) }
            guard parts.count == 2, parts[1] != 0 else { return nil }
            return parts[0] / parts[1]
        }
        let ticks = double(video["duration_ts"])
        let base = rational(video["time_base"])
        var videoDuration = (ticks != nil && base != nil) ? ticks! * base! : double(video["duration"])
        if videoDuration == nil || !(videoDuration!.isFinite && videoDuration! > 0) {
            // Some containers omit per-stream duration. Measure this video
            // stream's packets instead of extending it to trailing audio.
            let packets = try await ProcessRunner.run(ffprobe, arguments: [
                "-v", "error", "-select_streams", "V:0", "-show_entries", "packet=pts_time,duration_time",
                "-of", "csv=p=0", url.path
            ])
            let rate = rational(video["avg_frame_rate"]) ?? rational(video["r_frame_rate"]) ?? 0
            var start = Double.infinity, end = -Double.infinity
            for line in packets.stdout.split(separator: "\n") {
                let values = line.split(separator: ",", omittingEmptySubsequences: false)
                guard let first = values.first, let pts = Double(first), pts.isFinite else { continue }
                let step = values.count > 1 ? (Double(values[1]) ?? (rate > 0 ? 1/rate : 0)) : (rate > 0 ? 1/rate : 0)
                guard step.isFinite, step > 0 else { continue }
                start = min(start, pts); end = max(end, pts + step)
            }
            videoDuration = start.isFinite && end.isFinite ? end - start : nil
        }
        guard let duration = videoDuration,
              duration.isFinite, duration > 0 else {
            throw StudioError.unsupported("Could not determine the duration of \(url.lastPathComponent).")
        }
        let rateText = video["avg_frame_rate"] as? String ?? video["r_frame_rate"] as? String ?? "0/1"
        let parts = rateText.split(separator: "/").compactMap { Double($0) }
        let fps = parts.count == 2 && parts[1] != 0 ? parts[0] / parts[1] : (Double(rateText) ?? 0)
        let transfer = video["color_transfer"] as? String ?? ""
        let sideData = video["side_data_list"] as? [[String: Any]] ?? []
        let rotation = sideData.compactMap { double($0["rotation"]) }.first
            ?? double((video["tags"] as? [String: Any])?["rotate"]) ?? 0
        return MediaMetadata(duration: duration, width: video["width"] as? Int ?? 0,
            height: video["height"] as? Int ?? 0, frameRate: fps,
            codec: video["codec_name"] as? String ?? "unknown",
            hasAudio: streams.contains { ($0["codec_type"] as? String) == "audio" },
            isHDR: ["smpte2084", "arib-std-b67"].contains(transfer),
            rotation: rotation.isFinite && abs(rotation) < 36000 ? Int(rotation) : 0,
            fieldOrder: video["field_order"] as? String, colorSpace: video["color_space"] as? String,
            colorRange: video["color_range"] as? String)
    }
}
