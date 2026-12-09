import SwiftUI
import AppKit
import Observation

// MARK: - Entry

/// One line of the System Data breakdown. Cleanable entries carry the items the remover will act on.
struct SystemDataEntry: Identifiable, Sendable {
    enum Kind: Sendable { case safe, review, info }

    let id = UUID()
    var title: String
    var detail: String
    var symbol: String
    var kind: Kind
    /// nil when macOS does not let us measure it.
    var size: Int64?
    var items: [CleanerItem] = []
    /// When set, only files untouched for this long are removed (temp folders).
    var minAge: TimeInterval? = nil
    var reveal: URL? = nil
    var openAppID: String? = nil
    var blockedReason: String? = nil

    var needsAdmin: Bool { items.contains(where: \.needsAdmin) }
    var isSelectable: Bool { kind != .info && blockedReason == nil && !items.isEmpty }
}

// MARK: - Scanner

/// Builds the System Data breakdown. Read-only: nothing here changes the disk.
enum SystemDataScanner {
    private static var fm: FileManager { .default }
    private static var home: URL { AppPaths.home }
    private static let day: TimeInterval = 86_400

    static func scan(ctx: CleanerScanContext, runningNames: Set<String>) async -> [SystemDataEntry] {
        let all = await withTaskGroup(of: [SystemDataEntry].self) { group -> [SystemDataEntry] in
            group.addTask { await existingCategories(ctx) }
            group.addTask { await appCaches(runningNames) }
            group.addTask { await tempFolders(ctx) }
            group.addTask { await iosBackups() }
            group.addTask { await softwareUpdates() }
            group.addTask { await xcode(ctx) }
            group.addTask { await systemFiles(ctx) }
            group.addTask { await managedByMac() }
            group.addTask { await largeAppData() }
            var out: [SystemDataEntry] = []
            for await part in group { out += part }
            return out
        }
        return all.sorted { ($0.size ?? -1) > ($1.size ?? -1) }
    }

    // MARK: Helpers

    private static func kids(_ url: URL) -> [URL] {
        (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: [])) ?? []
    }

    private static func isDir(_ url: URL) -> Bool {
        var d: ObjCBool = false
        return fm.fileExists(atPath: url.path, isDirectory: &d) && d.boolValue
    }

    private static func isSymlink(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true
    }

    private static func sizes(_ urls: [URL]) async -> [URL: Int64] {
        await withTaskGroup(of: (URL, Int64).self) { group in
            var it = urls.makeIterator()
            var out: [URL: Int64] = [:]
            for _ in 0..<6 { if let u = it.next() { group.addTask { (u, AppPaths.allocatedSize(of: u)) } } }
            while let r = await group.next() {
                out[r.0] = r.1
                if let u = it.next() { group.addTask { (u, AppPaths.allocatedSize(of: u)) } }
            }
            return out
        }
    }

    private static func total(_ urls: [URL]) async -> Int64 { await sizes(urls).values.reduce(0, +) }

    /// Merges several scanner items into one item that the remover handles in a single pass.
    private static func merged(_ items: [CleanerItem], _ cat: CleanerCategoryID, name: String) -> CleanerItem? {
        guard let first = items.first else { return nil }
        return CleanerItem(category: cat, name: name, detail: nil, urls: items.flatMap(\.urls),
                           size: items.reduce(0) { $0 + $1.size }, action: first.action)
    }

    private static func entry(_ title: String, _ detail: String, _ symbol: String, _ kind: SystemDataEntry.Kind,
                              items: [CleanerItem], size: Int64? = nil) -> SystemDataEntry {
        SystemDataEntry(title: title, detail: detail, symbol: symbol, kind: kind,
                        size: size ?? items.reduce(0) { $0 + $1.size }, items: items)
    }

    private static func info(_ title: String, _ detail: String, _ symbol: String, size: Int64?, minSize: Int64 = 50 << 20,
                             reveal: URL? = nil, openAppID: String? = nil) -> SystemDataEntry? {
        if let size, size < minSize { return nil }
        var e = SystemDataEntry(title: title, detail: detail, symbol: symbol, kind: .info, size: size)
        e.reveal = reveal
        e.openAppID = openAppID
        return e
    }

    /// `/private/var/folders/xx/hash/` for this user, if it exists and is ours.
    private static func userTempRoots() -> (cache: URL, temp: URL)? {
        func dir(_ name: Int32) -> URL? {
            var buf = [CChar](repeating: 0, count: 1024)
            guard confstr(name, &buf, buf.count) > 0 else { return nil }
            var path = String(cString: buf)
            while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
            if path.hasPrefix("/var/") { path = "/private" + path }
            var st = stat()
            guard lstat(path, &st) == 0, st.st_uid == getuid() else { return nil }
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        guard let c = dir(Int32(_CS_DARWIN_USER_CACHE_DIR)), let t = dir(Int32(_CS_DARWIN_USER_TEMP_DIR)) else { return nil }
        return (c, t)
    }

    // MARK: Existing Cleaner categories

    private static func existingCategories(_ ctx: CleanerScanContext) async -> [SystemDataEntry] {
        var out: [SystemDataEntry] = []

        let caches = await CleanerScanner.scan(.userCaches, ctx: ctx)
        if let m = merged(caches, .userCaches, name: "App caches") {
            out.append(entry("App caches", "Files apps keep to load faster, in ~/Library/Caches. Apps that are open are skipped.",
                             "internaldrive", .safe, items: [m]))
        }

        let logs = await CleanerScanner.scan(.logs, ctx: ctx) + CleanerScanner.scan(.crashReports, ctx: ctx)
        if let m = merged(logs, .logs, name: "Logs and crash reports") {
            out.append(entry("Logs and crash reports", "App logs older than a week and crash reports.", "doc.text", .safe, items: [m]))
        }

        let derived = await CleanerScanner.scan(.devDerivedData, ctx: ctx)
        if let m = merged(derived, .devDerivedData, name: "Xcode build data") {
            out.append(entry("Xcode build data", "Build products and indexes. Xcode rebuilds them on the next build.",
                             "hammer", .safe, items: [m]))
        }

        for item in await CleanerScanner.scan(.devCaches, ctx: ctx) {
            let path = item.urls.first.map(CleanerFormat.abbreviatedPath) ?? ""
            out.append(entry(item.name, "\(path). Downloaded again when needed.", "shippingbox", .safe, items: [item]))
        }

        let trash = await CleanerScanner.scan(.trash, ctx: ctx)
        if let m = merged(trash, .trash, name: "Trash") {
            out.append(entry("Trash", "Files you already deleted. Emptying the Trash is permanent.", "trash", .review, items: [m]))
        }

        let snaps = await CleanerScanner.scan(.snapshots, ctx: ctx)
        if !snaps.isEmpty {
            let n = snaps.count
            out.append(entry("Time Machine local snapshots",
                             "\(n) snapshot\(n == 1 ? "" : "s") kept on this Mac. macOS removes them itself when space runs low. Needs your password.",
                             "clock.arrow.circlepath", .review, items: snaps, size: nil))
        }
        return out
    }

    // MARK: Electron and Chromium app caches

    private static let cacheDirs = ["Cache", "Code Cache", "GPUCache", "DawnCache", "GrShaderCache", "ShaderCache",
                                    "CachedData", "Service Worker/CacheStorage", "Service Worker/ScriptCache"]
    /// A folder is only treated as a Chromium profile when one of these sits next to the cache folders.
    private static let chromiumMarkers = ["GPUCache", "Code Cache", "Local Storage", "Session Storage", "DawnCache", "Network"]
    /// Browsers already handled by Smart Scan.
    private static let coveredBrowsers: Set<String> = ["Google", "Microsoft Edge", "BraveSoftware", "Arc", "Vivaldi",
                                                       "Firefox", "com.operasoftware.Opera"]

    private static func isRunning(_ app: String, _ names: Set<String>) -> Bool {
        let a = app.lowercased()
        return names.contains { $0 == a || a.hasPrefix($0 + " ") || $0.hasPrefix(a + " ") }
    }

    private static func appCaches(_ running: Set<String>) async -> [SystemDataEntry] {
        let base = home.appendingPathComponent("Library/Application Support")
        var out: [SystemDataEntry] = []
        for app in kids(base) {
            let name = app.lastPathComponent
            guard !name.hasPrefix("."), !coveredBrowsers.contains(name), isDir(app), !isSymlink(app) else { continue }
            var roots = [app]
            for c in kids(app) where isDir(c) {
                let n = c.lastPathComponent
                if n == "User Data" {
                    roots.append(c)
                    roots += kids(c).filter { $0.lastPathComponent == "Default" || $0.lastPathComponent.hasPrefix("Profile ") }
                } else if n == "Default" || n.hasPrefix("Profile ") {
                    roots.append(c)
                } else if n == "Partitions" {
                    roots += kids(c).filter { isDir($0) }
                }
            }
            var urls: [URL] = []
            for r in roots where chromiumMarkers.contains(where: { isDir(r.appendingPathComponent($0)) }) {
                urls += cacheDirs.map { r.appendingPathComponent($0) }.filter { isDir($0) && !isSymlink($0) }
            }
            guard !urls.isEmpty else { continue }
            let size = await total(urls)
            guard size >= 5 << 20 else { continue }
            let item = CleanerItem(category: .browserCaches, name: "\(name) cache", detail: nil, urls: urls, size: size, action: .delete)
            var e = entry("\(name) cache", "Web content cached by \(name). It is rebuilt when the app opens. Your data is not touched.",
                          "app.dashed", .safe, items: [item])
            if isRunning(name, running) { e.blockedReason = "Quit \(name) first" }
            out.append(e)
        }
        return out
    }

    // MARK: Temp and QuickLook (/private/var/folders)

    private static func tempFolders(_ ctx: CleanerScanContext) async -> [SystemDataEntry] {
        guard let roots = userTempRoots() else { return [] }
        func usable(_ dir: URL) -> [URL] {
            kids(dir).filter { u in
                let n = u.lastPathComponent
                guard !n.hasPrefix("."), !n.hasPrefix("com.apple."), !ctx.runningBundleIDs.contains(n), !isSymlink(u) else { return false }
                return true
            }
        }
        var out: [SystemDataEntry] = []
        let pairs: [(String, String, String, URL)] = [
            ("App temp caches", "Cache folders apps keep in the system temp area. Files changed in the last day are kept.",
             "internaldrive", roots.cache),
            ("Temporary files", "Scratch files left by apps and tools. Files changed in the last day are kept.",
             "clock", roots.temp),
        ]
        for (title, detail, symbol, dir) in pairs {
            let urls = usable(dir)
            guard !urls.isEmpty else { continue }
            let size = await total(urls)
            guard size > 0 else { continue }
            let item = CleanerItem(category: .userCaches, name: title, detail: nil, urls: urls, size: size, action: .delete)
            var e = entry(title, detail, symbol, .safe, items: [item])
            e.minAge = day
            out.append(e)
        }
        // Thumbnails: the official reset command lets macOS rebuild them.
        let thumbs = roots.cache.appendingPathComponent("com.apple.QuickLook.thumbnailcache")
        if let ql = CleanerTool.find("qlmanage"), isDir(thumbs) {
            let size = AppPaths.allocatedSize(of: thumbs)
            if size > 0 {
                let cmd = CleanerCommand(executable: ql, args: ["-r", "cache"], admin: false, label: "qlmanage -r cache")
                let item = CleanerItem(category: .userCaches, name: "QuickLook thumbnails", detail: nil, urls: [thumbs],
                                       size: size, action: .command(cmd))
                out.append(entry("QuickLook thumbnails", "Preview images Finder made for your files. macOS makes them again as you browse.",
                                 "photo", .safe, items: [item]))
            }
        }
        return out
    }

    // MARK: iOS backups

    private static func iosBackups() async -> [SystemDataEntry] {
        let base = home.appendingPathComponent("Library/Application Support/MobileSync/Backup")
        guard isDir(base) else { return [] }
        guard (try? fm.contentsOfDirectory(atPath: base.path)) != nil else {
            return [info("iPhone and iPad backups", "Grant Full Disk Access to see device backups and their sizes.",
                         "iphone", size: nil, reveal: base)].compactMap { $0 }
        }
        var out: [SystemDataEntry] = []
        for dir in kids(base) where isDir(dir) && !dir.lastPathComponent.hasPrefix(".") {
            let size = AppPaths.allocatedSize(of: dir)
            guard size > 0 else { continue }
            var name = "Unknown device", product = "", date: Date?
            if let data = try? Data(contentsOf: dir.appendingPathComponent("Info.plist")),
               let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
                name = plist["Device Name"] as? String ?? name
                product = [plist["Product Name"] as? String, plist["Product Version"] as? String].compactMap { $0 }.joined(separator: " ")
                date = plist["Last Backup Date"] as? Date
            }
            var bits: [String] = []
            if !product.isEmpty { bits.append(product) }
            if let date { bits.append("last backed up " + date.formatted(date: .abbreviated, time: .omitted)) }
            let item = CleanerItem(category: .devReview, name: "Backup of \(name)", detail: nil, urls: [dir], size: size, action: .trash)
            var e = entry("Backup of \(name)",
                          (bits.isEmpty ? "" : bits.joined(separator: ", ") + ". ") + "Moved to the Trash. If it is your only backup, keep it.",
                          "iphone", .review, items: [item])
            e.reveal = dir
            out.append(e)
        }
        return out
    }

    // MARK: Old iOS software updates

    private static func softwareUpdates() async -> [SystemDataEntry] {
        var files: [URL] = []
        for rel in ["Library/iPhone Software Updates", "Library/iTunes/iPhone Software Updates", "Downloads"] {
            files += kids(home.appendingPathComponent(rel)).filter { $0.pathExtension.lowercased() == "ipsw" }
        }
        guard !files.isEmpty else { return [] }
        let size = await total(files)
        guard size > 0 else { return [] }
        let item = CleanerItem(category: .installers, name: "iOS software updates", detail: nil, urls: files, size: size, action: .trash)
        return [entry("iOS software updates (.ipsw)",
                      "\(files.count) downloaded firmware file\(files.count == 1 ? "" : "s"). Moved to the Trash. You can download them again.",
                      "arrow.down.circle", .review, items: [item])]
    }

    // MARK: Xcode and simulators

    private static func xcode(_ ctx: CleanerScanContext) async -> [SystemDataEntry] {
        var out: [SystemDataEntry] = []
        let review = await CleanerScanner.scan(.devReview, ctx: ctx)
        var groups: [String: [CleanerItem]] = [:]
        for item in review {
            if item.name.hasPrefix("Docker") {
                out.append(entry("Unused Docker data", "Removes stopped containers and dangling images. Docker must be running.",
                                 "shippingbox", .review, items: [item], size: nil))
            } else if item.name.hasPrefix("Unavailable simulators") {
                out.append(entry("Unavailable simulators", (item.detail ?? "Simulators for runtimes that are gone.") + ". Safe to remove.",
                                 "iphone.gen3", .review, items: [item], size: nil))
            } else {
                groups[item.name.components(separatedBy: " · ").first ?? item.name, default: []].append(item)
            }
        }
        for (key, items) in groups {
            let isArchive = key == "Archives"
            guard let m = merged(items, .devReview, name: isArchive ? "Xcode archives" : "\(key) files") else { continue }
            out.append(entry(isArchive ? "Xcode archives" : "\(key) files",
                             isArchive ? "Apps you archived for release. Keep the ones you may need to submit or debug. Moved to the Trash."
                                       : "Files Xcode copied from your devices. They come back when a device connects. Moved to the Trash.",
                             isArchive ? "archivebox" : "hammer", .review, items: [m]))
        }
        let devices = home.appendingPathComponent("Library/Developer/CoreSimulator/Devices")
        if isDir(devices), let e = info("Simulator devices", "Apps and data inside your iOS simulators. Remove ones you do not use from Xcode > Window > Devices and Simulators.",
                                        "iphone.gen3", size: AppPaths.allocatedSize(of: devices), reveal: devices) {
            out.append(e)
        }
        return out
    }

    // MARK: Admin-only system locations

    private static func systemFiles(_ ctx: CleanerScanContext) async -> [SystemDataEntry] {
        var out: [SystemDataEntry] = []
        let sys = await CleanerScanner.scan(.systemCaches, ctx: ctx)
        if let m = merged(sys, .systemCaches, name: "System caches") {
            out.append(entry("System caches", "Caches in /Library/Caches shared by all users. Needs your password.", "gearshape.2", .review, items: [m]))
        }
        let logs = await CleanerScanner.scan(.systemLogs, ctx: ctx)
        if let m = merged(logs, .systemLogs, name: "System logs") {
            out.append(entry("System logs", "Logs in /Library/Logs and /var/log older than a week. Needs your password.",
                             "doc.text.magnifyingglass", .review, items: [m]))
        }
        let updates = kids(URL(fileURLWithPath: "/Library/Updates")).filter {
            !$0.lastPathComponent.hasPrefix(".") && fm.isReadableFile(atPath: $0.path)
        }
        if !updates.isEmpty {
            let size = await total(updates)
            if size > 0 {
                let item = CleanerItem(category: .systemCaches, name: "Software update leftovers", detail: nil, urls: updates,
                                       size: size, action: .adminDelete)
                out.append(entry("Software update leftovers", "Downloads from past macOS updates in /Library/Updates. Needs your password.",
                                 "arrow.triangle.2.circlepath", .review, items: [item]))
            }
        }
        return out
    }

    // MARK: Managed by macOS (information only)

    private static func managedByMac() async -> [SystemDataEntry] {
        var out: [SystemDataEntry?] = []
        let vm = URL(fileURLWithPath: "/private/var/vm")
        out.append(info("Sleep image", "A copy of memory so your Mac can recover from deep sleep. macOS manages it and resizes it after a restart.",
                        "moon.zzz", size: AppPaths.allocatedSize(of: vm.appendingPathComponent("sleepimage")), minSize: 1 << 20))
        let swap = kids(vm).filter { $0.lastPathComponent.hasPrefix("swapfile") }
        out.append(info("Swap files", "Overflow for memory when RAM is full. macOS grows and shrinks it, and it usually shrinks after a restart.",
                        "memorychip", size: swap.reduce(0) { $0 + AppPaths.allocatedSize(of: $1) }, minSize: 1 << 20))
        let diag = URL(fileURLWithPath: "/private/var/db/diagnostics"), uuid = URL(fileURLWithPath: "/private/var/db/uuidtext")
        out.append(info("System log database", "Logs and symbols macOS keeps for troubleshooting. It trims itself over time.",
                        "doc.text.magnifyingglass", size: await total([diag, uuid]), reveal: diag))
        let assets = URL(fileURLWithPath: "/System/Library/AssetsV2")
        out.append(info("Language, voice and Apple Intelligence assets", "Speech, dictation, language and on-device model downloads. Manage them in System Settings. Never delete them by hand.",
                        "brain", size: AppPaths.allocatedSize(of: assets), reveal: assets))
        let docker = home.appendingPathComponent("Library/Containers/com.docker.docker/Data/vms")
        out.append(info("Docker disk image", "Docker's virtual disk. It does not shrink by itself. Open Docker and lower the disk size or clean up images in its settings.",
                        "shippingbox", size: AppPaths.allocatedSize(of: docker), reveal: docker, openAppID: "com.docker.docker"))
        for rel in ["Virtual Machines.localized", "Parallels", "Virtual Machines"] {
            let dir = home.appendingPathComponent(rel)
            if isDir(dir) {
                out.append(info("Virtual machines (\(rel.replacingOccurrences(of: ".localized", with: "")))",
                                "Disk images for your virtual machines. Deleting one removes everything inside it.",
                                "desktopcomputer", size: AppPaths.allocatedSize(of: dir), reveal: dir))
            }
        }
        for (title, rel) in [("Mail", "Library/Mail"), ("Messages", "Library/Messages")] {
            let dir = home.appendingPathComponent(rel)
            guard isDir(dir), (try? fm.contentsOfDirectory(atPath: dir.path)) != nil else { continue }
            out.append(info("\(title) data", "Your \(title) messages and attachments. Manage them inside the \(title) app.",
                            title == "Mail" ? "envelope" : "message", size: AppPaths.allocatedSize(of: dir), minSize: 100 << 20, reveal: dir))
        }
        // Spotlight's index sits in a protected folder, so its size is not readable.
        out.append(info("Spotlight index", "The search index macOS keeps for Finder and Spotlight. It rebuilds itself when needed, and macOS hides its size.",
                        "magnifyingglass", size: nil))
        return out.compactMap { $0 }
    }

    /// Big app folders that are not caches. Shown so they are not a mystery, never offered for removal.
    private static func largeAppData() async -> [SystemDataEntry] {
        let base = home.appendingPathComponent("Library/Application Support")
        let apps = kids(base).filter { isDir($0) && !isSymlink($0) && !$0.lastPathComponent.hasPrefix(".") }
        let sz = await sizes(apps)
        var out: [SystemDataEntry] = []
        for app in apps {
            let size = sz[app] ?? 0
            guard size >= 1 << 30 else { continue }
            let hasVM = isDir(app.appendingPathComponent("vm_bundles"))
            let extra = hasVM ? " Includes a virtual machine disk image." : " May include caches listed above."
            if let e = info("\(app.lastPathComponent) app data",
                            "Settings, history and downloads kept by \(app.lastPathComponent). Not a cache, so MacMaster will not remove it." + extra,
                            "folder", size: size, reveal: app) {
                out.append(e)
            }
        }
        return out
    }
}

// MARK: - Model

@Observable
@MainActor
final class SystemDataModel {
    static let shared = SystemDataModel()

    enum Phase { case idle, scanning, cleaning }

    private(set) var phase: Phase = .idle
    private(set) var entries: [SystemDataEntry] = []
    var selected: Set<UUID> = []
    private(set) var status = ""
    private(set) var resultMessage: String?
    private(set) var failures: [CleanerFailure] = []
    private(set) var lastScan: Date?

    @ObservationIgnored private var scanTask: Task<Void, Never>?

    private init() {}

    // MARK: Derived

    private func bytes(_ kind: SystemDataEntry.Kind) -> Int64 {
        entries.filter { $0.kind == kind }.reduce(0) { $0 + ($1.size ?? 0) }
    }

    var safeBytes: Int64 { bytes(.safe) }
    var reviewBytes: Int64 { bytes(.review) }
    var infoBytes: Int64 { bytes(.info) }

    var selectedEntries: [SystemDataEntry] { entries.filter { selected.contains($0.id) && $0.isSelectable } }
    var selectedBytes: Int64 { selectedEntries.reduce(0) { $0 + ($1.size ?? 0) } }
    var selectionNeedsAdmin: Bool { selectedEntries.contains(where: \.needsAdmin) }
    var selectionIsPermanent: Bool { selectedEntries.contains { $0.items.contains(where: \.isPermanent) } }

    func selectSafe() {
        selected = Set(entries.filter { $0.kind == .safe && $0.isSelectable }.map(\.id))
    }

    // MARK: Scan

    func appear() {
        if entries.isEmpty && phase == .idle { scan() }
    }

    func scan(keepResult: Bool = false) {
        guard phase == .idle else { return }
        phase = .scanning
        status = "Measuring your Mac…"
        if !keepResult { resultMessage = nil; failures = [] }
        let ctx = CleanerScanContext(runningBundleIDs: CleanerEngine.runningBundleIDs())
        let names = Set(NSWorkspace.shared.runningApplications.compactMap { $0.localizedName?.lowercased() })
        scanTask = Task {
            let found = await SystemDataScanner.scan(ctx: ctx, runningNames: names)
            if Task.isCancelled { phase = .idle; return }
            withAnimation(.smooth) {
                entries = found
                lastScan = Date()
                phase = .idle
            }
            // Safe rows start selected, like Smart Scan. Review rows never do.
            selectSafe()
        }
    }

    // MARK: Clean

    func clean() {
        let chosen = selectedEntries
        guard !chosen.isEmpty, phase == .idle else { return }
        phase = .cleaning
        status = "Preparing…"
        resultMessage = nil
        failures = []
        Task {
            var all = CleanerOutcome()
            // Temp folders keep recent files; everything else is removed whole. Separate passes, one admin prompt at most.
            let groups = Dictionary(grouping: chosen, by: { $0.minAge ?? 0 })
            for (age, list) in groups.sorted(by: { $0.key < $1.key }) {
                let o = await CleanerRemover.run(items: list.flatMap(\.items), minAge: age > 0 ? age : nil, allowAdmin: true) { _, s in
                    Task { @MainActor in SystemDataModel.shared.status = s }
                }
                all.freed += o.freed
                all.removedCount += o.removedCount
                all.failures += o.failures
                for (k, v) in o.perCategory { all.perCategory[k, default: 0] += v }
            }
            CleanerScheduler.shared.record(CleanerHistoryEntry(
                date: Date(), freed: all.freed, itemCount: all.removedCount, failureCount: all.failures.count,
                automatic: false, categories: ["System Data"]))
            failures = all.failures
            resultMessage = all.freed > 0 ? "Freed \(Fmt.bytes(all.freed))." : (all.failures.isEmpty ? "Nothing needed removing." : nil)
            phase = .idle
            CleanerStorage.shared.refresh(force: true)
            scan(keepResult: true)
        }
    }
}
