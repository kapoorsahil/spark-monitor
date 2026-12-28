import SwiftUI
import AppKit

// MARK: - Shared bits

struct SectionLabel: View {
    let text: String
    var body: some View {
        HStack {
            Text(text)
                .font(.system(size: 11, weight: .bold))
                .tracking(1.0)
                .foregroundColor(Theme.textMuted.opacity(0.7))
            Spacer()
        }
        .padding(.top, 4)
    }
}

func fmtRate(_ v: Double) -> String { String(format: v < 10 ? "%.1f" : "%.0f", v) }

func modelStateColor(_ s: String) -> Color {
    switch s {
    case "on": return Theme.green
    case "loading": return Theme.amber
    case "failed", "missing": return Theme.red
    default: return Theme.textMuted.opacity(0.5)
    }
}

// MARK: - Alert line (Dashboard, only when something is wrong)

struct AlertLine: View {
    let alerts: [SparkAlert]
    let openControl: () -> Void

    var body: some View {
        if let first = alerts.first {
            let action = alerts.contains(where: \.opensControl)
            Button(action: { if action { openControl() } }) {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 12))
                    Text(first.text).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                    Spacer()
                    if alerts.count > 1 { Text("+\(alerts.count - 1)").font(.system(size: 11, weight: .semibold)) }
                    if action { Image(systemName: "chevron.right").font(.system(size: 10, weight: .bold)) }
                }
                .foregroundColor(Theme.amber)
                .padding(.horizontal, 13).frame(height: 34)
                .contentShape(Rectangle())
                .background(RoundedRectangle(cornerRadius: 10).fill(Theme.amber.opacity(0.12)))
            }
            .buttonStyle(.plain)
            .help(alerts.map(\.text).joined(separator: "\n"))
        }
    }
}

// MARK: - Live card (Dashboard)

struct Sparkline: View {
    let values: [Double]
    let color: Color
    var peak: Double? = nil         // shared scale when several lines overlap

    var body: some View {
        GeometryReader { g in
            let top = max(peak ?? values.max() ?? 0, 1)
            Path { p in
                let h = g.size.height, w = g.size.width
                guard values.count > 1 else {
                    p.move(to: CGPoint(x: 0, y: h - 1)); p.addLine(to: CGPoint(x: w, y: h - 1)); return
                }
                for (i, v) in values.enumerated() {
                    let pt = CGPoint(x: w * CGFloat(i) / CGFloat(values.count - 1),
                                     y: (h - 2) * (1 - CGFloat(v / top)) + 1)
                    if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
                }
            }
            .stroke(color, style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
        }
    }
}

struct LiveCard: View {
    let now: NowInfo

    private var up: Bool { now.up ?? false }
    private var active: Bool { up && ((now.running ?? 0) > 0 || (now.tokPerSec ?? 0) > 0) }

    var body: some View {
        Group {
            if let lines = now.lines, !lines.isEmpty { graph(lines) } else { single }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.surface))
    }

    // Every model in one graph on one scale, each in its own colour.
    private func graph(_ lines: [LiveLine]) -> some View {
        let peak = lines.flatMap(\.series).max()
        return VStack(alignment: .leading, spacing: 6) {
            // Two names to a row, so more models add little height.
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 16), GridItem(.flexible())], spacing: 4) {
                ForEach(lines, id: \.name) { line in
                    HStack(spacing: 6) {
                        Circle().fill(paletteColor(line.accent)).frame(width: 7, height: 7)
                        Text(line.name)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(Theme.textPrimary)
                            .lineLimit(1)
                        Spacer()
                        Text(fmtRate(line.tokPerSec))
                            .font(.system(size: 13, weight: .bold).monospacedDigit())
                            .foregroundColor(line.tokPerSec > 0 ? Theme.textPrimary : Theme.textMuted)
                        Text("tok/s")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundColor(Theme.textMuted)
                    }
                }
            }
            ZStack {
                ForEach(lines, id: \.name) { Sparkline(values: $0.series, color: paletteColor($0.accent), peak: peak) }
            }
            .frame(height: 30)
        }
    }

    private var single: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Circle().fill(!up ? Theme.red : active ? Theme.green : Theme.textMuted).frame(width: 8, height: 8)
                Text(now.model ?? "No model")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(up ? Theme.textPrimary : Theme.red)
                    .lineLimit(1)
            }
            HStack(alignment: .bottom, spacing: 14) {
                if up {
                    HStack(alignment: .lastTextBaseline, spacing: 4) {
                        Text(fmtRate(now.tokPerSec ?? 0))
                            .font(.system(size: 34, weight: .bold).monospacedDigit())
                            .foregroundColor(active ? Theme.textPrimary : Theme.textMuted)
                        Text("tok/s")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(Theme.textMuted)
                    }
                    .fixedSize()
                    Sparkline(values: now.series ?? [], color: active ? Theme.amber : Theme.textMuted.opacity(0.5))
                        .frame(height: 36)
                } else {
                    Text("—")
                        .font(.system(size: 34, weight: .bold))
                        .foregroundColor(Theme.textMuted.opacity(0.5))
                }
            }
        }
    }
}

// MARK: - Models tab

// One model the monitor can switch (qwen4, img-qwen, img-h3), with live load when it is a vLLM server.
struct ManagedModelRow: View {
    let model: ImageModelInfo
    let live: RunningModel?
    @ObservedObject var images: ImageStore
    @Binding var confirmStop: String?

    private var isOn: Bool { model.state == "on" || model.state == "loading" }

    private var meta: String {
        switch model.state {
        case "on": return live?.genTokS.map { "\(fmtRate($0)) tok/s" } ?? "On"
        case "loading": return "Loading…"
        case "failed": return "Failed to load"
        case "missing": return "Not installed"
        default: return "Off"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Circle().fill(modelStateColor(model.state)).frame(width: 7, height: 7)
                Text(model.label)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(isOn ? Theme.textPrimary : Theme.textMuted)
                    .lineLimit(1)
                Spacer()
                Text(meta)
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundColor(model.state == "failed" ? Theme.red : Theme.textMuted)
                Toggle("", isOn: Binding(
                    get: { isOn },
                    set: { on in
                        if on { images.turnOn(model.id) }
                        else if model.kind == "LLM" { confirmStop = model.id }
                        else { images.turnOff(model.id) }
                    }
                ))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .tint(Theme.green)
                .labelsHidden()
                .disabled(images.switching || images.busy != nil)
            }
            if confirmStop == model.id {
                HStack(spacing: 8) {
                    Text("Stop \(model.label)? \(model.note) go down.")
                        .font(.system(size: 11))
                        .foregroundColor(Theme.amber)
                        .lineLimit(2)
                    Spacer()
                    Button("Stop") { confirmStop = nil; images.turnOff(model.id) }
                    Button("Cancel") { confirmStop = nil }
                }
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.surface))
    }
}

// A server on the main port that the monitor can't switch, such as a container started by hand.
struct MainServerRow: View {
    let model: RunningModel

    // The container name tells it apart from the usual model: both serve as "qwen4".
    private var title: String {
        !model.container.isEmpty ? model.container : model.name.isEmpty ? model.engine : model.name
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Circle().fill(model.healthy ? Theme.green : Theme.amber).frame(width: 7, height: 7)
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(Theme.textPrimary)
                    .lineLimit(1)
                Spacer()
                Text(model.healthy ? model.genTokS.map { "\(fmtRate($0)) tok/s" } ?? "On"
                     : model.uptime < 1200 ? "Loading…" : "Not responding")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundColor(Theme.textMuted)
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.surface))
        .help([model.repoId, model.origin].filter { !$0.isEmpty }.joined(separator: "\n"))
    }
}

// Who holds the unified memory: each model process, everything else, and what is free.
struct MemorySplit: View {
    let host: HostInfo
    private static let palette = [Theme.green, Color(red: 0.55, green: 0.75, blue: 1), Color(red: 0.80, green: 0.55, blue: 1), Theme.amber]

    private var parts: [(name: String, gb: Double, color: Color)] {
        guard let total = host.memTotalGB, let free = host.memAvailGB else { return [] }
        let procs = host.gpuProcs ?? []
        var out = procs.enumerated().map { (name: $1.name, gb: $1.gb, color: Self.palette[$0 % Self.palette.count]) }
        let other = total - free - procs.reduce(0) { $0 + $1.gb }
        if other > 0 { out.append((name: "system", gb: other, color: Color.white.opacity(0.35))) }
        out.append((name: "free", gb: free, color: Color.white.opacity(0.10)))
        return out
    }

    var body: some View {
        let parts = parts, sum = max(parts.reduce(0) { $0 + $1.gb }, 1)
        VStack(alignment: .leading, spacing: 9) {
            GeometryReader { g in
                HStack(spacing: 2) {
                    ForEach(parts.indices, id: \.self) { i in
                        RoundedRectangle(cornerRadius: 3).fill(parts[i].color)
                            .frame(width: max(2, (g.size.width - 2 * CGFloat(parts.count - 1)) * CGFloat(parts[i].gb / sum)))
                    }
                }
            }
            .frame(height: 10)
            HStack(spacing: 11) {
                ForEach(parts.indices, id: \.self) { i in
                    HStack(spacing: 5) {
                        Circle().fill(parts[i].color).frame(width: 7, height: 7)
                        Text(parts[i].name).foregroundColor(Theme.textMuted)
                        Text(String(format: "%.0f GB", parts[i].gb)).foregroundColor(Theme.textPrimary)
                    }
                }
            }
            .font(.system(size: 11).monospacedDigit()).lineLimit(1).minimumScaleFactor(0.8)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.surface))
    }
}

// The switches, memory and apps: everything you act on.
struct ControlView: View {
    @ObservedObject var store: Store
    @ObservedObject var images: ImageStore
    @State private var confirmStop: String?

    private var running: [RunningModel] { store.dashboardData?.fleet?.running ?? [] }
    private var managed: [ImageModelInfo] { images.models }
    // Two slots. Main is the LLM port: the model the monitor switches, or whatever server has taken its place.
    private var main: ImageModelInfo? { images.main }
    private var mainServer: RunningModel? { store.server(on: main) }
    // Image is the first image model, unless another one is on.
    private var image: ImageModelInfo? {
        let all = managed.filter { $0.kind == "Image" }
        return all.first { $0.state != "off" && $0.state != "missing" } ?? all.first
    }
    private var host: HostInfo? { store.dashboardData?.host }
    private var apps: [Service] {
        store.services.filter { s in s.openable && !managed.contains { $0.port == s.port } }
            .sorted { $0.port < $1.port }
    }

    var body: some View {
        ScrollView { content }
            .task {
                while !Task.isCancelled {
                    await images.refreshModels()
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                }
            }
    }

    var content: some View {
        VStack(alignment: .leading, spacing: 8) {
            if store.dashboardData == nil && managed.isEmpty {
                HStack { Spacer(); ProgressView().scaleEffect(0.8); Spacer() }.padding(.top, 30)
            } else {
                if store.modelStates["litellm"] == false { routerRow }
                SectionLabel(text: "MAIN")
                if let main, main.state != "off" || mainServer == nil { row(main) }
                else if let mainServer { MainServerRow(model: mainServer) }
                if let image {
                    SectionLabel(text: "IMAGE")
                    row(image)
                }
                swapPrompt
                if let host, host.memTotalGB != nil {
                    SectionLabel(text: "MEMORY")
                    MemorySplit(host: host)
                }
                if !apps.isEmpty {
                    SectionLabel(text: "APPS")
                    VStack(spacing: 0) {
                        ForEach(apps) { ServiceRow(svc: $0, store: store) }
                    }
                    .padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Theme.surface))
                }
            }
        }
        .padding(16)
    }

    private func row(_ m: ImageModelInfo) -> some View {
        ManagedModelRow(model: m, live: m.state == "off" ? nil : running.first { $0.port == m.port },
                        images: images, confirmStop: $confirmStop)
    }

    @ViewBuilder var swapPrompt: some View {
        if let swap = images.swap {
            VStack(alignment: .leading, spacing: 8) {
                Text(swap.names).font(.system(size: 12)).foregroundColor(Theme.amber)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Stop them and start") { images.turnOn(swap.modelId, stopFirst: swap.stopIds) }
                    Button("Cancel") { images.swap = nil }
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 4)
        } else if let msg = images.message {
            Text(msg).font(.system(size: 12)).foregroundColor(Theme.red)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 4)
        }
    }

    // Shown only when it is off, since the models need it.
    private var routerRow: some View {
        HStack(spacing: 8) {
            Circle().fill(Theme.red).frame(width: 7, height: 7)
            Text("Model router is off").font(.system(size: 13, weight: .semibold)).foregroundColor(Theme.textPrimary)
            Spacer()
            Button("Turn on") { store.toggleModel("litellm", on: true) }.controlSize(.small)
        }
        .padding(.horizontal, 13).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.surface))
    }
}
