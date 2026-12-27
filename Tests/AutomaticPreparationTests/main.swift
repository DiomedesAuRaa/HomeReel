import Foundation
import DiscCore

@main struct AutomaticPreparationChecks {
    static func main() {
        func title(_ rate: Double, width: Int = 1920, height: Int = 1080) -> VideoTitle {
            VideoTitle(sourcePath: "/offline", name: "Fixture", metadata: MediaMetadata(
                duration: 10, width: width, height: height, frameRate: rate, codec: "h264", hasAudio: true))
        }
        func profile(_ titles: [VideoTitle]) -> OutputProfile? { AutomaticPreparation.recommend(titles: titles)?.profile }
        precondition(profile([]) == nil)
        precondition(profile([title(24000.0 / 1001)]) == .hd1080p23976)
        precondition(profile([title(24), title(24)]) == .hd1080p24)
        for rate in [30000.0 / 1001, 30, 60000.0 / 1001, 60] {
            precondition(profile([title(rate)]) == .hd1080i5994)
            precondition(profile([title(rate, width: 720, height: 480)]) == .hd720p5994)
        }
        for rate in [25.0, 50.0] { precondition(profile([title(rate)]) == .hd720p50) }
        let mixed = AutomaticPreparation.recommend(titles: [title(25), title(60)])!
        precondition(mixed.profile == .hd720p5994 && !mixed.warnings.isEmpty)
        precondition(!(AutomaticPreparation.recommend(titles: [title(30), title(60)])?.warnings.isEmpty ?? true))
        precondition(profile([title(17)]) == nil)
        func writer(_ state: OpticalMediaState = .blank, _ total: Int64? = 50_050_000_000,
                    _ free: Int64? = 48_000_000_000, kind: OpticalMediaKind = .bdR,
                    supports: Bool = true) -> OpticalWriter {
            OpticalWriter(id: UUID().uuidString, name: "fixture", supportsBDR: supports, supportsBDRE: supports,
                          media: OpticalMedia(kind: kind, state: state, freeBytes: free, capacityBytes: total))
        }
        let capacity = AutomaticPreparation.recommendCapacity
        precondition(capacity([]) == nil)
        precondition(capacity([writer()]) == .bd50)
        precondition(capacity([writer(.blank, 25_025_000_000, 24_000_000_000, kind: .bdRE)]) == .bd25)
        precondition(capacity([writer(.written)]) == nil)
        precondition(capacity([writer(.appendable)]) == nil)
        precondition(capacity([writer(.blank, nil, nil)]) == nil)
        precondition(capacity([writer(.blank, 50_050_000_000, 20_000_000_000)]) == nil)
        precondition(capacity([writer(.blank, 100_000_000_000, 99_000_000_000)]) == nil)
        precondition(capacity([writer(kind: .dvd)]) == nil)
        precondition(capacity([writer(supports: false)]) == nil)
        precondition(capacity([writer(), writer(.blank, nil, nil)]) == nil)
        print("Automatic preparation recommendations passed")
    }
}
