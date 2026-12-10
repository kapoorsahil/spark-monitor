import SwiftUI
import AppKit

// MARK: - Shared bits

struct SectionLabel: View {
    let text: String
    var trailing: String? = nil

    var body: some View {
        HStack {
            Text(text)
                .font(.system(size: 11, weight: .bold))
                .tracking(1.0)
                .foregroundColor(Theme.textMuted.opacity(0.7))
            Spacer()
            if let trailing {
                Text(trailing)
                    .font(.system(size: 11))
                    .foregroundColor(Theme.textMuted.opacity(0.7))
            }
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

struct MoreButton: View {
    let label: String
    let expanded: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(label)
                Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.system(size: 9, weight: .semibold))
            }
            .font(.system(size: 11))
            .foregroundColor(Theme.textMuted)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Live card (Dashboard)

struct Sparkline: View {
    let values: [Double]
    let color: Color

    var body: some View {
        GeometryReader { g in
            let top = max(values.max() ?? 0, 1)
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
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.surface))
    }
}

// MARK: - Models tab

struct LiveStatsRow: View {
    let model: RunningModel

    var body: some View {
        HStack(spacing: 18) {
            LiveStat(label: "tok/s", value: model.genTokS.map(fmtRate) ?? "–")
            LiveStat(label: "running", value: "\(model.requestsRunning ?? 0)")
            LiveStat(label: "waiting", value: "\(model.requestsWaiting ?? 0)", warn: (model.requestsWaiting ?? 0) > 0)
            LiveStat(label: "KV", value: String(format: "%.0f%%", (model.kvCache ?? 0) * 100), warn: (model.kvCache ?? 0) > 0.9)
        }
        .padding(.leading, 15)
    }
}

// One model the monitor can switch (qwen4, img-qwen, img-h3), with live load when it is a vLLM server.
struct ManagedModelRow: View {
    let model: ImageModelInfo
    let live: RunningModel?
    @ObservedObject var images: ImageStore
    @Binding var confirmStop: String?

    private var isOn: Bool { model.state == "on" || model.state == "loading" }

    private var meta: String {
        switch model.state {
        case "on": return live.map { ":\(model.port) · up \(fmtUptime($0.uptime))" } ?? ":\(model.port)"
        case "loading": return "Loading…"
        case "failed": return "Failed to load"
        case "missing": return "Container missing"
        default: return "~\(model.needGb) GB"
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
            if model.state == "on", let live, live.requestsRunning != nil {
                LiveStatsRow(model: live)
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

// A model server the monitor doesn't manage (started by hand or by a systemd unit).
struct OtherServerRow: View {
    let model: RunningModel

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Circle().fill(model.healthy ? Theme.green : Theme.amber).frame(width: 7, height: 7)
                Text(model.name.isEmpty ? model.engine : model.name)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(Theme.textPrimary)
                    .lineLimit(1)
                Spacer()
                Text(":\(model.port) · up \(fmtUptime(model.uptime))")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundColor(Theme.textMuted)
            }
            if model.requestsRunning != nil { LiveStatsRow(model: model) }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.surface))
        .help(model.origin)
    }
}

struct DownloadedRow: View {
    let hf: HFModel
    let service: ModelEntry?
    @ObservedObject var store: Store

    var body: some View {
        HStack(spacing: 8) {
            Text(hf.shortName)
                .font(.system(size: 12))
                .foregroundColor(Theme.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
            if let q = hf.quantTag { TagPill(label: q, color: tagColor(for: q)) }
            Spacer()
            if hf.sizeGB > 0 {
                Text(String(format: "%.1f GB", hf.sizeGB))
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundColor(Theme.textMuted)
            }
            if let svc = service {
                Toggle("", isOn: Binding(
                    get: { store.modelStates[svc.serviceId] ?? false },
                    set: { store.toggleModel(svc.serviceId, on: $0) }
                ))
                .toggleStyle(.switch).controlSize(.mini).tint(Theme.green).labelsHidden()
            }
        }
        .padding(.vertical, 5)
        .help(hf.repoId)
    }
}

struct ModelsView: View {
    @ObservedObject var store: Store
    @ObservedObject var images: ImageStore
    @State private var showAllClients = false
    @State private var showDownloaded = false
    @State private var confirmStop: String?

    private var running: [RunningModel] { store.dashboardData?.fleet?.running ?? [] }
    private var windows: [UsageWindow] { (store.dashboardData?.fleet?.windows ?? []).filter { $0.label != "30d" } }
    private var clients: [ClientUsage] {
        (store.dashboardData?.fleet?.clients ?? []).sorted { $0.genTokens > $1.genTokens }
    }
    private var managed: [ImageModelInfo] { images.models }
    private var others: [RunningModel] { running.filter { r in !managed.contains { $0.port == r.port } } }
    private var units: [ModelEntry] { store.dashboardData?.models ?? [] }
    private var downloaded: [HFModel] {
        let serving = Set(running.map(\.repoId))
        return (store.dashboardData?.hfModels ?? [])
            .filter { !serving.contains($0.repoId) }
            .sorted { $0.sizeGB > $1.sizeGB }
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
                SectionLabel(text: "SERVING")
                if managed.isEmpty && running.isEmpty {
                    Text("No model server is running")
                        .font(.system(size: 12)).foregroundColor(Theme.textMuted)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                }
                ForEach(managed) { m in
                    ManagedModelRow(model: m, live: running.first { $0.port == m.port },
                                    images: images, confirmStop: $confirmStop)
                }
                ForEach(others) { OtherServerRow(model: $0) }
                swapPrompt

                if !windows.isEmpty {
                    SectionLabel(text: "THROUGHPUT")
                    ThroughputTable(windows: windows)
                }

                if !clients.isEmpty { clientsSection }
                if !downloaded.isEmpty { downloadedSection }
            }
        }
        .padding(16)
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

    var clientsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionLabel(text: "CLIENTS", trailing: "last 7 days")
            VStack(spacing: 0) {
                ForEach(showAllClients ? clients : Array(clients.prefix(3))) { ClientRow(client: $0) }
                if clients.count > 3 {
                    MoreButton(label: showAllClients ? "Show fewer" : "Show all \(clients.count)",
                               expanded: showAllClients) { showAllClients.toggle() }
                }
            }
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 12).fill(Theme.surface))
        }
    }

    var downloadedSection: some View {
        let total = downloaded.reduce(0) { $0 + $1.sizeGB }
        return VStack(alignment: .leading, spacing: 8) {
            SectionLabel(text: "DOWNLOADED")
            VStack(spacing: 0) {
                Button(action: { showDownloaded.toggle() }) {
                    HStack {
                        Text("\(downloaded.count) models · " + (total >= 1000 ? String(format: "%.1f TB", total / 1024)
                                                                              : String(format: "%.0f GB", total)))
                            .font(.system(size: 12))
                            .foregroundColor(Theme.textPrimary)
                        Spacer()
                        Text(showDownloaded ? "Hide" : "Show").font(.system(size: 11)).foregroundColor(Theme.textMuted)
                        Image(systemName: showDownloaded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 9, weight: .semibold)).foregroundColor(Theme.textMuted)
                    }
                    .padding(.vertical, 9)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if showDownloaded {
                    ForEach(downloaded) { hf in
                        Rectangle().fill(Theme.divider).frame(height: 0.5)
                        DownloadedRow(hf: hf, service: units.first { $0.hfModel == hf.repoId }, store: store)
                    }
                }
            }
            .padding(.horizontal, 13)
            .background(RoundedRectangle(cornerRadius: 12).fill(Theme.surface))
        }
    }
}

// MARK: - Services tab

struct ServicesView: View {
    @ObservedObject var store: Store
    @State private var expanded: Set<String> = []

    // Router, token tracker proxy and the monitor page: what everything else depends on.
    private static let corePorts: Set<Int> = [8000, 8001, 3737]
    // Groups that start folded: infrastructure you rarely open from here.
    private static let foldedGroups: Set<String> = ["data", "service"]
    private static let preview = 3

    private var core: [Service] {
        store.services.filter { Self.corePorts.contains($0.port) && $0.port != 8000 }.sorted { $0.port < $1.port }
    }

    private func items(_ group: String) -> [Service] {
        store.services.filter { $0.group == group && !Self.corePorts.contains($0.port) }.sorted { $0.port < $1.port }
    }

    var body: some View { ScrollView { content } }

    var content: some View {
        VStack(alignment: .leading, spacing: 8) {
            if store.services.isEmpty && store.dashboardData == nil {
                HStack { Spacer(); ProgressView().scaleEffect(0.8); Spacer() }.padding(.top, 30)
            } else {
                SectionLabel(text: "CORE")
                VStack(spacing: 0) {
                    routerRow
                    ForEach(core) { ServiceRow(svc: $0, store: store) }
                }
                .padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 12).fill(Theme.surface))

                ForEach(groupOrder, id: \.key) { g in
                    let list = items(g.key)
                    if !list.isEmpty { groupSection(key: g.key, label: g.label, list: list) }
                }
            }
        }
        .padding(16)
    }

    @ViewBuilder
    func groupSection(key: String, label: String, list: [Service]) -> some View {
        let open = expanded.contains(key)
        let folded = Self.foldedGroups.contains(key) && !open
        SectionLabel(text: label.uppercased(), trailing: "\(list.count)")
        VStack(spacing: 0) {
            if folded {
                Button(action: { expanded.insert(key) }) {
                    HStack {
                        Text(list.map(\.service).joined(separator: ", "))
                            .font(.system(size: 12))
                            .foregroundColor(Theme.textMuted)
                            .lineLimit(1)
                        Spacer()
                        Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                            .foregroundColor(Theme.textMuted)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                ForEach(open ? list : Array(list.prefix(Self.preview))) { ServiceRow(svc: $0, store: store) }
                if list.count > Self.preview || (open && Self.foldedGroups.contains(key)) {
                    MoreButton(label: open ? "Show fewer" : "\(list.count - Self.preview) more", expanded: open) {
                        if open { expanded.remove(key) } else { expanded.insert(key) }
                    }
                }
            }
        }
        .padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.surface))
    }

    var routerRow: some View {
        let isActive = store.modelStates["litellm"] ?? false
        return HStack(spacing: 10) {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(Color(red: 0.55, green: 0.75, blue: 1.0).opacity(isActive ? 0.9 : 0.4))
                .frame(width: 18)
            Text("LiteLLM router")
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(isActive ? Theme.textPrimary : Theme.textMuted)
            Spacer()
            Text(verbatim: ":8000")
                .font(.system(size: 11).monospacedDigit())
                .foregroundColor(Theme.textMuted)
            Toggle("", isOn: Binding(
                get: { isActive },
                set: { store.toggleModel("litellm", on: $0) }
            ))
            .toggleStyle(.switch).controlSize(.mini).tint(Theme.green).labelsHidden()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }
}
