import SwiftUI

// The models the DGX monitor can switch, shown on the Control tab. On/off state
// comes from the tracker's /api/models on :3737 and switching goes through that API over SSH, so the
// control token stays on the DGX.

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

struct SwapRequest {
    let modelId: String
    let stopIds: [String]
    let names: String
}

@MainActor
final class ImageStore: ObservableObject {
    @Published var models: [ImageModelInfo] = []
    @Published var busy: String?
    var main: ImageModelInfo? { models.first { $0.kind == "LLM" } }
    @Published var switching = false
    @Published var swap: SwapRequest?
    @Published var message: String?

    let sshHost  = ProcessInfo.processInfo.environment["SPARK_HOST"] ?? "nvidia-dgx-spark"
    let httpHost = ProcessInfo.processInfo.environment["SPARK_HTTP_HOST"]
        ?? ProcessInfo.processInfo.environment["SPARK_HOST"] ?? "nvidia-dgx-spark"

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
