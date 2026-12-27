import SwiftUI
import AppKit
import DiscCore

struct SlideshowEditor: View {
    let store: StudioStore
    let title: VideoTitle?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title == nil ? "New photo slideshow" : "Photo slideshow").font(.title.bold())
            if store.slideshowDraft == nil {
                Button("Edit Slideshow…", systemImage: "slider.horizontal.3") { store.editSlideshow() }
                Text("Duration: \(timecode(title?.duration ?? 0)) · chapters start at the saved times below.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("Chapters").font(.title2.bold())
                if let title { ForEach(title.chapters) { ChapterRow(chapter: $0, title: title) } }
            } else if let spec = store.slideshowDraft {
                Text("Photo order and durations define the timeline. Apply keeps existing chapter times; use the explicit rebuild action if you want to replace them with photo starts.")
                    .font(.callout).foregroundStyle(.secondary)
                HStack {
                    Button("Add Photos…", systemImage: "photo.badge.plus") { store.addSlideshowPhotos() }
                    Spacer()
                    Text("\(spec.photos.count) photos").font(.caption).foregroundStyle(.secondary)
                }
                ForEach(spec.photos) { photo in photoRow(photo, photos: spec.photos) }
                Picker("Photo sizing", selection: Binding(get: { store.slideshowDraft?.fit ?? .fit }, set: { value in store.slideshowDraft?.fit = value })) {
                    Text("Fit · show full photo").tag(SlideshowFit.fit); Text("Fill · crop edges").tag(SlideshowFit.fill)
                }.pickerStyle(.segmented)
                Picker("Transition", selection: Binding(get: { store.slideshowDraft?.transition ?? .cut }, set: { value in store.slideshowDraft?.transition = value })) {
                    Text("Cut").tag(SlideshowTransition.cut); Text("Crossfade · 0.5 sec").tag(SlideshowTransition.crossfade)
                }.pickerStyle(.segmented)
                HStack {
                    if let path = store.slideshowDraft?.soundtrackPath {
                        Label(URL(fileURLWithPath: path).lastPathComponent, systemImage: FileManager.default.isReadableFile(atPath: path) ? "music.note" : "exclamationmark.triangle")
                            .lineLimit(1).foregroundStyle(FileManager.default.isReadableFile(atPath: path) ? Color.primary : Color.orange)
                        Button("Change Music…") { chooseSoundtrack() }
                        Button("Remove") { store.slideshowDraft?.soundtrackPath = nil }
                    } else {
                        Button("Choose Optional Music…", systemImage: "music.note") { chooseSoundtrack() }
                    }
                    Text("Soundtrack repeats to fill the slideshow.").font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    if let id = store.slideshowDraftTitleID, let persisted = store.project.titles.first(where: { $0.id == id }), !store.slideshowDraftIsNew {
                        Button("Rebuild Chapters from Photos…") { confirmRebuildChapters(persisted, spec: spec) }
                    }
                    Spacer()
                    Button("Cancel") { store.discardSlideshowDraft() }
                    Button("Apply Changes") { store.applySlideshowDraft() }.buttonStyle(.borderedProminent)
                        .disabled(spec.photos.isEmpty)
                }
            }
            if let progress = store.slideshowProgress {
                HStack { ProgressView().controlSize(.small); Text(progress).font(.caption); Button("Cancel Render") { store.cancelSlideshowRender() } }
            } else if title != nil {
                Button("Render & Play Preview", systemImage: "play.rectangle") { store.renderSlideshowPreview() }
                    .disabled(store.working || store.slideshowDraft != nil)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func photoRow(_ photo: SlideshowPhoto, photos: [SlideshowPhoto]) -> some View {
        let offset = photos.firstIndex(where: { $0.id == photo.id }) ?? 0
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(photo.name).lineLimit(1)
                Text(URL(fileURLWithPath: photo.sourcePath).lastPathComponent)
                    .font(.caption).foregroundStyle(FileManager.default.isReadableFile(atPath: photo.sourcePath) ? Color.secondary : Color.orange).lineLimit(1)
            }
            Spacer(minLength: 4)
            VStack(alignment: .leading, spacing: 2) {
                TextField("Seconds", text: Binding(
                    get: { store.slideshowPhotoDurationText(photo) },
                    set: { store.updateSlideshowPhotoDuration(photo.id, text: $0) }
                )).frame(width: 72)
                if let message = store.slideshowPhotoDurationErrors[photo.id] {
                    Text(message).font(.caption2).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                }
            }
            Button("Relink") { store.relinkSlideshowPhoto(photo.id) }
            Button {
                guard var draft = store.slideshowDraft else { return }
                draft.photos.removeAll { $0.id == photo.id }; store.slideshowDraft = draft
                store.slideshowPhotoDurationDrafts.removeValue(forKey: photo.id)
                store.slideshowPhotoDurationErrors.removeValue(forKey: photo.id)
            } label: { Image(systemName: "trash") }.help("Remove photo")
            Button {
                guard offset > 0, var draft = store.slideshowDraft else { return }
                draft.photos.swapAt(offset, offset - 1); store.slideshowDraft = draft
            } label: { Image(systemName: "arrow.up") }.disabled(offset == 0)
            Button {
                guard offset + 1 < photos.count, var draft = store.slideshowDraft else { return }
                draft.photos.swapAt(offset, offset + 1); store.slideshowDraft = draft
            } label: { Image(systemName: "arrow.down") }.disabled(offset + 1 == photos.count)
        }.padding(8).background(Color(nsColor: .controlBackgroundColor)).clipShape(RoundedRectangle(cornerRadius: 7))
    }

    private func confirmRebuildChapters(_ title: VideoTitle, spec: SlideshowSpec) {
        let alert = NSAlert(); alert.messageText = "Replace chapters with photo starts?"
        alert.informativeText = "This replaces every existing chapter, including custom chapter names and times, with chapters positioned at the current slideshow photo starts. The change is applied only after you choose Apply Changes."
        alert.addButton(withTitle: "Rebuild Chapters"); alert.addButton(withTitle: "Keep Chapters")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        store.replaceChapterDraftsForSlideshow(title.id)
    }

    private func chooseSoundtrack() {
        let panel = NSOpenPanel(); panel.title = "Choose Slideshow Music"; panel.allowedContentTypes = [.audio]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        store.slideshowDraft?.soundtrackPath = url.path
    }
}
