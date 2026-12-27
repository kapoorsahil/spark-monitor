import SwiftUI

// MARK: - Metrics tab: how today or this week has gone

// Figures for one slot, or for the whole window. nil where nothing was recorded.
struct TrendStats: Codable {
    let tokens: Double
    let requests: Double
    let speed: Double?   // highest tok/s
    let wait: Double?    // average seconds before a reply starts
    let util: Double?
    let temp: Double?
    let power: Double?
    let memory: Double?
}

struct TrendPoint: Decodable {
    let t: Double        // start of the slot, unix seconds
    let stats: TrendStats

    private enum Key: CodingKey { case t }
    init(from d: Decoder) throws {
        t = try d.container(keyedBy: Key.self).decode(Double.self, forKey: .t)
        stats = try TrendStats(from: d)
    }
}

struct Trends: Decodable {
    let stepHours: Int
    let points: [TrendPoint]
    let total: TrendStats

    private enum Key: CodingKey { case stepHours, points }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: Key.self)
        stepHours = try c.decode(Int.self, forKey: .stepHours)
        points = try c.decode([TrendPoint].self, forKey: .points)
        total = try TrendStats(from: d)
    }
}

struct MetricsView: View {
    @ObservedObject var store: Store
    @State private var hover: Int?

    private struct Chart {
        let title: String
        let unit: String
        let color: Color
        var line = false
        var format: (Double) -> String = { String(format: "%.0f", $0) }
        let value: (TrendStats) -> Double?
    }

    // Left to right, top to bottom: how much, how fast, how hard the machine works, what it holds.
    private static let blue = Color(red: 0.55, green: 0.75, blue: 1)
    private static let charts: [Chart] = [
        Chart(title: "TOKENS", unit: "", color: Theme.green, format: { fmtTokens(Int($0)) }) { $0.tokens },
        Chart(title: "REQUESTS", unit: "", color: Theme.green, format: { fmtTokens(Int($0)) }) { $0.requests },
        Chart(title: "TOP SPEED", unit: "tok/s", color: Theme.amber) { $0.speed },
        Chart(title: "REPLY WAIT", unit: "s", color: Theme.amber, format: { String(format: "%.1f", $0) }) { $0.wait },
        Chart(title: "GPU USE", unit: "%", color: blue, line: true) { $0.util },
        Chart(title: "TEMPERATURE", unit: "°C", color: blue, line: true) { $0.temp },
        Chart(title: "POWER", unit: "W", color: blue, line: true) { $0.power },
        Chart(title: "MEMORY", unit: "GB", color: blue, line: true) { $0.memory },
    ]

    private var trends: Trends? { store.trends[store.trendWindow] }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(slotLabel).font(.system(size: 12).monospacedDigit()).foregroundColor(Theme.textMuted)
                Spacer()
                Picker("", selection: $store.trendWindow) {
                    Text("24h").tag("24h")
                    Text("7d").tag("7d")
                }
                .pickerStyle(.segmented).labelsHidden().controlSize(.small).frame(width: 96)
            }
            if let t = trends, !t.points.isEmpty {
                let shown = hover.flatMap { t.points.indices.contains($0) ? t.points[$0].stats : nil } ?? t.total
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible())], spacing: 8) {
                    ForEach(Self.charts, id: \.title) { c in
                        TrendCard(title: c.title, value: c.value(shown).map(c.format) ?? "—", unit: c.unit,
                                  values: t.points.map { c.value($0.stats) }, color: c.color, line: c.line, hover: $hover)
                    }
                }
                HStack(spacing: 8) {
                    ForEach(0..<2, id: \.self) { _ in
                        HStack {
                            Text(time(t.points[0].t))
                            Spacer()
                            Text("Now")
                        }
                        .padding(.horizontal, 12)
                    }
                }
                .font(.system(size: 10).monospacedDigit()).foregroundColor(Theme.textMuted)
            } else {
                Spacer()
                HStack {
                    Spacer()
                    if store.trendsFailed {
                        Text("No history available").font(.system(size: 12)).foregroundColor(Theme.textMuted)
                    } else { ProgressView().scaleEffect(0.8) }
                    Spacer()
                }
                Spacer()
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onChange(of: store.trendWindow) { _ in hover = nil }
        .task(id: store.trendWindow) {
            while !Task.isCancelled {
                if store.panelVisible { store.refreshTrends() }
                try? await Task.sleep(nanoseconds: 30_000_000_000)
            }
        }
    }

    // What the numbers cover: the whole window, or the slot under the pointer.
    private var slotLabel: String {
        if let hover, let t = trends, t.points.indices.contains(hover) {
            let p = t.points[hover]
            return time(p.t) + " to " + (hover == t.points.count - 1 ? "now" : clock(p.t + Double(t.stepHours) * 3600))
        }
        return store.trendWindow == "7d" ? "Last 7 days" : "Last 24 hours"
    }

    private func time(_ t: Double) -> String { store.trendWindow == "7d" ? format(t, "EEE HH:mm") : clock(t) }
    private func clock(_ t: Double) -> String { format(t, "HH:mm") }
    private func format(_ t: Double, _ f: String) -> String {
        let d = DateFormatter(); d.dateFormat = f
        return d.string(from: Date(timeIntervalSince1970: t))
    }
}

// One metric: its value and a chart. Slots with nothing recorded stay empty.
struct TrendCard: View {
    let title: String
    let value: String
    let unit: String
    let values: [Double?]
    let color: Color
    let line: Bool
    @Binding var hover: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(title).font(.system(size: 10, weight: .bold)).tracking(0.6).foregroundColor(Theme.textMuted).lineLimit(1)
                Spacer()
                Text(value).font(.system(size: 16, weight: .bold).monospacedDigit()).foregroundColor(Theme.textPrimary)
                if !unit.isEmpty { Text(unit).font(.system(size: 11)).foregroundColor(Theme.textMuted) }
            }
            GeometryReader { g in chart(g.size) }.frame(height: 41)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.surface))
    }

    private func chart(_ size: CGSize) -> some View {
        let known = values.compactMap { $0 }
        // Bars start at zero. Lines start just below their lowest slot, or small changes would look flat.
        let lo = line ? max(0, (known.min() ?? 0) - 5) : 0
        let hi = max(known.max() ?? 0, lo + (line ? 10 : 0.001))
        let slot = size.width / CGFloat(max(values.count, 1))
        func height(_ v: Double) -> CGFloat { size.height * CGFloat((v - lo) / (hi - lo)) }
        return ZStack(alignment: .bottomLeading) {
            Rectangle().fill(Theme.divider).frame(height: 1)
            if line {
                if let hover, values.indices.contains(hover) {
                    Rectangle().fill(Color.white.opacity(0.15)).frame(width: 1).offset(x: slot * (CGFloat(hover) + 0.5))
                }
                Path { p in
                    var drawing = false
                    for (i, v) in values.enumerated() {
                        guard let v else { drawing = false; continue }
                        let pt = CGPoint(x: slot * (CGFloat(i) + 0.5), y: size.height - height(v) + 1)
                        if drawing { p.addLine(to: pt) } else { p.move(to: pt); drawing = true }
                    }
                }
                .stroke(color, style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
            } else {
                ForEach(values.indices, id: \.self) { i in
                    if let v = values[i], v > 0 {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(color.opacity(hover == nil || hover == i ? 1 : 0.4))
                            .frame(width: max(slot - 3, 1), height: max(height(v), 2))
                            .offset(x: slot * CGFloat(i) + 1.5)
                    }
                }
            }
        }
        .frame(width: size.width, height: size.height, alignment: .bottomLeading)
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            switch phase {
            case .active(let p): hover = min(max(Int(p.x / slot), 0), values.count - 1)
            case .ended: hover = nil
            }
        }
    }
}
