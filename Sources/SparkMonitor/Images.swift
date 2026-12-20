import SwiftUI
import AppKit

// Image generation through LiteLLM (img-qwen, img-h3), sent via the token tracker's proxy on :8001 so each
// image is counted in its /api/images. On/off state comes from the tracker's /api/models on :3737; switching
// goes through that API too, but over SSH so the control token stays on the DGX.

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

private struct GenReply: Codable {
    struct Item: Codable { let b64_json: String }
    let data: [Item]
}

struct ImageModelStats: Codable {
    let model: String?
    let today: Int
    let week: Int
    let total: Int
    let avgSec: Double?
}

struct ImageStats: Codable {
    let today: Int
    let week: Int
    let total: Int
    let models: [ImageModelStats]
}

struct SwapRequest {
    let modelId: String
    let stopIds: [String]
    let names: String
}

let imageSizes: [(label: String, value: String)] = [
    ("Square", "1024x1024"),
    ("Portrait", "832x1216"),
    ("Landscape", "1216x832"),
]

@MainActor
final class ImageStore: ObservableObject {
    @Published var models: [ImageModelInfo] = []
    @Published var busy: String?
    @Published var selected = "img-qwen"
    @Published var prompt = ""
    @Published var size = "1024x1024"
    @Published var seed = ""
    @Published var generatingSince: Date?
    @Published var switching = false
    @Published var swap: SwapRequest?
    @Published var message: String?
    @Published var current: URL?
    @Published var recent: [URL] = []
    @Published var stats: ImageStats?

    let sshHost  = ProcessInfo.processInfo.environment["SPARK_HOST"] ?? "nvidia-dgx-spark"
    let httpHost = ProcessInfo.processInfo.environment["SPARK_HTTP_HOST"]
        ?? ProcessInfo.processInfo.environment["SPARK_HOST"] ?? "nvidia-dgx-spark"
    let outDir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Pictures/Spark Images", isDirectory: true)

    private var apiKey: String?
    private var thumbs: [URL: NSImage] = [:]

    init() { loadRecent() }

    var imageModels: [ImageModelInfo] { models.filter { $0.kind == "Image" } }
    var selectedModel: ImageModelInfo? { models.first { $0.id == selected } }
    var generating: Bool { generatingSince != nil }

    func refreshModels() async {
        guard let url = URL(string: "http://\(httpHost):3737/api/models") else { return }
        var req = URLRequest(url: url); req.timeoutInterval = 4
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let reply = try? JSONDecoder().decode(ModelsReply.self, from: data) else { return }
        models = reply.models
        busy = reply.busy
    }

    func refreshStats() async {
        guard let url = URL(string: "http://\(httpHost):3737/api/images") else { return }
        var req = URLRequest(url: url); req.timeoutInterval = 4
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let reply = try? JSONDecoder().decode(ImageStats.self, from: data) else { return }
        stats = reply
    }

    func stats(for id: String) -> ImageModelStats? { stats?.models.first { $0.model == id } }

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

    // MARK: Generation

    func generate() {
        guard let model = selectedModel, model.state == "on", !generating else { return }
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        message = nil
        generatingSince = Date()
        let seedValue = Int(seed.trimmingCharacters(in: .whitespaces))
        let size = self.size
        Task {
            defer { generatingSince = nil }
            do {
                let key = try await imageKey()
                var payload: [String: Any] = ["model": model.id, "prompt": text, "size": size, "n": 1]
                if let seedValue { payload["seed"] = seedValue }
                guard let url = URL(string: "http://\(httpHost):8001/v1/images/generations") else { return }
                let started = Date()
                var req = URLRequest(url: url)
                req.httpMethod = "POST"
                req.timeoutInterval = 900
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
                req.httpBody = try JSONSerialization.data(withJSONObject: payload)
                let (data, resp) = try await URLSession.shared.data(for: req)
                let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                guard status == 200, let reply = try? JSONDecoder().decode(GenReply.self, from: data),
                      let first = reply.data.first, let png = Data(base64Encoded: first.b64_json) else {
                    if status == 401 { apiKey = nil }
                    message = "Generation failed: " + (errorText(data) ?? "HTTP \(status)")
                    return
                }
                let seconds = Date().timeIntervalSince(started)
                let file = try save(png: png, model: model, prompt: text, size: size, seed: seedValue, seconds: seconds)
                current = file
                loadRecent()
                message = String(format: "Done in %.0f s", seconds)
                await refreshStats()
            } catch {
                message = "Generation failed: \(error.localizedDescription)"
            }
        }
    }

    private func imageKey() async throws -> String {
        if let apiKey { return apiKey }
        let host = sshHost
        let out = await Task.detached {
            runSSH(host: host, command: "cat ~/Developer/DGX/dgx-services/image/.litellm-image-key", timeout: 15)
        }.value
        guard let key = out?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else {
            throw NSError(domain: "SparkImages", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "could not read the image key over SSH"])
        }
        apiKey = key
        return key
    }

    // LiteLLM wraps errors as {"error": {"message": ...}}; the image server's own are {"detail": ...}.
    private func errorText(_ data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let err = obj["error"] as? [String: Any], let msg = err["message"] { return "\(msg)" }
        return obj["detail"].map { "\($0)" }
    }

    private func save(png: Data, model: ImageModelInfo, prompt: String, size: String, seed: Int?, seconds: Double?) throws -> URL {
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"
        let base = "\(f.string(from: Date()))-\(model.id)"
        let file = outDir.appendingPathComponent(base + ".png")
        try png.write(to: file)
        let meta = "model: \(model.label)\nsize: \(size)\nseed: \(seed.map(String.init) ?? "random")\n" +
            "seconds: \(seconds.map { String(format: "%.1f", $0) } ?? "?")\n\n\(prompt)\n"
        try? meta.write(to: outDir.appendingPathComponent(base + ".txt"), atomically: true, encoding: .utf8)
        return file
    }

    func promptFor(_ url: URL) -> String? {
        guard let text = try? String(contentsOf: url.deletingPathExtension().appendingPathExtension("txt"), encoding: .utf8),
              let range = text.range(of: "\n\n") else { return nil }
        return String(text[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func loadRecent() {
        let files = (try? FileManager.default.contentsOfDirectory(at: outDir, includingPropertiesForKeys: nil)) ?? []
        recent = Array(files.filter { $0.pathExtension == "png" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }.prefix(12))
        if current == nil { current = recent.first }
    }

    func thumbnail(_ url: URL) -> NSImage? {
        if let t = thumbs[url] { return t }
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 600,
              ] as CFDictionary) else { return nil }
        let img = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        thumbs[url] = img
        return img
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

// MARK: - View

struct ImagesView: View {
    @ObservedObject var images: ImageStore

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                modelPicker
                modelStatus
                statsRow
                promptBox
                controls
                if let msg = images.message {
                    Text(msg)
                        .font(.system(size: 12))
                        .foregroundColor(msg.hasPrefix("Done") ? Theme.textMuted : Theme.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                result
                recentStrip
            }
            .padding(.horizontal, 18).padding(.vertical, 14)
        }
        .task {
            while !Task.isCancelled {
                await images.refreshModels()
                await images.refreshStats()
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }

    private func stateColor(_ s: String) -> Color {
        switch s {
        case "on": return Theme.green
        case "loading": return Theme.amber
        case "failed", "missing": return Theme.red
        default: return Theme.textMuted
        }
    }

    var modelPicker: some View {
        HStack(spacing: 8) {
            ForEach(images.imageModels) { m in
                Button(action: { images.selected = m.id; images.swap = nil }) {
                    HStack(spacing: 7) {
                        Circle().fill(stateColor(m.state)).frame(width: 7, height: 7)
                        Text(m.label).font(.system(size: 13, weight: images.selected == m.id ? .semibold : .regular))
                    }
                    .foregroundColor(images.selected == m.id ? Theme.textPrimary : Theme.textMuted)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 9)
                        .fill(images.selected == m.id ? Theme.surfaceStrong : Theme.surface))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder var modelStatus: some View {
        if images.models.isEmpty {
            Text("Can't reach the DGX monitor on :3737.")
                .font(.system(size: 12)).foregroundColor(Theme.textMuted)
        } else if let m = images.selectedModel {
            if let swap = images.swap, swap.modelId == m.id {
                VStack(alignment: .leading, spacing: 8) {
                    Text(swap.names).font(.system(size: 12)).foregroundColor(Theme.amber)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button("Stop them and start \(m.label)") { images.turnOn(m.id, stopFirst: swap.stopIds) }
                        Button("Cancel") { images.swap = nil }
                    }.controlSize(.small)
                }
            } else {
                HStack(spacing: 8) {
                    Text(statusText(m)).font(.system(size: 12)).foregroundColor(Theme.textMuted)
                    Spacer()
                    if images.switching || images.busy != nil {
                        ProgressView().scaleEffect(0.5).frame(width: 16, height: 16)
                    } else if m.state == "off" || m.state == "failed" {
                        Button("Turn on") { images.turnOn(m.id) }.controlSize(.small)
                    }
                }
            }
        }
    }

    @ViewBuilder var statsRow: some View {
        if let st = images.stats(for: images.selected) {
            HStack(spacing: 0) {
                statCell("\(st.today)", "today")
                statCell("\(st.week)", "7 days")
                statCell("\(st.total)", "all time")
                statCell(st.avgSec.map { String(format: "%.0f s", $0) } ?? "—", "per image")
            }
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 9).fill(Theme.surface))
        }
    }

    private func statCell(_ value: String, _ label: String) -> some View {
        VStack(spacing: 2) {
            Text(value).font(.system(size: 15, weight: .semibold).monospacedDigit()).foregroundColor(Theme.textPrimary)
            Text(label).font(.system(size: 10)).foregroundColor(Theme.textMuted)
        }
        .frame(maxWidth: .infinity)
    }

    private func statusText(_ m: ImageModelInfo) -> String {
        let load = m.id == "img-h3" ? "~13 min" : "~3 min"
        switch m.state {
        case "on": return m.id == "img-h3" ? "Ready · fixed 6 steps" : "Ready"
        case "loading": return "Loading, takes \(load)"
        case "failed": return "Failed to load, see docker logs \(m.id)"
        case "missing": return "Container missing on the DGX"
        default: return "Off · ~\(m.needGb) GB, loads in \(load)"
        }
    }

    var promptBox: some View {
        ZStack(alignment: .topLeading) {
            if images.prompt.isEmpty {
                Text("Describe the image…")
                    .font(.system(size: 13)).foregroundColor(Theme.textMuted)
                    .padding(.horizontal, 12).padding(.vertical, 9)
            }
            TextEditor(text: $images.prompt)
                .font(.system(size: 13))
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 7).padding(.vertical, 8)
        }
        .frame(height: 74)
        .background(RoundedRectangle(cornerRadius: 9).fill(Theme.surface))
    }

    var controls: some View {
        HStack(spacing: 10) {
            Picker("", selection: $images.size) {
                ForEach(imageSizes, id: \.value) { Text($0.label).tag($0.value) }
            }
            .labelsHidden().pickerStyle(.segmented).frame(width: 210)
            TextField("Seed", text: $images.seed)
                .textFieldStyle(.roundedBorder).frame(width: 64)
            Spacer()
            if let since = images.generatingSince {
                TimelineView(.periodic(from: since, by: 1)) { ctx in
                    HStack(spacing: 6) {
                        ProgressView().scaleEffect(0.5).frame(width: 14, height: 14)
                        Text("\(Int(ctx.date.timeIntervalSince(since))) s")
                            .font(.system(size: 12, design: .monospaced)).foregroundColor(Theme.textMuted)
                    }
                }
            } else {
                Button("Generate") { images.generate() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(images.selectedModel?.state != "on"
                              || images.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    @ViewBuilder var result: some View {
        if let url = images.current, let img = images.thumbnail(url) {
            VStack(alignment: .leading, spacing: 6) {
                Image(nsImage: img)
                    .resizable().aspectRatio(contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: 240)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .onTapGesture { NSWorkspace.shared.open(url) }
                    .help("Open in Preview")
                HStack(spacing: 12) {
                    Text(url.lastPathComponent).font(.system(size: 11)).foregroundColor(Theme.textMuted).lineLimit(1)
                    Spacer()
                    if let p = images.promptFor(url) {
                        Button("Reuse prompt") { images.prompt = p }.buttonStyle(.link).font(.system(size: 11))
                    }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        .buttonStyle(.link).font(.system(size: 11))
                }
            }
        }
    }

    @ViewBuilder var recentStrip: some View {
        if images.recent.count > 1 {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(images.recent, id: \.self) { url in
                        if let t = images.thumbnail(url) {
                            Image(nsImage: t)
                                .resizable().aspectRatio(contentMode: .fill)
                                .frame(width: 52, height: 52)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                                .overlay(RoundedRectangle(cornerRadius: 6)
                                    .stroke(images.current == url ? Theme.green : Color.clear, lineWidth: 2))
                                .onTapGesture { images.current = url }
                        }
                    }
                }
            }
        }
    }
}
