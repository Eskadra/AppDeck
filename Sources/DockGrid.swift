import AppKit
import SwiftUI
import CoreTransferable
import QuartzCore
import UniformTypeIdentifiers

private extension UTType {
    static let dockGridAppTile = UTType(exportedAs: "app.dockgrid.launcher.app-tile", conformingTo: .data)
}

extension FolderDragToken: Transferable {
    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .dockGridAppTile)
    }
}

private enum IconRaster {
    static let side = 112

    static func bitmap(for app: AppEntry) -> CGImage? {
        let source = NSWorkspace.shared.icon(forFile: app.url.path)
        var proposed = CGRect(x: 0, y: 0, width: side, height: side)
        guard let raw = source.cgImage(forProposedRect: &proposed, context: nil, hints: nil),
              let canvas = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                     bytesPerRow: side * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let scale = min(CGFloat(side) / CGFloat(raw.width), CGFloat(side) / CGFloat(raw.height))
        let w = CGFloat(raw.width) * scale
        let h = CGFloat(raw.height) * scale
        canvas.interpolationQuality = .high
        canvas.draw(raw, in: CGRect(x: (CGFloat(side) - w) / 2, y: (CGFloat(side) - h) / 2, width: w, height: h))
        return canvas.makeImage()
    }
}

@MainActor
final class GridModel: ObservableObject {
    @Published var apps = [AppEntry]() { didSet { catalogRevision &+= 1 } }
    private(set) var catalogRevision = 0
    @Published var query = "" { didSet { reset() } }
    @Published var page = 0
    @Published var favoritesOnly = false { didSet { reset() } }
    @Published var favoritePaths = Set(UserDefaults.standard.stringArray(forKey: "favoritePaths") ?? [])
    @Published var loading = true
    @Published var currentError: String?
    @Published var focusRequest = 0
    @Published private(set) var folders: AppFolders { didSet { folderRevision &+= 1 } }
    private(set) var folderRevision = 0
    @Published private(set) var currentFolderID: UUID?
    private var parentPage = 0
    private var rootPageSize = 24
    private var folderPageSize = 24
    private let persistFolders: Bool
    private let dragSession = UUID()
    private static let foldersKey = "logicalAppFolders.v1"

    init(folders: AppFolders? = nil) {
        persistFolders = folders == nil
        let saved = UserDefaults.standard.data(forKey: Self.foldersKey)
        self.folders = folders ?? saved.flatMap { try? JSONDecoder().decode(AppFolders.self, from: $0) } ?? AppFolders()
    }
    var perPage = 24
    @Published var icons = [String: NSImage]() { didSet { iconRevision &+= 1 } }
    private(set) var iconRevision = 0
    private let iconQueue = DispatchQueue(label: "app.dockgrid.launcher.icon-warmup", qos: .utility)
    private var pendingIcons = Set<String>()
    private let placeholderIcon = NSImage(systemSymbolName: "app", accessibilityDescription: nil)
        ?? NSImage(size: NSSize(width: 56, height: 56))
    var currentFolder: AppFolder? { folders.folder(currentFolderID) }
    var entries: [FolderTile] {
        folders.tiles(apps: apps, folderID: currentFolderID, query: query,
                      favorites: favoritesOnly ? favoritePaths : nil)
    }
    var paging: GridPaging { .init(size: perPage, count: entries.count) }
    var backdropPage: Int { parentPage }
    var backdropEntries: [FolderTile] {
        folders.tiles(apps: apps, folderID: nil, query: "", favorites: favoritesOnly ? favoritePaths : nil)
    }
    var hide: (() -> Void)?
    var onMotionStart: ((String) -> Void)?
    private var generation = 0
    private var scanInProgress = false
    private var didLoadCatalog = false

    func reset() { if page != 0 { page = 0 } }
    func refresh() {
        guard !scanInProgress else { return }
        scanInProgress = true
        generation += 1
        let token = generation
        let roots = AppCatalog.standardRoots()
        let exclude = Bundle.main.bundleURL
        DispatchQueue.global(qos: .userInitiated).async {
            let entries = AppCatalog().scan(roots: roots, excluding: exclude)
            DispatchQueue.main.async { [weak self] in
                guard let self, token == self.generation else { return }
                if self.didLoadCatalog {
                    self.publishCatalog(entries, token: token)
                    self.preloadIcons(for: entries)
                } else {
                    self.preloadIcons(for: entries) { [weak self] in self?.publishCatalog(entries, token: token) }
                    // A damaged or remote app bundle must not keep the launcher on its loading view.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) { [weak self] in
                        self?.publishCatalog(entries, token: token)
                    }
                }
            }
        }
    }

    private func publishCatalog(_ entries: [AppEntry], token: Int) {
        guard scanInProgress, token == generation else { return }
        scanInProgress = false
        didLoadCatalog = true
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            if apps != entries { apps = entries }
            if loading { loading = false }
            setPage(page)
        }
    }
    // Rendering a page never opens icon files or decodes original icon representations.
    func icon(_ app: AppEntry) -> NSImage { icons[app.id] ?? placeholderIcon }

    func preloadIcons(for apps: [AppEntry], onReady: (() -> Void)? = nil) {
        let early = Array(apps.prefix(max(48, rootPageSize * 2)))
        let memberKeys = folders.items.reduce(into: Set<String>()) { $0.formUnion($1.members) }
        let folderApps = apps.filter { memberKeys.contains(AppFolders.appKey($0)) }
        let cached = Set(icons.keys).union(pendingIcons)
        let priority = AppFolders.iconWarmupOrder(apps: [], prioritized: early + folderApps, alreadyCached: cached)
        let all = AppFolders.iconWarmupOrder(apps: apps, prioritized: priority, alreadyCached: cached)
        guard !all.isEmpty else { onReady?(); return }
        let boundary = min(all.count, max(1, priority.count))
        let batches = [Array(all.prefix(boundary)), Array(all.dropFirst(boundary))].filter { !$0.isEmpty }
        pendingIcons.formUnion(all.map(\.id))
        iconQueue.async { [weak self] in
            for (index, items) in batches.enumerated() {
                let batch = items.map { app in autoreleasepool { (app.id, IconRaster.bitmap(for: app)) } }
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    let size = NSSize(width: 56, height: 56)
                    var ready = self.icons
                    for (id, bitmap) in batch {
                        self.pendingIcons.remove(id)
                        if let bitmap { ready[id] = NSImage(cgImage: bitmap, size: size) }
                    }
                    var transaction = Transaction(animation: nil)
                    transaction.disablesAnimations = true
                    withTransaction(transaction) { self.icons = ready }
                    if index == 0 { onReady?() }
                }
            }
        }
    }
    func favorite(_ app: AppEntry) {
        if favoritePaths.contains(app.id) { favoritePaths.remove(app.id) } else { favoritePaths.insert(app.id) }
        UserDefaults.standard.set(favoritePaths.sorted(), forKey: "favoritePaths")
        if favoritesOnly { setPage(page) }
    }
    func configure(rootCapacity: Int, folderCapacity: Int) {
        rootPageSize = rootCapacity
        folderPageSize = folderCapacity
        perPage = currentFolderID == nil ? rootCapacity : folderCapacity
        setPage(page)
    }
    func setPage(_ p: Int) {
        let next = paging.clamped(p)
        if next != page { page = next }
    }
    func pageBy(_ delta: Int) {
        guard let next = paging.step(from: page, by: delta) else { return }
        onMotionStart?(currentFolderID == nil ? "root-page" : "folder-page")
        setPage(next)
    }
    func openFirstOnPage() {
        let all = entries
        let pageRange = paging.range(page)
        if !pageRange.isEmpty { activate(all[pageRange.lowerBound]) }
    }

    func activate(_ entry: FolderTile) {
        switch entry {
        case .app(let app): open(app)
        case .folder(let folder):
            onMotionStart?("folder-open")
            parentPage = page
            currentFolderID = folder.id
            perPage = folderPageSize
            query = ""
            reset()
            focusRequest += 1
        }
    }

    func goBack() {
        guard currentFolderID != nil else { return }
        onMotionStart?("folder-close")
        currentFolderID = nil
        perPage = rootPageSize
        query = ""
        setPage(parentPage)
        focusRequest += 1
    }

    func closeHeader(folderMode: Bool) {
        if folderMode { goBack() }
        else { hide?() }
    }

    func resetFolderView() {
        currentFolderID = nil
        perPage = rootPageSize
        parentPage = 0
    }

    func createFolder(name: String, containing app: AppEntry? = nil) {
        var updated = folders
        guard let id = updated.create(name) else { showFolderNameError(); return }
        if let app { updated.move(app, to: id) }
        save(updated)
        currentError = nil
        if currentFolderID != nil { goBack() }
        favoritesOnly = false
        query = ""
        if let index = entries.firstIndex(where: { $0.id == "folder:" + id.uuidString }) {
            setPage(paging.page(for: index))
        }
    }

    func renameFolder(_ folder: AppFolder, to name: String) {
        var updated = folders
        guard updated.rename(folder.id, to: name) else { showFolderNameError(); return }
        save(updated)
        currentError = nil
    }

    @discardableResult
    func moveApp(_ app: AppEntry, to id: UUID?) -> Bool {
        var updated = folders
        guard updated.move(app, to: id) else { return false }
        if updated != folders { save(updated) }
        return true
    }

    func dragToken(for app: AppEntry) -> FolderDragToken {
        FolderDragToken(session: dragSession, appID: app.id)
    }

    func dragToken(for folder: AppFolder) -> FolderDragToken {
        FolderDragToken(session: dragSession, appID: "", folderID: folder.id)
    }

    var canReorder: Bool { query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !favoritesOnly }

    private func draggedOrderKey(_ tokens: [FolderDragToken]) -> String? {
        guard canReorder, tokens.count == 1, let token = tokens.first, token.session == dragSession else { return nil }
        if let folderID = token.folderID {
            guard currentFolderID == nil, let folder = folders.folder(folderID) else { return nil }
            return FolderTile.folder(folder).orderKey
        }
        guard let app = draggedApp(tokens), folders.owner(of: app) == currentFolderID else { return nil }
        return FolderTile.app(app).orderKey
    }

    func reorderDragged(_ tokens: [FolderDragToken], relativeTo target: FolderTile,
                       after: Bool?, reveal: Bool = false) -> Bool {
        guard let source = draggedOrderKey(tokens) else { return false }
        var updated = folders
        guard updated.reorder(source, relativeTo: target.orderKey, after: after, in: currentFolderID, apps: apps) else { return false }
        if updated != folders { save(updated) }
        if reveal, let index = entries.firstIndex(where: { $0.orderKey == source }) { setPage(paging.page(for: index)) }
        return true
    }

    func reorderDragged(_ tokens: [FolderDragToken], ontoPage page: Int) -> Bool {
        let values = entries
        guard let key = draggedOrderKey(tokens),
              let source = values.firstIndex(where: { $0.orderKey == key }),
              let target = paging.dropAnchor(for: page, moving: source) else { return false }
        return reorderDragged(tokens, relativeTo: values[target.index], after: target.after, reveal: true)
    }

    func draggedApp(_ items: [FolderDragToken]) -> AppEntry? {
        FolderDragToken.resolve(items, session: dragSession, in: apps)
    }

    func putDraggedApp(_ items: [FolderDragToken], into folder: UUID) -> Bool {
        guard let app = draggedApp(items) else { return false }
        return moveApp(app, to: folder)
    }

    func returnDraggedAppToRoot(_ items: [FolderDragToken]) -> Bool {
        guard let folder = currentFolderID, let app = draggedApp(items) else { return false }
        var updated = folders
        guard updated.takeOut(app, from: folder) else { return false }
        save(updated)
        goBack()
        if let index = entries.firstIndex(where: { $0.id == "app:" + app.id }) {
            setPage(paging.page(for: index))
        }
        return true
    }

    func removeFolder(_ folder: AppFolder) {
        if currentFolderID == folder.id { goBack() }
        var updated = folders
        updated.remove(folder.id)
        save(updated)
    }

    private func showFolderNameError() {
        currentError = "Укажи уникальное имя папки от 1 до 60 символов."
    }

    private func save(_ updated: AppFolders) {
        guard let data = try? JSONEncoder().encode(updated) else {
            currentError = "Не удалось сохранить папки."
            return
        }
        if persistFolders { UserDefaults.standard.set(data, forKey: Self.foldersKey) }
        folders = updated
        setPage(page)
    }
    func open(_ app: AppEntry) {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.openApplication(at: app.url, configuration: config) { [weak self] _, error in
            DispatchQueue.main.async {
                guard let self else { return }
                if error != nil { self.currentError = "Не удалось открыть «\(app.name)»." }
                else { self.hide?() }
            }
        }
    }
}

// Page offsets and backdrop opacity animate outside this view. A page turn or
// folder overlay does not invalidate every unchanged tile and its drag handlers.
private struct StableGridPage<Cell: View>: View, Equatable {
    let items: [FolderTile]
    let metrics: GridMetrics
    let icons: Int
    let catalog: Int
    let folderRevision: Int
    let favorites: Set<String>
    let appHighlight: String?
    let folderHighlight: UUID?
    let reordering: Bool
    @ViewBuilder let cell: (FolderTile) -> Cell

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.items == rhs.items && lhs.metrics == rhs.metrics && lhs.icons == rhs.icons &&
        lhs.catalog == rhs.catalog && lhs.folderRevision == rhs.folderRevision && lhs.favorites == rhs.favorites && lhs.reordering == rhs.reordering &&
        lhs.appHighlight == rhs.appHighlight && lhs.folderHighlight == rhs.folderHighlight
    }

    var body: some View {
        LazyVGrid(columns: metrics.items, spacing: 8) { ForEach(items, content: cell) }
            .frame(width: metrics.width, alignment: .topLeading)
    }
}

// Independent layer-backed page hosts keep the live tile views (including
// native menus and drag targets). Only the position of the host layer animates.
@MainActor
private final class PageLayerView: NSView {
    let host: NSHostingView<AnyView>
    private(set) var slideX: CGFloat?
    var pageIsInteractive = false

    init(root: AnyView, size: CGSize, offset: CGFloat) {
        host = NSHostingView(rootView: root)
        super.init(frame: CGRect(origin: .zero, size: size))
        wantsLayer = true
        layer?.masksToBounds = true
        host.wantsLayer = true
        host.frame = CGRect(x: offset, y: 0, width: size.width, height: size.height)
        slideX = offset
        host.autoresizingMask = [.width, .height]
        addSubview(host)
    }

    required init?(coder: NSCoder) { fatalError("Use init(root:size:)") }

    override var isOpaque: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        pageIsInteractive ? super.hitTest(point) : nil
    }

    func move(to x: CGFloat, animated: Bool) {
        guard x != slideX else { return }
        let layer = host.layer
        let oldX = slideX ?? x
        let delta = x - oldX
        let oldPosition = layer?.position.x ?? host.frame.midX
        let previous = layer?.presentation()?.position.x ?? oldPosition
        let next = oldPosition + delta
        slideX = x
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.removeAnimation(forKey: "appdeck.page.slide")
        // Commit real AppKit geometry even before it has a backing layer.
        // Native drag hit-testing and paint clipping use that same geometry.
        host.setFrameOrigin(CGPoint(x: x, y: 0))
        if animated, let layer, abs(previous - next) > 0.5 {
            layer.position.x = next
            let slide = CABasicAnimation(keyPath: "position.x")
            slide.fromValue = previous
            slide.toValue = next
            slide.duration = 0.22
            slide.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer.add(slide, forKey: "appdeck.page.slide")
        }
        CATransaction.commit()
    }
}

private struct NativePageSlide<Content: View & Equatable>: NSViewRepresentable {
    let content: Content
    let size: CGSize
    let offset: CGFloat
    let active: Bool
    let animate: Bool

    final class Coordinator {
        var content: Content
        init(_ content: Content) { self.content = content }
    }

    func makeCoordinator() -> Coordinator { Coordinator(content) }

    func makeNSView(context: Context) -> PageLayerView {
        PageLayerView(root: hostedContent, size: size, offset: offset)
    }

    func updateNSView(_ view: PageLayerView, context: Context) {
        if context.coordinator.content != content {
            context.coordinator.content = content
            view.host.rootView = hostedContent
        }
        view.pageIsInteractive = active
        view.setAccessibilityHidden(!active)
        view.move(to: offset, animated: animate)
    }

    private var hostedContent: AnyView {
        AnyView(content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .environment(\.colorScheme, .dark))
    }
}

private struct GridMetrics: Equatable {
    let width: CGFloat
    let rows: Int
    var columns: Int { max(2, min(8, Int(width / 112))) }
    var capacity: Int { rows * columns }
    var tileWidth: CGFloat { (width - CGFloat(columns - 1) * 8) / CGFloat(columns) }
    var items: [GridItem] { Array(repeating: GridItem(.flexible(), spacing: 8), count: columns) }
}

struct GridScreen: View {
    @ObservedObject var model: GridModel
    private enum SearchFocus: Hashable { case root, folder }
    @FocusState private var focused: SearchFocus?
    @State private var targetedFolder: UUID?
    @State private var targetedApp: String?
    @State private var targetedPage: Int?
    @State private var folderButtonTargeted = false
    @State private var outsideTargeted = false
    @State private var insideTargeted = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { g in
            let size = g.size
            let root = GridMetrics(width: max(300, min(size.width - 60, 1150)),
                                   rows: max(1, min(5, Int((size.height - 248) / 112))))
            let card = FolderDropArea.panel(in: size)
            let inner = GridMetrics(width: max(200, card.width - 40),
                                    rows: max(1, Int((card.height - 164) / 112)))
            let inside = model.currentFolder != nil

            ZStack {
                launcherBackground
                screenContent(metrics: root, entries: inside ? model.backdropEntries : model.entries,
                              page: inside ? model.backdropPage : model.page, folderMode: false)
                    .opacity(inside ? 0.28 : 1.0)
                    .accessibilityHidden(inside)
                    .allowsHitTesting(!inside)
                if inside {
                    folderBackdrop(card: card, canvas: size).transition(.opacity)
                    folderPanel(metrics: inner, card: card)
                        .transition(reduceMotion ? .identity : .scale(scale: 0.90).combined(with: .opacity))
                        .zIndex(2)
                }
            }
            .frame(width: size.width, height: size.height)
            .animation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.85), value: inside)
            .onAppear { model.configure(rootCapacity: root.capacity, folderCapacity: inner.capacity); focused = .root }
            .onChange(of: root.capacity) { _ in model.configure(rootCapacity: root.capacity, folderCapacity: inner.capacity) }
            .onChange(of: inner.capacity) { _ in model.configure(rootCapacity: root.capacity, folderCapacity: inner.capacity) }
            .onChange(of: inside) { value in if !value { outsideTargeted = false; insideTargeted = false } }
            .onChange(of: model.focusRequest) { _ in focused = inside ? .folder : .root }
        }
        .preferredColorScheme(.dark)
    }

    private var launcherBackground: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.07, green: 0.10, blue: 0.21), Color(red: 0.04, green: 0.06, blue: 0.12), Color(red: 0.15, green: 0.08, blue: 0.22)], startPoint: .topLeading, endPoint: .bottomTrailing)
            RadialGradient(colors: [.blue.opacity(0.32), .clear], center: .topLeading, startRadius: 40, endRadius: 590)
            RadialGradient(colors: [.purple.opacity(0.28), .clear], center: .bottomTrailing, startRadius: 50, endRadius: 670)
        }.accessibilityHidden(true)
    }

    private func folderBackdrop(card: CGRect, canvas: CGSize) -> some View {
        let highlight = outsideTargeted && !insideTargeted
        return ZStack {
            Color.black.opacity(highlight ? 0.28 : 0.50)
            if highlight {
                RoundedRectangle(cornerRadius: 18).strokeBorder(.cyan.opacity(0.72), lineWidth: 2).padding(14)
                Label("Отпусти, чтобы вернуть в общий список", systemImage: "square.grid.2x2")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 7)
                    .background(.black.opacity(0.64), in: Capsule())
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .padding(.bottom, 18)
            }
        }
        .frame(width: canvas.width, height: canvas.height)
        .contentShape(Rectangle())
        .onTapGesture { model.goBack() }
        .dropDestination(for: FolderDragToken.self) { items, point in
            guard FolderDropArea.accepts(point, outside: card, in: canvas) else { return false }
            return model.returnDraggedAppToRoot(items)
        } isTargeted: { outsideTargeted = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: highlight)
        .accessibilityHidden(true)
    }

    private func folderPanel(metrics: GridMetrics, card: CGRect) -> some View {
        let shape = RoundedRectangle(cornerRadius: 30, style: .continuous)
        return screenContent(metrics: metrics, entries: model.entries, page: model.page, folderMode: true)
            .frame(width: card.width, height: card.height)
            .background(LinearGradient(
                colors: [Color(red: 0.15, green: 0.17, blue: 0.28), Color(red: 0.11, green: 0.12, blue: 0.22)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            ).opacity(0.97), in: shape)
            .overlay(shape.strokeBorder(.white.opacity(0.22), lineWidth: 1).allowsHitTesting(false))
            .shadow(color: .black.opacity(0.45), radius: 36, y: 15)
            .contentShape(shape)
            // A drop on the card itself is a no-op, even when the pointer is between tiles.
            .dropDestination(for: FolderDragToken.self) { _, _ in false } isTargeted: { insideTargeted = $0 }
    }

    private func screenContent(metrics: GridMetrics, entries: [FolderTile], page: Int, folderMode: Bool) -> some View {
        let paging = GridPaging(size: metrics.capacity, count: entries.count)
        let displayPage = paging.clamped(page)
        let inactiveRoot = !folderMode && model.currentFolder != nil
        return VStack(spacing: 13) {
            title(folderMode: folderMode)
            search(folderMode: folderMode)
            if let error = model.currentError, !inactiveRoot {
                HStack(spacing: 10) {
                    Label(error, systemImage: "exclamationmark.circle")
                    Button(action: { model.currentError = nil }) { Image(systemName: "xmark") }.buttonStyle(.plain)
                        .accessibilityLabel("Закрыть сообщение")
                }.font(.callout).foregroundStyle(.yellow)
            }
            ZStack(alignment: .top) {
                if entries.isEmpty {
                    VStack(spacing: 14) {
                        Image(systemName: model.favoritesOnly ? "star" : "square.grid.2x2").font(.system(size: 36))
                        Text(emptyTitle(folderMode: folderMode)).font(.headline)
                        if folderMode && !model.loading && !model.favoritesOnly && model.query.isEmpty {
                            Text("Добавь приложения, перетащив их на папку.").font(.callout)
                        } else if model.favoritesOnly && model.query.isEmpty && !model.loading {
                            Text("Добавь приложение через контекстное меню.").font(.callout)
                        }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity).foregroundStyle(.white.opacity(0.75))
                } else {
                    ForEach(paging.residentPages(around: displayPage), id: \.self) { index in
                        let tiles = Array(entries[paging.range(index)])
                        let content = StableGridPage(items: tiles, metrics: metrics, icons: model.iconRevision, catalog: model.catalogRevision,
                                       folderRevision: model.folderRevision, favorites: model.favoritePaths, appHighlight: targetedApp, folderHighlight: targetedFolder,
                                       reordering: model.canReorder) { entry in
                            switch entry {
                            case .app(let app): tile(app)
                            case .folder(let folder): folderTile(folder, width: metrics.tileWidth)
                            }
                        }
                        let offset = CGFloat(index - displayPage) * (metrics.width + 8)
                        if folderMode {
                            content.equatable()
                                .offset(x: reduceMotion ? 0 : offset)
                                .opacity(reduceMotion && index != displayPage ? 0 : 1)
                                .animation(reduceMotion ? nil : .easeInOut(duration: 0.23), value: displayPage)
                                .allowsHitTesting(index == displayPage)
                                .accessibilityHidden(index != displayPage)
                        } else {
                            let height = CGFloat(metrics.rows * 112)
                            NativePageSlide(content: content, size: CGSize(width: metrics.width, height: height),
                                            offset: offset, active: index == displayPage && !inactiveRoot,
                                            animate: !reduceMotion && !inactiveRoot)
                                .frame(width: metrics.width, height: height)
                                .allowsHitTesting(index == displayPage && !inactiveRoot)
                                .accessibilityHidden(index != displayPage || inactiveRoot)
                        }
                    }
                }
            }
            .frame(width: metrics.width, height: CGFloat(metrics.rows * 112), alignment: .topLeading)
            .clipped()
            footer(count: entries.count, page: displayPage, pageCount: paging.pageCount, active: !inactiveRoot)
        }
        .frame(width: metrics.width)
    }

    func emptyTitle(folderMode: Bool) -> String {
        if model.loading { return "Подготавливаю приложения…" }
        if !model.query.isEmpty { return "Приложения не найдены" }
        if model.favoritesOnly { return "Избранное пока пусто" }
        return folderMode ? "В папке пока пусто" : "Приложения не найдены"
    }

    func title(folderMode: Bool) -> some View {
        let folder = folderMode ? model.currentFolder : nil
        return ZStack {
            VStack(spacing: 5) {
                Text(folder?.name ?? "AppDeck")
                    .font(.system(size: 35, weight: .semibold, design: .rounded)).lineLimit(1)
                    .truncationMode(.middle).padding(.horizontal, folderMode ? 100 : 140)
                if !folderMode {
                    Text("ПРИЛОЖЕНИЯ")
                        .font(.system(size: 10, weight: .semibold)).tracking(3).foregroundStyle(.white.opacity(0.65))
                }
            }
            HStack {
                if !folderMode {
                    tool("arrow.clockwise", label: "Обновить список") { model.refresh() }
                    tool("folder.badge.plus", label: "Новая папка") { askFolderName() }
                        .overlay(RoundedRectangle(cornerRadius: 11)
                            .strokeBorder(Color.cyan.opacity(folderButtonTargeted ? 0.95 : 0), lineWidth: 2)
                            .allowsHitTesting(false))
                        .dropDestination(for: FolderDragToken.self) { tokens, _ in
                            guard let app = model.draggedApp(tokens) else { return false }
                            // Show the chooser after the system drag session is finished.
                            DispatchQueue.main.async { chooseFolder(for: app) }
                            return true
                        } isTargeted: { folderButtonTargeted = $0 }
                } else {
                    Button("Все приложения") { model.goBack() }
                        .buttonStyle(.plain).font(.callout)
                }
                Spacer()
                tool("xmark", label: folderMode ? "Закрыть папку" : "Закрыть панель") {
                    model.closeHeader(folderMode: folderMode)
                }
            }
        }.foregroundStyle(.white)
    }

    func search(folderMode: Bool) -> some View {
        let focus: SearchFocus = folderMode ? .folder : .root
        return HStack(spacing: 12) {
            Image(systemName: "magnifyingglass").foregroundStyle(.white.opacity(0.70))
            TextField("Найти приложение", text: $model.query)
                .textFieldStyle(.plain).font(.system(size: 17)).foregroundStyle(.white)
                .focused($focused, equals: focus).onSubmit { model.openFirstOnPage() }
                .accessibilityLabel("Поиск приложений")
            if !model.query.isEmpty {
                Button(action: { model.query = ""; focused = focus }) {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.white.opacity(0.72))
                }.buttonStyle(.plain).accessibilityLabel("Очистить поиск")
            }
            Divider().frame(height: 18).overlay(.white.opacity(0.13))
            Button(action: { model.favoritesOnly.toggle(); focused = focus }) {
                Image(systemName: model.favoritesOnly ? "star.fill" : "star")
                    .foregroundStyle(model.favoritesOnly ? Color.yellow : .white.opacity(0.8))
            }.buttonStyle(.plain).help("Только избранное").accessibilityLabel(model.favoritesOnly ? "Показать все приложения" : "Показать избранное")
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: 440)
        .frame(height: 45)
        .background(.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 15))
        .overlay(RoundedRectangle(cornerRadius: 15).strokeBorder(.white.opacity(0.16)))
    }

    func tool(_ icon: String, label: String, task: @escaping () -> Void) -> some View {
        Button(action: task) {
            Image(systemName: icon).font(.system(size: 15, weight: .medium))
                .frame(width: 37, height: 37).background(.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 11))
        }.buttonStyle(.plain).help(label).accessibilityLabel(label)
    }

    func tileCaption(_ name: String) -> some View {
        Text(verbatim: name)
            .font(.system(size: 12, weight: .medium))
            .lineLimit(2)
            .allowsTightening(true)
            .minimumScaleFactor(0.82)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .frame(height: 34, alignment: .top)
    }

    func tile(_ app: AppEntry) -> some View {
        let favorite = model.favoritePaths.contains(app.id)
        return Button(action: { model.open(app) }) {
            VStack(spacing: 6) {
                Image(nsImage: model.icon(app)).resizable().interpolation(.high)
                    .aspectRatio(contentMode: .fit).frame(width: 56, height: 56).accessibilityHidden(true)
                tileCaption(app.name)
            }
            .padding(.horizontal, 5).frame(maxWidth: .infinity).frame(height: 104)
            .background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 15))
            .overlay(RoundedRectangle(cornerRadius: 15).strokeBorder(.white.opacity(0.06)))
            .overlay(RoundedRectangle(cornerRadius: 15)
                .strokeBorder(.cyan.opacity(targetedApp == app.id ? 0.90 : 0), lineWidth: 2)
                .allowsHitTesting(false))
            .overlay(alignment: .topTrailing) {
                if favorite { Image(systemName: "star.fill").font(.system(size: 9)).foregroundStyle(.yellow).padding(9).accessibilityHidden(true) }
            }
            .contentShape(Rectangle())
        }.buttonStyle(.plain).foregroundStyle(.white).accessibilityLabel(app.name)
        .help(app.name)
        .draggable(model.dragToken(for: app)) {
            Image(nsImage: model.icon(app))
                .resizable().scaledToFit().frame(width: 62, height: 62)
        }
        .dropDestination(for: FolderDragToken.self) { tokens, _ in
            model.reorderDragged(tokens, relativeTo: .app(app), after: nil)
        } isTargeted: { inside in
            if inside && model.canReorder { targetedApp = app.id }
            else if targetedApp == app.id { targetedApp = nil }
        }
        .contextMenu {
            Button(favorite ? "Убрать из избранного" : "Добавить в избранное") { model.favorite(app) }
            Menu("Переместить в папку") {
                ForEach(model.folders.items) { folder in
                    Button(folder.name) { model.moveApp(app, to: folder.id) }
                        .disabled(model.folders.owner(of: app) == folder.id)
                }
                Button("Новая папка…") { askFolderName(containing: app) }
            }
            if model.folders.owner(of: app) != nil {
                Button("Убрать из папки") { model.moveApp(app, to: nil) }
            }
            Button("Показать в Finder") { NSWorkspace.shared.activateFileViewerSelecting([app.url]); model.hide?() }
        }
    }

    func folderTile(_ folder: AppFolder, width: CGFloat) -> some View {
        let icons = AppFolders.previewMembers(of: folder, in: model.apps)
        let isTargeted = targetedFolder == folder.id
        return Button(action: { model.activate(.folder(folder)) }) {
            VStack(spacing: 6) {
                ZStack(alignment: .topLeading) {
                    RoundedRectangle(cornerRadius: 15).fill(.white.opacity(0.14))
                    if icons.isEmpty {
                        Image(systemName: "folder").font(.system(size: 28, weight: .medium))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(0..<((icons.count + 1) / 2), id: \.self) { row in
                                HStack(spacing: 3) {
                                    ForEach(Array(icons[(row * 2)..<min(icons.count, row * 2 + 2)])) { app in
                                        Image(nsImage: model.icon(app)).resizable().scaledToFit()
                                            .frame(width: 18, height: 18)
                                    }
                                }
                            }
                        }.padding(7)
                    }
                }.frame(width: 56, height: 56, alignment: .topLeading).accessibilityHidden(true)
                tileCaption(folder.name)
            }
            .padding(.horizontal, 5).frame(maxWidth: .infinity).frame(height: 104)
            .background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 15))
            .overlay(RoundedRectangle(cornerRadius: 15).strokeBorder(.white.opacity(0.06)))
            .overlay(RoundedRectangle(cornerRadius: 15)
                .strokeBorder(Color.cyan.opacity(isTargeted ? 0.95 : 0), lineWidth: 2)
                .allowsHitTesting(false))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(.white).accessibilityLabel("Папка " + folder.name)
        .help(folder.name)
        .draggable(model.dragToken(for: folder)) {
            Image(systemName: "folder.fill").font(.system(size: 44)).foregroundStyle(.blue)
                .frame(width: 56, height: 56)
        }
        .dropDestination(for: FolderDragToken.self) { tokens, location in
            let onEdge = location.x <= width * 0.25 || location.x >= width * 0.75
            if onEdge || tokens.first?.folderID != nil {
                return model.reorderDragged(tokens, relativeTo: .folder(folder), after: location.x >= width / 2)
            }
            return model.putDraggedApp(tokens, into: folder.id)
        } isTargeted: { inside in
            if inside { targetedFolder = folder.id }
            else if targetedFolder == folder.id { targetedFolder = nil }
        }
        .contextMenu {
            Button("Переименовать…") { askFolderName(editing: folder) }
            Button("Удалить папку…") { confirmRemove(folder) }
        }
    }

    func chooseFolder(for app: AppEntry) {
        let destinations = model.folders.items.filter { $0.id != model.folders.owner(of: app) }
        guard !destinations.isEmpty else { askFolderName(containing: app); return }
        let alert = NSAlert()
        alert.messageText = "Переместить «" + app.name + "» в папку"
        let choices = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 250, height: 28), pullsDown: false)
        choices.addItems(withTitles: destinations.map(\.name))
        alert.accessoryView = choices
        alert.addButton(withTitle: "Переместить")
        alert.addButton(withTitle: "Отмена")
        if alert.runModal() == .alertFirstButtonReturn, destinations.indices.contains(choices.indexOfSelectedItem) {
            model.moveApp(app, to: destinations[choices.indexOfSelectedItem].id)
        }
    }

    func askFolderName(editing: AppFolder? = nil, containing app: AppEntry? = nil) {
        let alert = NSAlert()
        alert.messageText = editing == nil ? "Новая папка" : "Переименовать папку"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.placeholderString = "Название папки"
        field.stringValue = editing?.name ?? ""
        alert.accessoryView = field
        alert.addButton(withTitle: editing == nil ? "Создать" : "Сохранить")
        alert.addButton(withTitle: "Отмена")
        alert.window.initialFirstResponder = field
        if alert.runModal() == .alertFirstButtonReturn {
            if let editing { model.renameFolder(editing, to: field.stringValue) }
            else { model.createFolder(name: field.stringValue, containing: app) }
        }
    }

    func confirmRemove(_ folder: AppFolder) {
        let alert = NSAlert()
        alert.messageText = "Удалить папку «" + folder.name + "»?"
        alert.informativeText = "Приложения вернутся в общий список. Файлы не удаляются."
        alert.addButton(withTitle: "Отмена")
        alert.addButton(withTitle: "Удалить папку")
        if alert.runModal() == .alertSecondButtonReturn { model.removeFolder(folder) }
    }

    func footer(count: Int, page: Int, pageCount: Int, active: Bool) -> some View {
        ZStack {
            if pageCount > 1 {
                VStack(spacing: 5) {
                    if pageCount <= 12 {
                        HStack(spacing: 6) {
                            ForEach(0..<pageCount, id: \.self) { i in
                                Circle().fill(targetedPage == i && active ? Color.cyan : .white.opacity(i == page ? 0.95 : 0.30))
                                    .frame(width: 6, height: 6)
                                    .frame(width: 15, height: 15)
                                    .contentShape(Rectangle())
                                    .dropDestination(for: FolderDragToken.self) { items, _ in
                                        active && model.reorderDragged(items, ontoPage: i)
                                    } isTargeted: { inside in
                                        if inside && active && model.canReorder { targetedPage = i }
                                        else if targetedPage == i { targetedPage = nil }
                                    }
                            }
                        }.accessibilityHidden(true)
                    }
                    Text("\(page + 1) / \(pageCount) · свайп двумя пальцами")
                        .monospacedDigit()
                        .accessibilityLabel("Страница \(page + 1) из \(pageCount)")
                }
            }
            HStack {
                Text("\(count) в списке")
                Spacer()
                Text("↵   Esc")
            }
            .allowsHitTesting(false)
        }.font(.system(size: 12, weight: .medium)).foregroundStyle(.white.opacity(0.74))
    }
}

final class GridWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    func cover(_ target: NSScreen?, display: Bool = true) {
        let fallback = NSRect(x: 0, y: 0, width: 1000, height: 650)
        setFrame(target?.frame ?? fallback, display: display)
    }
}

// Opt-in launch flag. Uses only the launcher view's display-link callbacks.
@available(macOS 14.0, *)
@MainActor
private final class MotionReport: NSObject {
    private var link: CADisplayLink?
    private var intervals = [Double]()
    private var slow = 0
    private var previous: CFTimeInterval?
    private var current: String?
    private var begun: CFTimeInterval = 0
    private var counter = 0
    private var records = ["DockGrid motion report. Display-link callback gaps, not GPU frame capture."]
    private let reportWriter = DispatchQueue(label: "app.dockgrid.launcher.motion-report", qos: .utility)
    private let destination = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Downloads/DockGrid-motion.txt")

    func attach(to view: NSView) {
        guard link == nil else { return }
        let clock = view.displayLink(target: self, selector: #selector(tick(_:)))
        clock.add(to: .main, forMode: .common)
        clock.isPaused = true
        link = clock
    }

    func begin(_ name: String) {
        finish()
        guard counter < 12, let link else { return }
        counter += 1
        current = name
        let id = counter
        previous = nil
        intervals.removeAll(keepingCapacity: true)
        slow = 0
        begun = CACurrentMediaTime()
        link.isPaused = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.50) { [weak self] in
            if self?.counter == id { self?.finish() }
        }
    }

    @objc private func tick(_ clock: CADisplayLink) {
        let now = CACurrentMediaTime()
        guard current != nil else { return }
        let gap = now - (previous ?? begun)
        let expected = clock.targetTimestamp - clock.timestamp
        intervals.append(gap * 1000)
        if expected > 0, gap > expected * 1.65 { slow += 1 }
        previous = now
    }

    func finish() {
        guard let current else { return }
        link?.isPaused = true
        let ordered = intervals.sorted()
        let peak = Int((ordered.last ?? 0).rounded())
        let p95 = ordered.isEmpty ? 0 : Int(ordered[min(ordered.count - 1, Int(Double(ordered.count) * 0.95))].rounded())
        records.append("\(counter) \(current): callbacks=\(intervals.count), delayed=\(slow), p95=\(p95)ms, max=\(peak)ms")
        let report = records.joined(separator: "\n") + "\n"
        let url = destination
        reportWriter.async {
            do { try report.write(to: url, atomically: true, encoding: .utf8) }
            catch { NSLog("DockGrid could not write its motion report: %@", error.localizedDescription) }
        }
        self.current = nil
    }
}

@MainActor
final class LauncherDelegate: NSObject, NSApplicationDelegate {
    let model = GridModel()
    private var window: GridWindow?
    private var keyMonitor: Any?
    private var scrollMonitor: Any?
    private var swipe = PageSwipe()
    private var motionReport: NSObject?
    private var savedPresentation: NSApplication.PresentationOptions?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        let menu = NSMenu()
        let appItem = NSMenuItem()
        menu.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Скрыть AppDeck", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "Выйти из AppDeck", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        NSApp.mainMenu = menu
        model.hide = { [weak self] in self?.hideLauncher() }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.window?.isKeyWindow == true, !event.modifierFlags.contains(.command) else { return event }
            switch event.keyCode {
            case 53:
                if !self.model.query.isEmpty { self.model.query = "" }
                else if self.model.currentFolderID != nil { self.model.goBack() }
                else { self.model.hide?() }
            case 116: self.model.pageBy(-1)
            case 121: self.model.pageBy(1)
            default: return event
            }
            return nil
        }
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self, let window = self.window,
                  event.window === window, window.isKeyWindow, event.hasPreciseScrollingDeltas else { return event }
            let phase: PageSwipe.Phase
            if !event.momentumPhase.isEmpty { phase = .momentum }
            else if event.phase.contains(.cancelled) { phase = .cancel }
            else if event.phase.contains(.ended) { phase = .end }
            else if event.phase.contains(.began) { phase = .begin }
            else if event.phase.contains(.changed) { phase = .update }
            else if event.phase.isEmpty { phase = .unphased }
            else { return event }
            let direction = event.isDirectionInvertedFromDevice ? 1.0 : -1.0
            if let step = self.swipe.consume(x: event.scrollingDeltaX * direction,
                                             y: event.scrollingDeltaY, phase: phase, time: event.timestamp) {
                self.model.pageBy(step)
                return nil
            }
            return event
        }
        show()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        show()
        return false
    }

    func applicationDidBecomeActive(_ notification: Notification) { applyPresentationIfVisible() }

    func applicationWillResignActive(_ notification: Notification) { restorePresentation() }

    func applicationDidChangeScreenParameters(_ notification: Notification) {
        guard let window, window.isVisible else { return }
        window.cover(window.screen ?? NSScreen.main)
    }

    func applicationWillTerminate(_ notification: Notification) {
        restorePresentation()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor) }
    }

    private func applyPresentationIfVisible() {
        guard NSApp.isActive, window?.isVisible == true, savedPresentation == nil else { return }
        savedPresentation = NSApp.presentationOptions
        NSApp.presentationOptions = [.hideDock, .hideMenuBar]
    }

    private func restorePresentation() {
        guard let savedPresentation else { return }
        self.savedPresentation = nil
        NSApp.presentationOptions = savedPresentation
    }

    private func hideLauncher() {
        restorePresentation()
        window?.orderOut(nil)
        NSApp.hide(nil)
    }

    private func show() {
        if window == nil {
            let w = GridWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            w.isOpaque = true
            w.backgroundColor = .black
            w.collectionBehavior = [.moveToActiveSpace]
            w.title = "AppDeck"
            w.contentView = NSHostingView(rootView: GridScreen(model: model))
            window = w
        }
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        window?.cover(screen)
        swipe = PageSwipe()
        model.resetFolderView()
        model.query = ""
        model.currentError = nil
        model.refresh()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        if #available(macOS 14.0, *), CommandLine.arguments.contains("--motion-report"),
           motionReport == nil, let view = window?.contentView {
            let report = MotionReport()
            report.attach(to: view)
            motionReport = report
            model.onMotionStart = { [weak report] in report?.begin($0) }
        }
        applyPresentationIfVisible()
        DispatchQueue.main.async { self.model.focusRequest += 1 }
    }
}

@main
@MainActor
struct DockGridApp {
    static func main() {
        if CommandLine.arguments.contains("--self-check") {
            let entries = AppCatalog().scan()
            let app = NSApplication.shared
            app.setActivationPolicy(.prohibited)
            guard let screen = NSScreen.main else {
                fputs("Fullscreen smoke test requires a display\n", stderr); exit(1)
            }
            let window = GridWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: true)
            window.cover(screen, display: false)
            guard window.frame == screen.frame, !window.isVisible else {
                fputs("Unexpected launcher window frame or visibility\n", stderr); exit(1)
            }
            let slide = PageLayerView(root: AnyView(Color.clear), size: CGSize(width: 320, height: 100), offset: 328)
            guard slide.host.frame.origin.x == 328, slide.hitTest(CGPoint(x: 10, y: 10)) == nil else {
                fputs("Inactive page is not parked outside the viewport\n", stderr); exit(1)
            }
            slide.move(to: 0, animated: false)
            guard slide.host.frame.origin.x == 0, slide.host.layer?.animation(forKey: "appdeck.page.slide") == nil else {
                fputs("Reduced Motion must snap to the page without animation\n", stderr); exit(1)
            }
            slide.move(to: -328, animated: true)
            guard slide.host.frame.origin.x == -328 else {
                fputs("Layer animation must commit the final AppKit geometry\n", stderr); exit(1)
            }
            print("Native page position and Reduce Motion OK")
            print("Fullscreen window geometry OK: \(Int(screen.frame.width)) × \(Int(screen.frame.height)) points (window not shown)")
            var sampleFolders = AppFolders()
            if let first = entries.first, let folder = sampleFolders.create("Проверка") {
                sampleFolders.move(first, to: folder)
            }
            let model = GridModel(folders: sampleFolders)
            model.configure(rootCapacity: 40, folderCapacity: 24)
            let before = ProcessInfo.processInfo.systemUptime
            model.refresh()
            let deadline = Date().addingTimeInterval(6)
            while model.loading && Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            }
            let initialIcons = model.icons.count
            let readyMS = Int((ProcessInfo.processInfo.systemUptime - before) * 1000)
            guard !model.loading, model.apps == entries else {
                fputs("Cold launcher preparation did not publish the catalog\n", stderr); exit(1)
            }
            let prioritized = entries.prefix(80)
            while !prioritized.allSatisfy({ model.icons[$0.id] != nil }) && Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            }
            guard prioritized.allSatisfy({ model.icons[$0.id] != nil }) else {
                fputs("Priority icon warmup did not complete\n", stderr); exit(1)
            }
            print("Cold catalog ready: \(readyMS) ms, \(initialIcons) icons already cached")
            let view = NSHostingView(rootView: GridScreen(model: model))
            view.frame = NSRect(x: 0, y: 0, width: 1180, height: 700)
            view.layoutSubtreeIfNeeded()
            guard !entries.isEmpty else { fputs("No installed applications found\n", stderr); exit(1) }
            for capacity in [24, 30, 40] {
                let p = GridPaging(size: capacity, count: entries.count)
                let indices = (0..<p.pageCount).flatMap { Array(p.range($0)) }
                guard indices == Array(entries.indices),
                      Set(indices.map { entries[$0].id }).count == entries.count,
                      p.step(from: p.last, by: 1) == nil else {
                    fputs("Catalog pagination is not one-to-one\n", stderr); exit(1)
                }
            }
            if let folder = sampleFolders.items.first {
                let roots = model.entries
                guard roots.count == entries.count && roots.contains(where: { $0.id == "folder:" + folder.id.uuidString }) else {
                    fputs("Folder tile failed to replace grouped application\n", stderr); exit(1)
                }
                model.activate(.folder(folder))
                guard model.entries.count == 1 else { fputs("Folder navigation failed\n", stderr); exit(1) }
                if let first = entries.first {
                    let token = model.dragToken(for: first)
                    guard model.returnDraggedAppToRoot([token]), model.currentFolderID == nil,
                          model.folders.owner(of: first) == nil,
                          model.entries.contains(where: { $0.id == "app:" + first.id }) else {
                        fputs("Drag out of folder failed\n", stderr); exit(1)
                    }
                }
            }
            let fixtures = (0..<4).map { AppEntry(name: "Fixture \($0)", url: URL(fileURLWithPath: "/fixture/\($0).app"), bundleID: "fixture.\($0)") }
            var dragFolders = AppFolders()
            let dragFolderID = dragFolders.create("Folder test")!
            dragFolders.move(fixtures[0], to: dragFolderID)
            dragFolders.move(fixtures[1], to: dragFolderID)
            let dragModel = GridModel(folders: dragFolders)
            dragModel.apps = fixtures
            dragModel.favoritesOnly = false
            func checkDragPipeline() async throws {
                let type = UTType.dockGridAppTile
                func transfer(_ app: AppEntry) async throws -> FolderDragToken {
                    let token = dragModel.dragToken(for: app)
                    if #available(macOS 15.2, *) {
                        let data = try await token.exported(as: type)
                        return try await FolderDragToken(importing: data, contentType: type)
                    }
                    return token
                }
                let root = try await transfer(fixtures[3])
                guard dragModel.reorderDragged([root], relativeTo: .app(fixtures[2]), after: nil),
                      dragModel.entries.suffix(2).map(\.id) == [FolderTile.app(fixtures[3]).id, FolderTile.app(fixtures[2]).id] else {
                    throw CocoaError(.fileWriteUnknown)
                }
                dragModel.activate(.folder(dragFolders.folder(dragFolderID)!))
                let inner = try await transfer(fixtures[1])
                guard dragModel.reorderDragged([inner], relativeTo: .app(fixtures[0]), after: nil),
                      dragModel.entries.map(\.id) == [FolderTile.app(fixtures[1]).id, FolderTile.app(fixtures[0]).id] else {
                    throw CocoaError(.fileWriteUnknown)
                }
            }
            var succeeded: Bool?
            Task { @MainActor in
                do { try await checkDragPipeline(); succeeded = true }
                catch { fputs("Drag transfer smoke error: \(error)\n", stderr); succeeded = false }
            }
            let dragDeadline = Date().addingTimeInterval(5)
            while succeeded == nil && Date() < dragDeadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            }
            guard succeeded == true else { fputs("Drag transfer and reorder test failed\n", stderr); exit(1) }
            print("Native CoreTransferable round trip and root/folder reorder OK")
            dragModel.goBack()
            dragModel.configure(rootCapacity: 2, folderCapacity: 2)
            dragModel.setPage(1)
            var hideCount = 0
            dragModel.hide = { hideCount += 1 }
            dragModel.activate(.folder(dragFolders.folder(dragFolderID)!))
            dragModel.closeHeader(folderMode: true)
            guard dragModel.currentFolderID == nil, dragModel.page == 1, hideCount == 0 else {
                fputs("Folder close must restore its parent page without hiding the launcher\n", stderr); exit(1)
            }
            dragModel.closeHeader(folderMode: false)
            guard hideCount == 1 else {
                fputs("Root close must still hide the launcher\n", stderr); exit(1)
            }
            print("Folder close restores parent page; root close still hides window")
            print("Catalog + SwiftUI layout + unique page coverage + folder navigation and drag-out OK; installed apps: \(entries.count)")
            return
        }
        let app = NSApplication.shared
        let delegate = LauncherDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
