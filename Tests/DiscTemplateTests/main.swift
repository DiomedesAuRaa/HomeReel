import Foundation
import DiscCore

@main struct DiscTemplateChecks {
    static func main() throws {
        let source = VideoTitle(sourcePath: "/private/family.mov", name: "Summer", metadata:
            MediaMetadata(duration: 100, width: 1920, height: 1080, frameRate: 30, codec: "h264", hasAudio: true))
        let appearance = MenuAppearance(layout: .sceneGallery, backgroundImagePath: "/private/background.jpg",
                                        musicPath: "/private/song.wav", motionVideoPath: "/private/motion.mov")
        let project = StudioProject(name: "Our year", titles: [source], menuAppearance: appearance,
            menuPageAssets: MenuPageAssets(seed: 123, pages: ["home": MenuPageAssetAssignment(background: MenuAssetSource(sourcePath: "/private/asset.png"))]))
        let captured = DiscTemplate.capture(project: project, name: "My layout")
        let data = try JSONEncoder().encode(captured)
        let text = String(decoding: data, as: UTF8.self)
        precondition(!text.contains("/private") && !text.contains("family.mov"))
        let slot = captured.slots[0].id
        let one = try captured.instantiate(assignments: [slot: source])
        let two = try captured.instantiate(assignments: [slot: source])
        precondition(one.id != project.id && one.id != two.id)
        precondition(one.titles[0].id != source.id && one.titles[0].id != two.titles[0].id)
        precondition(!one.titles[0].chapters.isEmpty && one.titles[0].chapters[0].id != two.titles[0].chapters[0].id)
        precondition(one.menuPageAssets == nil && one.menuAppearance?.musicPath == nil && one.menuAppearance?.backgroundImagePath == nil)
        let empty = try captured.instantiate(assignments: [:])
        precondition(empty.titles.isEmpty)
        do { _ = try captured.instantiate(assignments: [UUID(): source]); fatalError("unknown slot accepted") } catch {}
        let first = DiscTemplate.familyYearbook, second = DiscTemplate.familyYearbook
        precondition(first == second && first.slots.count == 4)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = DiscTemplateStore(directory: dir)
        try store.save(captured)
        let loaded = try store.load(id: captured.id)
        precondition(loaded == captured)
        let savedList = try store.list()
        precondition(savedList == [captured])
        do { try store.save(first); fatalError("built-in overwritten") } catch {}
        try store.delete(id: captured.id)
        let deletedList = try store.list()
        precondition(deletedList.isEmpty)
        print("Disc template checks passed")
    }
}
