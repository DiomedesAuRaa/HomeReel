import Foundation
import DiscCore

@main struct ChapterNavigationChecks {
    static func main() {
        func check(_ value: @autoclosure () -> Bool, _ message: String) {
            guard value() else { fatalError(message) }
        }
        let id = UUID(uuidString: "8B6D18BB-C189-4D98-B890-0869187CF577")!
        let threeMinutes = AutomaticChapters.generate(titleID: id, duration: 180, frameRate: 24)
        check(threeMinutes.map(\.name) == ["Beginning", "25%", "Halfway", "75%"], "chapter names")
        check(threeMinutes.map(\.time) == [0, 45, 90, 135], "three minute percentages")
        check(threeMinutes == AutomaticChapters.generate(titleID: id, duration: 180, frameRate: 24), "stable rebuild")
        check(Set(threeMinutes.map(\.id)).count == threeMinutes.count, "distinct chapter IDs")
        check(Set(threeMinutes.map(\.id)).isDisjoint(with: AutomaticChapters.generate(titleID: UUID(), duration: 180, frameRate: 24).map(\.id)), "distinct title IDs")
        for (duration, rate) in [(0.01, 24.0), (0.1, 24.0), (180.0, 24000.0/1001.0), (14400.0, 60000.0/1001.0)] {
            let chapters = AutomaticChapters.generate(titleID: id, duration: duration, frameRate: rate)
            let finalFrame = max(0, Int(ceil(duration * rate)) - 1)
            check(chapters.first?.time == 0, "beginning survives short clips")
            check(Set(chapters.map(\.time)).count == chapters.count, "deduplicated frames")
            for (index, chapter) in chapters.enumerated() {
                let frame = chapter.time * rate
                check(abs(frame - frame.rounded()) < 0.000001, "frame aligned")
                check(chapter.time < duration, "strictly before EOF")
                check(index == 0 || Int(frame.rounded()) < finalFrame, "before last frame")
            }
        }
        check(AutomaticChapters.generate(titleID: id, duration: .nan, frameRate: 24).isEmpty, "invalid duration")
        let metadata = MediaMetadata(duration: 180, width: 1920, height: 1080, frameRate: 24, codec: "h264", hasAudio: true)
        let titles = (0..<13).map { VideoTitle(sourcePath: "/offline", name: "Title \($0)", metadata: metadata, chapters: threeMinutes.map { Chapter(name: $0.name, time: $0.time) }) }
        let graph = MenuGraph.make(project: StudioProject(titles: titles))
        for page in graph.pages where page.id != "home" {
            check(page.buttons.contains { $0.label == "Main Menu" && $0.action == .showPage("home") }, "home from \(page.id)")
            if page.id.hasPrefix("title-") {
                check(page.buttons.contains { $0.label == "Choose Video" }, "title retains choose video")
            }
        }
        check(graph.page(id: "videos-1")?.buttons.contains { $0.label == "Previous" } == true, "previous pagination")
        check(graph.page(id: "videos-1")?.buttons.contains { $0.label == "More" } == true, "next pagination")
        print("PASS automatic chapters and menu navigation")
    }
}
