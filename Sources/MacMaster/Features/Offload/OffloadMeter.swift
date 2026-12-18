import SwiftUI

struct OffloadMeter: View {
    let samples: [OffloadUsage]

    var body: some View {
        if let u = samples.last {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text(headline(u)).font(.callout)
                    Spacer()
                    key(Theme.ink.opacity(0.45), "Its own work"); key(Theme.accent, "Your jobs")
                }
                row("CPU", own: u.own / u.cores, jobs: u.jobCores / u.cores, limit: OffloadGuard.share,
                    text: "\(pct(u.busy / u.cores)) used" + (u.jobs > 0 ? ", \(pct(u.jobCores / u.cores)) of it yours" : ""))
                row("Memory", own: (u.memoryUsed - u.jobMemory) / max(u.memory, 0.1), jobs: u.jobMemory / max(u.memory, 0.1), limit: nil,
                    text: String(format: "%.1f of %.0f GB", u.memoryUsed, u.memory) + (u.jobs > 0 ? String(format: ", %.1f yours", u.jobMemory) : ""))
                history
            }
            .padding(.vertical, 4)
        } else {
            Text("Measuring…").font(.callout).foregroundStyle(.secondary)
        }
    }

    private func headline(_ u: OffloadUsage) -> String {
        if u.paused { return "Your job is paused: the computer needs its power" }
        if u.jobs > 0 { return u.jobs == 1 ? String(format: "Your job now adds %.1f cores of work", u.jobCores) : String(format: "Your %d jobs now add %.1f cores of work", u.jobs, u.jobCores) }
        return u.spare < min(0.6, u.cores * 0.4) ? "Busy with its own work, so jobs stay on this Mac" : String(format: "About %.1f of %.0f cores free for your jobs", u.spare, u.cores)
    }
    private func pct(_ f: Double) -> String { "\(Int((f * 100).rounded()))%" }

    private func key(_ c: Color, _ t: String) -> some View {
        HStack(spacing: 4) { Circle().fill(c).frame(width: 7, height: 7); Text(t).font(.caption).foregroundStyle(.secondary) }
    }

    private func row(_ name: String, own: Double, jobs: Double, limit: Double?, text: String) -> some View {
        HStack(spacing: 10) {
            Text(name).font(.caption).foregroundStyle(.secondary).frame(width: 52, alignment: .leading)
            GeometryReader { g in
                let w = g.size.width
                ZStack(alignment: .leading) {
                    Rectangle().fill(Theme.ink.opacity(0.10))
                    HStack(spacing: 0) {
                        Rectangle().fill(Theme.ink.opacity(0.45)).frame(width: w * min(1, own))
                        Rectangle().fill(Theme.accent).frame(width: w * min(max(0, 1 - own), jobs))
                    }
                    if let limit { Rectangle().fill(Theme.ink.opacity(0.7)).frame(width: 1.5).offset(x: w * limit).help("Jobs never push it past this line") }
                }
                .clipShape(Capsule())
                .animation(.smooth, value: own + jobs)
            }
            .frame(height: 8)
            Text(text).font(.caption).monospacedDigit().frame(width: 170, alignment: .trailing)
        }
        .accessibilityElement(children: .ignore).accessibilityLabel("\(name): \(text)")
    }

    /// CPU over the last minutes, so the rise while a job runs is visible.
    private var history: some View {
        HStack(alignment: .bottom, spacing: 10) {
            Text("Last \(OffloadManager.keep * 3 / 60) min").font(.caption).foregroundStyle(.secondary).frame(width: 52, alignment: .leading)
            Canvas { c, size in
                let n = OffloadManager.keep, step = size.width / CGFloat(n), from = n - samples.count
                for (i, u) in samples.enumerated() {
                    let x = CGFloat(from + i) * step, own = size.height * u.own / u.cores, jobs = size.height * u.jobCores / u.cores
                    c.fill(Path(CGRect(x: x, y: size.height - own, width: max(1, step - 1), height: own)), with: .color(Theme.ink.opacity(0.45)))
                    c.fill(Path(CGRect(x: x, y: size.height - own - jobs, width: max(1, step - 1), height: jobs)), with: .color(Theme.accent))
                }
            }
            .frame(height: 34)
            .background(Theme.ink.opacity(0.05), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        }
        .accessibilityHidden(true)
    }
}
