import Foundation

struct AppEntry: Identifiable, Equatable {
    let name: String
    let url: URL
    let bundleID: String?
    var id: String { url.path }
}

struct AppCatalog {
    private let fm = FileManager.default

    static func standardRoots(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        [home.appendingPathComponent("Applications"),
         URL(fileURLWithPath: "/Applications"),
         URL(fileURLWithPath: "/System/Applications"),
         URL(fileURLWithPath: "/System/Library/CoreServices/Applications")]
    }

    func scan(roots: [URL] = Self.standardRoots(), excluding exclude: URL? = Bundle.main.bundleURL) -> [AppEntry] {
        var found = [AppEntry]()
        var seen = Set<String>()
        var seenPaths = Set<String>()
        let excludedPath = exclude?.resolvingSymlinksInPath().path

        func visit(_ folder: URL, depth: Int) {
            guard let items = try? fm.contentsOfDirectory(at: folder,
                includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]) else { return }
            for item in items.sorted(by: { $0.path < $1.path }) {
                let v = try? item.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey])
                if item.pathExtension.lowercased() == "app" {
                    let actual = item.resolvingSymlinksInPath()
                    guard actual.path != excludedPath, let bundle = Bundle(url: actual),
                        bundle.object(forInfoDictionaryKey: "CFBundlePackageType") as? String == "APPL",
                        bundle.executableURL != nil else { continue }
                    let key = bundle.bundleIdentifier.map { "id:" + $0 } ?? "path:" + actual.path
                    guard !seenPaths.contains(actual.path), !seen.contains(key) else { continue }
                    seenPaths.insert(actual.path)
                    seen.insert(key)
                    let display = fm.displayName(atPath: actual.path)
                    let name = display.lowercased().hasSuffix(".app") ? String(display.dropLast(4)) : display
                    found.append(AppEntry(name: name, url: actual, bundleID: bundle.bundleIdentifier))
                } else if depth > 0, v?.isDirectory == true, v?.isPackage != true, v?.isSymbolicLink != true {
                    visit(item, depth: depth - 1)
                }
            }
        }
        for root in roots { visit(root, depth: 2) }
        return found.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    static func match(_ apps: [AppEntry], query: String, favorites: Set<String>? = nil) -> [AppEntry] {
        let parts = query.split(whereSeparator: { $0.isWhitespace })
        return apps.filter { a in
            if let favorites, !favorites.contains(a.id) { return false }
            let text = a.name + " " + (a.bundleID ?? "")
            return parts.allSatisfy { text.range(of: String($0), options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) != nil }
        }
    }
}

struct GridPaging {
    let size: Int
    let count: Int
    var pageCount: Int { count > 0 ? (count - 1) / max(1, size) + 1 : 0 }
    var last: Int { max(0, pageCount - 1) }
    func clamped(_ requested: Int) -> Int { min(last, max(0, requested)) }
    func page(for index: Int) -> Int { clamped(index / max(1, size)) }
    func step(from page: Int, by delta: Int) -> Int? {
        let current = clamped(page)
        let next = clamped(current + delta)
        return current == next ? nil : next
    }
    func residentPages(around current: Int, limit: Int = 3) -> Range<Int> {
        let width = min(pageCount, max(1, limit))
        guard width > 0 else { return 0..<0 }
        let start = min(pageCount - width, max(0, clamped(current) - width / 2))
        return start..<(start + width)
    }
    func dropAnchor(for page: Int, moving source: Int) -> (index: Int, after: Bool)? {
        guard let last = range(page).last, source >= 0, source < count, source != last else { return nil }
        // Removing a source that follows the target does not shift the target left.
        // In that case put it before the last slot, not on the next page.
        return (last, source < last)
    }
    func range(_ page: Int) -> Range<Int> {
        guard (0..<pageCount).contains(page) else { return 0..<0 }
        let start = page * max(1, size)
        return start..<min(count, start + max(1, size))
    }
}

struct PageSwipe {
    enum Phase { case begin, update, end, cancel, unphased, momentum }
    private var x = 0.0
    private var y = 0.0
    private var committed = false
    private var lastUnphased: Double?

    private mutating func reset() { x = 0; y = 0; committed = false }

    mutating func consume(x dx: Double, y dy: Double, phase: Phase, time: Double) -> Int? {
        switch phase {
        case .momentum:
            return nil
        case .cancel, .end:
            reset()
            lastUnphased = nil
            return nil
        case .begin:
            reset()
            lastUnphased = nil
        case .unphased:
            if lastUnphased.map({ time - $0 > 0.20 }) ?? true { reset() }
            lastUnphased = time
        case .update:
            lastUnphased = nil
        }
        guard !committed else { return nil }
        x += dx
        y += dy
        if abs(y) >= 32 && abs(y) > abs(x) * 1.3 { committed = true; return nil }
        guard abs(x) >= 34, abs(x) > abs(y) * 1.3 else { return nil }
        committed = true
        return x < 0 ? 1 : -1
    }
}
