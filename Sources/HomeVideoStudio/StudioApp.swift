import SwiftUI
import AppKit
import AVKit
import Observation
import DiscCore
import UniformTypeIdentifiers
import StudioSession

// Use the property-wrapper type explicitly: the macOS 27 SDK also exposes a
// State macro whose compiler plugin is not shipped in Command Line Tools.
private typealias ViewState<Value> = SwiftUI.State<Value>

@main struct HomeVideoStudioApp: App {
    @ViewState private var store = StudioStore()
    @NSApplicationDelegateAdaptor(AppLifecycleDelegate.self) private var lifecycle
    var body: some Scene {
        Window("HomeReel", id: "studio") {
            StudioView().environment(store).frame(minWidth: 1120, minHeight: 720)
                .background(CloseGuard(store: store))
                .onAppear { lifecycle.store = store; NSApp.setActivationPolicy(.regular); NSApp.activate(ignoringOtherApps: true) }
        }.defaultSize(width: 1320, height: 820)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Project") { store.newProject() }.keyboardShortcut("n")
                Button("Open Project…") { store.openProject() }.keyboardShortcut("o")
                Button("New from Template…") { store.showTemplates = true }.disabled(store.working)
                Button("Save as Template…") { store.saveProjectTemplate() }.disabled(store.working)
                Button("Save Project") { _ = store.save() }.keyboardShortcut("s")
                Button("Save Project As…") { _ = store.save(asNew: true) }.keyboardShortcut("s", modifiers: [.command, .shift])
                Divider()
                Button("Prepared Disc…") { store.showPreparedJob = true }.disabled(store.working)
            }
            CommandGroup(replacing: .appInfo) {
                Button("About HomeReel") {
                    NSApp.orderFrontStandardAboutPanel(options: [.applicationName: "HomeReel"])
                }
            }
        }
    }
}
@MainActor final class AppLifecycleDelegate: NSObject, NSApplicationDelegate {
    weak var store: StudioStore?
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        (store?.confirmClose() ?? true) ? .terminateNow : .terminateCancel
    }
}
private struct CloseGuard: NSViewRepresentable {
    let store: StudioStore
    func makeCoordinator() -> Coordinator { Coordinator(store: store) }
    func makeNSView(context: Context) -> GuardView {
        let view = GuardView()
        view.attach = { [weak coordinator = context.coordinator] window in window?.delegate = coordinator }
        return view
    }
    func updateNSView(_ view: GuardView, context: Context) {
        view.attach = { [weak coordinator = context.coordinator] window in window?.delegate = coordinator }
        view.attach?(view.window)
    }
    final class Coordinator: NSObject, NSWindowDelegate {
        weak var store: StudioStore?
        init(store: StudioStore) { self.store = store }
        func windowShouldClose(_ sender: NSWindow) -> Bool { store?.confirmClose() ?? true }
    }
    final class GuardView: NSView {
        var attach: ((NSWindow?) -> Void)?
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); attach?(window) }
    }
}

struct ChapterDraft: Codable, Equatable {
    var titleID: UUID
    var chapterID: UUID
    var name: String
    var timeText: String
}

@Observable @MainActor final class StudioStore {
    var project = StudioProject()
    var saved = StudioProject()
    var projectURL: URL?
    var selectedID: UUID?
    var section = 0
    var status = "Add your home videos to begin."
    var error: String?
    var busy = false
    var automaticPreparation = true
    var automaticCapacity = true
    var automaticPreparationNote: String?
    var exportTask: Task<Void, Never>?
    var burnTask: Task<Void, Never>?
    var burnStatus = "Check for your Blu-ray writer after exporting."
    var canBurn = false
    var writers = [OpticalWriter]()
    var selectedWriterID: String?
    var burnPreflight: BurnPreflight?
    var burnProgress: String?
    var burnLogURL: URL?
    var slideshowDraft: SlideshowSpec?
    var slideshowDraftTitleID: UUID?
    var slideshowDraftIsNew = false
    var slideshowPhotoDurationDrafts = [UUID: String]()
    var slideshowPhotoDurationErrors = [UUID: String]()
    var slideshowRenderTask: Task<Void, Never>?
    var slideshowPreviewURL: URL?
    var slideshowPreviewPlayer = AVPlayer()
    var slideshowProgress: String?
    var slideshowChapterReplacementRequested = false
    var motionPreviewURL: URL?
    var motionPreviewPlayer = AVPlayer()
    var motionPreviewTask: Task<Void, Never>?
    var motionPreviewTaskID: UUID?
    var motionPreviewMessage: String?
    var motionPreviewSnapshot: StudioProject?
    var motionStartDraft = "0"
    var motionDurationDraft = "8"
    var motionDraftsSeeded = false
    let recoveryStore = RecoveryStore()
    var recoveryOffer: RecoveryOffer?
    var recoveryPromptShown = false
    var recoverySuspended = false
    var recoveryGeneration: UInt64 = 0
    var recoveryTask: Task<Void, Never>?
    var recoveryStatus: String?
    var recoveredUnsavedState = false
    var runtimeCheckRunning = false
    var runtimeReport: RuntimePreflightReport?
    var runtimeCheckError: String?
    var menuArtwork: MenuArtwork?
    var menuArtworkSnapshot: StudioProject?
    var menuArtworkPageID: String?
    var menuArtworkTask: Task<Void, Never>?
    var menuArtworkTaskID: UUID?
    var menuArtworkError: String?
    var menuArtworkProgress: String?
    var pageAssetsTask: Task<Void, Never>?
    var pageAssetsTaskID: UUID?
    var pageAssetsProgress: String?
    var preparedDisc = PreparedJobController()
    var showPreparedJob = false
    var showYearlyBacklog = false
    var showTemplates = false
    var working: Bool { busy || exportTask != nil || burnTask != nil || slideshowRenderTask != nil || motionPreviewTask != nil || pageAssetsTask != nil || preparedDisc.hasActiveOperation }
    var exportReceipt: ExportReceipt?
    var freshReceipt: ExportReceipt? {
        guard let receipt = exportReceipt, receipt.matches(project: project), FileManager.default.isReadableFile(atPath: receipt.isoURL.path) else { return nil }
        return receipt
    }
    var chapterDrafts = [UUID: ChapterDraft]()
    var chapterDraftErrors = [UUID: String]()
    var currentTime = 0.0
    var showMenu = true
    var pageID = "home"
    var focus = 0
    var history = [String]()
    @ObservationIgnored let player = AVPlayer()
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var slideshowEndObserver: NSObjectProtocol?
    @ObservationIgnored private var sequence = false
    var selected: VideoTitle? { project.titles.first { $0.id == selectedID } }
    var graph: MenuGraph { MenuGraph.make(project: project) }
    var page: MenuPage? { graph.page(id: pageID) ?? graph.page(id: "home") }
    var menuAppearance: MenuAppearance { project.menuAppearance ?? MenuAppearance() }
    var menuArtworkIsCurrent: Bool { menuArtworkSnapshot == project && menuArtworkPageID == page?.id }
    var currentMenuArtwork: MenuArtwork? { menuArtworkIsCurrent ? menuArtwork : nil }
    var dirty: Bool {
        let startValue = Double(motionStartDraft)
        let durationValue = Double(motionDurationDraft)
        let motionDraftDirty = motionDraftsSeeded && menuAppearance.motionVideoPath != nil &&
            (startValue == nil || durationValue == nil || startValue != (menuAppearance.motionStartSeconds ?? 0) || durationValue != (menuAppearance.motionDurationSeconds ?? 8))
        return recoveredUnsavedState || project != saved || !chapterDrafts.isEmpty || slideshowDraft != nil || motionDraftDirty
    }
    init() {
        saved = project; recoveryOffer = recoveryStore.load()
        recoveryGeneration = max(recoveryOffer?.generation ?? 0, recoveryStore.generationWatermark)
        recoveryStatus = recoveryStore.lastLoadIssue
        restoreLastSessionIfAvailable()
    }

    private struct RecoveryEditingPayload: Codable {
        var chapterDrafts: [UUID: ChapterDraft]
        var slideshowDraft: SlideshowSpec?
        var slideshowDraftTitleID: UUID?
        var slideshowDraftIsNew: Bool
        var slideshowPhotoDurationDrafts: [UUID: String]
        var slideshowChapterReplacementRequested: Bool
        var motionStartDraft: String
        var motionDurationDraft: String
    }

    func scheduleRecoveryCheckpoint() {
        guard !recoverySuspended, recoveryOffer == nil, dirty else { return }
        recoveryTask?.cancel()
        recoveryTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled, let self else { return }
            self.flushRecoveryCheckpoint()
        }
    }
    func flushRecoveryCheckpoint() {
        guard !recoverySuspended, recoveryOffer == nil, dirty else { return }
        recoveryTask?.cancel(); recoveryTask = nil
        let payload = RecoveryEditingPayload(chapterDrafts: chapterDrafts, slideshowDraft: slideshowDraft,
            slideshowDraftTitleID: slideshowDraftTitleID, slideshowDraftIsNew: slideshowDraftIsNew,
            slideshowPhotoDurationDrafts: slideshowPhotoDurationDrafts,
            slideshowChapterReplacementRequested: slideshowChapterReplacementRequested,
            motionStartDraft: motionStartDraft, motionDurationDraft: motionDurationDraft)
        do {
            let data = try JSONEncoder().encode(payload)
            recoveryGeneration &+= 1
            try recoveryStore.save(RecoveryCheckpoint(project: project, savedProject: saved,
                projectURL: projectURL?.path, editingPayload: data), generation: recoveryGeneration)
            recoveryStatus = nil
        } catch { recoveryStatus = "Recovery snapshot failed: \(error.localizedDescription)" }
    }
    func decideRecovery(_ choice: String) {
        guard let offer = recoveryOffer else { return }
        switch choice {
        case "Recover":
            recoveryStatus = nil
            let c = offer.checkpoint
            project = c.project; saved = c.savedProject; projectURL = c.projectURL.map(URL.init(fileURLWithPath:))
            automaticPreparation = false; automaticCapacity = false; automaticPreparationNote = nil
            if let data = c.editingPayload, let payload = try? JSONDecoder().decode(RecoveryEditingPayload.self, from: data) {
                chapterDrafts = payload.chapterDrafts; slideshowDraft = payload.slideshowDraft
                slideshowDraftTitleID = payload.slideshowDraftTitleID; slideshowDraftIsNew = payload.slideshowDraftIsNew
                slideshowPhotoDurationDrafts = payload.slideshowPhotoDurationDrafts
                slideshowChapterReplacementRequested = payload.slideshowChapterReplacementRequested
                motionStartDraft = payload.motionStartDraft; motionDurationDraft = payload.motionDurationDraft
                motionDraftsSeeded = true
            }
            recoveryOffer = nil; recoveryPromptShown = true; recoverySuspended = false
            recoveredUnsavedState = true
            selectedID = project.titles.first?.id; resetMenu()
            recoveryGeneration &+= 1
            status = offer.recoveredFromPrevious ? "Recovered the previous autosave; current edits are unsaved." : "Recovered autosave; current edits are unsaved."
            scheduleRecoveryCheckpoint()
        case "Discard":
            do { try recoveryStore.clear(); recoveryOffer = nil; recoveryPromptShown = true; recoverySuspended = false; recoveryStatus = nil; status = "Recovery discarded."; restoreLastSessionIfAvailable(); scheduleRecoveryCheckpoint() }
            catch { recoveryStatus = "Could not clear recovery snapshot: \(error.localizedDescription)" }
        default:
            recoveryPromptShown = true; recoverySuspended = true; recoveryStatus = "Recovery is waiting for a decision."
        }
    }
    func clearRecoveryRecord() {
        recoveryTask?.cancel(); recoveryTask = nil
        do { try recoveryStore.clear(); recoveryStatus = nil; recoveryOffer = nil; recoverySuspended = false }
        catch { recoveryStatus = "Could not clear recovery snapshot: \(error.localizedDescription)" }
    }

    func select(_ id: UUID?) {
        guard slideshowDraft == nil else { return }
        guard id == selectedID || commitChapterDrafts() else { return }
        sequence = false
        selectedID = id
        guard let title = selected else { player.pause(); player.replaceCurrentItem(with: nil); return }
        load(title, at: 0, play: false)
    }
    func load(_ title: VideoTitle, at time: Double, play: Bool) {
        if title.slideshow != nil {
            selectedID = title.id
            player.pause(); player.replaceCurrentItem(with: nil)
            slideshowPreviewPlayer.pause()
            slideshowPreviewPlayer.replaceCurrentItem(with: nil)
            if let oldPreview = slideshowPreviewURL { try? FileManager.default.removeItem(at: oldPreview) }
            slideshowPreviewURL = nil
            if play { renderSlideshowPreview(at: time) }
            return
        }
        slideshowPreviewPlayer.pause()
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        selectedID = title.id
        let item = AVPlayerItem(url: URL(fileURLWithPath: title.sourcePath))
        player.replaceCurrentItem(with: item)
        player.seek(to: CMTime(seconds: time, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = time
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self, weak item] _ in
            Task { @MainActor in
                guard let self, let item, self.player.currentItem === item else { return }
                if (self.sequence || self.project.endBehavior == .nextTitle),
                   let index = self.project.titles.firstIndex(where: { $0.id == title.id }),
                   index + 1 < self.project.titles.count {
                    self.load(self.project.titles[index+1], at: 0, play: true)
                } else { self.resetMenu() }
            }
        }
        if play { player.play(); showMenu = false }
    }
    func resetMenu() { player.pause(); slideshowPreviewPlayer.pause(); showMenu = true; pageID = "home"; focus = 0; history = []; sequence = false }
    func previewChapter(_ titleID: UUID, chapterID: UUID) {
        guard commitChapterDrafts() else { player.pause(); showMenu = true; sequence = false; return }
        guard let title = project.titles.first(where: { $0.id == titleID }),
              let chapter = title.chapters.first(where: { $0.id == chapterID }) else {
            player.pause(); showMenu = true; sequence = false; return
        }
        sequence = false
        load(title, at: chapter.time, play: true)
    }
    func removeChapter(_ chapterID: UUID) {
        guard commitChapterDrafts() else { return }
        editTitle { $0.chapters.removeAll { $0.id == chapterID } }
    }
    func activate(_ button: DiscCore.MenuButton) {
        switch button.action {
        case .showPage(let id): history.append(pageID); pageID = id; focus = 0
        case .playAll:
            sequence = true
            if let title = project.titles.first { load(title, at: 0, play: true) }
        case .playTitle(let id, let time):
            sequence = false
            if let title = project.titles.first(where: { $0.id == id }) { load(title, at: time, play: true) }
        }
    }
    func moveFocus(_ delta: Int) {
        guard let count = page?.buttons.count, count > 0 else { return }
        focus = (focus + delta + count) % count
    }
    func addVideos() {
        guard slideshowDraft == nil else { error = "Apply or cancel the slideshow changes before adding videos."; return }
        guard !working, commitChapterDrafts() else { return }
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.movie]; panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        importVideos(urls: panel.urls)
    }
    func applyAutomaticRecommendation(including imported: [VideoTitle] = []) {
        let videos = project.titles.filter { $0.slideshow == nil } + imported
        guard !videos.isEmpty else { automaticPreparationNote = nil; return }
        guard let recommendation = AutomaticPreparation.recommend(titles: videos) else {
            automaticPreparationNote = "A picture format could not be recommended for these videos. Review the format before exporting."; return
        }
        if recommendation.profile != project.profile {
            do {
                for title in project.titles {
                    try ChapterValidation.validate(title: title, proposed: title.chapters, profile: recommendation.profile)
                }
                project.profile = recommendation.profile
            } catch {
                automaticPreparationNote = "The suggested picture format would invalidate existing chapters. Your format and chapter times were preserved; review them manually."; return
            }
        }
        automaticPreparationNote = recommendation.warnings.joined(separator: " ")
    }
    @discardableResult func importVideos(urls: [URL]) -> Bool {
        guard slideshowDraft == nil else { error = "Apply or cancel the slideshow changes before adding videos."; return false }
        guard !working, commitChapterDrafts() else { return false }
        guard !urls.isEmpty else { error = "Drop one or more movie files to add them."; return false }
        busy = true
        Task {
            defer { busy = false }
            var failures = [String](), imported = [VideoTitle]()
            for url in urls {
                guard url.isFileURL, let type = UTType(filenameExtension: url.pathExtension), (type.conforms(to: .movie) || type.conforms(to: .video)) else {
                    failures.append("\(url.lastPathComponent): Choose a supported movie file."); continue
                }
                status = "Reading \(url.lastPathComponent)…"
                do {
                    let metadata = try await MediaProbe.inspect(url)
                    imported.append(VideoTitle(sourcePath: url.path, name: url.deletingPathExtension().lastPathComponent,
                                               metadata: metadata, chapters: []))
                } catch { failures.append("\(url.lastPathComponent): \(error.localizedDescription)") }
            }
            if automaticPreparation, !imported.isEmpty { applyAutomaticRecommendation(including: imported) }
            for var title in imported {
                title.chapters = AutomaticChapters.generate(titleID: title.id, duration: title.duration, frameRate: project.profile.frameRate)
                project.titles.append(title); select(title.id)
            }
            status = "\(project.titles.count) videos in your project."
            if !failures.isEmpty { error = failures.joined(separator: "\n") }
        }
        return true
    }
    func beginSlideshow() {
        guard !working, slideshowDraft == nil, commitChapterDrafts() else { return }
        selectedID = nil; player.pause(); player.replaceCurrentItem(with: nil)
        slideshowDraft = SlideshowSpec(photos: [])
        slideshowPhotoDurationDrafts = [:]; slideshowPhotoDurationErrors = [:]
        slideshowDraftTitleID = UUID()
        slideshowDraftIsNew = true
    }
    func editSlideshow() {
        guard !working, commitChapterDrafts(), let title = selected, let spec = title.slideshow else { return }
        slideshowDraft = spec; slideshowDraftTitleID = title.id; slideshowDraftIsNew = false
        slideshowPhotoDurationDrafts = Dictionary(uniqueKeysWithValues: spec.photos.map { ($0.id, String($0.duration)) })
        slideshowPhotoDurationErrors = [:]
    }
    func discardSlideshowDraft() {
        slideshowDraft = nil; slideshowDraftTitleID = nil; slideshowDraftIsNew = false; slideshowChapterReplacementRequested = false
        slideshowPhotoDurationDrafts = [:]; slideshowPhotoDurationErrors = [:]
    }
    func replaceChapterDraftsForSlideshow(_ titleID: UUID) {
        guard slideshowDraftTitleID == titleID else { return }
        slideshowChapterReplacementRequested = true
    }
    func addSlideshowPhotos() {
        guard slideshowDraft != nil else { return }
        let panel = NSOpenPanel(); panel.title = "Add Photos to Slideshow"; panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK, var draft = slideshowDraft else { return }
        let existing = Set(draft.photos.map(\.sourcePath))
        draft.photos += panel.urls.filter { !existing.contains($0.path) }.map {
            SlideshowPhoto(sourcePath: $0.path, name: $0.deletingPathExtension().lastPathComponent)
        }
        for photo in draft.photos where slideshowPhotoDurationDrafts[photo.id] == nil {
            slideshowPhotoDurationDrafts[photo.id] = String(photo.duration)
        }
        slideshowDraft = draft
    }
    func updateSlideshowPhotoDuration(_ id: UUID, text: String) {
        slideshowPhotoDurationDrafts[id] = text
        slideshowPhotoDurationErrors.removeValue(forKey: id)
    }
    func slideshowPhotoDurationText(_ photo: SlideshowPhoto) -> String {
        slideshowPhotoDurationDrafts[photo.id] ?? String(photo.duration)
    }
    func relinkSlideshowPhoto(_ photoID: UUID) {
        guard let index = slideshowDraft?.photos.firstIndex(where: { $0.id == photoID }) else { return }
        let panel = NSOpenPanel(); panel.title = "Relink Slideshow Photo"; panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        slideshowDraft?.photos[index].sourcePath = url.path
        slideshowDraft?.photos[index].name = url.deletingPathExtension().lastPathComponent
    }
    func applySlideshowDraft() {
        // Commit the active native field editor before reading staged text.
        if let window = NSApp.keyWindow, !window.makeFirstResponder(nil) {
            error = "Finish editing the photo duration before applying."
            return
        }
        guard var spec = slideshowDraft, let id = slideshowDraftTitleID else { return }
        guard !spec.photos.isEmpty else { error = "Add at least one photo to the slideshow."; return }
        slideshowPhotoDurationErrors.removeAll()
        var durationsAreValid = true
        for index in spec.photos.indices {
            let photo = spec.photos[index]
            let text = slideshowPhotoDurationDrafts[photo.id] ?? String(photo.duration)
            guard let duration = Double(text), duration.isFinite, (1...SlideshowRenderer.maximumPhotoDuration).contains(duration) else {
                slideshowPhotoDurationErrors[photo.id] = "Enter a number from 1 to 600 seconds."
                durationsAreValid = false
                continue
            }
            spec.photos[index].duration = duration
        }
        guard durationsAreValid else { error = "Fix the highlighted photo durations before applying."; return }
        do { try SlideshowRenderer.validate(spec) }
        catch { self.error = error.localizedDescription; return }
        let duration = SlideshowRenderer.duration(of: spec)
        guard duration > 0, duration.isFinite else { error = "The photo durations must add up to a positive slideshow length."; return }
        let metadata = MediaMetadata(duration: duration, width: project.profile.width, height: project.profile.height,
                                    frameRate: project.profile.frameRate, codec: "slideshow", hasAudio: spec.soundtrackPath != nil)
        if let index = project.titles.firstIndex(where: { $0.id == id }) {
            var candidate = project.titles[index]
            let chapters = slideshowChapterReplacementRequested ? SlideshowRenderer.generatedChapters(for: spec) : candidate.chapters
            if let lastChapter = chapters.map(\.time).max(), lastChapter >= duration {
                error = "This timing change moves the last chapter past the slideshow end. Adjust chapter times or duration before applying; existing chapters were preserved."
                return
            }
            candidate.slideshow = spec; candidate.metadata = metadata; candidate.chapters = chapters
            project.titles[index] = candidate
        } else if slideshowDraftIsNew {
            project.titles.append(VideoTitle(id: id, sourcePath: "", name: "Photo Slideshow", metadata: metadata,
                                             chapters: SlideshowRenderer.generatedChapters(for: spec), slideshow: spec))
            selectedID = id
        } else {
            error = "This slideshow title no longer exists. Its pending changes are still retained; cancel them before continuing."
            return
        }
        let rebuilt = slideshowChapterReplacementRequested
        discardSlideshowDraft(); status = rebuilt ? "Slideshow changes and photo chapters applied." : "Slideshow changes applied. Existing chapter times were preserved."
    }
    func renderSlideshowPreview(at startTime: Double = 0) {
        guard let spec = selected?.slideshow, !spec.photos.isEmpty, !working else { return }
        slideshowRenderTask?.cancel()
        let target = FileManager.default.temporaryDirectory.appendingPathComponent("homereel-preview-\(UUID().uuidString).mp4")
        slideshowProgress = "Rendering slideshow preview…"
        let profile = project.profile
        let projectSnapshot = project
        slideshowRenderTask = Task { [weak self] in
            defer { if self?.slideshowRenderTask != nil { self?.slideshowRenderTask = nil; self?.slideshowProgress = nil } }
            do {
                let url = try await SlideshowRenderer.render(spec: spec, profile: profile, destination: target) { message in
                    Task { @MainActor [weak self] in self?.slideshowProgress = message }
                }
                try Task.checkCancellation()
                guard let self, self.project == projectSnapshot, self.selected?.slideshow == spec, self.project.profile == profile else { try? FileManager.default.removeItem(at: url); return }
                let previousPreview = self.slideshowPreviewURL
                let item = AVPlayerItem(url: url)
                self.slideshowPreviewPlayer.replaceCurrentItem(with: item)
                if let previousPreview, previousPreview != url { try? FileManager.default.removeItem(at: previousPreview) }
                self.slideshowPreviewURL = url
                if let oldObserver = self.slideshowEndObserver { NotificationCenter.default.removeObserver(oldObserver) }
                self.slideshowEndObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self, weak item] _ in
                    Task { @MainActor in
                        guard let self, let item, self.slideshowPreviewPlayer.currentItem === item else { return }
                        if (self.sequence || self.project.endBehavior == .nextTitle),
                           let index = self.project.titles.firstIndex(where: { $0.id == self.selectedID }),
                           index + 1 < self.project.titles.count {
                            self.load(self.project.titles[index + 1], at: 0, play: true)
                        } else { self.resetMenu() }
                    }
                }
                _ = await self.slideshowPreviewPlayer.seek(to: CMTime(seconds: max(0, startTime), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
                try Task.checkCancellation()
                guard self.project == projectSnapshot, self.selected?.slideshow == spec,
                      self.project.profile == profile, self.slideshowPreviewPlayer.currentItem === item else {
                    if self.slideshowPreviewPlayer.currentItem !== item { try? FileManager.default.removeItem(at: url) }
                    return
                }
                self.slideshowPreviewPlayer.play(); self.showMenu = false
            } catch is CancellationError {
                if self?.slideshowPreviewURL == target {
                    self?.slideshowPreviewPlayer.replaceCurrentItem(with: nil)
                    self?.slideshowPreviewURL = nil
                }
                try? FileManager.default.removeItem(at: target)
            }
            catch { self?.error = "Slideshow preview failed: \(error.localizedDescription)" }
        }
    }
    func cancelSlideshowRender() { slideshowRenderTask?.cancel(); slideshowPreviewPlayer.pause() }
    func editTitle(_ action: (inout VideoTitle) -> Void) {
        guard let index = project.titles.firstIndex(where: { $0.id == selectedID }) else { return }
        action(&project.titles[index])
    }
    func addChapter(at time: Double) {
        guard slideshowDraft == nil else { error = "Apply or cancel the slideshow changes before editing chapters."; return }
        guard let title = selected, time.isFinite, time >= 0, time < title.duration else { error = "Choose a chapter time within the video."; return }
        guard !title.chapters.contains(where: { abs($0.time-time) < 0.05 }) else { error = "A chapter already exists at this time."; return }
        editTitle { $0.chapters.append(Chapter(name: "Chapter \($0.chapters.count+1)", time: time)); $0.chapters.sort { $0.time < $1.time } }
    }
    func draft(for chapter: Chapter, titleID: UUID) -> ChapterDraft {
        chapterDrafts[chapter.id] ?? ChapterDraft(titleID: titleID, chapterID: chapter.id,
            name: chapter.name, timeText: String(format: "%.3f", chapter.time))
    }
    func updateDraft(_ draft: ChapterDraft) {
        chapterDrafts[draft.chapterID] = draft
        chapterDraftErrors.removeValue(forKey: draft.chapterID)
    }
    @discardableResult func commitChapterDrafts(reportErrors: Bool = true) -> Bool {
        guard !chapterDrafts.isEmpty else { return true }
        chapterDraftErrors.removeAll()
        var proposedByTitle = [UUID: [Chapter]]()
        var failedID: UUID?
        var failure = ""
        for title in project.titles {
            var chapters = title.chapters
            for i in chapters.indices {
                guard let draft = chapterDrafts[chapters[i].id] else { continue }
                guard draft.titleID == title.id else { failedID = chapters[i].id; failure = "This chapter belongs to another video."; break }
                guard let time = Double(draft.timeText), time.isFinite else {
                    failedID = chapters[i].id; failure = "Enter a valid time in seconds."; break
                }
                chapters[i].name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
                chapters[i].time = time
            }
            if failedID != nil { break }
            chapters.sort { $0.time < $1.time }
            do { try ChapterValidation.validate(title: title, proposed: chapters, profile: project.profile) }
            catch {
                failedID = chapterDrafts.values.first(where: { $0.titleID == title.id })?.chapterID
                failure = error.localizedDescription
                break
            }
            proposedByTitle[title.id] = chapters
        }
        if !failure.isEmpty {
            if let failedID { chapterDraftErrors[failedID] = failure }
            if reportErrors { error = "Chapter edit needs attention: \(failure)" }
            return false
        }
        for i in project.titles.indices {
            if let chapters = proposedByTitle[project.titles[i].id] { project.titles[i].chapters = chapters }
        }
        chapterDrafts.removeAll(); chapterDraftErrors.removeAll()
        return true
    }
    func rebuildAutomaticChapters() {
        guard !working, slideshowDraft == nil, commitChapterDrafts(), let title = selected else { return }
        let alert = NSAlert()
        alert.messageText = "Rebuild automatic chapters?"
        alert.informativeText = "This replaces this video’s existing chapters and names with Beginning, 25%, Halfway and 75% where possible."
        alert.addButton(withTitle: "Rebuild"); alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let chapters = AutomaticChapters.generate(titleID: title.id, duration: title.duration, frameRate: project.profile.frameRate)
        editTitle { $0.chapters = chapters }
    }
    func intervalChapters() {
        guard slideshowDraft == nil else { error = "Apply or cancel the slideshow changes before editing chapters."; return }
        guard commitChapterDrafts(), let title = selected else { return }
        for t in stride(from: 300.0, to: title.duration, by: 300.0) where !title.chapters.contains(where: { abs($0.time-t) < 0.05 }) {
            editTitle { $0.chapters.append(Chapter(name: timecode(t), time: t)); $0.chapters.sort { $0.time < $1.time } }
        }
    }
    func relink() {
        guard slideshowDraft == nil else { error = "Apply or cancel the slideshow changes before relinking a video."; return }
        guard commitChapterDrafts(), let id = selectedID else { return }
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.movie]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                let metadata = try await MediaProbe.inspect(url)
                guard let index = project.titles.firstIndex(where: { $0.id == id }) else { return }
                var candidate = project
                candidate.titles[index].sourcePath = url.path; candidate.titles[index].metadata = metadata
                try ProjectStructure.validate(candidate)
                project = candidate
                select(id); status = "Video relinked. Review chapter times if its length changed."
            } catch { self.error = error.localizedDescription }
        }
    }
    func save(asNew: Bool = false) -> Bool {
        guard recoveryOffer == nil else { error = "Choose Recover or Discard Recovery before saving this session."; return false }
        if slideshowDraft != nil {
            applySlideshowDraft()
            guard slideshowDraft == nil else { return false }
        }
        guard commitChapterDrafts() else { return false }
        var target = asNew ? nil : projectURL
        if target == nil {
            let panel = NSSavePanel(); panel.allowedContentTypes = [UTType(filenameExtension: "homedisc") ?? .json]; panel.canCreateDirectories = true
            panel.isExtensionHidden = false
            panel.nameFieldStringValue = (project.name as NSString).lastPathComponent + ".homedisc"
            guard panel.runModal() == .OK else { return false }; target = panel.url
        }
        guard let target else { return false }
        if menuAppearance.motionVideoPath != nil, !applyMotionDrafts() { return false }
        do { try ProjectStore.save(project, to: target); projectURL = target; saved = project; recoveredUnsavedState = false; clearRecoveryRecord(); recoveryOffer = nil; recoverySuspended = false; status = "Project saved."; rememberSession(); return true }
        catch { self.error = error.localizedDescription; return false }
    }
    func mayReplace() -> Bool {
        guard recoveryOffer == nil else { error = "Choose Recover or Discard Recovery before replacing this session."; return false }
        let initial = SessionPolicy.decide(isDirty: dirty, hasActiveJob: working)
        guard initial != .blocked else { error = "Wait for the current job to finish before replacing this project."; return false }
        let decision = SessionPolicy.decide(isDirty: dirty, hasActiveJob: working)
        guard decision == .prompt else { return decision == .proceed }
        let alert = NSAlert(); alert.messageText = "Save changes before replacing this project?"
        alert.informativeText = "Your current changes have not been saved."
        alert.addButton(withTitle: "Save"); alert.addButton(withTitle: "Discard"); alert.addButton(withTitle: "Cancel")
        let result = alert.runModal()
        let choice: SessionPolicy.Choice = result == .alertFirstButtonReturn ? .save
            : result == .alertSecondButtonReturn ? .discard : .cancel
        switch SessionPolicy.decide(isDirty: dirty, hasActiveJob: working, choice: choice) {
        case .save: return save()
        case .proceed:
            project = saved; recoveredUnsavedState = false; clearRecoveryRecord()
            chapterDrafts.removeAll(); chapterDraftErrors.removeAll()
            discardSlideshowDraft()
            motionDraftsSeeded = false
        seedMotionTimingDraftsIfNeeded()
            select(project.titles.first?.id)
            return true
        default: return false
        }
    }
    func installTemplateProject(_ newProject: StudioProject) {
        clearRecoveryRecord(); recoveryOffer = nil; recoverySuspended = false
        discardSlideshowDraft(); chapterDrafts.removeAll(); chapterDraftErrors.removeAll()
        project = newProject; saved = StudioProject(); projectURL = nil; recoveredUnsavedState = false
        automaticPreparation = false; automaticCapacity = false; automaticPreparationNote = nil
        motionDraftsSeeded = false; seedMotionTimingDraftsIfNeeded()
        select(project.titles.first?.id); resetMenu(); exportReceipt = nil; canBurn = false
        status = "Template project created. Choose its menu background, music and scene images in Menu."
    }
    func saveProjectTemplate() {
        guard !working, slideshowDraft == nil, commitChapterDrafts() else { return }
        let alert = NSAlert(); alert.messageText = "Save as Template"
        alert.informativeText = "Saves the design and video labels without movies, music or images."
        let field = NSTextField(string: project.name); field.frame = NSRect(x: 0, y: 0, width: 280, height: 24); alert.accessoryView = field
        alert.addButton(withTitle: "Save"); alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("HomeReel/Templates", isDirectory: true)
        do { try DiscTemplateStore(directory: directory).save(.capture(project: project, name: field.stringValue)); status = "Template saved." }
        catch { self.error = error.localizedDescription }
    }
    func newProject() {
        guard recoveryOffer == nil else { error = "Choose Recover or Discard Recovery before starting a new project."; return }
        guard mayReplace() else { return }; clearRecoveryRecord(); recoveryOffer = nil; recoverySuspended = false
        project = StudioProject(); saved = project; projectURL = nil; recoveredUnsavedState = false; motionDraftsSeeded = false
        automaticPreparation = true; automaticCapacity = true; automaticPreparationNote = nil
        seedMotionTimingDraftsIfNeeded()
        discardSlideshowDraft()
        select(nil); resetMenu(); exportReceipt = nil; chapterDrafts.removeAll(); chapterDraftErrors.removeAll()
        canBurn = false; status = "New project."
    }
    func openProject() {
        guard recoveryOffer == nil else { error = "Choose Recover or Discard Recovery before opening another project."; return }
        guard !working else { return }
        let panel = NSOpenPanel(); panel.allowedFileTypes = ["homedisc", "json"]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let loaded = try ProjectStore.load(from: url)
            guard mayReplace() else { return }
            clearRecoveryRecord(); recoveryOffer = nil; recoverySuspended = false; recoveredUnsavedState = false
            discardSlideshowDraft()
            project = loaded; saved = loaded; projectURL = url; exportReceipt = nil; motionDraftsSeeded = false
            automaticPreparation = false; automaticCapacity = false; automaticPreparationNote = nil
            seedMotionTimingDraftsIfNeeded()
            chapterDrafts.removeAll(); chapterDraftErrors.removeAll(); canBurn = false
            select(project.titles.first?.id); resetMenu(); status = "Project opened."
        } catch { self.error = error.localizedDescription }
    }
    func export() {
        guard slideshowDraft == nil else { error = "Apply or cancel slideshow changes before exporting."; return }
        guard !working, commitChapterDrafts() else { return }
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
        panel.title = "Choose where to prepare your disc"
        panel.prompt = "Prepare Disc"
        panel.message = "HomeReel will encode your videos and save a Blu-ray image here. This step does not burn your blank disc."
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        guard !destination.resolvingSymlinksInPath().standardizedFileURL.pathComponents.contains(where: { ($0 as NSString).pathExtension.lowercased() == "fpbf" }) else {
            error = "Choose a normal folder for the exported disc image."; return
        }
        if menuAppearance.motionVideoPath != nil, !applyMotionDrafts() { return }
        exportReceipt = nil; canBurn = false
        exportTask = Task {
            defer { exportTask = nil }
            if automaticCapacity {
                status = "Checking for blank Blu-ray media…"
                do {
                    let found = try await BurnService.discoverWriters()
                    if let capacity = AutomaticPreparation.recommendCapacity(writers: found) {
                        project.discCapacity = capacity
                        automaticPreparationNote = "Using the detected blank disc capacity."
                    } else {
                        project.discCapacity = .bd50
                        automaticPreparationNote = "No single blank disc was detected. Planning for 50 GB."
                    }
                } catch {
                    project.discCapacity = .bd50
                    automaticPreparationNote = "Could not check the writer. Planning for 50 GB."
                }
            }
            let snapshot = project
            do {
                try Task.checkCancellation()
                exportReceipt = try await AuthoringEngine.exportReceipt(project: snapshot, destination: destination) { [weak self] message in
                    Task { @MainActor in self?.status = message }
                }
                if let receipt = exportReceipt { registerPreparedExport(receipt) }
                checkBurner()
            } catch is CancellationError { status = "Export cancelled. Completed encodes are kept for retry." }
            catch { self.error = error.localizedDescription; status = "Export did not finish." }
        }
    }
    func checkBurner() {
        Task {
            do {
                let found = try await BurnService.discoverWriters()
                writers = found
                if !found.contains(where: { $0.id == selectedWriterID }) {
                    selectedWriterID = found.first(where: { $0.supportsBDR || $0.supportsBDRE })?.id
                }
                guard let receipt = freshReceipt, let selectedWriterID,
                      let writer = found.first(where: { $0.id == selectedWriterID }) else {
                    burnPreflight = nil; canBurn = false
                    burnStatus = found.isEmpty ? "No optical writer is connected." : "Choose a Blu-ray writer and check readiness."
                    return
                }
                let result = try await BurnService.preflight(iso: receipt.isoURL, writerID: writer.id)
                guard freshReceipt == receipt, self.selectedWriterID == writer.id else { return }
                burnPreflight = result; canBurn = result.ready; burnStatus = result.message
            } catch { burnPreflight = nil; canBurn = false; burnStatus = "Writer check failed: \(error.localizedDescription)" }
        }
    }
    func selectWriter(_ id: String?) {
        selectedWriterID = id; burnPreflight = nil; canBurn = false
        guard let id else { burnStatus = "Choose a writer."; return }
        checkBurner()
    }
    func checkRuntime() {
        guard !runtimeCheckRunning else { return }
        runtimeCheckRunning = true
        runtimeCheckError = nil; runtimeReport = nil
        Task {
            defer { runtimeCheckRunning = false }
            do { runtimeReport = try await RuntimePreflight.check() }
            catch { runtimeReport = nil; runtimeCheckError = error.localizedDescription }
        }
    }
    func updateMenuAppearance(_ edit: (inout MenuAppearance) -> Void) {
        guard slideshowDraft == nil else { error = "Apply or cancel the slideshow changes before editing the menu."; return }
        guard commitChapterDrafts() else { return }
        var appearance = menuAppearance
        let previous = appearance
        edit(&appearance)
        guard appearance != previous else { return }
        project.menuAppearance = appearance
        menuArtworkSnapshot = nil
        menuArtworkPageID = nil
    }
    func chooseMotionVideo() {
        let panel = NSOpenPanel(); panel.title = "Choose Menu Motion Video"; panel.allowedContentTypes = [.movie]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        project.menuAppearance = menuAppearance
        project.menuAppearance?.motionVideoPath = url.path
        project.menuAppearance?.motionStartSeconds = 0
        project.menuAppearance?.motionDurationSeconds = 8
        motionStartDraft = "0"; motionDurationDraft = "8"
        motionDraftsSeeded = true
        invalidateMotionPreview()
    }
    func seedMotionTimingDraftsIfNeeded() {
        guard !motionDraftsSeeded else { return }
        motionStartDraft = String(menuAppearance.motionStartSeconds ?? 0)
        motionDurationDraft = String(menuAppearance.motionDurationSeconds ?? 8)
        motionDraftsSeeded = true
    }
    func relinkMotionVideo() { chooseMotionVideo() }
    func chooseMenuMusic() {
        let panel = NSOpenPanel(); panel.title = "Choose Optional Menu Music"; panel.allowedContentTypes = [.audio]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        project.menuAppearance = menuAppearance; project.menuAppearance?.musicPath = url.path
    }
    func removeMenuMusic() {
        project.menuAppearance = menuAppearance; project.menuAppearance?.musicPath = nil
    }
    func removeMotionVideo() {
        project.menuAppearance = menuAppearance
        project.menuAppearance?.motionVideoPath = nil
        project.menuAppearance?.motionStartSeconds = nil
        project.menuAppearance?.motionDurationSeconds = nil
        invalidateMotionPreview()
    }
    @discardableResult func applyMotionDrafts() -> Bool {
        NSApp.keyWindow?.makeFirstResponder(nil)
        seedMotionTimingDraftsIfNeeded()
        guard let start = Double(motionStartDraft), start.isFinite, start >= 0,
              let duration = Double(motionDurationDraft), duration.isFinite, (3...30).contains(duration) else {
            error = "Enter a start time of 0 or more seconds and a motion duration from 3 to 30 seconds."; return false
        }
        project.menuAppearance = menuAppearance
        project.menuAppearance?.motionStartSeconds = start
        project.menuAppearance?.motionDurationSeconds = duration
        motionStartDraft = String(start); motionDurationDraft = String(duration)
        invalidateMotionPreview()
        return true
    }
    func invalidateMotionPreview() {
        motionPreviewTask?.cancel(); motionPreviewTask = nil; motionPreviewTaskID = nil
        if let url = motionPreviewURL { try? FileManager.default.removeItem(at: url) }
        motionPreviewPlayer.pause(); motionPreviewPlayer.replaceCurrentItem(with: nil)
        motionPreviewURL = nil; motionPreviewSnapshot = nil; motionPreviewMessage = nil
    }
    func cancelMotionPreview() {
        motionPreviewTask?.cancel(); motionPreviewTask = nil; motionPreviewTaskID = nil; motionPreviewMessage = nil
    }
    func renderMotionPreview() {
        guard !working, commitChapterDrafts(), let page, menuAppearance.motionVideoPath != nil else { return }
        guard applyMotionDrafts() else { return }
        let snapshot = project; let pageID = page.id
        let previewProject = MenuPageAssetsResolver.effectiveProject(pageID: pageID, project: snapshot)
        guard previewProject.menuAppearance?.motionVideoPath != nil else {
            error = "This page uses its own background, so the global motion background does not play on this page. Refresh the artwork preview instead."
            return
        }
        motionPreviewSnapshot = snapshot
        let target = FileManager.default.temporaryDirectory.appendingPathComponent("homereel-motion-preview-\(UUID().uuidString).mp4")
        motionPreviewMessage = "Rendering full menu motion preview…"
        let taskID = UUID(); motionPreviewTaskID = taskID
        motionPreviewTask = Task { [weak self] in
            defer {
                if self?.motionPreviewTaskID == taskID {
                    self?.motionPreviewMessage = nil; self?.motionPreviewTask = nil; self?.motionPreviewTaskID = nil
                }
            }
            do {
                let thumbnailDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("homereel-motion-thumbnails-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: thumbnailDirectory, withIntermediateDirectories: false)
                defer { try? FileManager.default.removeItem(at: thumbnailDirectory) }
                var thumbnails = [String: URL]()
                if snapshot.menuAppearance?.layout == .sceneGallery {
                    let persisted = MenuPageAssetsResolver.thumbnailURLs(pageID: page.id, project: snapshot)
                    for (index, button) in page.buttons.enumerated() {
                        try Task.checkCancellation()
                        let key = MenuRenderer.thumbnailKey(page: page, button: button)
                        if let existing = persisted[key], FileManager.default.isReadableFile(atPath: existing.path) { continue }
                        let targetTitle: VideoTitle?
                        let targetTime: Double
                        switch button.action {
                        case .playTitle(let id, let seconds):
                            targetTitle = snapshot.titles.first { $0.id == id }
                            targetTime = button.id == "play" && seconds == 0
                                ? (targetTitle.map { min($0.duration * 0.25, max(0, $0.duration - 0.1)) } ?? 0) : seconds
                        case .showPage:
                            targetTitle = UUID(uuidString: button.id).flatMap { id in snapshot.titles.first { $0.id == id } }
                            targetTime = targetTitle.map { min($0.duration * 0.25, max(0, $0.duration - 0.1)) } ?? 0
                        case .playAll: targetTitle = nil; targetTime = 0
                        }
                        guard let targetTitle, targetTitle.slideshow != nil || ToolLocator.find("ffmpeg") != nil else { continue }
                        let thumb = thumbnailDirectory.appendingPathComponent("thumb-\(index).png")
                        let image = try await MenuThumbnailExtractor.extract(title: targetTitle, at: targetTime,
                            ffmpeg: ToolLocator.find("ffmpeg"), destination: thumb)
                        thumbnails[MenuRenderer.thumbnailKey(page: page, button: button)] = image
                    }
                }
                let result = try await MenuMotionRenderer.renderPreview(page: page, project: previewProject, thumbnails: thumbnails,
                    ffmpeg: ToolLocator.find("ffmpeg"), ffprobe: ToolLocator.find("ffprobe"), destination: target)
                try Task.checkCancellation()
                guard let self, self.project == snapshot, self.page?.id == pageID else { try? FileManager.default.removeItem(at: result); return }
                self.motionPreviewURL = result; self.motionPreviewSnapshot = snapshot
                let item = AVPlayerItem(url: result)
                self.motionPreviewPlayer.replaceCurrentItem(with: item)
                self.motionPreviewPlayer.play()
            } catch is CancellationError { try? FileManager.default.removeItem(at: target) }
            catch { self?.error = "Menu motion preview failed: \(error.localizedDescription)"; try? FileManager.default.removeItem(at: target) }
        }
    }
    func chooseMenuBackground() {
        guard commitChapterDrafts() else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose Menu Background"
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        menuArtworkSnapshot = nil; menuArtworkPageID = nil
        updateMenuAppearance { $0.backgroundImagePath = url.path }
        menuArtworkError = nil
        menuArtworkProgress = nil
    }
    func removeMenuBackground() {
        updateMenuAppearance { $0.backgroundImagePath = nil }
        menuArtworkSnapshot = nil; menuArtworkPageID = nil
        menuArtworkError = nil
    }
    var menuBackgroundIsMissing: Bool {
        guard let path = menuAppearance.backgroundImagePath else { return false }
        return !FileManager.default.isReadableFile(atPath: path)
    }
    func renderMenuArtwork(commitDrafts: Bool = true) {
        guard !working, (!commitDrafts || commitChapterDrafts()), let page else { return }
        menuArtworkTask?.cancel()
        menuArtworkSnapshot = nil
        menuArtworkPageID = nil
        let snapshot = project
        let pageID = page.id
        if let path = MenuPageAssetsResolver.backgroundPath(pageID: pageID, project: snapshot), !FileManager.default.isReadableFile(atPath: path) {
            menuArtworkError = "This menu photo can’t be read. Relink it or remove it before previewing."
            return
        }
        let ffmpeg = ToolLocator.find("ffmpeg")
        menuArtworkError = nil
        menuArtworkProgress = nil
        let taskID = UUID()
        let workDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("homereel-menu-\(UUID().uuidString)", isDirectory: true)
        menuArtworkTaskID = taskID
        menuArtworkTask = Task { [weak self] in
            guard let self else { return }
            defer {
                try? FileManager.default.removeItem(at: workDirectory)
                if self.menuArtworkTaskID == taskID {
                    self.menuArtworkTask = nil
                    self.menuArtworkTaskID = nil
                    self.menuArtworkProgress = nil
                }
            }
            do {
                try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: false)
                var thumbnails = [String: URL]()
                if snapshot.menuAppearance?.layout == .sceneGallery {
                    func thumbnailTarget(_ button: DiscCore.MenuButton) -> (VideoTitle, Double)? {
                        switch button.action {
                        case .playTitle(let titleID, let seconds):
                            guard let title = snapshot.titles.first(where: { $0.id == titleID }) else { return nil }
                            if button.id == "play" && seconds == 0 {
                                return (title, min(title.duration * 0.25, max(0, title.duration - 0.1)))
                            }
                            return (title, seconds)
                        case .showPage(_):
                            guard let titleID = UUID(uuidString: button.id),
                                  let title = snapshot.titles.first(where: { $0.id == titleID }) else { return nil }
                            return (title, min(title.duration * 0.25, max(0, title.duration - 0.1)))
                        case .playAll:
                            return nil
                        }
                    }
                    let frameButtons = page.buttons.filter { button in
                        switch button.action {
                        case .playTitle(_, _): return true
                        case .showPage(_): return UUID(uuidString: button.id) != nil
                        case .playAll: return false
                        }
                    }
                    let persisted = MenuPageAssetsResolver.thumbnailURLs(pageID: page.id, project: snapshot)
                    for (index, button) in frameButtons.enumerated() {
                        try Task.checkCancellation()
                        let key = MenuRenderer.thumbnailKey(page: page, button: button)
                        if let existing = persisted[key], FileManager.default.isReadableFile(atPath: existing.path) { continue }
                        guard let (title, seconds) = thumbnailTarget(button) else { continue }
                        guard title.slideshow != nil || ffmpeg != nil else { continue }
                        self.menuArtworkProgress = "Capturing scene \(index + 1) of \(frameButtons.count)…"
                        let destination = workDirectory.appendingPathComponent("\(UUID().uuidString).png")
                        let image = try await MenuThumbnailExtractor.extract(
                            title: title, at: seconds, ffmpeg: ffmpeg, destination: destination
                        )
                        thumbnails[MenuRenderer.thumbnailKey(page: page, button: button)] = image
                    }
                }
                self.menuArtworkProgress = "Rendering menu artwork…"
                let artwork = try await MenuRenderer.render(page: page, project: snapshot, thumbnails: thumbnails)
                try Task.checkCancellation()
                guard self.project == snapshot, self.page?.id == pageID else {
                    self.menuArtworkError = "The menu changed while its preview was rendering. The latest preview will update shortly."
                    return
                }
                self.menuArtwork = artwork
                self.menuArtworkSnapshot = snapshot
                self.menuArtworkPageID = pageID
                self.menuArtworkProgress = nil
            } catch is CancellationError {
                if self.menuArtworkTaskID == taskID { self.menuArtworkProgress = nil }
                return
            } catch {
                self.menuArtworkProgress = nil
                self.menuArtworkError = error.localizedDescription
            }
        }
    }
    func burn() async {
        let deleteISOAfterVerifiedBurn = UserDefaults.standard.bool(forKey: "deleteISOAfterVerifiedBurn")
        guard !working, commitChapterDrafts() else { return }
        guard let receipt = freshReceipt else {
            burnStatus = exportReceipt == nil ? "Export the current project before writing a disc." : "Project changed since this export. Export again before writing."
            return
        }
        guard let writerID = selectedWriterID, canBurn,
              burnPreflight?.writer.id == writerID, burnPreflight?.ready == true else {
            error = "Select a writer with blank Blu-ray media and run its capacity check before writing."; return
        }
        busy = true
        defer { busy = false }
        do {
            try await receipt.validateMenuBackground()
            try await receipt.validateImage()
        } catch { burnStatus = "Export image check failed: \(error.localizedDescription)"; return }
        let alert = NSAlert(); alert.messageText = "Write this Blu-ray disc?"
        alert.informativeText = "\(burnPreflight?.message ?? "")\n\nThe write and verification cannot be cancelled once started. Keep the writer connected until it finishes."
        alert.addButton(withTitle: "Write Disc"); alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        burnTask = Task {
            defer { burnTask = nil }
            do {
                let result = try await BurnService.burn(iso: receipt.isoURL, writerID: writerID, expectedSHA256: receipt.isoSHA256) { [weak self] diagnostic in
                    Task { @MainActor in
                        self?.burnProgress = diagnostic.message
                        if let logURL = diagnostic.logURL { self?.burnLogURL = logURL }
                        self?.status = diagnostic.message
                    }
                }
                burnLogURL = result.logURL
                canBurn = false; burnPreflight = nil
                status = result.verified ? "Disc completed and verified. Insert a new blank for another copy." : "Disc write needs review."
                burnStatus = result.verified ? "Disc written and verified · SHA-256 \(result.isoSHA256)" : "Disc write finished without verified status."
                if result.verified {
                    do {
                        try PreparedExportLibrary().recordVerifiedBurn(
                            receiptURL: receipt.isoURL.deletingLastPathComponent().appendingPathComponent("export-receipt.json"),
                            isoSHA256: result.isoSHA256, writerID: result.writerID)
                    } catch { burnStatus += " · Disc verified, but Yearly Discs could not save the completion record: \(error.localizedDescription)" }
                }
                if result.verified && deleteISOAfterVerifiedBurn {
                    do {
                        try await Task.detached(priority: .utility) {
                            try ISOImageCleanup.removeVerifiedImage(at: receipt.isoURL, expectedSHA256: receipt.isoSHA256)
                        }.value
                        burnStatus += " · ISO removed; cleanup audit saved."
                    } catch {
                        let retained = FileManager.default.fileExists(atPath: receipt.isoURL.path)
                        burnStatus += retained
                            ? " · ISO retained; cleanup failed: \(error.localizedDescription)"
                            : " · ISO was removed, but cleanup audit finalization failed: \(error.localizedDescription)"
                    }
                }
            } catch {
                self.error = error.localizedDescription
                burnStatus = "Burn did not finish. The disc may already contain data. Keep the prepared image; check the writer and media before retrying with a fresh blank."
                status = "Burn stopped — review the disc before retrying."
                canBurn = false; burnPreflight = nil
            }
        }
    }
    func confirmClose() -> Bool {
        if SessionPolicy.decide(isDirty: dirty, hasActiveJob: working) == .blocked {
            let alert = NSAlert(); alert.messageText = "A project job is still running."
            alert.informativeText = "Wait for import, export, or disc writing to finish before closing the app."
            alert.addButton(withTitle: "OK"); alert.runModal(); return false
        }
        let decision = SessionPolicy.decide(isDirty: dirty, hasActiveJob: working)
        if decision != .prompt {
            if decision == .proceed, recoveryOffer == nil { clearRecoveryRecord(); rememberSession() }
            return decision == .proceed
        }
        let alert = NSAlert(); alert.messageText = "Save changes before closing?"
        alert.informativeText = "Your project has unsaved changes."
        flushRecoveryCheckpoint()
        alert.addButton(withTitle: "Save"); alert.addButton(withTitle: "Discard"); alert.addButton(withTitle: "Cancel")
        let result = alert.runModal()
        switch result {
        case .alertFirstButtonReturn:
            guard SessionPolicy.decide(isDirty: dirty, hasActiveJob: working, choice: .save) == .save, save() else { return false }
            clearRecoveryRecord(); return true
        case .alertSecondButtonReturn:
            guard SessionPolicy.decide(isDirty: dirty, hasActiveJob: working, choice: .discard) == .proceed else { return false }
            project = saved; recoveredUnsavedState = false
            chapterDrafts.removeAll(); chapterDraftErrors.removeAll()
            discardSlideshowDraft()
            motionDraftsSeeded = false; seedMotionTimingDraftsIfNeeded()
            selectedID = project.titles.first?.id
            if let selected { load(selected, at: 0, play: false) } else { player.pause(); player.replaceCurrentItem(with: nil) }
            resetMenu()
            if recoveryOffer == nil { clearRecoveryRecord(); rememberSession() }
            return true
        default:
            flushRecoveryCheckpoint()
            return SessionPolicy.decide(isDirty: dirty, hasActiveJob: working, choice: .cancel) == .proceed
        }
    }
}
struct StudioView: View {
    @Environment(StudioStore.self) private var store
    @AppStorage("deleteISOAfterVerifiedBurn") private var deleteISOAfterVerifiedBurn = false
    @ViewState private var artworkRefreshTask: Task<Void, Never>?
    private var workspace: some View {
        HStack(spacing: 0) {
            sidebar.frame(width: 245)
            Divider()
            VStack(spacing: 0) {
                if store.recoveryOffer != nil, store.recoveryPromptShown {
                    HStack {
                        Label("Previous recovery is waiting. Autosave is paused until you choose.", systemImage: "exclamationmark.triangle")
                        Spacer()
                        Button("Recover") { store.decideRecovery("Recover") }
                        Button("Discard Recovery") { store.decideRecovery("Discard") }
                    }.padding(10).background(.orange.opacity(0.16))
                }
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(store.project.name.isEmpty ? "Untitled disc" : store.project.name).font(.title2.bold())
                        Text((store.projectURL?.lastPathComponent ?? "Unsaved project") + (store.dirty ? " •" : "")).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Save") { _ = store.save() }
                    Button("Add Videos", systemImage: "plus") { store.addVideos() }.buttonStyle(.bordered).disabled(store.busy)
                }.padding(22).disabled(store.working)
                HStack(spacing: 12) {
                    Label(workflowGuidance, systemImage: workflowSymbol).font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button(workflowActionTitle, systemImage: workflowActionSymbol) { advanceWorkflow() }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                        .disabled(!workflowActionEnabled || store.working)
                }.padding(.horizontal, 22).padding(.vertical, 10)
                Divider()
                HSplitView {
                    editor.frame(minWidth: 470, maxWidth: .infinity, maxHeight: .infinity)
                        .disabled(store.busy || store.exportTask != nil || store.burnTask != nil)
                    preview.frame(minWidth: 350, idealWidth: 410, maxWidth: 500, maxHeight: .infinity)
                }
                Divider()
                HStack {
                    if store.busy || store.working { ProgressView().controlSize(.small) }
                    Text(store.recoveryStatus ?? store.status).font(.caption).lineLimit(2)
                    Spacer()
                    if store.exportTask != nil { Button("Cancel Export") { store.exportTask?.cancel() } }
                }.padding(12)
            }
        }
    }
    private var presentedWorkspace: some View {
        workspace
        .dropDestination(for: URL.self) { urls, _ in
            guard !store.showTemplates else { return false }
            return store.importVideos(urls: urls)
        }
        .alert("Please check", isPresented: Binding(get: { store.error != nil }, set: { if !$0 { store.error = nil } })) {
            Button("OK") { store.error = nil }
        } message: { Text(store.error ?? "") }
        .sheet(isPresented: Binding(get: { store.showTemplates }, set: { store.showTemplates = $0 })) { TemplateChooser(store: store) }
        .sheet(isPresented: Binding(get: { store.showPreparedJob }, set: { value in
            if !store.preparedDisc.hasActiveOperation { store.showPreparedJob = value }
        })) {
            PreparedJobView(controller: store.preparedDisc) { store.showPreparedJob = false }
        }
        .sheet(isPresented: Binding(get: { store.showYearlyBacklog }, set: { store.showYearlyBacklog = $0 })) {
            YearlyBacklogView(onPrepare: { urls, name in
                guard store.mayReplace() else { return }
                store.installTemplateProject(StudioProject(name: name))
                store.automaticPreparation = true; store.automaticCapacity = true
                _ = store.importVideos(urls: urls)
                store.section = 1
                store.showYearlyBacklog = false
            }, onOpenPrepared: { url in
                guard !store.working else { return }
                if url.lastPathComponent == "export-receipt.json" {
                    store.reviewPreparedExport(url)
                    return
                }
                store.preparedDisc.load(url)
                store.showPreparedJob = true
                store.showYearlyBacklog = false
            }, onClose: { store.showYearlyBacklog = false })
        }
    }
    private var sessionWorkspace: some View {
        presentedWorkspace
        .onChange(of: store.project) { _, _ in
            store.menuArtworkTask?.cancel()
            scheduleArtworkRefresh()
            store.slideshowPreviewPlayer.pause()
            store.slideshowPreviewPlayer.replaceCurrentItem(with: nil)
            if let oldPreview = store.slideshowPreviewURL { try? FileManager.default.removeItem(at: oldPreview) }
            store.slideshowPreviewURL = nil
            if store.freshReceipt == nil { store.canBurn = false; store.burnPreflight = nil }
            if store.motionPreviewSnapshot != store.project { store.invalidateMotionPreview() }
            store.scheduleRecoveryCheckpoint()
            store.rememberSession()
        }
        .onChange(of: store.projectURL) { _, _ in store.rememberSession() }
        .onChange(of: store.preparedDisc.jobURL) { _, _ in store.rememberSession() }
        .onChange(of: store.section) { _, _ in store.rememberSession() }
        .onChange(of: store.automaticPreparation) { _, _ in store.rememberSession() }
        .onChange(of: store.automaticCapacity) { _, _ in store.rememberSession() }
        .onChange(of: store.exportReceipt) { _, _ in store.rememberSession() }
    }

    var body: some View {
        sessionWorkspace
        .onChange(of: store.chapterDrafts) { _, _ in store.scheduleRecoveryCheckpoint() }
        .onChange(of: store.slideshowDraft) { _, _ in store.scheduleRecoveryCheckpoint() }
        .onChange(of: store.slideshowPhotoDurationDrafts) { _, _ in store.scheduleRecoveryCheckpoint() }
        .onChange(of: store.slideshowChapterReplacementRequested) { _, _ in store.scheduleRecoveryCheckpoint() }
        .onChange(of: store.motionStartDraft) { _, _ in store.scheduleRecoveryCheckpoint() }
        .onChange(of: store.motionDurationDraft) { _, _ in store.scheduleRecoveryCheckpoint() }
        .onChange(of: store.pageID) { _, _ in store.menuArtworkTask?.cancel(); scheduleArtworkRefresh(); store.invalidateMotionPreview() }
        .onChange(of: store.showMenu) { _, isShowingMenu in
            if isShowingMenu { scheduleArtworkRefresh() }
            else { artworkRefreshTask?.cancel() }
        }
        .onChange(of: store.working) { oldValue, newValue in
            if oldValue && !newValue { scheduleArtworkRefresh() }
        }
        .task(id: capacityRefreshKey) { await refreshAutomaticCapacityWhileExportIsVisible() }
        .onDisappear { artworkRefreshTask?.cancel(); store.menuArtworkTask?.cancel() }
        .onAppear { presentRecoveryOfferIfNeeded(); scheduleArtworkRefresh() }
    }
    private func scheduleArtworkRefresh() {
        artworkRefreshTask?.cancel()
        guard store.showMenu else { return }
        let pageID = store.page?.id
        let project = store.project
        artworkRefreshTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, store.showMenu, !store.working,
                  store.project == project, store.page?.id == pageID,
                  !store.menuArtworkIsCurrent else { return }
            store.renderMenuArtwork(commitDrafts: false)
        }
    }
    private var capacityRefreshKey: String {
        "\(store.section)-\(store.automaticCapacity)-\(store.project.id.uuidString)"
    }
    private func refreshAutomaticCapacityWhileExportIsVisible() async {
        guard store.section == 2, store.automaticCapacity else { return }
        while !Task.isCancelled {
            if !store.working {
                let projectID = store.project.id
                do {
                    let writers = try await BurnService.discoverWriters()
                    guard !Task.isCancelled, store.section == 2, store.automaticCapacity else { return }
                    if !store.working, store.project.id == projectID {
                        let detected = AutomaticPreparation.recommendCapacity(writers: writers)
                        let capacity = detected ?? .bd50
                        if store.project.discCapacity != capacity { store.project.discCapacity = capacity }
                        store.automaticPreparationNote = detected == nil ? "No single blank disc was detected. Planning for 50 GB." : "Using the detected blank disc capacity."
                    }
                } catch {
                    guard !Task.isCancelled, store.section == 2, store.automaticCapacity else { return }
                    if !store.working, store.project.id == projectID {
                        store.project.discCapacity = .bd50
                        store.automaticPreparationNote = "Could not check the writer. Planning for 50 GB."
                    }
                }
            }
            do { try await Task.sleep(for: .seconds(5)) }
            catch { return }
        }
    }
    private var workflowGuidance: String {
        if store.section == 0 { return store.project.titles.isEmpty ? "Add videos to begin. You can reorder and review them here." : "Videos are ready to review. Next, check the menu." }
        if store.section == 1 { return "Review the menu navigation, then prepare the disc image." }
        if store.freshReceipt == nil { return "Prepare a Blu-ray folder and ISO. Preparing does not write a disc." }
        if store.canBurn { return "The prepared image and writer are ready. Burn Disc starts a confirmed write and verification." }
        return "The prepared image is current. Check the writer and media before burning."
    }
    private var workflowSymbol: String {
        store.section == 2 ? (store.canBurn && store.freshReceipt != nil ? "checkmark.circle" : "opticaldisc") : "arrow.right.circle"
    }
    private var workflowActionTitle: String {
        if store.section == 0 { return "Review Menu" }
        if store.section == 1 { return "Continue to Prepare Disc" }
        if store.freshReceipt == nil { return "Prepare Disc…" }
        return store.canBurn ? "Burn Disc…" : "Check Writer & Media"
    }
    private var workflowActionSymbol: String {
        store.section == 2 ? (store.freshReceipt == nil ? "opticaldisc" : store.canBurn ? "opticaldisc.fill" : "checkmark.magnifyingglass") : "arrow.right"
    }
    private var workflowActionEnabled: Bool {
        if store.section == 0 { return !store.project.titles.isEmpty }
        if store.section == 1 { return true }
        if store.freshReceipt == nil { return !store.project.titles.isEmpty }
        return true
    }
    private func advanceWorkflow() {
        switch store.section {
        case 0:
            guard store.commitChapterDrafts() else { return }
            store.section = 1
        case 1:
            guard store.commitChapterDrafts() else { return }
            store.section = 2
        default:
            if store.freshReceipt == nil { store.export() }
            else if store.canBurn { Task { await store.burn() } }
            else { store.checkBurner() }
        }
    }
    private func presentRecoveryOfferIfNeeded() {
        guard !store.recoveryPromptShown, let offer = store.recoveryOffer else { return }
        let alert = NSAlert(); alert.messageText = "Recover the previous HomeReel session?"
        alert.informativeText = offer.recoveredFromPrevious
            ? "The latest snapshot was unavailable. Recover the previous saved editing state?"
            : "A recovery snapshot contains your project and unfinished editor drafts."
        alert.addButton(withTitle: "Recover"); alert.addButton(withTitle: "Discard"); alert.addButton(withTitle: "Not Now")
        let response = alert.runModal()
        store.decideRecovery(response == .alertFirstButtonReturn ? "Recover" : response == .alertSecondButtonReturn ? "Discard" : "Not Now")
    }
    private func readinessRow(_ title: String, ready: Bool, detail: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: ready ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(ready ? .green : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.callout.weight(.medium))
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
    private var workflowNavigation: some View {
        VStack(spacing: 4) {
            ForEach(0..<3, id: \.self) { step in
                Button {
                    guard store.commitChapterDrafts() else { return }
                    store.section = step
                } label: {
                    HStack {
                        Image(systemName: ["film", "rectangle.on.rectangle", "opticaldisc"][step]).frame(width: 20)
                        Text(["1 · Videos", "2 · Review Menu", "3 · Prepare & Burn"][step])
                        Spacer(minLength: 0)
                    }.padding(10)
                    .background(store.section == step ? Color.accentColor.opacity(0.18) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                }.buttonStyle(.plain)
                .accessibilityValue(store.section == step ? "Current step" : "")
            }
        }
    }
    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label("HomeReel", systemImage: "opticaldisc").font(.headline).padding(.top, 22)
            TextField("Disc title", text: Binding(get: { store.project.name }, set: { store.project.name = $0 })).textFieldStyle(.roundedBorder)
            workflowNavigation
            Text("VIDEOS & SLIDESHOWS").font(.caption.bold()).foregroundStyle(.secondary)
            List(selection: Binding(get: { store.selectedID }, set: { store.select($0) })) {
                ForEach(store.project.titles) { title in
                    VStack(alignment: .leading, spacing: 4) {
                        Label(title.name, systemImage: title.slideshow != nil ? "photo.stack" : (FileManager.default.isReadableFile(atPath: title.sourcePath) ? "film" : "exclamationmark.triangle"))
                        Text(timecode(title.duration)).font(.caption).foregroundStyle(.secondary)
                    }.tag(title.id)
                }.onMove { source, destination in
                    guard store.slideshowDraft == nil else { return }
                    guard store.commitChapterDrafts() else { return }
                    store.project.titles.move(fromOffsets: source, toOffset: destination)
                }
            }.listStyle(.sidebar).moveDisabled(store.slideshowDraft != nil)
            HStack {
                Button("↑") { move(-1) }.help("Move selected video earlier").disabled(store.selectedID == nil || store.slideshowDraft != nil)
                Button("↓") { move(1) }.help("Move selected video later").disabled(store.selectedID == nil || store.slideshowDraft != nil)
                Spacer()
                Button("Add Slideshow", systemImage: "photo.stack") { store.beginSlideshow(); store.section = 0 }
                    .disabled(store.slideshowDraft != nil)
                Button("Remove", role: .destructive) {
                    guard store.commitChapterDrafts() else { return }
                    store.project.titles.removeAll { $0.id == store.selectedID }; store.select(store.project.titles.first?.id)
                }.disabled(store.selectedID == nil || store.slideshowDraft != nil)
            }
            HStack {
                Button("New") { store.newProject() }; Button("Open…") { store.openProject() }
                Button("Templates…") { store.showTemplates = true }
            }.padding(.bottom, 16)
            Button("Yearly Discs", systemImage: "calendar") { store.showYearlyBacklog = true }
                .disabled(store.working)
            Button("Prepared Disc…", systemImage: "opticaldisc") { store.showPreparedJob = true }
                .padding(.bottom, 12)
        }.padding(.horizontal, 14).background(Color(nsColor: .controlBackgroundColor))
         .disabled(store.busy || store.working)
    }
    private func move(_ delta: Int) {
        guard store.slideshowDraft == nil else { return }
        guard store.commitChapterDrafts(), let i = store.project.titles.firstIndex(where: { $0.id == store.selectedID }),
            store.project.titles.indices.contains(i+delta) else { return }
        store.project.titles.swapAt(i, i+delta)
    }
    private func layoutCard(_ layout: MenuLayoutStyle, title: String, detail: String, symbol: String) -> some View {
        let selected = store.menuAppearance.layout == layout
        return Button {
            store.updateMenuAppearance { $0.layout = layout }
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                Image(systemName: symbol).font(.title2).foregroundStyle(.tint)
                Text(title).font(.headline)
                Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, minHeight: 92, alignment: .leading)
            .padding(12)
            .background(selected ? Color.accentColor.opacity(0.12) : Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(selected ? Color.accentColor : .clear, lineWidth: 2))
        }
        .buttonStyle(.plain)
    }
    @ViewBuilder private var editor: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                if store.section == 0 {
                    if let title = store.selected {
                        if title.slideshow != nil {
                            SlideshowEditor(store: store, title: title)
                        } else {
                        Text("The moments that matter").font(.title.bold())
                        TextField("Video name", text: Binding(get: { store.selected?.name ?? "" }, set: { name in store.editTitle { $0.name = name } })).textFieldStyle(.roundedBorder)
                        Text("\(title.metadata.width) × \(title.metadata.height) · \(String(format: "%.2f", title.metadata.frameRate)) fps · \(title.metadata.codec.uppercased())").font(.caption).foregroundStyle(.secondary)
                        if title.metadata.isHDR { Label("HDR export is not supported yet. Use an SDR version.", systemImage: "sun.max").foregroundStyle(.orange) }
                        Button("Relink source video…") { store.relink() }
                        Divider()
                        Text("Chapters").font(.title2.bold())
                        HStack {
                            Button("Add at preview position") { store.addChapter(at: store.currentTime) }
                            Button("Every 5 minutes") { store.intervalChapters() }
                            Button("Rebuild Automatic Chapters…") { store.rebuildAutomaticChapters() }
                        }
                        Text("Select Video in the preview to find a moment. Chapter starts align to the output video’s frame timing.")
                            .font(.caption).foregroundStyle(.secondary)
                        ForEach(title.chapters) { chapter in ChapterRow(chapter: chapter, title: title) }
                        }
                    } else if store.slideshowDraft != nil {
                        SlideshowEditor(store: store, title: nil)
                    } else {
                        ContentUnavailableView("Your memories, on disc", systemImage: "film.stack",
                            description: Text("Add home videos, arrange them, and choose the moments viewers can jump to."))
                        Button("Add Videos") { store.addVideos() }.buttonStyle(.borderedProminent)
                    }
                } else if store.section == 1 {
                    Text("Menu design").font(.largeTitle.bold())
                    Text("Choose how your videos appear on the disc.").foregroundStyle(.secondary)

                    VStack(alignment: .leading, spacing: 10) {
                        Text("Layout").font(.headline)
                        HStack(spacing: 12) {
                            layoutCard(.classic, title: "Classic", detail: "A clear list of video and chapter names.", symbol: "text.alignleft")
                            layoutCard(.sceneGallery, title: "Scene gallery", detail: "Picture tiles for videos and chapters.", symbol: "square.grid.2x2")
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Default background photo").font(.headline)
                        if let path = store.menuAppearance.backgroundImagePath {
                            HStack {
                                Label(URL(fileURLWithPath: path).lastPathComponent,
                                      systemImage: store.menuBackgroundIsMissing ? "exclamationmark.triangle" : "photo")
                                    .lineLimit(1)
                                    .foregroundStyle(store.menuBackgroundIsMissing ? .orange : .primary)
                                Spacer(minLength: 4)
                                Button(store.menuBackgroundIsMissing ? "Relink…" : "Change…") { store.chooseMenuBackground() }
                                Button("Remove") { store.removeMenuBackground() }
                            }
                            if store.menuBackgroundIsMissing {
                                Text("This photo can’t be found. Relink it or remove it before exporting.")
                                    .font(.caption).foregroundStyle(.orange)
                            }
                        } else {
                            Button("Choose Photo…", systemImage: "photo.badge.plus") { store.chooseMenuBackground() }
                            Text(store.graph.pages.contains { MenuPageAssetsResolver.backgroundSource(pageID: $0.id, project: store.project) != nil } ? "Some pages already have their own artwork. Review them under Advanced; this photo is the default for other pages." : "Without a photo, the selected built-in theme is used.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }

                    Toggle("Feature the first movie and show tours on the main menu", isOn: Binding(
                        get: { store.menuAppearance.featuredHome == true },
                        set: { enabled in
                            store.updateMenuAppearance {
                                $0.featuredHome = enabled ? true : nil
                                if enabled { $0.layout = .sceneGallery }
                            }
                            store.resetMenu()
                        }
                    ))
                    Toggle("Group extra videos under Room Tours", isOn: Binding(
                        get: { store.menuAppearance.roomTours == true },
                        set: { enabled in
                            store.updateMenuAppearance { $0.roomTours = enabled ? true : nil }
                            store.resetMenu()
                        }
                    ))
                    if store.menuAppearance.roomTours == true {
                        Text("The first video plays from the main menu. Each remaining video has its own button under Room Tours.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    MenuMotionEditor(store: store, showMotion: false)
                        Picker("Built-in theme", selection: Binding(
                            get: { store.project.theme },
                            set: { value in
                                guard store.commitChapterDrafts() else { return }
                                store.project.theme = value
                            }
                        )) {
                            ForEach(MenuTheme.allCases) { Text($0.displayName).tag($0) }
                        }.pickerStyle(.segmented).frame(maxWidth: 500)
                    Button("Choose page photos & music automatically…", systemImage: "wand.and.stars") { store.preparePageAssets(shuffle: false) }
                    Text("Uses frames from your videos and a music folder you choose. Review or customize each page under Advanced.")
                        .font(.caption).foregroundStyle(.secondary)
                    DisclosureGroup("Advanced · page artwork, music, motion and typography") {
                    MenuPageAssetsEditor(store: store)
                    ManualThumbnailEditor(store: store)

                    MenuMotionEditor(store: store, showMusic: false)

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Title style").font(.headline)
                        Picker("Font", selection: Binding(
                            get: { store.menuAppearance.titleFont },
                            set: { value in store.updateMenuAppearance { $0.titleFont = value } }
                        )) {
                            Text("Modern").tag(MenuTitleFont.modern)
                            Text("Serif").tag(MenuTitleFont.serif)
                        }.pickerStyle(.segmented).frame(maxWidth: 340)

                        Picker("Accent", selection: Binding(
                            get: { store.menuAppearance.accent },
                            set: { value in store.updateMenuAppearance { $0.accent = value } }
                        )) {
                            Text("Gold").tag(MenuAccent.gold)
                            Text("Teal").tag(MenuAccent.teal)
                            Text("Coral").tag(MenuAccent.coral)
                            Text("Blue").tag(MenuAccent.blue)
                        }.pickerStyle(.segmented).frame(maxWidth: 500)


                    }

                    }

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Artwork preview").font(.headline)
                            Spacer()
                            Button("Retry Preview", systemImage: "arrow.clockwise") { store.renderMenuArtwork() }
                                .disabled(store.menuArtworkTask != nil || store.working)
                        }
                        if store.menuArtworkTask != nil {
                            ProgressView(store.menuArtworkProgress ?? "Preparing menu artwork…").controlSize(.small)
                        } else if store.menuArtworkIsCurrent {
                            Label("Preview matches this project and page.", systemImage: "checkmark.circle.fill")
                                .font(.caption).foregroundStyle(.secondary)
                        } else {
                            Text("Preview refreshes automatically when the project or page changes.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if let message = store.menuArtworkError {
                            Label(message, systemImage: "exclamationmark.triangle.fill")
                                .font(.caption).foregroundStyle(.red)
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("After a video finishes").font(.headline)
                        Picker("End behavior", selection: Binding(
                            get: { store.project.endBehavior },
                            set: { value in
                                guard store.commitChapterDrafts() else { return }
                                store.project.endBehavior = value
                            }
                        )) {
                            ForEach(EndBehavior.allCases) { Text($0.displayName).tag($0) }
                        }
                        Text("Play All follows your video order, then returns Home.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                } else {
                    Text(store.freshReceipt == nil ? "Prepare your disc" : "Burn your disc").font(.largeTitle.bold())
                    Text("Prepare a disc image first. Burning is a separate, confirmed step.").foregroundStyle(.secondary)
                    GroupBox("Readiness") {
                        VStack(alignment: .leading, spacing: 8) {
                            readinessRow("Videos added", ready: !store.project.titles.isEmpty, detail: store.project.titles.isEmpty ? "Add videos in the sidebar." : "\(store.project.titles.count) item(s) in this project.")
                            readinessRow("Disc plan", ready: (try? BuildPlanner.plan(project: store.project)) != nil, detail: (try? BuildPlanner.plan(project: store.project)) == nil ? "Review Advanced format and capacity settings." : "Estimate available below in Advanced.")
                            readinessRow("Current disc image", ready: store.freshReceipt != nil, detail: store.freshReceipt != nil ? "Prepared for this version of the project." : "Prepare Disc creates the Blu-ray folder and ISO.")
                            readinessRow("Writer and media", ready: store.canBurn && store.freshReceipt != nil, detail: store.canBurn && store.freshReceipt != nil ? "Writer check passed." : store.burnStatus)
                        }.padding(8)
                    }
                    if let note = store.automaticPreparationNote, !note.isEmpty { Text(note).font(.caption).foregroundStyle(.secondary) }
                    if store.exportTask != nil {
                        ProgressView(store.status).controlSize(.small)
                        Text("If preparation stops, completed video encodes are kept for retry.").font(.caption).foregroundStyle(.secondary)
                    } else if store.status == "Export did not finish." {
                        Label("Preparation failed. Your blank disc has not been written. Correct the issue, then prepare again; completed video encodes are reused.", systemImage: "exclamationmark.triangle")
                            .font(.caption).foregroundStyle(.orange)
                    }
                    DisclosureGroup("Advanced · picture format, capacity and setup") {
                        VStack(alignment: .leading, spacing: 12) {
                            Toggle("Choose picture format automatically", isOn: Binding(get: { store.automaticPreparation }, set: { value in
                                if value && !store.commitChapterDrafts() { return }
                                store.automaticPreparation = value
                                if value { store.applyAutomaticRecommendation() }
                            }))
                            Toggle("Detect blank disc capacity when preparing", isOn: Binding(get: { store.automaticCapacity }, set: { store.automaticCapacity = $0 }))
                            Text("Videos are encoded automatically during preparation. A detected blank disc can set capacity; otherwise the selected capacity is used. Preparing never starts a burn.")
                                .font(.caption).foregroundStyle(.secondary)
                            Picker("Disc capacity", selection: Binding(get: { store.project.effectiveDiscCapacity }, set: { store.project.discCapacity = $0; store.automaticCapacity = false })) {
                                Text("25 GB").tag(DiscCapacity.bd25); Text("50 GB").tag(DiscCapacity.bd50)
                            }
                            Picker("Picture format", selection: Binding(get: { store.project.profile }, set: { value in
                                guard store.commitChapterDrafts() else { return }
                                do {
                                    for title in store.project.titles { try ChapterValidation.validate(title: title, proposed: title.chapters, profile: value) }
                                    store.project.profile = value; store.automaticPreparation = false
                                } catch { store.error = "This format would invalidate existing chapters. Adjust them before changing the format." }
                            })) { ForEach(OutputProfile.allCases) { Text($0.displayName).tag($0) } }
                            exportPlan
                            HStack {
                                Button("Check Setup", systemImage: "wrench.and.screwdriver") { store.checkRuntime() }.disabled(store.runtimeCheckRunning)
                                if store.runtimeCheckRunning { ProgressView().controlSize(.small); Text("Checking local tools…").font(.caption).foregroundStyle(.secondary) }
                            }
                            if let report = store.runtimeReport { Text(report.details).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled) }
                            if let message = store.runtimeCheckError { Label(message, systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(.red).textSelection(.enabled) }
                        }.padding(.top, 8)
                    }
                    Button(store.freshReceipt == nil ? "Prepare Disc…" : "Prepare Again…", systemImage: "opticaldisc") { store.export() }
                        .buttonStyle(.bordered).controlSize(.large).disabled(store.project.titles.isEmpty || (!store.automaticCapacity && (try? BuildPlanner.plan(project: store.project)) == nil))
                    Toggle("Delete ISO after a successful verified burn", isOn: $deleteISOAfterVerifiedBurn)
                        .font(.callout)
                    Text("Keeps your videos, project and verification records. Failed or unverified writes keep their ISO.")
                        .font(.caption).foregroundStyle(.secondary)
                    if let receipt = store.exportReceipt {
                        Text(store.freshReceipt == nil
                             ? "Previous export · project changed since \(receipt.createdAt.formatted(date: .abbreviated, time: .shortened))"
                             : "Current export · created \(receipt.createdAt.formatted(date: .abbreviated, time: .shortened))")
                            .font(.callout).foregroundStyle(store.freshReceipt == nil ? .orange : .secondary)
                        Button("Show Export in Finder") { NSWorkspace.shared.activateFileViewerSelecting([receipt.isoURL]) }
                        Divider()
                        Text("Burn Disc").font(.title2.bold())
                        Text(store.burnStatus).font(.caption).foregroundStyle(.secondary)
                        if !store.writers.isEmpty {
                            Picker("Blu-ray writer", selection: Binding(get: { store.selectedWriterID ?? "" }, set: { store.selectWriter($0.isEmpty ? nil : $0) })) {
                                Text("Select a writer").tag("")
                                ForEach(store.writers) { writer in
                                    Text("\(writer.name)\(writer.supportsBDR || writer.supportsBDRE ? " · Blu-ray capable" : " · no Blu-ray write support")").tag(writer.id)
                                }
                            }.frame(maxWidth: 550)
                        }
                        if let preflight = store.burnPreflight {
                            Label(preflight.message, systemImage: preflight.ready ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .font(.caption).foregroundStyle(preflight.ready ? .green : .orange)
                            Text("ISO size: \(ByteCountFormatter.string(fromByteCount: preflight.isoBytes, countStyle: .decimal))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        HStack {
                            Button("Check Writer & Media") { store.checkBurner() }
                            Button("Burn Disc…", systemImage: "opticaldisc.fill") { Task { await store.burn() } }
                                .buttonStyle(.borderedProminent).controlSize(.large)
                                .disabled(store.freshReceipt == nil || !store.canBurn || store.working || store.burnTask != nil)
                        }
                        if store.burnTask != nil { HStack { ProgressView().controlSize(.small); Text(store.burnProgress ?? "Writing and verifying… Keep the writer connected; this cannot be cancelled.").font(.caption) } }
                        if let log = store.burnLogURL { Button("Open Burn Log") { NSWorkspace.shared.open(log) }.font(.caption) }
                    }
                    Text("Test each finished disc in your Blu-ray player.").font(.caption).foregroundStyle(.secondary)
                }
            }.padding(26).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    @ViewBuilder private var exportPlan: some View {
        switch Result(catching: { try BuildPlanner.plan(project: store.project) }) {
        case .success(let plan):
            GroupBox(store.project.effectiveDiscCapacity == .bd50 ? "50 GB Blu-ray" : "25 GB Blu-ray") {
                VStack(alignment: .leading, spacing: 8) {
                    LabeledContent("Running time", value: timecode(plan.totalDuration))
                    LabeledContent("Estimated disc size", value: ByteCountFormatter.string(fromByteCount: plan.estimatedBytes, countStyle: .decimal))
                    ForEach(Array(plan.warnings.enumerated()), id: \.offset) { _, warning in Text(warning).font(.caption).foregroundStyle(.secondary) }
                }.padding(8)
            }
        case .failure(let error): Label(error.localizedDescription, systemImage: "info.circle").foregroundStyle(.orange)
        }
    }
    private var preview: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Preview").font(.headline); Spacer()
                Picker("", selection: Binding(get: { store.showMenu }, set: { store.player.pause(); store.slideshowPreviewPlayer.pause(); store.showMenu = $0 })) {
                    Text("Menu").tag(true); Text("Video").tag(false)
                }.pickerStyle(.segmented).frame(width: 180)
            }
            if store.showMenu {
                if let artwork = store.currentMenuArtwork {
                    RenderedMenuArtworkPreview(artwork: artwork, page: store.page, selectedButtonID: selectedMenuButtonID) { button in
                        guard let index = store.page?.buttons.firstIndex(where: { $0.id == button.id }) else { return }
                        store.focus = index
                        store.activate(button)
                    }
                        .frame(maxWidth: .infinity)
                Text("Menu artwork and button navigation simulation only · no disc audio · Back is preview-only")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(store.page?.title ?? store.project.name).font(.title2.bold()).padding(.bottom, 12).lineLimit(2)
                        ForEach(Array((store.page?.buttons ?? []).enumerated()), id: \.offset) { i, button in
                            Button { store.focus = i; store.activate(button) } label: {
                                HStack { Text(button.label).lineLimit(1); Spacer(); if store.focus == i { Image(systemName: "chevron.right") } }
                                    .padding(10).background(store.focus == i ? .white.opacity(0.2) : .clear)
                                    .clipShape(RoundedRectangle(cornerRadius: 7))
                            }.buttonStyle(.plain)
                        }
                        Spacer(minLength: 0)
                    }.padding(24).frame(maxWidth: .infinity, minHeight: 370, alignment: .topLeading)
                        .foregroundStyle(.white).background(themeGradient).clipShape(RoundedRectangle(cornerRadius: 16))
                    }
                HStack {
                    Button("↑") { store.moveFocus(-1) }; Button("↓") { store.moveFocus(1) }
                    Button("Back (preview)") { store.pageID = store.history.popLast() ?? "home"; store.focus = 0 }
                    Spacer()
                    Button("Enter") {
                        if let page = store.page, page.buttons.indices.contains(store.focus) { store.activate(page.buttons[store.focus]) }
                    }.buttonStyle(.borderedProminent)
                }
                .focusable()
                .onMoveCommand { direction in store.moveFocus(direction == .up || direction == .left ? -1 : 1) }
                .onKeyPress(.return) {
                    if let page = store.page, page.buttons.indices.contains(store.focus) { store.activate(page.buttons[store.focus]) }
                    return .handled
                }
                if store.currentMenuArtwork == nil {
                    Text("Menu simulation only. Artwork preview updates automatically as you edit the project.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                NativeVideoPreview(player: store.selected?.slideshow != nil ? store.slideshowPreviewPlayer : store.player).frame(height: 270).background(.black).clipShape(RoundedRectangle(cornerRadius: 12))
                Text("Source preview · \(store.selected?.name ?? "Select a video") · \(timecode(store.selected?.slideshow != nil ? store.slideshowPreviewPlayer.currentTime().seconds : store.currentTime)) · disc audio is not simulated").font(.caption)
                Button("Return to Menu") { store.resetMenu() }
            }
            Spacer()
            Text("On the disc, Next and Previous skip chapters. Try the player’s Top Menu button to return to the main menu; this command still needs hardware verification. The Back control above is for this preview only.")
                .font(.caption).foregroundStyle(.secondary)
            Text("This preview doesn’t test disc playback. Test each finished disc in your Blu-ray player.")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(20).background(Color(nsColor: .controlBackgroundColor))
        .onReceive(Timer.publish(every: 0.2, on: .main, in: .common).autoconnect()) { _ in
            let time = (store.selected?.slideshow != nil ? store.slideshowPreviewPlayer : store.player).currentTime().seconds
            if time.isFinite { store.currentTime = max(0, time) }
        }
    }
    private var selectedMenuButtonID: String? {
        guard let page = store.page, page.buttons.indices.contains(store.focus) else { return nil }
        return page.buttons[store.focus].id
    }
    private var themeGradient: LinearGradient {
        let colors: [Color]
        switch store.project.theme {
        case .midnight: colors = [.init(red: 0.04, green: 0.08, blue: 0.16), .init(red: 0.12, green: 0.25, blue: 0.36)]
        case .paper: colors = [.init(red: 0.23, green: 0.19, blue: 0.15), .init(red: 0.5, green: 0.4, blue: 0.29)]
        case .forest: colors = [.init(red: 0.04, green: 0.15, blue: 0.12), .init(red: 0.12, green: 0.32, blue: 0.24)]
        }
        return LinearGradient(colors: colors, startPoint: .bottomLeading, endPoint: .topTrailing)
    }
}
private struct RenderedMenuArtworkPreview: View {
    let artwork: MenuArtwork
    let page: MenuPage?
    let selectedButtonID: String?
    let activate: (DiscCore.MenuButton) -> Void

    var body: some View {
        Group {
            if let background = NSImage(data: artwork.backgroundPNG) {
                GeometryReader { geometry in
                    let scale = min(geometry.size.width / 1920, geometry.size.height / 1080)
                    let fittedWidth = 1920 * scale
                    let fittedHeight = 1080 * scale
                    let originX = (geometry.size.width - fittedWidth) / 2
                    let originY = (geometry.size.height - fittedHeight) / 2
                    ZStack(alignment: .topLeading) {
                        Image(nsImage: background)
                            .resizable()
                            .frame(width: fittedWidth, height: fittedHeight)
                            .position(x: originX + fittedWidth / 2, y: originY + fittedHeight / 2)
                            .allowsHitTesting(false)
                        if let selectedButtonID,
                           let button = artwork.buttons.first(where: { $0.buttonID == selectedButtonID }),
                           let highlight = NSImage(data: button.selectionPNG) {
                            Image(nsImage: highlight)
                                .resizable()
                                .frame(width: CGFloat(button.width) * scale, height: CGFloat(button.height) * scale)
                                .position(x: originX + (CGFloat(button.x) + CGFloat(button.width) / 2) * scale,
                                          y: originY + (CGFloat(button.y) + CGFloat(button.height) / 2) * scale)
                                .allowsHitTesting(false)
                        }
                        ForEach(artwork.buttons, id: \.buttonID) { artworkButton in
                            if let button = page?.buttons.first(where: { $0.id == artworkButton.buttonID }) {
                                Button { activate(button) } label: { Color.clear.contentShape(Rectangle()) }
                                    .buttonStyle(.plain)
                                    .frame(width: CGFloat(artworkButton.width) * scale, height: CGFloat(artworkButton.height) * scale)
                                    .position(x: originX + (CGFloat(artworkButton.x) + CGFloat(artworkButton.width) / 2) * scale,
                                              y: originY + (CGFloat(artworkButton.y) + CGFloat(artworkButton.height) / 2) * scale)
                                    .accessibilityLabel(button.label)
                                    .accessibilityHint("Activate this menu item")
                            }
                        }
                    }
                    .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
                }
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .background(.black)
                .clipShape(RoundedRectangle(cornerRadius: 14))
            } else {
                ContentUnavailableView("Artwork preview unavailable", systemImage: "photo",
                    description: Text("The artwork preview updates automatically when this page changes."))
            }
        }
    }
}

/// Avoid the SwiftUI VideoPlayer bridge, which aborted in runtime class
/// metadata initialization on the acceptance Mac. The native AVKit view also
/// provides standard playback, seeking and volume controls.
private struct NativeVideoPreview: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.showsFullScreenToggleButton = false
        view.player = player
        return view
    }
    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }
    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) {
        view.player = nil
    }
}

struct ChapterRow: View {
    @Environment(StudioStore.self) private var store
    let chapter: Chapter
    let title: VideoTitle
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                TextField("Chapter", text: Binding(
                    get: { store.draft(for: chapter, titleID: title.id).name },
                    set: { var draft = store.draft(for: chapter, titleID: title.id); draft.name = $0; store.updateDraft(draft) }
                ))
                TextField("Seconds", text: Binding(
                    get: { store.draft(for: chapter, titleID: title.id).timeText },
                    set: { var draft = store.draft(for: chapter, titleID: title.id); draft.timeText = $0; store.updateDraft(draft) }
                ))
                .frame(width: 95)
                .foregroundStyle(store.chapterDraftErrors[chapter.id] == nil ? Color.primary : Color.red)
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(store.chapterDraftErrors[chapter.id] == nil ? .clear : .red, lineWidth: 1))
                .help(store.chapterDraftErrors[chapter.id] ?? "Position in seconds")
                Button("Preview") { store.previewChapter(title.id, chapterID: chapter.id) }
                Button(role: .destructive) { store.removeChapter(chapter.id) } label: { Image(systemName: "trash") }
            }.textFieldStyle(.roundedBorder).onSubmit { _ = store.commitChapterDrafts() }
            if let reason = store.chapterDraftErrors[chapter.id] {
                Label(reason, systemImage: "exclamationmark.circle.fill").font(.caption).foregroundStyle(.red)
            }
        }
    }
}
