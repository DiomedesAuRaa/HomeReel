import Foundation
import DiscCore

@main struct DeinterlacePolicyChecks {
    static func main() throws {
        func metadata(_ width: Int = 720, _ height: Int = 480, _ rate: Double = 30000.0 / 1001,
                      _ order: String? = "tt", _ matrix: String? = nil, _ range: String? = "tv") -> MediaMetadata {
            MediaMetadata(duration: 445.3449, width: width, height: height, frameRate: rate,
                          codec: "mpeg2video", hasAudio: true, fieldOrder: order,
                          colorSpace: matrix, colorRange: range)
        }
        for width in [720, 704] {
            let p = SDDeinterlacePolicy.resolve(metadata(width))!
            precondition(p.fieldOrder == "tt" && p.assumedMatrix && !p.assumedRange)
        }
        precondition(SDDeinterlacePolicy.resolve(metadata(720, 576, 25, "bb", "bt470bg"))?.fieldOrder == "bb")
        precondition(SDDeinterlacePolicy.resolve(metadata(720, 480, 30000.0 / 1001, "tt", "smpte170m"))?.assumedMatrix == false)
        for m in [metadata(720, 480, 25), metadata(720, 576, 30000.0 / 1001), metadata(640, 480),
                  metadata(720, 480, 30000.0 / 1001, "tb"), metadata(720, 480, 30000.0 / 1001, "bt"),
                  metadata(720, 480, 30000.0 / 1001, "tt", "bt709"), metadata(720, 480, 30000.0 / 1001, "tt", nil, "pc"),
                  metadata(720, 480, 30000.0 / 1001, "tt", nil, "mpeg")] {
            precondition(SDDeinterlacePolicy.resolve(m) == nil)
        }
        var title = VideoTitle(sourcePath: "/offline", name: "SD interlaced", metadata: metadata())
        var project = StudioProject(titles: [title]); project.profile = .hd720p5994
        let plan = try BuildPlanner.plan(project: project, checkFiles: false)
        precondition(plan.deinterlacePolicies[title.id]?.standard == "ntsc")
        precondition(plan.warnings.contains { $0.contains("automatically deinterlaced") && $0.contains("BT.601 limited range to BT.709") })
        title.metadata = metadata(1920, 1080, 30000.0 / 1001, "tt")
        project.titles = [title]
        do { _ = try BuildPlanner.plan(project: project, checkFiles: false); preconditionFailure("interlaced HD must reject") }
        catch StudioError.unsupported { }
        print("SD deinterlacing policy checks passed")
    }
}
