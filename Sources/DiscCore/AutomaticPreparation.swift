import Foundation

/// Recommendations only. Export still performs all ordinary source and media checks.
public enum AutomaticPreparation {
    public struct Recommendation: Equatable, Sendable {
        public let profile: OutputProfile
        public let warnings: [String]
    }

    public static func recommend(titles: [VideoTitle]) -> Recommendation? {
        guard !titles.isEmpty else { return nil }
        enum Standard: Hashable { case film23976, film24, ntsc, pal }
        func standard(_ rate: Double) -> Standard? {
            guard rate.isFinite else { return nil }
            if abs(rate - 24000.0 / 1001.0) < 0.015 { return .film23976 }
            if abs(rate - 24) < 0.015 { return .film24 }
            if [30000.0 / 1001.0, 30, 60000.0 / 1001.0, 60].contains(where: { abs(rate - $0) < 0.03 }) { return .ntsc }
            if [25.0, 50.0].contains(where: { abs(rate - $0) < 0.02 }) { return .pal }
            return nil
        }
        let standards = titles.compactMap { standard($0.metadata.frameRate) }
        guard standards.count == titles.count else { return nil }
        let unique = Set(standards)
        if unique == [.film23976] { return Recommendation(profile: .hd1080p23976, warnings: []) }
        if unique == [.film24] { return Recommendation(profile: .hd1080p24, warnings: []) }
        let hasNTSC = unique.contains(.ntsc)
        let hasPAL = unique.contains(.pal)
        let profile: OutputProfile
        if hasPAL && !hasNTSC {
            profile = .hd720p50
        } else if hasNTSC && !hasPAL && titles.allSatisfy({ $0.metadata.width >= 1280 && $0.metadata.height >= 720 }) {
            profile = .hd1080i5994
        } else {
            profile = .hd720p5994
        }
        let rates = Set(titles.map { Int(($0.metadata.frameRate * 1000).rounded()) })
        let warnings = rates.count > 1 ? ["Videos use different frame rates; review converted motion before writing."] : []
        return Recommendation(profile: profile, warnings: warnings)
    }

    /// Uses conservative observed capacity classes; actual ISO fit and writer
    /// readiness are checked again by burn preflight. Multiple blank candidates
    /// require explicit user selection, including candidates of unknown size.
    public static func recommendCapacity(writers: [OpticalWriter]) -> DiscCapacity? {
        let candidates = writers.filter { writer in
            guard let media = writer.media, media.state == .blank else { return false }
            return (media.kind == .bdR && writer.supportsBDR) || (media.kind == .bdRE && writer.supportsBDRE)
        }
        guard candidates.count == 1, let media = candidates[0].media,
              let total = media.capacityBytes, let free = media.freeBytes,
              total > 0, free > 0, free <= total, Double(free) >= Double(total) * 0.90 else { return nil }
        if (22_000_000_000...27_000_000_000).contains(total) { return .bd25 }
        if (45_000_000_000...55_000_000_000).contains(total) { return .bd50 }
        return nil
    }
}
