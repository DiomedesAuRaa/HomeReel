import Foundation

/// Resolved runtime inputs. Tests may inject exact paths; nil is treated as missing.
public struct RuntimePreflightTools: Sendable {
    public var python: URL?
    public var ffmpeg: URL?
    public var ffprobe: URL?
    public var bundledPackages: URL?
    public var developmentPackages: URL?

    public init(python: URL?, ffmpeg: URL?, ffprobe: URL?, bundledPackages: URL?, developmentPackages: URL?) {
        self.python = python
        self.ffmpeg = ffmpeg
        self.ffprobe = ffprobe
        self.bundledPackages = bundledPackages
        self.developmentPackages = developmentPackages
    }
}

public struct RuntimePreflightReport: Sendable {
    public let pythonPath: String
    public let pythonVersion: String
    public let packagePath: String
    public let bdmvkitVersion: String
    public let udfkitVersion: String
    public let ffmpegPath: String
    public let ffmpegVersion: String
    public let ffprobePath: String
    public let ffprobeVersion: String
    public let requiredEncoders: [String]
    public let requiredFilters: [String]

    public var details: String {
        [
            "Authoring setup is ready.",
            "Python \(pythonVersion): \(pythonPath)",
            "Authoring packages: \(packagePath)",
            "bdmvkit \(bdmvkitVersion) · udfkit \(udfkitVersion)",
            "FFmpeg: \(ffmpegVersion) · \(ffmpegPath)",
            "Encoders: \(requiredEncoders.joined(separator: ", ")) · filters: \(requiredFilters.joined(separator: ", "))",
            "Additional FFmpeg support: scale reset_sar option · lavfi input device",
            "FFprobe: \(ffprobeVersion) · \(ffprobePath)"
        ].joined(separator: "\n")
    }
}

/// Checks the exact local authoring runtime used by the exporter. Python runs
/// with `-B`; the check imports packages but never writes bytecode into a bundle.
public enum RuntimePreflight {
    private static let requiredEncoders = ["libx264", "pcm_bluray"]
    private static let requiredFilters = ["scale", "pad", "setsar", "fps", "format", "apad", "anullsrc", "bwdif"]

    public static func check() async throws -> RuntimePreflightReport {
        let hasPythonOverride = ProcessInfo.processInfo.environment["DISCSTUDIO_PYTHON"] != nil
        let python: URL?
        if hasPythonOverride || ToolLocator.bundledRuntime != nil {
            python = ToolLocator.find("python3")
        } else {
            python = ["python3.14", "python3.13", "python3.12", "python3.11", "python3"].compactMap(ToolLocator.find).first
        }
        let configuredPackages = ProcessInfo.processInfo.environment["DISCSTUDIO_PACKAGES"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
        let tools = RuntimePreflightTools(
            python: python,
            ffmpeg: ToolLocator.find("ffmpeg"),
            ffprobe: ToolLocator.find("ffprobe"),
            bundledPackages: configuredPackages ?? Bundle.main.resourceURL?.appendingPathComponent("python-packages", isDirectory: true),
            developmentPackages: configuredPackages == nil ? developmentPackages() : nil
        )
        return try await check(using: tools)
    }

    /// Locate a development checkout from the working directory or executable.
    /// Installed apps use their resource folder and need no checkout.
    private static func developmentPackages() -> URL? {
        let manager = FileManager.default
        let starts = [
            URL(fileURLWithPath: manager.currentDirectoryPath, isDirectory: true),
            Bundle.main.executableURL?.deletingLastPathComponent()
        ].compactMap { $0 }
        for start in starts {
            var directory = start.standardizedFileURL
            while directory.path != "/" {
                let candidate = directory.appendingPathComponent(".tools/python-packages", isDirectory: true)
                if manager.fileExists(atPath: candidate.appendingPathComponent("bdmvkit").path) {
                    return candidate
                }
                let parent = directory.deletingLastPathComponent()
                guard parent.path != directory.path else { break }
                directory = parent
            }
        }
        return nil
    }

    public static func check(using tools: RuntimePreflightTools) async throws -> RuntimePreflightReport {
        guard let python = executable(tools.python) else {
            throw StudioError.missingTool("Python 3.11 or newer was not found. Install Python 3.11+ or set DISCSTUDIO_PYTHON to its executable.")
        }
        guard let ffmpeg = executable(tools.ffmpeg) else {
            throw StudioError.missingTool("FFmpeg was not found. Install an FFmpeg build that includes libx264 and Blu-ray PCM audio support, then make ffmpeg available on PATH.")
        }
        guard let ffprobe = executable(tools.ffprobe) else {
            throw StudioError.missingTool("ffprobe was not found. Install FFmpeg with ffprobe available on PATH.")
        }

        // Match AuthoringEngine's package resolution: prefer a bundled package
        // root if it contains bdmvkit; otherwise use the project-local setup.
        let packageRoot = [tools.bundledPackages, tools.developmentPackages]
            .compactMap { $0 }
            .first { FileManager.default.fileExists(atPath: $0.appendingPathComponent("bdmvkit").path) }
        guard let packageRoot else {
            throw StudioError.missingTool("Blu-ray authoring packages were not found. Use the packaged app, or run `bash scripts/setup-authoring.sh` in a checkout and set DISCSTUDIO_PACKAGES to the installed package folder.")
        }

        let pythonScript = #"""
        import importlib.metadata as metadata
        import platform, sys
        from pathlib import Path
        packages = sys.argv[1]
        package_root = Path(packages).resolve()
        if sys.version_info < (3, 11):
            raise RuntimeError("Python 3.11 or newer is required; found " + sys.version.split()[0])
        sys.path.insert(0, packages)
        for name, expected in (("bdmvkit", "0.7.0"), ("udfkit", "0.1.0")):
            distribution = metadata.distribution(name)
            found = distribution.version
            if found != expected:
                raise RuntimeError(f"{name} {expected} is required; found {found}")
            distribution_root = Path(distribution.locate_file("")).resolve()
            if package_root not in distribution_root.parents and distribution_root != package_root:
                raise RuntimeError(f"{name} metadata loaded outside selected package folder: {distribution_root}")
        from bdmvkit import Disc, MenuButton
        from bdmvkit import encode, formats
        from udfkit.bluray import write_image
        import bdmvkit, bdmvkit.disc, bdmvkit.encode, bdmvkit.formats
        import udfkit, udfkit.bluray
        for module in (bdmvkit, bdmvkit.disc, bdmvkit.encode, bdmvkit.formats, udfkit, udfkit.bluray):
            module_path = Path(module.__file__).resolve()
            if package_root not in module_path.parents:
                raise RuntimeError(f"{module.__name__} loaded outside selected package folder: {module_path}")
        print("python=" + platform.python_version())
        print("bdmvkit=" + metadata.version("bdmvkit"))
        print("udfkit=" + metadata.version("udfkit"))
        """#
        let pythonOutput: ProcessOutput
        do {
            pythonOutput = try await ProcessRunner.run(python, arguments: ["-B", "-c", pythonScript, packageRoot.path])
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw StudioError.missingTool("The Blu-ray Python environment is not ready. Expected Python 3.11+ with bdmvkit 0.7.0 and udfkit 0.1.0 and their authoring imports. Run `bash scripts/setup-authoring.sh` or set DISCSTUDIO_PYTHON to a compatible interpreter.\n\n\(error.localizedDescription)")
        }
        let pythonValues = keyValues(pythonOutput.stdout)
        guard let pythonVersion = pythonValues["python"], !pythonVersion.isEmpty,
              let bdmvkitVersion = pythonValues["bdmvkit"], bdmvkitVersion == "0.7.0",
              let udfkitVersion = pythonValues["udfkit"], udfkitVersion == "0.1.0" else {
            throw StudioError.missingTool("The selected Python executable did not confirm Python 3.11+ and the exact bdmvkit/udfkit versions. Choose a real Python 3.11+ interpreter and run `bash scripts/setup-authoring.sh`.")
        }

        let ffmpegVersion = try await firstVersionLine(ffmpeg, name: "FFmpeg")
        let encoderOutput = try await run(ffmpeg, name: "FFmpeg encoder check", arguments: ["-hide_banner", "-encoders"])
        let availableEncoders = Set(namedCapabilityRows(in: encoderOutput))
        let missingEncoders = requiredEncoders.filter { !availableEncoders.contains($0) }
        guard missingEncoders.isEmpty else {
            throw StudioError.missingTool("FFmpeg at \(ffmpeg.path) is missing encoder(s): \(missingEncoders.joined(separator: ", ")). Install an FFmpeg build with libx264 and pcm_bluray encoders.")
        }

        let filterOutput = try await run(ffmpeg, name: "FFmpeg filter check", arguments: ["-hide_banner", "-filters"])
        let availableFilters = Set(namedCapabilityRows(in: filterOutput))
        let missingFilters = requiredFilters.filter { !availableFilters.contains($0) }
        guard missingFilters.isEmpty else {
            throw StudioError.missingTool("FFmpeg at \(ffmpeg.path) is missing filter(s): \(missingFilters.joined(separator: ", ")). Install an FFmpeg build with scale, pad, setsar, fps, format, apad, and anullsrc filters.")
        }

        let scaleHelp = try await run(ffmpeg, name: "FFmpeg scale-filter check", arguments: ["-hide_banner", "-h", "filter=scale"])
        guard scaleHelp.contains("reset_sar") else {
            throw StudioError.missingTool("FFmpeg at \(ffmpeg.path) has an older scale filter without reset_sar. Install a newer FFmpeg build.")
        }
        let deviceOutput = try await run(ffmpeg, name: "FFmpeg lavfi-device check", arguments: ["-hide_banner", "-devices"])
        guard namedCapabilityRows(in: deviceOutput).contains("lavfi") else {
            throw StudioError.missingTool("FFmpeg at \(ffmpeg.path) does not include the lavfi input device required for silent-video audio. Install a build with libavfilter support.")
        }

        let ffprobeVersion = try await firstVersionLine(ffprobe, name: "ffprobe")
        return RuntimePreflightReport(
            pythonPath: python.path,
            pythonVersion: pythonVersion,
            packagePath: packageRoot.path,
            bdmvkitVersion: bdmvkitVersion,
            udfkitVersion: udfkitVersion,
            ffmpegPath: ffmpeg.path,
            ffmpegVersion: ffmpegVersion,
            ffprobePath: ffprobe.path,
            ffprobeVersion: ffprobeVersion,
            requiredEncoders: requiredEncoders,
            requiredFilters: requiredFilters
        )
    }

    private static func executable(_ url: URL?) -> URL? {
        guard let url, FileManager.default.isExecutableFile(atPath: url.path) else { return nil }
        return url
    }

    private static func firstVersionLine(_ executable: URL, name: String) async throws -> String {
        let output = try await run(executable, name: name, arguments: ["-version"])
        guard let line = output.split(whereSeparator: \.isNewline).first else {
            throw StudioError.missingTool("\(name) at \(executable.path) did not report a version. Reinstall FFmpeg.")
        }
        return String(line)
    }

    private static func run(_ executable: URL, name: String, arguments: [String]) async throws -> String {
        do {
            let output = try await ProcessRunner.run(executable, arguments: arguments)
            return output.stdout + "\n" + output.stderr
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw StudioError.missingTool("\(name) could not run at \(executable.path). Check the installation and permissions.\n\(error.localizedDescription)")
        }
    }

    private static func namedCapabilityRows(in text: String) -> [String] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let columns = line.split(whereSeparator: \.isWhitespace)
            guard columns.count >= 2 else { return nil }
            return String(columns[1])
        }
    }

    private static func keyValues(_ text: String) -> [String: String] {
        text.split(whereSeparator: \.isNewline).reduce(into: [String: String]()) { values, line in
            let pieces = line.split(separator: "=", maxSplits: 1).map(String.init)
            guard pieces.count == 2 else { return }
            values[pieces[0]] = pieces[1]
        }
    }
}
