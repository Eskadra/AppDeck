import Foundation
import CoreGraphics

var passed = 0
func expect(_ condition: @autoclosure () -> Bool, _ name: String) {
    guard condition() else { fputs("FAIL: \(name)\n", stderr); exit(1) }
    passed += 1
    print("PASS: \(name)")
}
let appA = AppEntry(name: "Café Notes", url: URL(fileURLWithPath: "/Applications/Notes.app"), bundleID: "com.acme.notes")
let appB = AppEntry(name: "Почта", url: URL(fileURLWithPath: "/Applications/Mail.app"), bundleID: "com.apple.mail")
expect(AppCatalog.match([appA, appB], query: "cafe NOTES") == [appA], "case and accents")
expect(AppCatalog.match([appA, appB], query: "  ПОЧТА   ") == [appB], "Cyrillic and whitespace")
expect(AppCatalog.match([appA, appB], query: "com.apple mail") == [appB], "bundle identifier search")
expect(AppCatalog.match([appA, appB], query: "", favorites: [appA.id]) == [appA], "favorites")
expect(AppCatalog.match([appA, appB], query: "No matches").isEmpty, "empty results")
let p = GridPaging(size: 24, count: 49)
expect(p.range(0) == 0..<24, "first page")
expect(p.range(2) == 48..<49, "partial last page contains only remaining apps")
expect(p.range(8).isEmpty && p.step(from: p.last, by: 1) == nil, "no replay after last page")
expect(p.step(from: 0, by: -1) == nil && p.step(from: 1, by: -1) == 0, "previous page and first boundary")
for size in [1, 24, 30, 40, 48] {
    let layout = GridPaging(size: size, count: 150)
    expect((0..<layout.pageCount).flatMap { Array(layout.range($0)) } == Array(0..<150), "all 150 exactly once with page size " + String(size))
}
var swipe = PageSwipe()
expect(swipe.consume(x: -12, y: 2, phase: .begin, time: 0) == nil &&
       swipe.consume(x: -24, y: 2, phase: .update, time: 0.01) == 1, "trackpad swipe left advances")
expect(swipe.consume(x: -80, y: 0, phase: .update, time: 0.02) == nil &&
       swipe.consume(x: -80, y: 0, phase: .momentum, time: 0.03) == nil, "long swipe and momentum cannot skip pages")
expect(swipe.consume(x: 50, y: 4, phase: .begin, time: 0.25) == -1, "new swipe right returns one page")
expect(swipe.consume(x: 10, y: 45, phase: .begin, time: 0.50) == nil &&
       swipe.consume(x: 40, y: 6, phase: .update, time: 0.51) == nil, "vertical scroll does not turn pages")
expect(swipe.consume(x: 50, y: 0, phase: .unphased, time: 1) == -1 &&
       swipe.consume(x: 50, y: 0, phase: .unphased, time: 1.1) == nil &&
       swipe.consume(x: 50, y: 0, phase: .unphased, time: 1.4) == -1, "unphased swipe groups events")

expect(p.page(for: 23) == 0 && p.page(for: 24) == 1 && p.page(for: 48) == 2, "page boundaries")
expect(GridPaging(size: 24, count: 0).range(4).isEmpty, "empty grid")

let fm = FileManager.default
let fixture = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("dockgrid-test-" + UUID().uuidString)
try fm.createDirectory(at: fixture, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: fixture) }
func fixtureApp(_ path: String, id: String) throws -> URL {
    let app = fixture.appendingPathComponent(path)
    let contents = app.appendingPathComponent("Contents")
    let exe = contents.appendingPathComponent("MacOS/Stub")
    try fm.createDirectory(at: exe.deletingLastPathComponent(), withIntermediateDirectories: true)
    let plist = ["CFBundlePackageType": "APPL", "CFBundleIdentifier": id, "CFBundleExecutable": "Stub"]
    try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        .write(to: contents.appendingPathComponent("Info.plist"))
    try Data("#!/bin/sh\nexit 0\n".utf8).write(to: exe)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
    return app
}
let outer = try fixtureApp("Parent.app", id: "tests.parent")
_ = try fixtureApp("Parent.app/Contents/Resources/Hidden.app", id: "tests.hidden")
_ = try fixtureApp("Utilities/Nested.app", id: "tests.nested")
_ = try fixtureApp("Utilities/NestedCopy.app", id: "tests.nested")
_ = try fixtureApp("Folder/Deep/TooDeep/Never.app", id: "tests.depth")
try fm.createDirectory(at: fixture.appendingPathComponent("NotABundle.app"), withIntermediateDirectories: true)
let scan = AppCatalog().scan(roots: [fixture], excluding: nil)
expect(Set(scan.compactMap(\.bundleID)) == ["tests.parent", "tests.nested"] && scan.count == 2, "valid bundles, bounded scan, deduplication, no inner helpers")
expect(AppCatalog().scan(roots: [fixture], excluding: outer).map(\.bundleID) == ["tests.nested"], "excludes own bundle")
_ = try fixtureApp("First/Echo.app", id: "tests.echo.first")
_ = try fixtureApp("Second/Echo.app", id: "tests.echo.second")
let echo = AppCatalog.match(AppCatalog().scan(roots: [fixture], excluding: nil), query: "Echo")
expect(echo.count == 2 && Set(echo.map(\.id)).count == 2, "same label, distinct application targets")

var folders = AppFolders()
expect(folders.create("  \n ") == nil, "rejects empty folder name")
let games = folders.create("  Мои   Игры ")!
expect(folders.folder(games)?.name == "Мои Игры" && folders.create("мои игры") == nil, "validates and normalizes folder names")
let utility = folders.create("Инструменты")!
expect(folders.move(appA, to: games) && folders.owner(of: appA) == games, "places an app into a folder")
let entries = [appA, appB]
let root = folders.tiles(apps: entries, folderID: nil, query: "", favorites: nil)
expect(root.count == 3 && !root.contains(where: { $0.id == "app:" + appA.id }), "root hides grouped app without duplicating it")
expect(folders.tiles(apps: entries, folderID: games, query: "", favorites: nil).map(\.id) == ["app:" + appA.id], "folder displays only its members")
expect(folders.tiles(apps: entries, folderID: nil, query: "cafe", favorites: nil).map(\.id) == ["app:" + appA.id], "global search still finds grouped apps")
expect(folders.tiles(apps: entries, folderID: nil, query: "", favorites: [appA.id]).map(\.id) == ["app:" + appA.id], "favorites still finds grouped apps")
expect(folders.move(appA, to: utility) && folders.folder(games)?.members.isEmpty == true && folders.owner(of: appA) == utility, "moving folders preserves single ownership")
expect(!folders.move(appA, to: UUID()) && folders.owner(of: appA) == utility, "invalid destination leaves membership unchanged")
expect(!folders.rename(utility, to: "Мои Игры") && folders.rename(utility, to: "Софт"), "rename validates conflicts")
let restored = try JSONDecoder().decode(AppFolders.self, from: JSONEncoder().encode(folders))
expect(restored == folders && restored.owner(of: appA) == utility, "folders and membership survive persistence roundtrip")
let relocated = AppEntry(name: appA.name, url: URL(fileURLWithPath: "/Applications/Moved.app"), bundleID: appA.bundleID)
expect(folders.owner(of: relocated) == utility, "stable bundle ownership survives relocation")
expect(folders.move(appA, to: nil) && folders.owner(of: appA) == nil, "returns app to root")
folders.move(appB, to: utility)
folders.remove(utility)
expect(folders.owner(of: appB) == nil &&
       folders.tiles(apps: entries, folderID: nil, query: "", favorites: nil).contains(where: { $0.id == "app:" + appB.id }), "removing a folder returns its apps without removing them")

let session = UUID()
let drag = FolderDragToken(session: session, appID: appA.id)
let transferred = try JSONDecoder().decode(FolderDragToken.self, from: JSONEncoder().encode(drag))
expect(FolderDragToken.resolve([transferred], session: session, in: entries) == appA, "drag roundtrip resolves the exact app")
expect(FolderDragToken.resolve([drag], session: UUID(), in: entries) == nil, "rejects foreign drag session")
expect(FolderDragToken.resolve([drag, drag], session: session, in: entries) == nil &&
       FolderDragToken.resolve([], session: session, in: entries) == nil, "rejects ambiguous and empty drag payloads")
expect(FolderDragToken.resolve([drag], session: session, in: [appB]) == nil, "rejects unknown application instead of using last tile")
let resolved = FolderDragToken.resolve([drag], session: session, in: entries)!
expect(folders.move(resolved, to: games) && folders.owner(of: appA) == games &&
       AppFolders.appKey(resolved) == AppFolders.appKey(appA), "drop moves only the resolved tile into target folder")

let screenSize = CGSize(width: 1512, height: 982)
let panel = FolderDropArea.panel(in: screenSize)
expect(panel.midX == 756 && panel.midY == 491, "folder panel centered on display")
expect(FolderDropArea.accepts(CGPoint(x: 60, y: 480), outside: panel, in: screenSize) &&
       FolderDropArea.accepts(CGPoint(x: 1400, y: 480), outside: panel, in: screenSize), "sidebar background accepts drop")
expect(FolderDropArea.accepts(CGPoint(x: 700, y: 44), outside: panel, in: screenSize) &&
       FolderDropArea.accepts(CGPoint(x: 700, y: 930), outside: panel, in: screenSize), "top and bottom background accept drop")
expect(!FolderDropArea.accepts(CGPoint(x: panel.midX, y: panel.midY), outside: panel, in: screenSize) &&
       !FolderDropArea.accepts(CGPoint(x: panel.minX - 1, y: panel.midY), outside: panel, in: screenSize) &&
       !FolderDropArea.accepts(CGPoint(x: -6, y: 450), outside: panel, in: screenSize), "drops inside card, by border or offscreen are refused")
expect(!folders.takeOut(appA, from: UUID()) && folders.owner(of: appA) == games, "drag out rejects wrong source folder")
expect(folders.takeOut(appA, from: games) && folders.owner(of: appA) == nil &&
       folders.tiles(apps: entries, folderID: nil, query: "", favorites: nil).filter { $0.id == "app:" + appA.id }.count == 1,
       "drag out returns exactly one app to root")
expect(!folders.takeOut(appA, from: games), "repeated drop is harmless")

let candidates = (1...6).map { index in AppEntry(name: "Test \(index)", url: URL(fileURLWithPath: "/preview/\(index).app"), bundleID: nil) }
let previewFolder = AppFolder(id: UUID(), name: "Preview", members: Set(candidates.map(AppFolders.appKey)))
expect(AppFolders.previewMembers(of: previewFolder, in: candidates) == Array(candidates.prefix(4)), "preview limits and preserves app order")
expect(AppFolders.previewMembers(of: previewFolder, in: Array(candidates.suffix(2))) == Array(candidates.suffix(2)), "preview skips unavailable apps")
let order = AppFolders.iconWarmupOrder(apps: candidates, prioritized: [candidates[4], candidates[1], candidates[4]], alreadyCached: [candidates[1].id])
expect(order == [candidates[4], candidates[0], candidates[2], candidates[3], candidates[5]], "icon warmup prioritizes requested apps, skips cached, and deduplicates")

let resident = GridPaging(size: 40, count: 150)
expect(resident.residentPages(around: 0) == 0..<3 && resident.residentPages(around: 1) == 0..<3,
       "first swipe does not mount or unmount any page")
expect(resident.residentPages(around: 2) == 1..<4 && resident.residentPages(around: 3) == 1..<4,
       "later swipe keeps outgoing and incoming pages resident")
expect(GridPaging(size: 40, count: 1).residentPages(around: 0) == 0..<1 &&
       GridPaging(size: 40, count: 0).residentPages(around: 0).isEmpty,
       "resident page window does not invent pages")

var manual = AppFolders()
let group = manual.create("Group")!
let allCandidates = candidates
let k1 = FolderTile.app(candidates[0]).orderKey
let k2 = FolderTile.app(candidates[1]).orderKey
let k3 = FolderTile.app(candidates[2]).orderKey
let groupTile = FolderTile.folder(manual.folder(group)!).orderKey
expect(manual.reorder(k2, relativeTo: groupTile, after: false, in: nil, apps: allCandidates) &&
       manual.tiles(apps: allCandidates, folderID: nil, query: "", favorites: nil).first?.orderKey == k2, "root icons can move before a folder")
expect(manual.reorder(k1, relativeTo: k3, after: true, in: nil, apps: allCandidates), "root reorders app after target")
let mainKeys = manual.tiles(apps: allCandidates, folderID: nil, query: "", favorites: nil).map(\.orderKey)
expect(mainKeys.firstIndex(of: k1) == (mainKeys.firstIndex(of: k3) ?? 0) + 1 && Set(mainKeys).count == mainKeys.count, "stored root order is unique")
manual.move(candidates[0], to: group)
manual.move(candidates[2], to: group)
expect(manual.reorder(k3, relativeTo: k1, after: false, in: group, apps: allCandidates) &&
       manual.tiles(apps: allCandidates, folderID: group, query: "", favorites: nil).map(\.orderKey) == [k3, k1], "folder order is independent")
expect(AppFolders.previewMembers(of: manual.folder(group)!, in: allCandidates) == [candidates[2], candidates[0]], "folder badge follows manual order")
expect(!manual.reorder(k2, relativeTo: k1, after: false, in: group, apps: allCandidates), "reordering never steals app from another scope")
let manualRestored = try JSONDecoder().decode(AppFolders.self, from: JSONEncoder().encode(manual))
expect(manualRestored == manual, "both manual orders survive persistence")
let oldFolders = try JSONDecoder().decode(AppFolders.self, from: Data("{\"items\":[]}".utf8))
expect(oldFolders.rootOrder == nil, "reads existing settings without an order field")

let across = GridPaging(size: 4, count: 10)
let backwards = across.dropAnchor(for: 0, moving: 5)
let forwards = across.dropAnchor(for: 1, moving: 1)
expect(backwards?.index == 3 && backwards?.after == false, "cross-page reorder from a later page stays on target page")
expect(forwards?.index == 7 && forwards?.after == true, "cross-page reorder from an earlier page stays on target page")
expect(across.dropAnchor(for: 0, moving: 3) == nil && across.dropAnchor(for: 4, moving: 1) == nil, "cross-page no-op and invalid targets are ignored")
let legacyBody = "{\"items\":[{\"id\":\"00000000-0000-0000-0000-000000000001\",\"name\":\"Legacy\",\"members\":[\"path:/preview/1.app\"]}]}"
let legacy = try JSONDecoder().decode(AppFolders.self, from: Data(legacyBody.utf8))
expect(legacy.items.first?.manualOrder == nil && legacy.owner(of: candidates[0]) != nil, "legacy folder members survive migration")

var direct = AppFolders()
let f = direct.create("Direct folder")!
expect(direct.reorder(k1, relativeTo: k2, after: nil, in: nil, apps: candidates) &&
       direct.tiles(apps: candidates, folderID: nil, query: "", favorites: nil).map(\.orderKey).prefix(3).elementsEqual([FolderTile.folder(direct.folder(f)!).orderKey, k2, k1]), "drop on next app always advances adjacent tile")
expect(direct.reorder(k1, relativeTo: k2, after: nil, in: nil, apps: candidates) &&
       direct.tiles(apps: candidates, folderID: nil, query: "", favorites: nil)[1].orderKey == k1, "drop on previous app always moves tile back")
direct.move(candidates[0], to: f)
direct.move(candidates[1], to: f)
direct.move(candidates[2], to: f)
expect(direct.reorder(k2, relativeTo: k1, after: nil, in: f, apps: candidates) &&
       direct.tiles(apps: candidates, folderID: f, query: "", favorites: nil).map(\.orderKey) == [k2,k1,k3], "folder drop ignores pointer half")
expect(direct.reorder(k2, relativeTo: k3, after: nil, in: f, apps: candidates) &&
       direct.tiles(apps: candidates, folderID: f, query: "", favorites: nil).map(\.orderKey) == [k1,k3,k2], "folder drop lands on nonadjacent target slot")
print("\(passed) tests passed")
