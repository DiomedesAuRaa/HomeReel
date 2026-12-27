import Foundation

/// A reusable design and ordered drop areas. It intentionally contains no
/// movie, soundtrack, artwork, generated-asset, or prepared-job paths.
public struct DiscTemplate: Codable, Identifiable, Equatable, Sendable {
    public struct Slot: Codable, Identifiable, Equatable, Sendable {
        public var id: UUID
        public var label: String
        public init(id: UUID = UUID(), label: String) { self.id = id; self.label = label }
    }
    public var schemaVersion: Int
    public var id: UUID
    public var name: String
    public var discTitle: String
    public var slots: [Slot]
    public var theme: MenuTheme
    public var layout: MenuLayoutStyle
    public var accent: MenuAccent
    public var titleFont: MenuTitleFont
    public var endBehavior: EndBehavior
    public var profile: OutputProfile
    public var discCapacity: DiscCapacity?
    public var roomTours: Bool?

    public init(id: UUID = UUID(), name: String, discTitle: String, slots: [Slot],
                theme: MenuTheme = .midnight, layout: MenuLayoutStyle = .sceneGallery,
                accent: MenuAccent = .gold, titleFont: MenuTitleFont = .serif,
                endBehavior: EndBehavior = .returnToMenu, profile: OutputProfile = .hd720p5994,
                discCapacity: DiscCapacity? = .bd50, roomTours: Bool? = nil) {
        self.schemaVersion = 1; self.id = id; self.name = name; self.discTitle = discTitle
        self.slots = slots; self.theme = theme; self.layout = layout; self.accent = accent
        self.titleFont = titleFont; self.endBehavior = endBehavior; self.profile = profile
        self.discCapacity = discCapacity
        self.roomTours = roomTours
    }
    public static var familyYearbook: DiscTemplate {
        DiscTemplate(id: UUID(uuidString: "3852A6A0-8750-4C02-933C-7E1E8675B2ED")!,
                     name: "Family Yearbook", discTitle: "Family Yearbook",
                     slots: (1...4).map { Slot(id: UUID(uuidString: String(format: "3852A6A0-8750-4C02-933C-%012d", $0))!, label: "Movie \($0)") })
    }
    /// Save the visible design and labels, never identities or asset assignments.
    public static func capture(project: StudioProject, name: String) -> DiscTemplate {
        let appearance = project.menuAppearance ?? MenuAppearance()
        return DiscTemplate(name: name, discTitle: project.name,
            slots: project.titles.map { Slot(label: $0.name) }, theme: project.theme,
            layout: appearance.layout, accent: appearance.accent, titleFont: appearance.titleFont,
            endBehavior: project.endBehavior, profile: project.profile, discCapacity: project.discCapacity,
            roomTours: appearance.roomTours)
    }
    public func validate() throws {
        guard schemaVersion == 1 else { throw StudioError.unsupported("Unsupported template version \(schemaVersion).") }
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !discTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              slots.count <= 99, Set(slots.map(\.id)).count == slots.count,
              slots.allSatisfy({ !$0.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw StudioError.invalidProject("The template needs a name, disc title, and distinct, named slots (up to 99).")
        }
    }
    /// Assignments are supplied explicitly for this new instance. Unfilled slots
    /// remain in the template and are not represented by invalid dummy movies.
    public func instantiate(assignments: [UUID: VideoTitle]) throws -> StudioProject {
        try validate()
        let slotIDs = Set(slots.map(\.id))
        guard Set(assignments.keys).isSubset(of: slotIDs) else {
            throw StudioError.invalidProject("A movie was assigned to a slot outside this template.")
        }
        if roomTours == true {
            guard let first = slots.first, assignments[first.id] != nil else {
                throw StudioError.invalidProject("Room Tours requires a movie in the first area for the main feature.")
            }
        }
        let titles = slots.compactMap { slot -> VideoTitle? in
            guard var title = assignments[slot.id] else { return nil }
            title.id = UUID()
            let duration = title.slideshow.map { SlideshowRenderer.duration(of: $0) } ?? title.duration
            title.chapters = AutomaticChapters.generate(titleID: title.id, duration: duration, frameRate: profile.frameRate)
            return title
        }
        let project = StudioProject(name: discTitle, titles: titles, theme: theme,
            endBehavior: endBehavior, profile: profile,
            menuAppearance: MenuAppearance(layout: layout, accent: accent, titleFont: titleFont, roomTours: roomTours),
            discCapacity: discCapacity)
        try ProjectStructure.validate(project)
        return project
    }
}

/// Files are identified only by UUID; caller-supplied names never become paths.
public struct DiscTemplateStore {
    public let directory: URL
    public init(directory: URL) { self.directory = directory }
    private func url(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString + ".json") }
    public func save(_ template: DiscTemplate) throws {
        try template.validate()
        guard template.id != DiscTemplate.familyYearbook.id else { throw StudioError.invalidProject("The built-in template cannot be replaced.") }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(template).write(to: url(template.id), options: .atomic)
    }
    public func load(id: UUID) throws -> DiscTemplate {
        let template = try JSONDecoder().decode(DiscTemplate.self, from: Data(contentsOf: url(id)))
        try template.validate()
        guard template.id == id, id != DiscTemplate.familyYearbook.id else { throw StudioError.invalidProject("Template identity does not match its file.") }
        return template
    }
    public func list() throws -> [DiscTemplate] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        return try files.filter { $0.pathExtension == "json" }.map { file in
            guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent) else {
                throw StudioError.invalidProject("A template file has an invalid identity: \(file.lastPathComponent).")
            }
            return try load(id: id)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    public func delete(id: UUID) throws {
        guard id != DiscTemplate.familyYearbook.id else { throw StudioError.invalidProject("The built-in template cannot be deleted.") }
        try FileManager.default.removeItem(at: url(id))
    }
}
