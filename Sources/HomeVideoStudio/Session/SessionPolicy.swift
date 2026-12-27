import Foundation

/// Pure decision seam shared by the desktop lifecycle UI and regression tests.
public enum SessionPolicy {
    public enum Choice: Sendable { case save, discard, cancel }
    public enum Decision: Equatable, Sendable { case prompt, save, proceed, cancel, blocked }

    public static func decide(isDirty: Bool, hasActiveJob: Bool, choice: Choice? = nil) -> Decision {
        guard !hasActiveJob else { return .blocked }
        guard isDirty else { return .proceed }
        guard let choice else { return .prompt }
        switch choice {
        case .save: return .save
        case .discard: return .proceed
        case .cancel: return .cancel
        }
    }
}
