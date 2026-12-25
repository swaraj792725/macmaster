import SwiftUI

/// One entry of a `HistoryList`.
struct HistoryItem {
    var symbol: String
    var title: String
    var detail: String
    var date: Date
    var color: Color

    init(symbol: String, title: String, detail: String = "", date: Date, color: Color = .secondary) {
        self.symbol = symbol; self.title = title; self.detail = detail; self.date = date; self.color = color
    }
}

/// Icon, short title, one detail line and a time. Recent entries read "5 min ago", older ones the clock time.
struct HistoryRow: View {
    let symbol: String
    let title: String
    var detail: String = ""
    let date: Date
    var color: Color = .secondary
    var count: Int = 1

    var body: some View {
        HStack(spacing: Theme.Space.m) {
            IconTile(symbol: symbol, colors: [color], size: 24)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: Theme.Space.s6) {
                    Text(title).font(.callout.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                    if count > 1 {
                        Badge("×\(count)").accessibilityLabel("\(count) times")
                    }
                }
                if !detail.isEmpty {
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(2).help(detail)
                }
            }
            Spacer(minLength: Theme.Space.m)
            // Only entries under an hour old have a time that still changes.
            if Date.now.timeIntervalSince(date) < 3600 {
                TimelineView(.everyMinute) { context in timeText(now: context.date) }
            } else {
                timeText(now: .now)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func timeText(now: Date) -> some View {
        Text(Self.time(date, now: now))
            .font(.caption).monospacedDigit().foregroundStyle(.secondary).fixedSize()
    }

    private static func time(_ date: Date, now: Date) -> String {
        let age = now.timeIntervalSince(date)
        if age < 60 { return "Just now" }
        if age < 3600 { return date.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated)) }
        return date.formatted(date: .omitted, time: .shortened)
    }
}

/// Newest-first log card with day headers. Identical neighbours are merged and counted.
struct HistoryList: View {
    let items: [HistoryItem]
    var title: String? = nil
    var limit: Int = 8
    var emptyText: String = "Nothing yet"
    var onClear: (() -> Void)? = nil
    @State private var extra = 0
    @State private var confirmClear = false

    init(items: [HistoryItem], title: String? = nil, limit: Int = 8, emptyText: String = "Nothing yet",
         onClear: (() -> Void)? = nil) {
        self.items = items; self.title = title; self.limit = limit
        self.emptyText = emptyText; self.onClear = onClear
    }

    private struct Entry: Identifiable {
        let id: Int
        let item: HistoryItem
        let day: Date
        var count: Int
    }

    private var entries: [Entry] {
        let calendar = Calendar.current
        var out: [Entry] = []
        for item in items.sorted(by: { $0.date > $1.date }) {
            let day = calendar.startOfDay(for: item.date)
            if let last = out.last, last.day == day, last.item.title == item.title,
               last.item.detail == item.detail, last.item.symbol == item.symbol, last.item.color == item.color {
                out[out.count - 1].count += 1
            } else {
                out.append(Entry(id: out.count, item: item, day: day, count: 1))
            }
        }
        return out
    }

    var body: some View {
        let all = entries
        let shown = Array(all.prefix(limit + extra))
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
        VStack(alignment: .leading, spacing: 6) {
            if title != nil || (onClear != nil && !items.isEmpty) {
                HStack {
                    if let title { SectionTitle(text: title) }
                    Spacer()
                    if onClear != nil, !items.isEmpty {
                        Button("Clear…") { confirmClear = true }.buttonStyle(.mmGhost).controlSize(.small)
                    }
                }
                .padding(.horizontal, 4)
            }
            VStack(alignment: .leading, spacing: 0) {
                if all.isEmpty {
                    Text(emptyText).font(.callout).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(Theme.Space.l)
                }
                ForEach(shown) { entry in
                    if entry.id == 0 || shown[entry.id - 1].day != entry.day {
                        Text(Self.dayTitle(entry.day))
                            .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            .padding(.horizontal, Theme.Space.lx)
                            .padding(.top, Theme.Space.ml).padding(.bottom, Theme.Space.xxs)
                            .accessibilityAddTraits(.isHeader)
                    } else {
                        HairlineDivider(leadingInset: Theme.Space.lx)
                    }
                    HistoryRow(symbol: entry.item.symbol, title: entry.item.title, detail: entry.item.detail,
                               date: entry.item.date, color: entry.item.color, count: entry.count)
                        .padding(.horizontal, Theme.Space.lx).padding(.vertical, 7)
                }
                if all.count > shown.count {
                    HairlineDivider()
                    Button("Show more") { extra += 25 }
                        .buttonStyle(.mmGhost)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, Theme.Space.xs)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.cardFill, in: shape)
            .overlay(shape.strokeBorder(Theme.hairline, lineWidth: 0.5))
            .clipShape(shape)
        }
        .confirmationDialog("Clear this history?", isPresented: $confirmClear) {
            Button("Clear History", role: .destructive) { extra = 0; onClear?() }
        } message: {
            Text("This cannot be undone.")
        }
    }

    private static func dayTitle(_ day: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(day) { return "Today" }
        if calendar.isDateInYesterday(day) { return "Yesterday" }
        return day.formatted(.dateTime.weekday(.wide).day().month(.wide))
    }
}
