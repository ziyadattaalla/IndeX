
import AppKit
import CoreWLAN
import Foundation

enum LowPowerModeOption: String, Sendable {
    case always
    case batteryOnly
    case off
}

enum SystemAction: Sendable {
    case wifi(enable: Bool)
    case darkMode(enable: Bool?)
    case lowPowerMode(mode: LowPowerModeOption)
    case volume(percent: Int)
    case mute(Bool)
    case lockScreen
    case openPane(String)
}

@MainActor
final class SystemController {
    static let shared = SystemController()
    private init() {}

    func execute(_ action: SystemAction) async -> (success: Bool, message: String) {
        switch action {
        case .wifi(let enable):
            return await setWifi(enabled: enable)

        case .darkMode(let enable):
            let script: String
            if let enable {
                script = "tell application \"System Events\" to tell appearance preferences to set dark mode to \(enable ? "true" : "false")"
            } else {
                script = "tell application \"System Events\" to tell appearance preferences to set dark mode to not dark mode"
            }
            let ok = await runOsascript(script)
            if ok {
                let msg = enable == true ? "Dark Mode enabled" : (enable == false ? "Light Mode enabled" : "Toggled Dark Mode")
                return (true, msg)
            }
            return (false, "Could not toggle Dark Mode")

        case .lowPowerMode(let mode):
            let cmd: String
            switch mode {
            case .always: cmd = "/usr/bin/pmset -a lowpowermode 1"
            case .batteryOnly: cmd = "/usr/bin/pmset -b lowpowermode 1"
            case .off: cmd = "/usr/bin/pmset -a lowpowermode 0"
            }
            let ok = await runOsascript("do shell script \"\(cmd)\" with administrator privileges")
            if ok {
                return (true, mode == .off ? "Low Power Mode off" : "Low Power Mode updated")
            }
            _ = openSettingsPane(named: "battery")
            return (false, "Opened Battery Settings")

        case .volume(let percent):
            let clamped = max(0, min(100, percent))
            let ok = await runOsascript("set volume output volume \(clamped)")
            return ok ? (true, "Volume \(clamped)%") : (false, "Could not change volume")

        case .mute(let muted):
            let ok = await runOsascript("set volume output muted \(muted ? "true" : "false")")
            return ok ? (true, muted ? "Muted" : "Unmuted") : (false, "Could not change mute")

        case .lockScreen:
            let ok = await runProcess(executable: "/usr/bin/pmset", arguments: ["displaysleepnow"])
            return ok.status == 0 ? (true, "Display sleeping") : (false, "Could not lock display")

        case .openPane(let pane):
            if openSettingsPane(named: pane) {
                return (true, "Opened \(pane.capitalized) Settings")
            }
            return (false, "Could not open \(pane) Settings")
        }
    }

    private func setWifi(enabled: Bool) async -> (Bool, String) {
        if let iface = CWWiFiClient.shared().interface() {
            do {
                try iface.setPower(enabled)
                return (true, enabled ? "Wi-Fi turned on" : "Wi-Fi turned off")
            } catch {
                // Fall back to networksetup below
            }
        }

        let portList = await runProcess(executable: "/usr/sbin/networksetup", arguments: ["-listallhardwareports"])
        let device = extractWifiDevice(from: portList.output) ?? "en0"
        let stateArg = enabled ? "on" : "off"
        let result = await runProcess(executable: "/usr/sbin/networksetup", arguments: ["-setairportpower", device, stateArg])

        if result.status == 0 {
            return (true, enabled ? "Wi-Fi turned on" : "Wi-Fi turned off")
        }
        _ = openSettingsPane(named: "wifi")
        return (false, "Opened Wi-Fi Settings")
    }

    @discardableResult
    func openSettingsPane(named raw: String) -> Bool {
        let lower = raw.lowercased()
        let urlString: String
        if lower.contains("wifi") || lower.contains("wi-fi") {
            urlString = "x-apple.systempreferences:com.apple.wifi-settings.extension"
        } else if lower.contains("bluetooth") {
            urlString = "x-apple.systempreferences:com.apple.BluetoothSettings"
        } else if lower.contains("battery") || lower.contains("power") {
            urlString = "x-apple.systempreferences:com.apple.Battery-Settings.extension"
        } else if lower.contains("sound") || lower.contains("audio") {
            urlString = "x-apple.systempreferences:com.apple.Sound-Settings.extension"
        } else if lower.contains("display") || lower.contains("screen") {
            urlString = "x-apple.systempreferences:com.apple.Displays-Settings.extension"
        } else if lower.contains("privacy") || lower.contains("security") {
            urlString = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension"
        } else {
            urlString = "x-apple.systempreferences:"
        }
        guard let url = URL(string: urlString) else { return false }
        return NSWorkspace.shared.open(url)
    }

    private func extractWifiDevice(from output: String) -> String? {
        var matchedWifi = false
        for line in output.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("Hardware Port:") &&
                (trimmed.localizedCaseInsensitiveContains("Wi-Fi") || trimmed.localizedCaseInsensitiveContains("AirPort")) {
                matchedWifi = true
            } else if matchedWifi && trimmed.hasPrefix("Device:") {
                return trimmed.replacingOccurrences(of: "Device:", with: "").trimmingCharacters(in: .whitespaces)
            } else if trimmed.isEmpty {
                matchedWifi = false
            }
        }
        return nil
    }

    private func runOsascript(_ script: String) async -> Bool {
        let res = await runProcess(executable: "/usr/bin/osascript", arguments: ["-e", script])
        return res.status == 0
    }

    private func runProcess(executable: String, arguments: [String]) async -> (status: Int32, output: String) {
        await Task.detached(priority: .userInitiated) {
            let pipe = Pipe()
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.standardOutput = pipe
            process.standardError = pipe
            do {
                try process.run()
                process.waitUntilExit()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                let out = String(data: data, encoding: .utf8) ?? ""
                return (process.terminationStatus, out)
            } catch {
                return (-1, error.localizedDescription)
            }
        }.value
    }
}
