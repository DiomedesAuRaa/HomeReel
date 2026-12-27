import Foundation
import DiscCore

@main struct FormatPreparationChecks {
    static func main() throws {
        let profile = OutputProfile.hd1080i5994
        precondition(profile.width == 1920 && profile.height == 1080)
        precondition(profile.frameRateArgument == "30000/1001")
        precondition(abs(profile.frameRate - 30000.0 / 1001.0) < 0.000001)
        let encoded = try JSONEncoder().encode(profile)
        let decoded = try JSONDecoder().decode(OutputProfile.self, from: encoded)
        precondition(decoded == profile)
        func plan(_ m: MediaMetadata) throws -> BuildPlan {
            let title = VideoTitle(sourcePath: "/offline", name: "Fixture", metadata: m)
            return try BuildPlanner.plan(project: StudioProject(titles: [title], profile: profile), checkFiles: false)
        }
        let hd = MediaMetadata(duration: 10, width: 3840, height: 2160, frameRate: 60, codec: "hevc", hasAudio: true)
        let result = try plan(hd)
        precondition(result.warnings.contains { $0.contains("BT.709 limited range is assumed") })
        precondition(result.warnings.contains { $0.contains("59.94 fields/s") })
        let missingRange = MediaMetadata(duration: 10, width: 1920, height: 1080, frameRate: 30, codec: "h264", hasAudio: true, colorSpace: "bt709")
        let rangeResult = try plan(missingRange)
        precondition(rangeResult.warnings.contains { $0.contains("untagged range") })
        let sd = MediaMetadata(duration: 10, width: 720, height: 480, frameRate: 30, codec: "mpeg2video", hasAudio: true)
        do { _ = try plan(sd); fatalError("untagged SD must be rejected") } catch {}
        let hdr = MediaMetadata(duration: 10, width: 3840, height: 2160, frameRate: 30, codec: "hevc", hasAudio: true, isHDR: true)
        do { _ = try plan(hdr); fatalError("HDR must be rejected") } catch {}
        print("Format preparation planning checks passed")
    }
}
