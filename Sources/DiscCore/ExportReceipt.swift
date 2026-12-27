import CryptoKit
import Foundation

public struct SourceFingerprint: Codable, Equatable, Sendable {
    public var path: String
    public var size: Int64
    public var modifiedAt: Date
    public var sha256: String
    public init(path: String, size: Int64, modifiedAt: Date, sha256: String) {
        self.path = path; self.size = size; self.modifiedAt = modifiedAt; self.sha256 = sha256
    }
    public static func capture(_ input: URL) throws -> SourceFingerprint {
        let url = input.resolvingSymlinksInPath().standardizedFileURL
        let fm = FileManager.default
        let before = try fm.attributesOfItem(atPath: url.path)
        guard before[.type] as? FileAttributeType == .typeRegular else { throw StudioError.invalidProject("Expected a regular media file: \(url.lastPathComponent)") }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        // Foundation may autorelease each read buffer. Drain it per chunk so
        // hashing a disc image cannot retain gigabytes until this task returns.
        while try autoreleasepool(invoking: {
            guard let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty else { return false }
            try Task.checkCancellation()
            hash.update(data: chunk)
            return true
        }) {}
        let after = try fm.attributesOfItem(atPath: url.path)
        guard (before[.size] as? NSNumber) == (after[.size] as? NSNumber),
            (before[.modificationDate] as? Date) == (after[.modificationDate] as? Date) else {
            throw StudioError.invalidProject("The file changed while it was being checked. Try again.")
        }
        return .init(path: url.path, size: (after[.size] as? NSNumber)?.int64Value ?? 0,
            modifiedAt: after[.modificationDate] as? Date ?? .distantPast,
            sha256: hash.finalize().map { String(format: "%02x", $0) }.joined())
    }
}

public struct ExportReceipt: Codable, Equatable, Sendable {
    public var isoURL: URL
    public var isoSHA256: String
    public var projectSnapshot: StudioProject
    public var authoredProject: StudioProject
    public var createdAt: Date
    public var sourceFingerprints: [SourceFingerprint]
    public init(isoURL: URL, isoSHA256: String, projectSnapshot: StudioProject,
        authoredProject: StudioProject, createdAt: Date = Date(), sourceFingerprints: [SourceFingerprint]) {
        self.isoURL = isoURL; self.isoSHA256 = isoSHA256; self.projectSnapshot = projectSnapshot
        self.authoredProject = authoredProject; self.createdAt = createdAt; self.sourceFingerprints = sourceFingerprints
    }
    public func matches(project: StudioProject) -> Bool { projectSnapshot == project }
    /// Revalidates a user-selected menu image whose path may be unchanged while its bytes change.
    public func validateMenuBackground() async throws {
        let pages = MenuGraph.make(project: projectSnapshot).pages
        let menuPaths: [String] = [pages.contains(where: { MenuPageAssetsResolver.backgroundSource(pageID: $0.id, project: projectSnapshot) == nil }) ? projectSnapshot.menuAppearance?.backgroundImagePath : nil,
                                   pages.contains(where: { projectSnapshot.menuPageAssets?.pages[$0.id]?.music == nil }) ? projectSnapshot.menuAppearance?.musicPath : nil,
                                   pages.contains(where: { MenuPageAssetsResolver.effectiveProject(pageID: $0.id, project: projectSnapshot).menuAppearance?.motionVideoPath != nil }) ? projectSnapshot.menuAppearance?.motionVideoPath : nil].compactMap { $0 }
        let slideshowPaths: [String] = projectSnapshot.titles.flatMap { title -> [String] in
            guard let spec = title.slideshow else { return [] }
            let soundtrack: [String] = spec.soundtrackPath.map { [$0] } ?? []
            return spec.photos.map(\.sourcePath) + soundtrack
        }
        let paths = menuPaths + slideshowPaths + MenuPageAssetsResolver.sourceURLs(project: projectSnapshot).map(\.path)
        for path in paths {
            do {
                let current = try SourceFingerprint.capture(URL(fileURLWithPath: path))
                guard sourceFingerprints.contains(where: { $0.path == current.path && $0 == current }) else {
                    throw StudioError.invalidProject("A photo, music track, or menu background changed after export. Export again before writing.")
                }
            } catch let error as StudioError {
                throw error
            } catch {
                throw StudioError.invalidProject("A photo, music track, or menu background is missing or changed. Relink it and export again before writing.")
            }
        }
    }
    public func validateImage() async throws {
        guard FileManager.default.isReadableFile(atPath: isoURL.path) else {
            throw StudioError.invalidProject("The exported ISO is missing. Export again before writing.")
        }
        guard try SourceFingerprint.capture(isoURL).sha256 == isoSHA256 else {
            throw StudioError.invalidProject("The exported ISO changed after export. Export again before writing.")
        }
    }
}

public enum ChapterValidation {
    public static func validate(title: VideoTitle, proposed: [Chapter], profile: OutputProfile) throws {
        guard title.duration.isFinite, title.duration > 0, title.duration < 86400 else {
            throw StudioError.invalidProject("The video duration is invalid.")
        }
        var ids = Set<UUID>(), frames = Set<Int>()
        for chapter in proposed {
            guard ids.insert(chapter.id).inserted, chapter.time.isFinite,
                chapter.time >= 0, chapter.time < title.duration,
                !chapter.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw StudioError.invalidProject("Chapters in “\(title.name)” need names, unique identifiers, and times within the video.")
            }
            let frame = Int((chapter.time * profile.frameRate).rounded())
            guard frames.insert(frame).inserted, !(chapter.time > 0 && frame == 0),
                frame < Int(ceil(title.duration * profile.frameRate)) else {
                throw StudioError.invalidProject("Chapters in “\(title.name)” must land on distinct frames before the video ends.")
            }
        }
    }
}
