import SwiftUI
import AppKit

// The image models (img-qwen, img-h3) are used by other clients through LiteLLM on :8001; this tab only
// watches them. On/off state comes from the tracker's /api/models on :3737 and switching goes through that
// API over SSH, so the control token stays on the DGX. Usage and the gallery come from /api/images, fed by
// the proxy, which keeps a copy and a thumbnail of every image it passes.

struct ImageModelInfo: Codable, Identifiable {
    let id: String
    let label: String
    let kind: String
    let port: Int
    let needGb: Int
    let note: String
    let state: String
    let startedAt: String?
}

private struct ModelsReply: Codable {
    let models: [ImageModelInfo]
    let availGb: Double?
    let busy: String?
}

struct ImageModelStats: Codable {
    let model: String?
    let today: Int
    let week: Int
    let total: Int
    let avgSec: Double?
}

struct ImageClient: Codable, Identifiable {
    let client: String
    let week: Int
    let lastAt: String?
    var id: String { client }
}

struct RecentImage: Codable, Identifiable {
    let id: String
    let ts: String
    let model: String?
    let client: String?
    let size: String?
    let seconds: Double?
    let prompt: String?
}

struct ImageStats: Codable {
    let today: Int
    let week: Int
    let total: Int
    let avgSec: Double?
    let models: [ImageModelStats]
    let clients: [ImageClient]?
    let recent: [RecentImage]?
}

struct SwapRequest {
    let modelId: String
    let stopIds: [String]
    let names: String
}

@MainActor
final class ImageStore: ObservableObject {
    @Published var models: [ImageModelInfo] = []
    @Published var busy: String?
    @Published var switching = false
    @Published var swap: SwapRequest?
    @Published var message: String?
    @Published var stats: ImageStats?

    let sshHost  = ProcessInfo.processInfo.environment["SPARK_HOST"] ?? "nvidia-dgx-spark"
    let httpHost = ProcessInfo.processInfo.environment["SPARK_HTTP_HOST"]
        ?? ProcessInfo.processInfo.environment["SPARK_HOST"] ?? "nvidia-dgx-spark"
    let outDir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Pictures/Spark Images", isDirectory: true)

    private var thumbs: [String: NSImage] = [:]

    var imageModels: [ImageModelInfo] { models.filter { $0.kind == "Image" } }

    func refreshModels() async {
        guard let url = URL(string: "http://\(httpHost):3737/api/models") else { return }
        var req = URLRequest(url: url); req.timeoutInterval = 4
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let reply = try? JSONDecoder().decode(ModelsReply.self, from: data) else { return }
        models = reply.models
        busy = reply.busy
        // A pending "stop them first" question goes stale as soon as the model it was for is up or loading
        // (started some other way, or by the confirm button), or when nothing it names is still running.
        if let pending = swap {
            let running: (String) -> Bool = { id in
                reply.models.contains { $0.id == id && ($0.state == "on" || $0.state == "loading") }
            }
            if running(pending.modelId) || !pending.stopIds.contains(where: running) { swap = nil }
        }
    }

    func refreshStats() async {
        guard let url = URL(string: "http://\(httpHost):3737/api/images") else { return }
        var req = URLRequest(url: url); req.timeoutInterval = 4
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let reply = try? JSONDecoder().decode(ImageStats.self, from: data) else { return }
        stats = reply
    }

    // MARK: Switching

    func turnOn(_ id: String, stopFirst: [String] = []) { control(id, action: "start", stopFirst: stopFirst) }
    func turnOff(_ id: String) { control(id, action: "stop") }

    private func control(_ id: String, action: String, stopFirst: [String] = []) {
        guard !switching, models.contains(where: { $0.id == id }) else { return }
        switching = true; swap = nil; message = nil
        let ids = stopFirst.filter { s in models.contains { $0.id == s } }
        let body = "{\"stopFirst\":[" + ids.map { "\"\($0)\"" }.joined(separator: ",") + "]}"
        // Model ids come from the tracker's fixed list ([a-z0-9-]), so they are safe inside the quoted command.
        let cmd = "T=$(grep '^MONITOR_CONTROL_TOKEN=' ~/Developer/Projects/dgx-token-tracker/.env | cut -d= -f2-); " +
            "curl -s -m 150 -w '\\n%{http_code}' -X POST -H \"X-Control-Token: $T\" -H 'Content-Type: application/json' " +
            "-d '\(body)' http://127.0.0.1:3737/api/models/\(id)/\(action)"
        let host = sshHost
        Task {
            let out = await Task.detached { runSSH(host: host, command: cmd, timeout: 180) }.value
            switching = false
            let lines = (out ?? "").split(separator: "\n", omittingEmptySubsequences: false)
            let code = lines.last.map(String.init) ?? ""
            let json = lines.dropLast().joined(separator: "\n")
            let obj = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
            if code == "409", let must = obj?["mustStop"] as? [[String: Any]] {
                let label = models.first { $0.id == id }?.label ?? id
                let names = must.compactMap { m -> String? in
                    guard let l = m["label"] as? String else { return nil }
                    return l + ((m["note"] as? String).map { " (\($0))" } ?? "")
                }.joined(separator: ", ")
                swap = SwapRequest(modelId: id, stopIds: must.compactMap { $0["id"] as? String },
                                   names: "\(label) needs \(names) stopped first.")
            } else if code != "200" {
                message = "Could not \(action): " + ((obj?["error"] as? String) ?? (out == nil ? "SSH failed" : "HTTP \(code)"))
            }
            await refreshModels()
        }
    }

    // MARK: Gallery

    // A thumbnail is written a moment after its image, so a miss is not cached and the next look retries.
    func thumbnail(_ id: String) async -> NSImage? {
        if let t = thumbs[id] { return t }
        guard let url = URL(string: "http://\(httpHost):3737/api/images/\(id).jpg"),
              let (data, resp) = try? await URLSession.shared.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let img = NSImage(data: data) else { return nil }
        thumbs[id] = img
        return img
    }

    // Copies the full image to ~/Pictures/Spark Images on first open, then opens it in Preview.
    func open(_ image: RecentImage) {
        let file = outDir.appendingPathComponent(image.id + ".png")
        if FileManager.default.fileExists(atPath: file.path) { NSWorkspace.shared.open(file); return }
        guard let url = URL(string: "http://\(httpHost):3737/api/images/\(image.id).png") else { return }
        Task {
            do {
                let (data, resp) = try await URLSession.shared.data(from: url)
                guard (resp as? HTTPURLResponse)?.statusCode == 200 else { message = "Image is no longer on the DGX"; return }
                try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
                try data.write(to: file)
                NSWorkspace.shared.open(file)
            } catch {
                message = "Could not open image: \(error.localizedDescription)"
            }
        }
    }
}

private func runSSH(host: String, command: String, timeout: TimeInterval) -> String? {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
    proc.arguments = ["-o", "ConnectTimeout=6", "-o", "BatchMode=yes", host, command]
    let out = Pipe(); proc.standardOutput = out; proc.standardError = Pipe()
    do { try proc.run() } catch { return nil }
    let killer = DispatchWorkItem { if proc.isRunning { proc.terminate() } }
    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
    let data = out.fileHandleForReading.readDataToEndOfFile()
    proc.waitUntilExit()
    killer.cancel()
    guard proc.terminationStatus == 0 else { return nil }
    return String(data: data, encoding: .utf8)
}

private let isoParser: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
}()

private func ago(_ iso: String?) -> String {
    guard let iso, let d = isoParser.date(from: iso) else { return "" }
    let s = Int(Date().timeIntervalSince(d))
    if s < 60 { return "just now" }
    if s < 3600 { return "\(s / 60) min ago" }
    if s < 86400 { return "\(s / 3600) h ago" }
    return "\(s / 86400) d ago"
}

// MARK: - View

struct ImagesView: View {
    @ObservedObject var images: ImageStore
    @State private var confirmStop: String?

    private var recent: [RecentImage] { images.stats?.recent ?? [] }
    private var clients: [ImageClient] { images.stats?.clients ?? [] }

    var body: some View {
        ScrollView { content }
            .task {
                while !Task.isCancelled {
                    await images.refreshModels()
                    await images.refreshStats()
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                }
            }
    }

    var content: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionLabel(text: "MODELS")
            if images.models.isEmpty {
                Text("Can't reach the DGX monitor on :3737.")
                    .font(.system(size: 12)).foregroundColor(Theme.textMuted)
                    .padding(.horizontal, 4)
            }
            ForEach(images.imageModels) { m in
                ManagedModelRow(model: m, live: nil, images: images, confirmStop: $confirmStop)
            }
            notice

            if let st = images.stats {
                SectionLabel(text: "USAGE")
                HStack(spacing: 0) {
                    statCell("\(st.today)", "today")
                    statCell("\(st.week)", "7 days")
                    statCell("\(st.total)", "all time")
                    statCell(st.avgSec.map { String(format: "%.0f s", $0) } ?? "—", "per image")
                }
                .padding(.vertical, 10)
                .background(RoundedRectangle(cornerRadius: 12).fill(Theme.surface))
            }

            if !clients.isEmpty {
                SectionLabel(text: "CLIENTS", trailing: "last 7 days")
                VStack(spacing: 0) {
                    ForEach(clients) { c in
                        HStack {
                            Text(c.client).font(.system(size: 12)).foregroundColor(Theme.textPrimary).lineLimit(1)
                            Spacer()
                            Text(ago(c.lastAt)).font(.system(size: 11)).foregroundColor(Theme.textMuted)
                            Text("\(c.week)").font(.system(size: 12, weight: .semibold).monospacedDigit())
                                .foregroundColor(Theme.textPrimary).frame(minWidth: 28, alignment: .trailing)
                        }
                        .padding(.horizontal, 13).padding(.vertical, 6)
                    }
                }
                .padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 12).fill(Theme.surface))
            }

            SectionLabel(text: "RECENT", trailing: recent.isEmpty ? nil : "click to open")
            if recent.isEmpty {
                Text("No images kept yet. Clients generate through LiteLLM on :8001 with model img-qwen or img-h3, and each one shows up here.")
                    .font(.system(size: 12)).foregroundColor(Theme.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 13).padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Theme.surface))
            } else {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                    ForEach(recent) { RecentTile(image: $0, images: images) }
                }
            }
        }
        .padding(16)
    }

    @ViewBuilder var notice: some View {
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

    private func statCell(_ value: String, _ label: String) -> some View {
        VStack(spacing: 2) {
            Text(value).font(.system(size: 15, weight: .semibold).monospacedDigit()).foregroundColor(Theme.textPrimary)
            Text(label).font(.system(size: 10)).foregroundColor(Theme.textMuted)
        }
        .frame(maxWidth: .infinity)
    }
}

private struct RecentTile: View {
    let image: RecentImage
    @ObservedObject var images: ImageStore
    @State private var thumb: NSImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Color.clear
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    if let thumb {
                        Image(nsImage: thumb).resizable().aspectRatio(contentMode: .fill)
                    } else {
                        Rectangle().fill(Theme.surface)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 8))
            Text("\(ago(image.ts)) · \(image.client ?? "?")")
                .font(.system(size: 10)).foregroundColor(Theme.textMuted).lineLimit(1)
        }
        .contentShape(Rectangle())
        .onTapGesture { images.open(image) }
        .help(tooltip)
        .task(id: image.id) {
            for _ in 0..<5 where thumb == nil {
                thumb = await images.thumbnail(image.id)
                if thumb == nil { try? await Task.sleep(nanoseconds: 2_000_000_000) }
            }
        }
    }

    private var tooltip: String {
        var parts = [image.model ?? "", image.size ?? "", image.seconds.map { String(format: "%.0f s", $0) } ?? ""]
            .filter { !$0.isEmpty }.joined(separator: " · ")
        if let p = image.prompt, !p.isEmpty { parts += "\n\n" + p }
        return parts
    }
}
