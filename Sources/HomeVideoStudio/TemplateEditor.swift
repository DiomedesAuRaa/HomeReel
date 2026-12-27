import SwiftUI
import AppKit
import DiscCore
import UniformTypeIdentifiers

private typealias TemplateViewState<Value> = SwiftUI.State<Value>

/// Explicit page images are persisted with the project, not the reusable template.
struct ManualThumbnailEditor: View {
    @Bindable var store: StudioStore
    var body: some View {
        if let page = store.page {
            VStack(alignment: .leading, spacing: 6) {
                Text("Scene images").font(.headline)
                Text("Choose an image for a menu tile, or use its automatic video frame.")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(page.buttons.filter { button in
                    if case .playTitle = button.action { return true }
                    if case .showPage(let id) = button.action { return id.hasPrefix("title-") }
                    return false
                }) { button in
                    HStack {
                        Text(button.label).lineLimit(1)
                        Spacer()
                        if let path = store.project.menuPageAssets?.pages[page.id]?.thumbnails?[button.id]?.sourcePath {
                            Text(URL(fileURLWithPath: path).lastPathComponent).font(.caption).lineLimit(1)
                            Button("Use Frame") { set(nil, page: page, button: button) }
                        }
                        Button("Choose Image…") {
                            let panel = NSOpenPanel(); panel.allowedContentTypes = [.image]
                            if panel.runModal() == .OK, let url = panel.url { set(url, page: page, button: button) }
                        }
                    }
                }
            }.disabled(store.working || store.slideshowDraft != nil)
        }
    }
    private func set(_ url: URL?, page: MenuPage, button: DiscCore.MenuButton) {
        guard !store.working, store.slideshowDraft == nil, store.commitChapterDrafts() else { return }
        var assets = store.project.menuPageAssets ?? MenuPageAssets(seed: UInt64.random(in: .min ... .max))
        var assignment = assets.pages[page.id] ?? MenuPageAssetAssignment()
        var thumbnails = assignment.thumbnails ?? [:]
        thumbnails[button.id] = url.map { MenuAssetSource(sourcePath: $0.path) }
        assignment.thumbnails = thumbnails.isEmpty ? nil : thumbnails
        assets.pages[page.id] = assignment; store.project.menuPageAssets = assets
        store.menuArtworkSnapshot = nil; store.menuArtworkPageID = nil; store.invalidateMotionPreview()
    }
}

struct TemplateChooser: View {
    @Bindable var store: StudioStore
    @Environment(\.dismiss) private var dismiss
    @TemplateViewState private var template = DiscTemplate.familyYearbook
    @TemplateViewState private var templates: [DiscTemplate] = []
    @TemplateViewState private var assignments: [UUID: URL] = [:]
    @TemplateViewState private var message: String?
    @TemplateViewState private var preparing = false
    private var library: DiscTemplateStore {
        DiscTemplateStore(directory: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HomeReel/Templates", isDirectory: true))
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Start from a Template").font(.title2.bold())
            Picker("Template", selection: Binding(get: { template.id }, set: { id in
                if let chosen = ([DiscTemplate.familyYearbook] + templates).first(where: { $0.id == id }) {
                    template = chosen; assignments = [:]; message = nil
                }
            })) {
                ForEach([DiscTemplate.familyYearbook] + templates) { item in Text(item.name).tag(item.id) }
            }
            TextField("Disc title", text: $template.discTitle)
            Toggle("Room Tours", isOn: Binding(get: { template.roomTours == true }, set: { template.roomTours = $0 ? true : nil }))
            if template.roomTours == true {
                Text("Use the first area for the main feature and the remaining areas for separate room tours.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text("Drop a movie into each area or choose a file. Empty areas are omitted from the project.")
                .font(.caption).foregroundStyle(.secondary)
            ScrollView {
                VStack(spacing: 8) {
                    ForEach(template.slots) { slot in
                        HStack {
                            TextField("Menu label", text: Binding(get: { template.slots.first(where: { $0.id == slot.id })?.label ?? "" }, set: { value in
                                if let index = template.slots.firstIndex(where: { $0.id == slot.id }) { template.slots[index].label = value }
                            })).frame(width: 180)
                            Text(assignments[slot.id]?.lastPathComponent ?? "Drop a movie here")
                                .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                            Button("Choose…") { choose(slot.id) }
                            if assignments[slot.id] != nil { Button("Clear") { assignments[slot.id] = nil } }
                            Button("Remove") { assignments[slot.id] = nil; template.slots.removeAll { $0.id == slot.id } }
                        }.padding(8).background(Color(nsColor: .controlBackgroundColor)).cornerRadius(6)
                            .dropDestination(for: URL.self) { urls, _ in
                                guard urls.count == 1, isMovie(urls[0]) else { message = "Drop one supported movie file into this area."; return false }
                                assignments[slot.id] = urls[0]; return true
                            }
                    }
                }
            }.frame(minHeight: 180, maxHeight: 350)
            HStack {
                Button("Add Area") { template.slots.append(.init(label: "Movie \(template.slots.count + 1)")) }
                    .disabled(template.slots.count >= 99)
                Button("Save Design as Template…") { saveDesign() }
            }
            if let message { Text(message).foregroundStyle(.red).font(.caption) }
            HStack {
                Text("Choose backgrounds, music, and scene images in Menu after creating your project.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if preparing { ProgressView().controlSize(.small) }
                Button("Cancel") { dismiss() }.disabled(preparing)
                Button("Create Project") { create() }.buttonStyle(.borderedProminent)
                    .disabled(preparing || assignments.isEmpty || (template.roomTours == true && template.slots.first.flatMap { assignments[$0.id] } == nil))
            }
        }.padding(24).frame(width: 720).disabled(preparing || store.working)
            .interactiveDismissDisabled(preparing)
            .onAppear { do { templates = try library.list() } catch { message = error.localizedDescription } }
    }
    private func isMovie(_ url: URL) -> Bool {
        guard url.isFileURL, let type = UTType(filenameExtension: url.pathExtension) else { return false }
        return type.conforms(to: .movie) || type.conforms(to: .video)
    }
    private func choose(_ slot: UUID) {
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.movie]
        if panel.runModal() == .OK, let url = panel.url { assignments[slot] = url }
    }
    private func saveDesign() {
        let alert = NSAlert(); alert.messageText = "Save Template"; alert.informativeText = "Templates save design and labels, not personal media."
        let field = NSTextField(string: template.name); field.frame = NSRect(x: 0, y: 0, width: 280, height: 24); alert.accessoryView = field
        alert.addButton(withTitle: "Save"); alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        var copy = template; copy.id = UUID(); copy.name = field.stringValue
        do { try library.save(copy); templates = try library.list(); template = copy; message = nil }
        catch { message = error.localizedDescription }
    }
    private func create() {
        guard !store.working, store.slideshowDraft == nil else { return }
        let design = template, chosen = assignments
        preparing = true; store.busy = true
        Task {
            do {
                var videos: [UUID: VideoTitle] = [:]
                for slot in design.slots {
                    guard let url = chosen[slot.id] else { continue }
                    let metadata = try await MediaProbe.inspect(url)
                    videos[slot.id] = VideoTitle(sourcePath: url.path, name: slot.label, metadata: metadata, chapters: [])
                }
                let project = try design.instantiate(assignments: videos)
                preparing = false; store.busy = false
                guard store.mayReplace() else { return }
                store.installTemplateProject(project)
                dismiss()
            } catch { preparing = false; store.busy = false; message = error.localizedDescription }
        }
    }
}
