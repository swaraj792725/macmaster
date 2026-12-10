import SwiftUI
import AppKit
import Observation

/// Review list for two things that quietly fill a disk: old downloads and old screenshots / screen recordings.
/// Nothing is selected by default and nothing is deleted: chosen items go to the Trash after a confirmation.
struct ToolsTidyItem: Identifiable, Hashable, Sendable {
    enum Group: String, Sendable { case downloads, screens }
    let url: URL
    let size: Int64
    let modified: Date
    let group: Group
    var id: URL { url }
    var name: String { url.lastPathComponent }
}

enum ToolsTidyScanner {
    static let downloadsAgeDays = 30
    static let screenAgeDays = 7

    private static let screenPrefixes = ["Screenshot", "Screen Shot", "Screen Recording", "CleanShot", "Simulator Screenshot"]
    private static let screenExts: Set<String> = ["png", "jpg", "jpeg", "heic", "mov", "mp4", "gif"]

    /// Blocking; run off the main thread.
    static func scan() -> [ToolsTidyItem] {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .addedToDirectoryDateKey, .isSymbolicLinkKey]
        var out: [ToolsTidyItem] = []

        func entries(_ dir: URL) -> [(URL, Date)] {
            guard let urls = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else { return [] }
            return urls.compactMap { u in
                guard let v = try? u.resourceValues(forKeys: Set(keys)), v.isSymbolicLink != true else { return nil }
                // The newer of "added" and "modified": a file moved here today is not old.
                let d = [v.contentModificationDate, v.addedToDirectoryDate].compactMap { $0 }.max() ?? .distantFuture
                return (u, d)
            }
        }

        let downloads = AppPaths.home.appendingPathComponent("Downloads")
        let dCut = Date().addingTimeInterval(-Double(downloadsAgeDays) * 86_400)
        for (u, d) in entries(downloads) where d < dCut {
            out.append(ToolsTidyItem(url: u, size: AppPaths.allocatedSize(of: u), modified: d, group: .downloads))
        }

        let desktop = AppPaths.home.appendingPathComponent("Desktop")
        let sCut = Date().addingTimeInterval(-Double(screenAgeDays) * 86_400)
        for (u, d) in entries(desktop) where d < sCut {
            let name = u.lastPathComponent
            guard screenPrefixes.contains(where: { name.hasPrefix($0) }), screenExts.contains(u.pathExtension.lowercased()) else { continue }
            out.append(ToolsTidyItem(url: u, size: AppPaths.allocatedSize(of: u), modified: d, group: .screens))
        }
        return out.sorted { $0.size > $1.size }
    }
}

@Observable
@MainActor
final class ToolsTidyModel {
    private(set) var items: [ToolsTidyItem] = []
    private(set) var isScanning = false
    private(set) var hasScanned = false
    var selection: Set<URL> = []

    func items(_ g: ToolsTidyItem.Group) -> [ToolsTidyItem] { items.filter { $0.group == g } }
    var selectedItems: [ToolsTidyItem] { items.filter { selection.contains($0.url) } }
    var selectedBytes: Int64 { selectedItems.reduce(0) { $0 + $1.size } }

    func scan() {
        guard !isScanning else { return }
        isScanning = true; selection = []
        Task {
            items = await Task.detached(priority: .userInitiated) { ToolsTidyScanner.scan() }.value
            isScanning = false; hasScanned = true
        }
    }

    func toggle(_ i: ToolsTidyItem) {
        if selection.contains(i.url) { selection.remove(i.url) } else { selection.insert(i.url) }
    }

    func selectAll(_ g: ToolsTidyItem.Group) { selection.formUnion(items(g).map(\.url)) }

    func trashSelected() {
        let chosen = selectedItems
        Task {
            let failed: [String] = await Task.detached {
                chosen.compactMap { AppPaths.trash($0.url) == nil ? nil : $0.name }
            }.value
            let gone = Set(chosen.map(\.url)).filter { !FileManager.default.fileExists(atPath: $0.path) }
            items.removeAll { gone.contains($0.url) }
            selection.subtract(gone)
            let freed = chosen.filter { gone.contains($0.url) }.reduce(Int64(0)) { $0 + $1.size }
            if failed.isEmpty {
                ToolsToastCenter.shared.show("Moved \(gone.count) item\(gone.count == 1 ? "" : "s") to the Trash · \(Fmt.bytes(freed))")
            } else {
                ToolsToastCenter.shared.show("Could not trash: " + failed.prefix(3).joined(separator: ", "), error: true)
            }
        }
    }
}

struct ToolsTidyView: View {
    @State private var model = ToolsTidyModel()
    @State private var confirm = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("Old downloads (over 30 days) and old screenshots or screen recordings on your Desktop (over a week). You choose what goes; it all moves to the Trash, so you can restore it.")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer(minLength: 12)
                if model.isScanning { ProgressView().controlSize(.small) }
                if model.hasScanned {
                    Button("Scan again") { model.scan() }.buttonStyle(.mmSecondary).disabled(model.isScanning)
                } else {
                    Button("Scan") { model.scan() }.buttonStyle(.mmPrimary).disabled(model.isScanning)
                }
            }
            .padding(.horizontal, Theme.pagePadding).padding(.vertical, 12)
            Divider()

            if !model.hasScanned {
                ToolsEmptyHint(symbol: "tray.full", text: "Press Scan to look through Downloads and the Desktop.\nNothing is selected or removed until you say so.")
                Spacer()
            } else if model.items.isEmpty {
                ToolsEmptyHint(symbol: "checkmark.circle", text: "Nothing old here. Downloads and Desktop are tidy.")
                Spacer()
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        section("Old downloads", "Items untouched for over 30 days", .downloads)
                        section("Old screenshots and recordings", "Desktop captures over a week old", .screens)
                    }
                    .padding(Theme.pagePadding)
                }
                Divider()
                HStack(spacing: 12) {
                    Text(model.selection.isEmpty ? "Tick the items you no longer need."
                         : "\(model.selection.count) selected · \(Fmt.bytes(model.selectedBytes))")
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("Reveal") { toolsReveal(model.selectedItems.map(\.url)) }
                        .buttonStyle(.mmSecondary).disabled(model.selection.isEmpty)
                    Button("Move to Trash…") { confirm = true }
                        .buttonStyle(.mmPrimary).disabled(model.selection.isEmpty)
                }
                .padding(.horizontal, Theme.pagePadding).padding(.vertical, 10)
            }
        }
        .confirmationDialog("Move \(model.selection.count) item\(model.selection.count == 1 ? "" : "s") to the Trash?",
                            isPresented: $confirm, titleVisibility: .visible) {
            Button("Move to Trash (\(Fmt.bytes(model.selectedBytes)))", role: .destructive) { model.trashSelected() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("You can restore them from the Trash until you empty it.") }
    }

    @ViewBuilder
    private func section(_ title: String, _ subtitle: String, _ g: ToolsTidyItem.Group) -> some View {
        let list = model.items(g)
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                SectionTitle(text: title)
                Text("\(list.count) · \(Fmt.bytes(list.reduce(Int64(0)) { $0 + $1.size }))").font(.caption).foregroundStyle(.secondary)
                Spacer()
                if !list.isEmpty { Button("Select all") { model.selectAll(g) }.buttonStyle(.mmGhost) }
            }
            if list.isEmpty {
                Text("\(subtitle) would show up here. None found.").font(.callout).foregroundStyle(.secondary)
            } else {
                VStack(spacing: 0) {
                    ForEach(list) { i in
                        HStack(spacing: 10) {
                            Toggle("", isOn: Binding(get: { model.selection.contains(i.url) }, set: { _ in model.toggle(i) }))
                                .toggleStyle(.checkbox).labelsHidden()
                            Image(nsImage: NSWorkspace.shared.icon(forFile: i.url.path)).resizable().frame(width: 18, height: 18)
                            Text(i.name).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 8)
                            Text(i.modified.formatted(date: .abbreviated, time: .omitted)).foregroundStyle(.secondary)
                            Text(Fmt.bytes(i.size)).monospacedDigit().frame(width: 72, alignment: .trailing)
                        }
                        .font(.callout)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .contentShape(Rectangle())
                        .onTapGesture { model.toggle(i) }
                        .contextMenu {
                            Button("Reveal in Finder") { toolsReveal([i.url]) }
                            Button("Quick Look") { ToolsQuickLook.shared.show([i.url]) }
                        }
                        if i.id != list.last?.id { Divider() }
                    }
                }
                .card(padding: 0)
            }
        }
    }
}
