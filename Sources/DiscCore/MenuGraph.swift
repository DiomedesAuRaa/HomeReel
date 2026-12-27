import Foundation

public enum MenuAction: Equatable, Sendable {
    case playAll, playTitle(UUID, Double), showPage(String)
}
public struct MenuButton: Equatable, Sendable, Identifiable {
    public var id: String
    public var label: String
    public var action: MenuAction
}
public struct MenuPage: Equatable, Sendable, Identifiable {
    public var id: String
    public var title: String
    public var buttons: [MenuButton]
    public func button(downFrom id: String) -> MenuButton? { adjacent(id, 1) }
    public func button(upFrom id: String) -> MenuButton? { adjacent(id, -1) }
    private func adjacent(_ id: String, _ step: Int) -> MenuButton? {
        guard let index = buttons.firstIndex(where: { $0.id == id }), !buttons.isEmpty else { return nil }
        return buttons[(index + step + buttons.count) % buttons.count]
    }
}
public struct MenuGraph: Equatable, Sendable {
    public static let maxContentButtonsPerPage = 6
    public var pages: [MenuPage]
    public func page(id: String) -> MenuPage? { pages.first { $0.id == id } }
    public static func make(project: StudioProject) -> MenuGraph {
        guard !project.titles.isEmpty else { return MenuGraph(pages: [.init(id: "home", title: project.name, buttons: [])]) }
        var pages = [MenuPage]()
        func paginate(id: String, title: String, content: [MenuButton], back: String) {
            // Reserve a fourth navigation slot on chapter pages for Main Menu.
            let pageSize = back == "home" ? 6 : 5
            let count = max(1, (content.count + pageSize - 1) / pageSize)
            for page in 0..<count {
                let start = page * pageSize
                var buttons = Array(content.dropFirst(start).prefix(pageSize))
                if page > 0 { buttons.append(.init(id: "previous", label: "Previous", action: .showPage("\(id)-\(page-1)"))) }
                if page + 1 < count { buttons.append(.init(id: "next", label: "More", action: .showPage("\(id)-\(page+1)"))) }
                if back != "home" {
                    buttons.append(.init(id: "back", label: "Choose Video", action: .showPage(back)))
                }
                buttons.append(.init(id: "home", label: "Main Menu", action: .showPage("home")))
                pages.append(.init(id: "\(id)-\(page)", title: title, buttons: buttons))
            }
        }
        if project.menuAppearance?.featuredHome == true, let movie = project.titles.first {
            let extras = project.titles.dropFirst().map {
                MenuButton(id: $0.id.uuidString, label: $0.name, action: .playTitle($0.id, 0))
            }
            var buttons = [MenuButton(id: "play", label: "Play \(movie.name)", action: .playTitle(movie.id, 0))]
            buttons.append(contentsOf: extras.prefix(4))
            if extras.count > 4 {
                buttons.append(.init(id: "more-tours", label: "More Tours", action: .showPage("room-tours-0")))
            }
            pages.append(.init(id: "home", title: project.name, buttons: buttons))
            if extras.count > 4 {
                paginate(id: "room-tours", title: "More Tours", content: Array(extras.dropFirst(4)), back: "home")
            }
            return MenuGraph(pages: pages)
        }
        if project.menuAppearance?.roomTours == true, let movie = project.titles.first {
            let tours = project.titles.dropFirst()
            var buttons = [MenuButton(id: "play", label: "Play \(movie.name)", action: .playTitle(movie.id, 0))]
            if !tours.isEmpty {
                buttons.append(.init(id: "room-tours", label: "Room Tours", action: .showPage("room-tours-0")))
            }
            pages.append(.init(id: "home", title: project.name, buttons: buttons))
            if !tours.isEmpty {
                paginate(id: "room-tours", title: "Room Tours", content: tours.map {
                    .init(id: $0.id.uuidString, label: $0.name, action: .playTitle($0.id, 0))
                }, back: "home")
            }
            return MenuGraph(pages: pages)
        }
        pages.append(.init(id: "home", title: project.name, buttons: [
            .init(id: "all", label: "Play All", action: .playAll),
            .init(id: "choose", label: "Choose Video", action: .showPage("videos-0"))
        ]))
        paginate(id: "videos", title: "Choose Video", content: project.titles.map {
            .init(id: $0.id.uuidString, label: $0.name, action: .showPage("title-\($0.id)-0"))
        }, back: "home")
        for (index, title) in project.titles.enumerated() {
            var buttons = [MenuButton(id: "play", label: "Play Video", action: .playTitle(title.id, 0))]
            buttons += title.chapters.map { .init(id: $0.id.uuidString, label: $0.name, action: .playTitle(title.id, $0.time)) }
            paginate(id: "title-\(title.id)", title: title.name, content: buttons, back: "videos-\(index/6)")
        }
        return MenuGraph(pages: pages)
    }
}
