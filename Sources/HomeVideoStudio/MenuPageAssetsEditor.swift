import SwiftUI
import AppKit
import DiscCore
import UniformTypeIdentifiers

struct MenuPageAssetsEditor: View {
    @Bindable var store: StudioStore

    private var assignment: MenuPageAssetAssignment? {
        store.project.menuPageAssets?.pages[store.page?.id ?? "home"]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Page backgrounds and music").font(.headline)
            Picker("Page", selection: Binding(get: { store.page?.id ?? "home" }, set: { id in
                guard store.commitChapterDrafts() else { return }
                store.pageID = id; store.focus = 0; store.history = []
            })) {
                ForEach(store.graph.pages) { page in
                    Text(pageLabel(page)).tag(page.id)
                }
            }
            Text("Each page plays its full song before looping. Changing pages starts that page’s song. Pages without their own selection inherit the project-wide setting.")
                .font(.caption).foregroundStyle(.secondary)
            assetRow("Background", source: assignment?.background, type: .image, key: \.background)
            assetRow("Music", source: assignment?.music, type: .audio, key: \.music)
            if assignment?.background != nil && store.menuAppearance.motionVideoPath != nil {
                Text("This page’s own background replaces the global motion background. The artwork preview updates automatically for this page.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let thumbnails = assignment?.thumbnails, !thumbnails.isEmpty {
                Text("Selected scene images: \(thumbnails.count)").font(.caption).foregroundStyle(.secondary)
                ForEach(thumbnails.keys.sorted(), id: \.self) { key in
                    if let source = thumbnails[key] {
                        Text("\(store.page?.buttons.first(where: { $0.id == key })?.label ?? "Scene"): \(audit(source))").font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
            }
            HStack {
                Button("Generate Page Looks & Music…") { store.preparePageAssets(shuffle: false) }
                Button("Shuffle Page Looks & Music…") { store.preparePageAssets(shuffle: true) }
                if store.pageAssetsTask != nil { Button("Cancel") { store.pageAssetsTask?.cancel() } }
            }
            .disabled(store.working && store.pageAssetsTask == nil)
            if let progress = store.pageAssetsProgress { ProgressView(progress).controlSize(.small) }
        }
    }

    private func audit(_ source: MenuAssetSource) -> String {
        let time = source.seconds.map { String(format: " · %.2f s", $0) } ?? ""
        return URL(fileURLWithPath: source.sourcePath).lastPathComponent + time
    }

    private func pageLabel(_ page: MenuPage) -> String {
        let prefix = page.id.split(separator: "-").dropLast().joined(separator: "-")
        let siblings = store.graph.pages.filter { $0.id.split(separator: "-").dropLast().joined(separator: "-") == prefix }
        guard siblings.count > 1, let index = siblings.firstIndex(where: { $0.id == page.id }) else { return page.title }
        return "\(page.title) · Page \(index + 1) of \(siblings.count)"
    }

    private func assetRow(_ label: String, source: MenuAssetSource?, type: UTType,
                          key: WritableKeyPath<MenuPageAssetAssignment, MenuAssetSource?>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(label + ":").fontWeight(.medium)
                if let source {
                    let missing = !FileManager.default.isReadableFile(atPath: source.preparedPath ?? source.sourcePath)
                    Label(audit(source), systemImage: missing ? "exclamationmark.triangle" : "checkmark.circle")
                        .foregroundStyle(missing ? Color.orange : Color.secondary).lineLimit(1)
                    Spacer()
                    Button(missing ? "Relink…" : "Change…") { choose(type, key: key) }
                    Button("Use Global") { set(nil, key: key) }
                } else {
                    Text("Use global").foregroundStyle(.secondary)
                    Spacer()
                    Button("Choose…") { choose(type, key: key) }
                }
            }
        }.disabled(store.working)
    }

    private func choose(_ type: UTType, key: WritableKeyPath<MenuPageAssetAssignment, MenuAssetSource?>) {
        guard !store.working, store.commitChapterDrafts() else { return }
        let panel = NSOpenPanel(); panel.allowedContentTypes = [type]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if type == .audio { store.preparePageMusic(source: url) }
        else { set(MenuAssetSource(sourcePath: url.path), key: key) }
    }

    private func set(_ source: MenuAssetSource?, key: WritableKeyPath<MenuPageAssetAssignment, MenuAssetSource?>) {
        guard !store.working, store.commitChapterDrafts(), store.slideshowDraft == nil, let pageID = store.page?.id else { return }
        var assets = store.project.menuPageAssets ?? MenuPageAssets(seed: UInt64.random(in: .min ... .max), pages: [:])
        var page = assets.pages[pageID] ?? MenuPageAssetAssignment()
        page[keyPath: key] = source
        assets.pages[pageID] = page
        store.project.menuPageAssets = assets
        store.menuArtworkSnapshot = nil; store.menuArtworkPageID = nil
        store.invalidateMotionPreview()
    }
}

extension StudioStore {
    func preparePageMusic(source: URL) {
        guard !working, slideshowDraft == nil, commitChapterDrafts(), let pageID = page?.id else { return }
        let snapshot = project
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HomeReel/PageAssets", isDirectory: true)
        let directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let taskID = UUID(); pageAssetsTaskID = taskID
        pageAssetsProgress = "Preparing selected page music…"
        pageAssetsTask = Task { [weak self] in
            var installed = false
            defer {
                if !installed { try? FileManager.default.removeItem(at: directory) }
                if self?.pageAssetsTaskID == taskID {
                    self?.pageAssetsTask = nil; self?.pageAssetsTaskID = nil; self?.pageAssetsProgress = nil
                }
            }
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let prepared = try await MenuPageAssetsPreparer.prepareMusic(source: source,
                    destination: directory.appendingPathComponent("music.m4a"))
                try Task.checkCancellation()
                guard let self, self.pageAssetsTaskID == taskID, self.project == snapshot else { return }
                var assets = snapshot.menuPageAssets ?? MenuPageAssets(seed: UInt64.random(in: .min ... .max))
                var assignment = assets.pages[pageID] ?? MenuPageAssetAssignment()
                assignment.music = prepared; assets.pages[pageID] = assignment
                self.project.menuPageAssets = assets; installed = true
                self.menuArtworkSnapshot = nil; self.menuArtworkPageID = nil; self.invalidateMotionPreview()
                self.status = "Page music prepared."
            } catch is CancellationError {
                // Preserve the prior assignment.
            } catch {
                self?.error = "Could not prepare page music: \(error.localizedDescription)"
            }
        }
    }

    private var snapshotHasAssignments: Bool { !(project.menuPageAssets?.pages.isEmpty ?? true) }

    func preparePageAssets(shuffle: Bool) {
        guard !working, slideshowDraft == nil, commitChapterDrafts() else { return }
        if snapshotHasAssignments {
            let alert = NSAlert(); alert.messageText = "Replace page selections?"
            alert.informativeText = "Preparing page looks and music can replace the current page selections."
            alert.addButton(withTitle: "Continue"); alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        let panel = NSOpenPanel()
        panel.title = "Choose a Folder of Menu Music"
        panel.canChooseDirectories = true; panel.canChooseFiles = false
        if let path = UserDefaults.standard.string(forKey: "menuMusicFolder"),
           FileManager.default.fileExists(atPath: path) {
            panel.directoryURL = URL(fileURLWithPath: path, isDirectory: true)
        }
        guard panel.runModal() == .OK, let musicDirectory = panel.url else { return }
        UserDefaults.standard.set(musicDirectory.path, forKey: "menuMusicFolder")
        let snapshot = project
        let seed = shuffle ? UInt64.random(in: .min ... .max) : (snapshot.menuPageAssets?.seed ?? UInt64.random(in: .min ... .max))
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HomeReel/PageAssets", isDirectory: true)
        let directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let taskID = UUID(); pageAssetsTaskID = taskID
        pageAssetsProgress = "Preparing page backgrounds, scenes and music…"
        pageAssetsTask = Task { [weak self] in
            var installed = false
            defer {
                if !installed { try? FileManager.default.removeItem(at: directory) }
                if self?.pageAssetsTaskID == taskID {
                    self?.pageAssetsTask = nil; self?.pageAssetsTaskID = nil; self?.pageAssetsProgress = nil
                }
            }
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let result = try await MenuPageAssetsPreparer.prepare(project: snapshot, seed: seed, directory: directory,
                    musicDirectory: musicDirectory, ffmpeg: ToolLocator.find("ffmpeg"))
                try Task.checkCancellation()
                guard let self, self.pageAssetsTaskID == taskID, self.project == snapshot else { return }
                self.project = result; installed = true
                self.menuArtworkSnapshot = nil; self.menuArtworkPageID = nil; self.invalidateMotionPreview()
                self.status = "Page looks and music prepared."
            } catch is CancellationError {
                // Keep the current project and its previous assignments.
            } catch {
                self?.error = "Could not prepare page assets: \(error.localizedDescription)"
            }
        }
    }
}
