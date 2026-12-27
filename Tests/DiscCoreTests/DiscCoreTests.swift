import Foundation
@_spi(BurnTesting) import DiscCore
import StudioSession

private final class LockedLines: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    func append(_ value: String) { lock.lock(); storage.append(value); lock.unlock() }
    var values: [String] { lock.lock(); defer { lock.unlock() }; return storage }
}

final class DiscCoreTests {
    func title(_ duration: Double = 30, chapters: Int = 2) -> VideoTitle {
        VideoTitle(sourcePath: "/fixture/video.mp4", name: "Family video",
            metadata: MediaMetadata(duration: duration, width: 1920, height: 1080,
            frameRate: 24000.0/1001, codec: "h264", hasAudio: true),
            chapters: (0..<chapters).map { Chapter(name: "Scene \($0)", time: Double($0)) })
    }
    func testProjectRoundTripAndFutureVersionRejection() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        var p = StudioProject(titles: [title()])
        XCTAssertEqual(p.effectiveDiscCapacity, .bd50)
        var legacy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(p)) as! [String: Any]
        legacy.removeValue(forKey: "discCapacity")
        let legacyProject = try JSONDecoder().decode(StudioProject.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertEqual(legacyProject.effectiveDiscCapacity, .bd25)
        try ProjectStore.save(p, to: url)
        XCTAssertEqual(try ProjectStore.load(from: url), p)
        p.schemaVersion = 2
        try JSONEncoder().encode(p).write(to: url)
        XCTAssertThrowsError(try ProjectStore.load(from: url))
    }
    func testResumeCheckpointRoundTripAndReceiptRequiresMatchingProject() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ResumeStore(fileURL: directory.appendingPathComponent("resume.json"))
        let project = StudioProject(titles: [title()])
        let checkpoint = ResumeCheckpoint(projectURL: "/tmp/family.homereel", projectSnapshot: project,
            section: 2, automaticPreparation: false, automaticCapacity: true,
            exportReceiptURL: "/tmp/export-receipt.json")
        try store.save(checkpoint)
        XCTAssertEqual(store.load(), checkpoint)
        XCTAssertEqual(checkpoint.receiptURL(matching: project)?.path, "/tmp/export-receipt.json")
        var edited = project
        edited.name = "Changed"
        XCTAssertTrue(checkpoint.receiptURL(matching: edited) == nil)
    }
    func testResumeStoreBoundsReadsAndClampsSection() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("resume.json")
        let store = ResumeStore(fileURL: url, maximumRecordBytes: 128)
        let checkpoint = ResumeCheckpoint(projectURL: nil, projectSnapshot: StudioProject(), section: 99,
            automaticPreparation: true, automaticCapacity: true)
        XCTAssertEqual(checkpoint.section, 2)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: 129).write(to: url)
        XCTAssertTrue(store.load() == nil)
        XCTAssertThrowsError(try store.save(checkpoint))
    }
    func testResumeStorePreservesMalformedRecordOnSave() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("resume.json")
        let original = Data("{ damaged future record".utf8)
        try original.write(to: url)
        let store = ResumeStore(fileURL: url)
        let checkpoint = ResumeCheckpoint(projectURL: nil, projectSnapshot: StudioProject(), section: 0,
            automaticPreparation: true, automaticCapacity: true)
        XCTAssertThrowsError(try store.save(checkpoint))
        XCTAssertEqual(try Data(contentsOf: url), original)
    }
    func testPreparedExportLibraryRegistryAndVerifiedCompletion() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = PreparedExportLibrary(directory: directory)
        let receipt = directory.appendingPathComponent("export-receipt.json")
        try library.register(receiptURL: receipt)
        try library.register(receiptURL: receipt)
        XCTAssertEqual(library.receiptURLs(), [receipt])
        let hash = String(repeating: "a", count: 64)
        try library.recordVerifiedBurn(receiptURL: receipt, isoSHA256: hash, writerID: "writer-1")
        XCTAssertTrue(library.completionMatches(receiptURL: receipt, isoSHA256: hash.uppercased()))
        XCTAssertTrue(!library.completionMatches(receiptURL: receipt, isoSHA256: String(repeating: "b", count: 64)))
        let record = library.completionRecord(receiptURL: receipt)
        XCTAssertTrue(record?.writerID == "writer-1")
        XCTAssertTrue(record?.verifiedAt.timeIntervalSince1970.isFinite == true)
    }
    func testPreparedExportLibraryPreservesMalformedRegistry() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let original = Data("unsupported registry".utf8)
        try original.write(to: directory.appendingPathComponent("exports.json"))
        let library = PreparedExportLibrary(directory: directory)
        do {
            try library.register(receiptURL: directory.appendingPathComponent("receipt.json"))
            XCTFail("Malformed registry was overwritten")
        } catch { XCTAssertTrue(!error.localizedDescription.isEmpty) }
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("exports.json")), original)
    }
    func testRoomToursMenu() {
        var movie = title()
        movie.name = "2026 Movie"
        let tours = (1...8).map { number in
            var tour = title()
            tour.name = "Room Tour \(number)"
            return tour
        }
        var project = StudioProject(name: "2026", titles: [movie] + tours)
        project.menuAppearance = MenuAppearance(layout: .sceneGallery, roomTours: true)
        let graph = MenuGraph.make(project: project)
        XCTAssertEqual(graph.page(id: "home")?.buttons.map(\.label), ["Play 2026 Movie", "Room Tours"])
        XCTAssertEqual(graph.page(id: "home")?.buttons.first?.action, .playTitle(movie.id, 0))
        XCTAssertEqual(graph.page(id: "home")?.buttons.last?.action, .showPage("room-tours-0"))
        let tourPages = graph.pages.filter { $0.id.hasPrefix("room-tours-") }
        XCTAssertEqual(tourPages.count, 2)
        for page in tourPages {
            XCTAssertTrue(page.buttons.contains { $0.action == .showPage("home") })
        }
        let actual = tourPages.flatMap(\.buttons).filter { button in
            if case .playTitle = button.action { return true }
            return false
        }
        XCTAssertEqual(actual.map(\.action), tours.map { .playTitle($0.id, 0) })
        project.menuAppearance?.featuredHome = true
        let featured = MenuGraph.make(project: project)
        let home = featured.pages[0]
        XCTAssertEqual(home.buttons.first?.action, .playTitle(movie.id, 0))
        XCTAssertEqual(home.buttons.dropFirst().prefix(4).map(\.action), tours.prefix(4).map { .playTitle($0.id, 0) })
        let layout = MenuRenderer.layout(page: home, project: project)
        XCTAssertEqual(layout.first.map { $0.x * 2 + $0.width }, 1920)
        XCTAssertEqual(layout.first?.buttonID, home.buttons.first?.id)
        project.menuAppearance?.featuredHome = nil
        project.titles = [movie]
        XCTAssertEqual(MenuGraph.make(project: project).page(id: "home")?.buttons.map(\.label), ["Play 2026 Movie"])
    }
    func testGraphPaginationReachabilityAndChapterTargets() {
        let project = StudioProject(titles: (0..<13).map { _ in title(chapters: 14) })
        let graph = MenuGraph.make(project: project)
        XCTAssertEqual(graph, MenuGraph.make(project: project))
        var reached = Set(["home"]), queue = ["home"]
        while let id = queue.popLast(), let page = graph.page(id: id) {
            XCTAssertLessThanOrEqual(page.buttons.count, 9)
            for button in page.buttons {
                switch button.action {
                case .showPage(let target):
                    XCTAssertNotNil(graph.page(id: target))
                    if reached.insert(target).inserted { queue.append(target) }
                case .playTitle(let id, let seconds):
                    XCTAssertTrue(project.titles.contains { $0.id == id && seconds < $0.duration })
                case .playAll: break
                }
            }
            if let first = page.buttons.first, let last = page.buttons.last {
                XCTAssertEqual(page.button(upFrom: first.id), last)
                XCTAssertEqual(page.button(downFrom: last.id), first)
            }
        }
        XCTAssertEqual(reached.count, graph.pages.count)
        let chapterTargets = graph.pages.flatMap(\.buttons).filter {
            if case .playTitle(_, let t) = $0.action { return t > 0 }; return false
        }
        XCTAssertEqual(chapterTargets.count, 13 * 13)
    }
    func testEmptyGraphHasNoDanglingActions() {
        XCTAssertEqual(MenuGraph.make(project: StudioProject()).pages.first?.buttons.count, 0)
    }
    func testCapacityIsBoundedAndIncludesOverhead() throws {
        let plan = try BuildPlanner.plan(project: StudioProject(titles: [title(7200)], discCapacity: .bd25), checkFiles: false)
        XCTAssertLessThan(plan.videoBitrate, BuildPlanner.maximumVideoBitrate)
        XCTAssertGreaterThanOrEqual(plan.videoBitrate, BuildPlanner.minimumVideoBitrate)
        XCTAssertLessThanOrEqual(plan.estimatedBytes, BuildPlanner.targetDiscBytes)
        XCTAssertGreaterThan(plan.estimatedBytes, Int64(plan.totalDuration * Double(plan.videoBitrate) / 8))
        XCTAssertThrowsError(try BuildPlanner.plan(project: StudioProject(titles: [title(40000)], discCapacity: .bd25), checkFiles: false))
    }
    func testMalformedAndUnsupportedProjectsAreRejected() {
        XCTAssertThrowsError(try BuildPlanner.plan(project: StudioProject(), checkFiles: false))
        for duration in [Double.nan, .infinity, -1, 0, 1e-20] {
            XCTAssertThrowsError(try BuildPlanner.plan(project: StudioProject(titles: [title(duration)]), checkFiles: false))
        }
        var t = title()
        t.metadata.isHDR = true
        XCTAssertThrowsError(try BuildPlanner.plan(project: StudioProject(titles: [t]), checkFiles: false))
        t = title(); t.chapters[1].time = 0
        XCTAssertThrowsError(try BuildPlanner.plan(project: StudioProject(titles: [t]), checkFiles: false))
        t = title(); t.chapters[1].time = 0.001
        XCTAssertThrowsError(try BuildPlanner.plan(project: StudioProject(titles: [t]), checkFiles: false))
        t = title()
        XCTAssertThrowsError(try BuildPlanner.plan(project: StudioProject(titles: [t,t]), checkFiles: false))
        t = title(); t.metadata.fieldOrder = "tt"
        XCTAssertThrowsError(try BuildPlanner.plan(project: StudioProject(titles: [t]), checkFiles: false))
        t = title(); t.metadata.colorSpace = "smpte170m"
        XCTAssertThrowsError(try BuildPlanner.plan(project: StudioProject(titles: [t]), checkFiles: false))
        t = title(); t.metadata.colorRange = "pc"
        XCTAssertThrowsError(try BuildPlanner.plan(project: StudioProject(titles: [t]), checkFiles: false))
        XCTAssertThrowsError(try BuildPlanner.plan(project: StudioProject(titles: [title()])))
    }
    func testConversionWarningsAndFiniteTimecode() throws {
        var t = title(); t.metadata.hasAudio = false; t.metadata.frameRate = 60
        let plan = try BuildPlanner.plan(project: StudioProject(titles: [t]), checkFiles: false)
        XCTAssertEqual(plan.warnings.count, 2)
        XCTAssertEqual(timecode(.infinity), "--:--")
        XCTAssertEqual(timecode(Double.greatestFiniteMagnitude), "--:--")
        XCTAssertEqual(timecode(3661.9), "01:01:01")
    }
    func testProcessRunnerHasNoShellExpansionAndReportsFailure() async throws {
        let result = try await ProcessRunner.run(URL(fileURLWithPath: "/bin/echo"), arguments: ["$(touch should-not-exist)", "hello;world"])
        XCTAssertEqual(result.stdout, "$(touch should-not-exist) hello;world\n")
        do {
            _ = try await ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/false"), arguments: [])
            XCTFail("Expected process failure")
        } catch { XCTAssertTrue(error.localizedDescription.contains("failed")) }
    }
    func testProcessCancellationTerminatesWorker() async throws {
        let task = Task { try await ProcessRunner.run(URL(fileURLWithPath: "/bin/sleep"), arguments: ["20"]) }
        try await Task.sleep(nanoseconds: 100_000_000)
        task.cancel()
        let start = Date()
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch is CancellationError {} catch { XCTFail("Cancellation must not be reported as a process failure") }
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
    }
}

extension DiscCoreTests {
    func testWriterPreflightRules() {
        let noWriters: [OpticalWriter] = []
        XCTAssertTrue(noWriters.isEmpty)

        let dvdOnly = OpticalWriter(id: "ioreg:1", name: "DVD writer", supportsBDR: false, supportsBDRE: false,
            media: OpticalMedia(kind: .dvd, state: .blank, freeBytes: 50_000_000_000, capacityBytes: 50_000_000_000))
        XCTAssertTrue(!BurnService.assess(writer: dvdOnly, isoBytes: 1_000).ready)

        let first = OpticalWriter(id: "ioreg:writer-a", name: "Writer A", supportsBDR: true, supportsBDRE: true,
            media: OpticalMedia(kind: .bdR, state: .blank, freeBytes: 40_000_000_000, capacityBytes: 50_000_000_000))
        let second = OpticalWriter(id: "ioreg:writer-b", name: "Writer B", supportsBDR: true, supportsBDRE: false,
            media: OpticalMedia(kind: .bdR, state: .blank, freeBytes: 40_000_000_000, capacityBytes: 50_000_000_000))
        let writers = [first, second]
        XCTAssertEqual(writers.count, 2)
        XCTAssertEqual(writers.first(where: { $0.id == second.id })?.name, "Writer B")
        XCTAssertTrue(writers.first(where: { $0.id == "ioreg:disconnected" }) == nil)
        XCTAssertTrue(BurnService.assess(writer: first, isoBytes: 20_000_000_000).ready)

        let noMedia = OpticalWriter(id: "ioreg:missing", name: "Missing media", supportsBDR: true, supportsBDRE: true, media: nil)
        XCTAssertTrue(!BurnService.assess(writer: noMedia, isoBytes: 1).ready)
        let wrongMedia = OpticalWriter(id: "ioreg:dvd", name: "Wrong media", supportsBDR: true, supportsBDRE: true,
            media: OpticalMedia(kind: .dvd, state: .blank, freeBytes: 50_000_000_000, capacityBytes: 50_000_000_000))
        XCTAssertTrue(!BurnService.assess(writer: wrongMedia, isoBytes: 1).ready)
        let used = OpticalWriter(id: "ioreg:used", name: "Used media", supportsBDR: false, supportsBDRE: true,
            media: OpticalMedia(kind: .bdRE, state: .written, freeBytes: 48_000_000_000, capacityBytes: 50_000_000_000))
        XCTAssertTrue(!BurnService.assess(writer: used, isoBytes: 1).ready)
        let unknownBlank = OpticalWriter(id: "ioreg:unknown", name: "Unknown media state", supportsBDR: false, supportsBDRE: true,
            media: OpticalMedia(kind: .bdRE, state: .unknown, freeBytes: 50_000_000_000, capacityBytes: 50_000_000_000))
        XCTAssertTrue(!BurnService.assess(writer: unknownBlank, isoBytes: 1).ready)
        XCTAssertTrue(!BurnService.assess(writer: first, isoBytes: 40_000_000_001).ready)

        let args = BurnService.burnArguments(iso: URL(fileURLWithPath: "/tmp/family.iso"), writerID: "IOService:/usb/burner-7")
        XCTAssertTrue(args.contains("IOService:/usb/burner-7"))
        XCTAssertTrue(args.contains("/tmp/family.iso"))
        XCTAssertTrue(args.contains("-verifyburn"))
        XCTAssertEqual(args[args.firstIndex(of: "-speed")! + 1], "2")
        XCTAssertTrue(!args.contains(where: { $0.localizedCaseInsensitiveContains("erase") }))
    }

    func testBurnLiveOutputAndVerificationFailureLog() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let iso = folder.appendingPathComponent("test.iso")
        let log = folder.appendingPathComponent("burn.log")
        try Data("fixture".utf8).write(to: iso)
        let lines = LockedLines()
        do {
            try await BurnService.streamBurn(iso: iso, writerID: "unused", logURL: log,
                executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "printf 'writing started\\n'; sleep 0.15; printf 'verification failed\\n'; exit 1"]) { diagnostic in
                    lines.append(diagnostic.message)
                }
            XCTFail("Expected injected verification failure")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("verification failed"))
        }
        XCTAssertTrue(lines.values.contains(where: { $0.contains("writing started") }))
        XCTAssertTrue(lines.values.contains(where: { $0.contains("verification failed") }))
        XCTAssertTrue(FileManager.default.fileExists(atPath: log.path))
        XCTAssertTrue((try String(contentsOf: log, encoding: .utf8)).contains("verification failed"))
    }

    func testSlideshowModelValidationTimelineAndLegacyOptionalDecode() throws {
        let a = SlideshowPhoto(sourcePath: "/missing/a.jpg", name: "A", duration: 4)
        let b = SlideshowPhoto(sourcePath: "/missing/b.jpg", name: "B", duration: 5)
        let c = SlideshowPhoto(sourcePath: "/missing/c.jpg", name: "C", duration: 6)
        let cut = SlideshowSpec(photos: [a, b, c], transition: .cut)
        let crossfade = SlideshowSpec(photos: [a, b, c], transition: .crossfade)
        try SlideshowRenderer.validate(cut)
        try SlideshowRenderer.validate(crossfade)
        XCTAssertEqual(SlideshowRenderer.duration(of: cut), 15)
        XCTAssertEqual(SlideshowRenderer.duration(of: crossfade), 14)
        XCTAssertEqual(SlideshowRenderer.generatedChapters(for: cut).map(\.time), [0, 4, 9])
        XCTAssertEqual(SlideshowRenderer.generatedChapters(for: crossfade).map(\.time), [0, 3.5, 8])

        var invalid = SlideshowSpec(photos: [SlideshowPhoto(sourcePath: "", name: "Empty", duration: 5)])
        XCTAssertThrowsError(try SlideshowRenderer.validate(invalid))
        invalid = SlideshowSpec(photos: [SlideshowPhoto(sourcePath: "/missing/a.jpg", name: "A", duration: 0)])
        XCTAssertThrowsError(try SlideshowRenderer.validate(invalid))
        invalid.photos[0].duration = 600.01
        XCTAssertThrowsError(try SlideshowRenderer.validate(invalid))
        invalid.photos = (0..<51).map { SlideshowPhoto(sourcePath: "/missing/\($0).jpg", name: "\($0)") }
        XCTAssertThrowsError(try SlideshowRenderer.validate(invalid))
        invalid.photos = [a, SlideshowPhoto(id: a.id, sourcePath: "/missing/other.jpg", name: "Duplicate ID")]
        XCTAssertThrowsError(try SlideshowRenderer.validate(invalid))
        invalid.photos = [a, SlideshowPhoto(sourcePath: "/missing/./a.jpg", name: "Duplicate path")]
        XCTAssertThrowsError(try SlideshowRenderer.validate(invalid))

        // A missing original remains represented and editable in schema 1;
        // the export renderer/preflight owns the relink gate.
        let project = StudioProject(titles: [VideoTitle(sourcePath: "", name: "Trip", metadata: MediaMetadata(
            duration: 15, width: 1920, height: 1080, frameRate: 24, codec: "photo", hasAudio: false), slideshow: cut)])
        let encoded = try JSONEncoder().encode(project)
        var root = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
        var titles = root["titles"] as! [[String: Any]]
        titles[0].removeValue(forKey: "slideshow")
        root["titles"] = titles
        let legacy = try JSONDecoder().decode(StudioProject.self, from: JSONSerialization.data(withJSONObject: root))
        XCTAssertTrue(legacy.schemaVersion == 1)
        XCTAssertTrue(legacy.titles[0].slideshow == nil)
    }

    func testStoredStructureAndExtremeFormatting() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        for value in [-1e300, -1.0, Double.nan, -.infinity, .infinity, Double.greatestFiniteMagnitude] {
            XCTAssertEqual(timecode(value), "--:--")
        }
        try ProjectStore.save(StudioProject(), to: url)
        XCTAssertEqual(try ProjectStore.load(from: url).titles.count, 0)
        var t = title(); t.metadata.isHDR = true
        let editable = StudioProject(titles: [t])
        try ProjectStore.save(editable, to: url)
        XCTAssertEqual(try ProjectStore.load(from: url), editable)
        t.metadata.duration = -1e300
        try JSONEncoder().encode(StudioProject(titles: [t])).write(to: url)
        XCTAssertThrowsError(try ProjectStore.load(from: url))
        XCTAssertThrowsError(try ProjectStore.save(StudioProject(titles: [t]), to: url))
        t = title()
        XCTAssertThrowsError(try ProjectStructure.validate(StudioProject(titles: [t,t])))
        t.metadata.duration = 0.5
        XCTAssertThrowsError(try ProjectStore.save(StudioProject(titles: [t]), to: url))
    }
    func testSessionChoicesAndChapterRules() throws {
        XCTAssertEqual(SessionPolicy.decide(isDirty: false, hasActiveJob: false), .proceed)
        XCTAssertEqual(SessionPolicy.decide(isDirty: true, hasActiveJob: false), .prompt)
        XCTAssertEqual(SessionPolicy.decide(isDirty: true, hasActiveJob: false, choice: .discard), .proceed)
        XCTAssertEqual(SessionPolicy.decide(isDirty: true, hasActiveJob: false, choice: .cancel), .cancel)
        XCTAssertEqual(SessionPolicy.decide(isDirty: true, hasActiveJob: false, choice: .save), .save)
        XCTAssertEqual(SessionPolicy.decide(isDirty: true, hasActiveJob: true, choice: .discard), .blocked)
        let t = title()
        try ChapterValidation.validate(title: t, proposed: [Chapter(name: "Two words", time: 2.25)], profile: .hd1080p23976)
        XCTAssertThrowsError(try ChapterValidation.validate(title: t, proposed: [
            Chapter(name: "Start", time: 0), Chapter(name: "Near", time: 0.001)], profile: .hd1080p23976))
        XCTAssertThrowsError(try ChapterValidation.validate(title: t, proposed: [Chapter(name: "End", time: 30)], profile: .hd1080p23976))
    }
    func testReceiptIdentityAndImageValidation() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".iso")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("test image".utf8).write(to: file)
        let project = StudioProject(titles: [title()])
        let receipt = ExportReceipt(isoURL: file, isoSHA256: try SourceFingerprint.capture(file).sha256,
            projectSnapshot: project, authoredProject: project, sourceFingerprints: [])
        try await receipt.validateImage()
        XCTAssertTrue(receipt.matches(project: project))
        var changed = project; changed.theme = .forest
        XCTAssertTrue(!receipt.matches(project: changed))
        changed = project; changed.titles[0].chapters[0].name = "Changed chapter"
        XCTAssertTrue(!receipt.matches(project: changed))
        try Data("changed".utf8).write(to: file)
        do { try await receipt.validateImage(); XCTFail("Modified ISO accepted") } catch {}
        try FileManager.default.removeItem(at: file)
        do { try await receipt.validateImage(); XCTFail("Missing ISO accepted") } catch {}
    }
    func testRuntimePreflight() async throws {
        let report = try await RuntimePreflight.check()
        XCTAssertEqual(report.bdmvkitVersion, "0.7.0")
        XCTAssertEqual(report.udfkitVersion, "0.1.0")
        XCTAssertTrue(report.requiredEncoders.contains("libx264"))
        XCTAssertTrue(report.requiredEncoders.contains("pcm_bluray"))
        let tools = RuntimePreflightTools(python: URL(fileURLWithPath: report.pythonPath),
            ffmpeg: URL(fileURLWithPath: report.ffmpegPath), ffprobe: URL(fileURLWithPath: report.ffprobePath),
            bundledPackages: URL(fileURLWithPath: report.packagePath), developmentPackages: nil)
        var cases = [RuntimePreflightTools]()
        var altered = tools; altered.python = nil; cases.append(altered)
        altered = tools; altered.ffmpeg = nil; cases.append(altered)
        altered = tools; altered.ffprobe = nil; cases.append(altered)
        altered = tools; altered.bundledPackages = nil; cases.append(altered)
        altered = tools; altered.python = URL(fileURLWithPath: "/usr/bin/true"); cases.append(altered)
        altered = tools; altered.ffmpeg = URL(fileURLWithPath: "/usr/bin/true"); cases.append(altered)
        altered = tools; altered.ffprobe = URL(fileURLWithPath: "/usr/bin/true"); cases.append(altered)
        for candidate in cases {
            do { _ = try await RuntimePreflight.check(using: candidate); XCTFail("Unusable runtime accepted") }
            catch { XCTAssertTrue(!error.localizedDescription.isEmpty) }
        }
        let partial = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: partial.appendingPathComponent("bdmvkit"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: partial) }
        altered = tools; altered.bundledPackages = partial
        do { _ = try await RuntimePreflight.check(using: altered); XCTFail("Incomplete pinned package tree accepted") }
        catch { XCTAssertTrue(error.localizedDescription.contains("Python")) }
    }
    func testSelectedVideoDuration() async throws {
        guard let ffmpeg = ToolLocator.find("ffmpeg") else { throw StudioError.missingTool("FFmpeg required for selected-video timeline regression") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let fixture = folder.appendingPathComponent("long-audio.mp4")
        _ = try await ProcessRunner.run(ffmpeg, arguments: ["-v", "error", "-nostdin", "-y",
            "-f", "lavfi", "-i", "testsrc=size=64x64:rate=24:duration=1",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=2",
            "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac", fixture.path])
        let media = try await MediaProbe.inspect(fixture)
        XCTAssertTrue(abs(media.duration-1) < 0.05)
        let t = VideoTitle(sourcePath: fixture.path, name: "Unequal streams", metadata: media, chapters: [Chapter(name: "Beyond picture", time: 1.5)])
        XCTAssertThrowsError(try BuildPlanner.plan(project: StudioProject(titles: [t])))
    }

    func testLegacyAppearanceLoadsAndRendersLikeOriginal() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = StudioProject(name: "Legacy family disc", titles: [title()])
        let encoded = try JSONEncoder().encode(project)
        var object = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
        object.removeValue(forKey: "menuAppearance")
        let projectURL = folder.appendingPathComponent("legacy.homedisc")
        try JSONSerialization.data(withJSONObject: object).write(to: projectURL)

        let loaded = try ProjectStore.load(from: projectURL)
        XCTAssertEqual(loaded.menuAppearance, nil)
        let page = MenuGraph.make(project: loaded).page(id: "home")!
        let fromLegacyFile = try await MenuRenderer.render(page: page, project: loaded)
        let fromDefaultModel = try await MenuRenderer.render(page: page, project: project)
        XCTAssertEqual(fromLegacyFile, fromDefaultModel)

        var customized = loaded
        customized.menuAppearance = MenuAppearance(layout: .sceneGallery, accent: .coral, titleFont: .serif)
        try ProjectStore.save(customized, to: projectURL)
        XCTAssertEqual(try ProjectStore.load(from: projectURL), customized)
        let customPage = MenuGraph.make(project: customized).page(id: "home")!
        let customArtwork = try await MenuRenderer.render(page: customPage, project: customized)
        XCTAssertTrue(fromLegacyFile.buttons.first?.selectionPNG != customArtwork.buttons.first?.selectionPNG)
    }

    func testMenuLayoutsKeepPaginatedActionsInsideCanvas() {
        let titles = (0..<7).map { index in
            VideoTitle(sourcePath: "/fixture/\(index).mp4", name: "Video \(index)",
                metadata: MediaMetadata(duration: 60, width: 1920, height: 1080,
                    frameRate: 24000.0 / 1001, codec: "h264", hasAudio: true),
                chapters: (0..<8).map { chapter in
                    Chapter(name: "Scene \(chapter)", time: Double(chapter * 5))
                })
        }
        let graph = MenuGraph.make(project: StudioProject(titles: titles))
        for layout in [MenuLayoutStyle.classic, .sceneGallery] {
            let project = StudioProject(titles: titles,
                menuAppearance: MenuAppearance(layout: layout, accent: .teal, titleFont: .modern))
            for page in graph.pages {
                let placements = MenuRenderer.layout(page: page, project: project)
                XCTAssertEqual(placements.map(\.buttonID), page.buttons.map(\.id))
                for placement in placements {
                    XCTAssertTrue(placement.x >= 0 && placement.y >= 0)
                    XCTAssertTrue(placement.width > 0 && placement.height > 0)
                    XCTAssertTrue(placement.x + placement.width <= MenuRenderer.canvasWidth)
                    XCTAssertTrue(placement.y + placement.height <= MenuRenderer.canvasHeight)
                }
                for first in placements.indices {
                    for second in placements.indices where second > first {
                        let a = placements[first], b = placements[second]
                        let overlaps = a.x < b.x + b.width && b.x < a.x + a.width
                            && a.y < b.y + b.height && b.y < a.y + a.height
                        XCTAssertTrue(!overlaps)
                    }
                }
            }
        }
        let galleryProject = StudioProject(titles: titles,
            menuAppearance: MenuAppearance(layout: .sceneGallery))
        let gallery = MenuGraph.make(project: galleryProject)
        for page in gallery.pages {
            let keys = page.buttons.map { MenuRenderer.thumbnailKey(page: page, button: $0) }
            XCTAssertEqual(Set(keys).count, keys.count)
        }
    }

    func testMissingBackgroundRemainsEditableButBlocksExportAndReceiptWrite() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("source.mp4")
        try Data("source fixture".utf8).write(to: source)
        let background = folder.appendingPathComponent("missing-background.png")
        let title = VideoTitle(sourcePath: source.path, name: "Source",
            metadata: MediaMetadata(duration: 60, width: 1920, height: 1080,
                frameRate: 24000.0 / 1001, codec: "h264", hasAudio: true))
        let project = StudioProject(titles: [title], menuAppearance: MenuAppearance(
            layout: .sceneGallery, backgroundImagePath: background.path, accent: .blue))
        let projectURL = folder.appendingPathComponent("missing-background.homedisc")
        try ProjectStore.save(project, to: projectURL)
        XCTAssertEqual(try ProjectStore.load(from: projectURL), project)
        do {
            _ = try BuildPlanner.plan(project: project)
            XCTFail("Export planning accepted a missing menu background")
        } catch {
            XCTAssertTrue(error.localizedDescription.localizedCaseInsensitiveContains("background"))
        }

        try Data("background-v1".utf8).write(to: background)
        let fingerprint = try SourceFingerprint.capture(background)
        let receipt = ExportReceipt(isoURL: folder.appendingPathComponent("not-used.iso"),
            isoSHA256: "unused", projectSnapshot: project, authoredProject: project,
            sourceFingerprints: [fingerprint])
        try await receipt.validateMenuBackground()
        var edited = project
        edited.menuAppearance?.accent = .coral
        XCTAssertTrue(!receipt.matches(project: edited))
        try Data("background-v2".utf8).write(to: background)
        do {
            try await receipt.validateMenuBackground()
            XCTFail("Receipt accepted a same-path changed menu background")
        } catch {
            XCTAssertTrue(error.localizedDescription.localizedCaseInsensitiveContains("background"))
        }
    }

    func testRecoveryRoundTripPreservesInvalidEditorTextAndBaseline() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = RecoveryStore(directory: dir)
        let baseline = StudioProject(titles: [title()])
        var edited = baseline; edited.name = "Edited"
        let raw = Data("{\"chapterTimeText\":\"not a time\",\"durationText\":\"1:2x\"}".utf8)
        let checkpoint = RecoveryCheckpoint(project: edited, savedProject: baseline,
            projectURL: "/Users/test/actual.homedisc", editingPayload: raw)
        try store.save(checkpoint, generation: 4)
        let offer = store.load()
        XCTAssertNotNil(offer)
        XCTAssertEqual(offer?.checkpoint, checkpoint)
        XCTAssertTrue(offer?.recoveredFromPrevious == false)
    }

    func testRecoveryRejectsStaleGenerationAndClearsWithoutResurrection() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = RecoveryStore(directory: dir)
        let checkpoint = RecoveryCheckpoint(project: StudioProject(), savedProject: StudioProject(), editingPayload: Data("draft".utf8))
        try store.save(checkpoint, generation: 8)
        XCTAssertThrowsError(try store.save(checkpoint, generation: 7))
        try store.clear()
        XCTAssertTrue(store.load() == nil)
    }

    func testRecoveryFallsBackAndPreservesMalformedOrFutureCurrentRecord() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = RecoveryStore(directory: dir)
        let first = RecoveryCheckpoint(project: StudioProject(name: "prior"), savedProject: StudioProject())
        try store.save(first, generation: 1)
        try store.save(RecoveryCheckpoint(project: StudioProject(name: "new"), savedProject: StudioProject()), generation: 2)
        let current = dir.appendingPathComponent("current.json")
        let future = Data("{\"formatVersion\":999,\"future\":true}".utf8)
        try future.write(to: current)
        let offer = store.load()
        XCTAssertEqual(offer?.checkpoint.project.name, "prior")
        XCTAssertTrue(offer?.recoveredFromPrevious == true)
        XCTAssertEqual(offer?.generation, 1)
        XCTAssertEqual(try Data(contentsOf: current), future)
        try store.clear()
        let archived = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("preserved-") }
        XCTAssertTrue(archived.contains { (try? Data(contentsOf: $0)) == future })
    }

    func testRecoverySaveDoesNotPromoteInvalidCurrentOverPrevious() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = RecoveryStore(directory: dir)
        try store.save(RecoveryCheckpoint(project: StudioProject(name: "known-good"), savedProject: StudioProject()), generation: 1)
        try store.save(RecoveryCheckpoint(project: StudioProject(name: "next"), savedProject: StudioProject()), generation: 2)
        let current = dir.appendingPathComponent("current.json")
        var envelope = try JSONSerialization.jsonObject(with: Data(contentsOf: current)) as! [String: Any]
        var checkpoint = envelope["checkpoint"] as! [String: Any]
        var project = checkpoint["project"] as! [String: Any]
        var titles = project["titles"] as! [[String: Any]]
        titles.append(["id": UUID().uuidString, "sourcePath": "/bad.mp4", "name": "Bad",
            "metadata": ["duration": -1, "width": 1920, "height": 1080, "frameRate": 24,
                "codec": "h264", "hasAudio": true, "isHDR": false, "rotation": 0],
            "chapters": []])
        project["titles"] = titles; checkpoint["project"] = project; envelope["checkpoint"] = checkpoint
        try JSONSerialization.data(withJSONObject: envelope).write(to: current)
        try store.save(RecoveryCheckpoint(project: StudioProject(name: "latest"), savedProject: StudioProject()), generation: 3)
        try Data("bad current".utf8).write(to: current)
        XCTAssertEqual(store.load()?.checkpoint.project.name, "known-good")
    }

    func testRecoveryDefaultPathIsAppOwned() {
        XCTAssertTrue(RecoveryStore.defaultDirectory.path.hasSuffix("Library/Application Support/HomeReel/Recovery"))
    }

    func testMotionAppearanceLegacyDecodeAndSettingsBounds() throws {
        let original = MenuAppearance()
        let encoded = try JSONEncoder().encode(original)
        var legacy = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
        legacy.removeValue(forKey: "motionVideoPath")
        legacy.removeValue(forKey: "motionStartSeconds")
        legacy.removeValue(forKey: "motionDurationSeconds")
        let decoded = try JSONDecoder().decode(MenuAppearance.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertEqual(decoded, original)

        let defaults = try MenuMotionRenderer.settings(MenuAppearance(motionVideoPath: "/tmp/menu.mp4"))
        XCTAssertTrue(defaults?.start == 0 && defaults?.duration == 8)
        let lower = try MenuMotionRenderer.settings(MenuAppearance(motionVideoPath: "/tmp/menu.mp4", motionStartSeconds: 0, motionDurationSeconds: 3))
        let upper = try MenuMotionRenderer.settings(MenuAppearance(motionVideoPath: "/tmp/menu.mp4", motionStartSeconds: 1, motionDurationSeconds: 30))
        XCTAssertTrue(lower?.duration == 3 && upper?.duration == 30)
        for (start, duration) in [(-0.01, 8.0), (.infinity, 8.0), (.nan, 8.0),
                                  (0.0, 2.99), (0.0, 30.01), (0.0, .nan), (0.0, .infinity)] {
            let appearance = MenuAppearance(motionVideoPath: "/tmp/menu.mp4", motionStartSeconds: start, motionDurationSeconds: duration)
            XCTAssertThrowsError(try MenuMotionRenderer.settings(appearance))
        }
        switch try MenuMotionRenderer.settings(MenuAppearance()) {
        case nil: XCTAssertTrue(true)
        case .some: XCTFail("No motion source should disable motion settings")
        }
    }

    func testMotionMenuKeepsDiscGraphNavigation() {
        let project = StudioProject(titles: [title()], menuAppearance: MenuAppearance(
            motionVideoPath: "/tmp/menu.mp4", motionStartSeconds: 1, motionDurationSeconds: 3.5))
        let graph = MenuGraph.make(project: project)
        var reached = Set(["home"]), queue = ["home"]
        while let id = queue.popLast(), let page = graph.page(id: id) {
            for button in page.buttons {
                if case .showPage(let destination) = button.action, reached.insert(destination).inserted {
                    queue.append(destination)
                }
            }
        }
        XCTAssertEqual(reached.count, graph.pages.count)
        XCTAssertTrue(graph.page(id: "home")?.buttons.contains { $0.id == "all" && $0.action == .playAll } == true)
        XCTAssertTrue(graph.page(id: "videos-0")?.buttons.contains { $0.id == project.titles[0].id.uuidString } == true)
        let chapter = project.titles[0].chapters[1]
        XCTAssertTrue(graph.pages.flatMap(\.buttons).contains {
            $0.id == chapter.id.uuidString && $0.action == .playTitle(project.titles[0].id, chapter.time)
        })
        var still = project; still.menuAppearance = nil
        XCTAssertEqual(graph, MenuGraph.make(project: still))
    }

    func testMotionSourceFingerprintInvalidatesReceipt() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let motion = folder.appendingPathComponent("motion.mp4")
        let iso = folder.appendingPathComponent("disc.iso")
        try Data("motion source v1".utf8).write(to: motion)
        try Data("test iso".utf8).write(to: iso)
        let project = StudioProject(titles: [title()], menuAppearance: MenuAppearance(motionVideoPath: motion.path))
        let receipt = ExportReceipt(isoURL: iso, isoSHA256: try SourceFingerprint.capture(iso).sha256,
            projectSnapshot: project, authoredProject: project, sourceFingerprints: [try SourceFingerprint.capture(motion)])
        try await receipt.validateMenuBackground()
        XCTAssertTrue(receipt.matches(project: project))
        var changed = project
        changed.menuAppearance?.motionStartSeconds = 1
        XCTAssertTrue(!receipt.matches(project: changed))
        try Data("motion source v2 changed".utf8).write(to: motion)
        do { try await receipt.validateMenuBackground(); XCTFail("Changed motion source accepted") }
        catch { XCTAssertTrue(!error.localizedDescription.isEmpty) }
    }
}

private var checks = 0
private var failures = 0
private func record(_ success: Bool, _ text: String, file: StaticString = #filePath, line: UInt = #line) {
    checks += 1
    if !success { failures += 1; print("FAIL \(file):\(line) \(text)") }
}
private func XCTFail(_ text: String) { record(false, text) }
private func XCTAssertTrue(_ value: Bool) { record(value, "Expected true") }
private func XCTAssertNotNil<T>(_ value: T?) { record(value != nil, "Expected a value") }
private func XCTAssertEqual<T: Equatable>(_ lhs: T, _ rhs: T) { record(lhs == rhs, "Expected \(lhs) == \(rhs)") }
private func XCTAssertLessThan<T: Comparable>(_ lhs: T, _ rhs: T) { record(lhs < rhs, "Expected \(lhs) < \(rhs)") }
private func XCTAssertLessThanOrEqual<T: Comparable>(_ lhs: T, _ rhs: T) { record(lhs <= rhs, "Expected \(lhs) <= \(rhs)") }
private func XCTAssertGreaterThan<T: Comparable>(_ lhs: T, _ rhs: T) { record(lhs > rhs, "Expected \(lhs) > \(rhs)") }
private func XCTAssertGreaterThanOrEqual<T: Comparable>(_ lhs: T, _ rhs: T) { record(lhs >= rhs, "Expected \(lhs) >= \(rhs)") }
private func XCTAssertThrowsError<T>(_ body: @autoclosure () throws -> T) {
    do { _ = try body(); record(false, "Expected an error") } catch { record(true, "") }
}
@main struct CoreChecks {
    static func main() async {
        let tests = DiscCoreTests()
        let cases: [(String, () throws -> Void)] = [
            ("project round trip", tests.testProjectRoundTripAndFutureVersionRejection),
            ("resume receipt identity", tests.testResumeCheckpointRoundTripAndReceiptRequiresMatchingProject),
            ("resume bounds", tests.testResumeStoreBoundsReadsAndClampsSection),
            ("resume preservation", tests.testResumeStorePreservesMalformedRecordOnSave),
            ("prepared export library", tests.testPreparedExportLibraryRegistryAndVerifiedCompletion),
            ("prepared export preservation", tests.testPreparedExportLibraryPreservesMalformedRegistry),
            ("room tours menu", tests.testRoomToursMenu),
            ("graph reachability and chapters", tests.testGraphPaginationReachabilityAndChapterTargets),
            ("empty graph", tests.testEmptyGraphHasNoDanglingActions),
            ("capacity and overhead", tests.testCapacityIsBoundedAndIncludesOverhead),
            ("malformed projects", tests.testMalformedAndUnsupportedProjectsAreRejected),
            ("conversion warnings", tests.testConversionWarningsAndFiniteTimecode),
            ("writer preflight rules", tests.testWriterPreflightRules),
            ("slideshow model and timeline", tests.testSlideshowModelValidationTimelineAndLegacyOptionalDecode),
            ("stored structure", tests.testStoredStructureAndExtremeFormatting),
            ("session choices and shared chapters", tests.testSessionChoicesAndChapterRules),
            ("recovery round trip", tests.testRecoveryRoundTripPreservesInvalidEditorTextAndBaseline),
            ("recovery generation and clear", tests.testRecoveryRejectsStaleGenerationAndClearsWithoutResurrection),
            ("recovery fallback and preservation", tests.testRecoveryFallsBackAndPreservesMalformedOrFutureCurrentRecord),
            ("recovery invalid current does not replace previous", tests.testRecoverySaveDoesNotPromoteInvalidCurrentOverPrevious),
            ("recovery app-owned path", tests.testRecoveryDefaultPathIsAppOwned),
            ("motion backward decode and bounds", tests.testMotionAppearanceLegacyDecodeAndSettingsBounds),
            ("motion menu graph navigation", tests.testMotionMenuKeepsDiscGraphNavigation)
        ]
        for (name, body) in cases {
            let before = failures
            do { try body() } catch { XCTFail("\(name): \(error)") }
            print("\(failures == before ? "PASS" : "FAIL") \(name)")
        }
        do { try await tests.testProcessRunnerHasNoShellExpansionAndReportsFailure() } catch { XCTFail("\(error)") }
        do { try await tests.testProcessCancellationTerminatesWorker() } catch { XCTFail("\(error)") }
        do { try await tests.testReceiptIdentityAndImageValidation() } catch { XCTFail("\(error)") }
        do { try await tests.testMotionSourceFingerprintInvalidatesReceipt() } catch { XCTFail("Motion fingerprint: \(error)") }
        do { try await tests.testSelectedVideoDuration() } catch { XCTFail("\(error)") }
        do { try await tests.testLegacyAppearanceLoadsAndRendersLikeOriginal() } catch { XCTFail("Legacy appearance: \(error)") }
        tests.testMenuLayoutsKeepPaginatedActionsInsideCanvas()
        do { try await tests.testMissingBackgroundRemainsEditableButBlocksExportAndReceiptWrite() } catch { XCTFail("Background validation: \(error)") }
        do { try await tests.testRuntimePreflight() } catch { XCTFail("Runtime preflight: \(error)") }
        do { try await tests.testBurnLiveOutputAndVerificationFailureLog() } catch { XCTFail("Burn live diagnostics: \(error)") }
        print("\(cases.count + 10) scenarios, \(checks) assertions, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
