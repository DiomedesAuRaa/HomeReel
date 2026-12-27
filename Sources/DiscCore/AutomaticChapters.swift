import Foundation
import CryptoKit

/// The default chapter policy for a newly added movie, or an explicit rebuild.
/// Existing chapter arrays are never mutated by this generator.
public enum AutomaticChapters {
    public static let policy = "percentages-0-25-50-75-v1"

    public static func generate(titleID: UUID, duration: Double, frameRate: Double) -> [Chapter] {
        guard duration.isFinite, duration > 0, frameRate.isFinite, frameRate > 0,
              (duration * frameRate).isFinite, duration * frameRate < Double(Int64.max) else { return [] }
        let frameCount = max(Int64(1), Int64(ceil(duration * frameRate)))
        let slots: [(Double, String)] = [(0, "Beginning"), (0.25, "25%"), (0.5, "Halfway"), (0.75, "75%")]
        var frames = Set<Int64>()
        var chapters: [Chapter] = []
        for (slot, entry) in slots.enumerated() {
            let frame = Int64((duration * frameRate * entry.0).rounded(.down))
            // Beginning is retained for even a single-frame clip. Other marks
            // must be strictly before the final playable frame and unique.
            guard (slot == 0 || frame < frameCount - 1), frames.insert(frame).inserted else { continue }
            let digest = SHA256.hash(data: Data("HomeReel automatic chapter v1|\(titleID.uuidString)|\(slot)".utf8))
            var bytes = Array(digest.prefix(16))
            bytes[6] = (bytes[6] & 0x0f) | 0x50
            bytes[8] = (bytes[8] & 0x3f) | 0x80
            let id = UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7], bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
            chapters.append(Chapter(id: id, name: entry.1, time: Double(frame) / frameRate))
        }
        return chapters
    }
}
