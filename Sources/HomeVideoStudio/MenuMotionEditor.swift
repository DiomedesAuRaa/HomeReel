import SwiftUI
import AppKit
import AVKit
import DiscCore

struct MenuMotionEditor: View {
    let store: StudioStore
    var showMotion = true
    var showMusic = true
    private var assignedMusicPages: Int { store.graph.pages.filter { store.project.menuPageAssets?.pages[$0.id]?.music != nil }.count }
    private var path: String? { store.menuAppearance.motionVideoPath }
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if showMotion {
            Text("Menu motion").font(.headline)
            Text("Optional moving background for the exported menu. The menu artwork and text stay readable above it.")
                .font(.caption).foregroundStyle(.secondary)
            if let path {
                HStack {
                    Label(URL(fileURLWithPath: path).lastPathComponent,
                          systemImage: FileManager.default.isReadableFile(atPath: path) ? "film" : "exclamationmark.triangle")
                        .lineLimit(1).foregroundStyle(FileManager.default.isReadableFile(atPath: path) ? Color.primary : Color.orange)
                    Spacer()
                    Button(FileManager.default.isReadableFile(atPath: path) ? "Relink…" : "Choose…") { store.relinkMotionVideo() }
                    Button("Remove") { store.removeMotionVideo() }
                }
                HStack {
                    TextField("Start (seconds)", text: Binding(get: { store.motionStartDraft }, set: { store.motionStartDraft = $0 })).frame(width: 135)
                    TextField("Duration (3–30 seconds)", text: Binding(get: { store.motionDurationDraft }, set: { store.motionDurationDraft = $0 })).frame(width: 180)
                    Button("Apply Timing") { store.applyMotionDrafts() }
                }
                Text("Source video audio is always muted. Optional menu music remains available separately.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("Render Motion Preview", systemImage: "play.rectangle") { store.renderMotionPreview() }
                        .disabled(store.working || !FileManager.default.isReadableFile(atPath: path))
                    if store.motionPreviewTask != nil {
                        ProgressView(store.motionPreviewMessage ?? "Rendering…").controlSize(.small)
                        Button("Cancel") { store.cancelMotionPreview() }
                    }
                }
                if let url = store.motionPreviewURL, store.motionPreviewSnapshot == store.project {
                    MotionPreviewPlayer(player: store.motionPreviewPlayer).frame(height: 190).clipShape(RoundedRectangle(cornerRadius: 8))
                    Label("Rendered motion composite preview", systemImage: "checkmark.circle")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Button("Choose Motion Video…", systemImage: "film.badge.plus") { store.chooseMotionVideo() }
            }
            Label("Static poster artwork preview", systemImage: "photo")
                .font(.caption).foregroundStyle(.secondary)
            Text("Artwork previews are still images. The rendered motion composite above is the actual moving preview.")
                .font(.caption).foregroundStyle(.secondary)
            }
            if showMusic {
            Text("Default menu music").font(.subheadline.bold())
            if assignedMusicPages > 0 {
                Text("\(assignedMusicPages) pages already have their own music. Those tracks take priority; review them under Advanced.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let music = store.menuAppearance.musicPath {
                HStack {
                    Label(URL(fileURLWithPath: music).lastPathComponent,
                          systemImage: FileManager.default.isReadableFile(atPath: music) ? "music.note" : "exclamationmark.triangle")
                        .lineLimit(1).foregroundStyle(FileManager.default.isReadableFile(atPath: music) ? Color.primary : Color.orange)
                    Spacer()
                    Button("Change…") { store.chooseMenuMusic() }
                    Button("Remove") { store.removeMenuMusic() }
                }
            } else {
                Button("Choose Music…", systemImage: "music.note") { store.chooseMenuMusic() }
                Text("Each page plays its whole song before looping. Moving backgrounds repeat underneath it. Changing pages starts that page’s song.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            }
        }.onAppear { store.seedMotionTimingDraftsIfNeeded() }
    }
}

private struct MotionPreviewPlayer: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView(); view.controlsStyle = .inline; view.showsFullScreenToggleButton = false; view.player = player
        return view
    }
    func updateNSView(_ view: AVPlayerView, context: Context) { if view.player !== player { view.player = player } }
}
