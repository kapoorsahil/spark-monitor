import Foundation

// What the Dashboard warns about. Limits are set so normal heavy use stays quiet: the GPU often
// peaks near 90 °C under load, and a single long prompt can take several seconds to start.
struct AlertInput {
    var mainState: String?          // the main model's state in the monitor: on, loading, off, failed, missing
    var mainLabel = "Main model"
    var standIn: String?            // another server answering on the main model's port
    var serverStuck = false         // that port's server is up but has not answered for a long time
    var routerOff = false
    var gpuTemp: Double?
    var memFreeGB: Double?
    var diskFreePct: Double?
    var slowWait: Double?           // seconds, set only once waits have stayed long
}

struct SparkAlert: Equatable {
    let text: String
    let opensControl: Bool          // Control has the switch that fixes it
}

func sparkAlerts(_ i: AlertInput) -> [SparkAlert] {
    var out: [SparkAlert] = []
    func add(_ text: String, control: Bool = false) { out.append(SparkAlert(text: text, opensControl: control)) }

    if let other = i.standIn {
        add("Main model changed to \(other)", control: true)
        if i.serverStuck { add("\(other) is not responding", control: true) }
    } else if i.mainState == "off" || i.mainState == "missing" {
        add("Main model is off", control: true)
    } else if i.mainState == "failed" {
        add("\(i.mainLabel) failed to load", control: true)
    } else if i.serverStuck {
        add("\(i.mainLabel) is not responding", control: true)
    }
    if i.routerOff { add("Model router is off", control: true) }
    if let g = i.memFreeGB, g < 5 { add(String(format: "Almost out of memory: %.0f GB free", g), control: true) }
    if let t = i.gpuTemp, t >= 95 { add(String(format: "Running hot: %.0f °C", t)) }
    if let d = i.diskFreePct, d < 10 { add(String(format: "Disk almost full: %.0f%% free", d)) }
    if let w = i.slowWait { add(String(format: "Replies are slow: %.0f s wait", w)) }
    return out
}
