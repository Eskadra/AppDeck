import Foundation
import CoreGraphics

enum FolderDropArea {
    static func panel(in size: CGSize) -> CGRect {
        let w: CGFloat = max(0, min(920, size.width - 112))
        let h: CGFloat = max(0, min(650, size.height - 124))
        let x: CGFloat = (size.width - w) * 0.5
        let y: CGFloat = (size.height - h) * 0.5
        return CGRect(x: x, y: y, width: w, height: h)
    }

    static func accepts(_ point: CGPoint, outside panel: CGRect, in size: CGSize) -> Bool {
        CGRect(origin: .zero, size: size).contains(point) && !panel.insetBy(dx: -2, dy: -2).contains(point)
    }
}

struct FolderDragToken: Codable, Equatable {
    let session: UUID
    let appID: String
    var folderID: UUID? = nil

    static func resolve(_ tokens: [Self], session: UUID, in apps: [AppEntry]) -> AppEntry? {
        guard tokens.count == 1, let token = tokens.first, token.session == session, token.folderID == nil else { return nil }
        return apps.first { $0.id == token.appID }
    }
}

struct AppFolder: Codable, Identifiable, Equatable {
    let id: UUID
    var name: String
    var members: Set<String> = []
    var manualOrder: [String]?
}

enum FolderTile: Identifiable, Equatable {
    case app(AppEntry)
    case folder(AppFolder)
    var orderKey: String {
        switch self {
        case .app(let app): return "app:" + AppFolders.appKey(app)
        case .folder(let folder): return "folder:" + folder.id.uuidString
        }
    }

    var id: String {
        switch self {
        case .app(let app): return "app:" + app.id
        case .folder(let folder): return "folder:" + folder.id.uuidString
        }
    }
}

struct AppFolders: Codable, Equatable {
    private(set) var items = [AppFolder]()
    private(set) var rootOrder: [String]?

    static func appKey(_ app: AppEntry) -> String {
        app.bundleID.map { "bundle:" + $0 } ?? "path:" + app.id
    }

    func folder(_ id: UUID?) -> AppFolder? { items.first { $0.id == id } }
    func owner(of app: AppEntry) -> UUID? {
        let key = Self.appKey(app)
        return items.first { $0.members.contains(key) }?.id
    }

    private func usableName(_ proposed: String, excluding: UUID? = nil) -> String? {
        let name = proposed.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !name.isEmpty, name.count <= 60 else { return nil }
        let occupied = items.contains {
            $0.id != excluding && $0.name.compare(name, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) == .orderedSame
        }
        return occupied ? nil : name
    }

    mutating func create(_ proposed: String) -> UUID? {
        guard let name = usableName(proposed) else { return nil }
        let folder = AppFolder(id: UUID(), name: name)
        items.append(folder)
        return folder.id
    }

    mutating func rename(_ id: UUID, to proposed: String) -> Bool {
        guard let i = items.firstIndex(where: { $0.id == id }), let name = usableName(proposed, excluding: id) else { return false }
        items[i].name = name
        return true
    }

    mutating func remove(_ id: UUID) {
        items.removeAll { $0.id == id }
        rootOrder?.removeAll { $0 == "folder:" + id.uuidString }
    }

    @discardableResult
    mutating func move(_ app: AppEntry, to id: UUID?) -> Bool {
        if let id, folder(id) == nil { return false }
        if owner(of: app) == id { return true }
        let key = Self.appKey(app)
        let orderKey = FolderTile.app(app).orderKey
        rootOrder?.removeAll { $0 == orderKey }
        for i in items.indices {
            items[i].members.remove(key)
            items[i].manualOrder?.removeAll { $0 == orderKey }
        }
        if let id, let i = items.firstIndex(where: { $0.id == id }) { items[i].members.insert(key) }
        return true
    }

    @discardableResult
    mutating func takeOut(_ app: AppEntry, from id: UUID) -> Bool {
        guard owner(of: app) == id else { return false }
        return move(app, to: nil)
    }

    static func previewMembers(of folder: AppFolder, in apps: [AppEntry]) -> [AppEntry] {
        let members = apps.filter { folder.members.contains(appKey($0)) }
        guard let order = folder.manualOrder else { return Array(members.prefix(4)) }
        let tiles = inManualOrder(members.map(FolderTile.app), order: order).prefix(4)
        return tiles.compactMap { if case .app(let app) = $0 { return app }; return nil }
    }

    static func iconWarmupOrder(apps: [AppEntry], prioritized: [AppEntry], alreadyCached: Set<String>) -> [AppEntry] {
        var seen = alreadyCached
        return (prioritized + apps).filter { seen.insert($0.id).inserted }
    }

    private static func inManualOrder(_ values: [FolderTile], order: [String]?) -> [FolderTile] {
        guard let order, !order.isEmpty else { return values }
        var byKey = Dictionary(values.map { ($0.orderKey, $0) }, uniquingKeysWith: { first, _ in first })
        let known = order.compactMap { byKey.removeValue(forKey: $0) }
        return known + values.filter { byKey.removeValue(forKey: $0.orderKey) != nil }
    }

    @discardableResult
    mutating func reorder(_ source: String, relativeTo target: String, after: Bool?,
                          in folderID: UUID?, apps: [AppEntry]) -> Bool {
        guard source != target else { return false }
        let view = tiles(apps: apps, folderID: folderID, query: "", favorites: nil)
        var order = view.map(\.orderKey)
        guard let i = order.firstIndex(of: source), let targetSlot = order.firstIndex(of: target) else { return false }
        order.remove(at: i)
        guard let j = order.firstIndex(of: target) else { return false }
        // App-to-app drops land on the target's original slot. An explicit
        // before/after is still used for folder edges and page indicators.
        let placeAfter = after ?? (i < targetSlot)
        order.insert(source, at: j + (placeAfter ? 1 : 0))
        if let folderID {
            guard let index = items.firstIndex(where: { $0.id == folderID }) else { return false }
            items[index].manualOrder = order
        } else {
            rootOrder = order
        }
        return true
    }

    func tiles(apps: [AppEntry], folderID: UUID?, query: String, favorites: Set<String>?) -> [FolderTile] {
        let filtered = AppCatalog.match(apps, query: query, favorites: favorites)
        if let current = folder(folderID) {
            return Self.inManualOrder(filtered.filter { current.members.contains(Self.appKey($0)) }.map(FolderTile.app),
                                      order: current.manualOrder)
        }
        if favorites != nil || !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return filtered.map(FolderTile.app)
        }
        let placed = items.reduce(into: Set<String>()) { $0.formUnion($1.members) }
        let ordered = items.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let root = ordered.map(FolderTile.folder) + filtered.filter { !placed.contains(Self.appKey($0)) }.map(FolderTile.app)
        return Self.inManualOrder(root, order: rootOrder)
    }
}
