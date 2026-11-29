// Mac Studio Setup: one-window assistant for the onsite person.
// Checks remote-access readiness every 2 s and fixes what can be automated.
// Run with --check to print the report to stdout and exit (useful over SSH).

import SwiftUI
import AppKit

// MARK: - Shell

struct ShellResult { var status: Int32; var out: String; var err: String }

@discardableResult
func sh(_ path: String, _ args: [String] = [], timeout: TimeInterval = 5) -> ShellResult {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let o = Pipe(), e = Pipe()
    p.standardOutput = o
    p.standardError = e
    p.standardInput = FileHandle.nullDevice
    do { try p.run() } catch { return ShellResult(status: -1, out: "", err: "\(error)") }
    let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
    var errData = Data()
    let group = DispatchGroup()
    group.enter()
    DispatchQueue.global().async { errData = e.fileHandleForReading.readDataToEndOfFile(); group.leave() }
    let outData = o.fileHandleForReading.readDataToEndOfFile()
    group.wait()
    p.waitUntilExit()
    killer.cancel()
    return ShellResult(status: p.terminationStatus,
                       out: String(decoding: outData, as: UTF8.self),
                       err: String(decoding: errData, as: UTF8.self))
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var lines: [String] { components(separatedBy: "\n") }
}

func portOpen(_ port: Int) -> Bool {
    sh("/usr/bin/nc", ["-z", "-G", "1", "127.0.0.1", String(port)], timeout: 3).status == 0
}

// MARK: - Checks

enum CheckState {
    case pass, warn, progress, fail, unknown
    /// Plain-text tag for the copied report.
    var label: String {
        switch self {
        case .pass: "[ok]  "
        case .warn: "[warn]"
        case .progress: "[wait]"
        case .fail: "[todo]"
        case .unknown: "[?]   "
        }
    }
    /// Warnings (Wi-Fi only) are reported but do not block "All Done".
    var ok: Bool { self == .pass || self == .warn }
}

struct CheckResult {
    var state: CheckState = .unknown
    var detail: String = "Checking…"
}

enum Fix {
    case settings(url: String, button: String, hint: String)
    case admin(button: String, hint: String)
    case tailscale(hint: String)
}

enum CheckID: Int, CaseIterable, Identifiable {
    case ethernet, fileVault, ssh, screenSharing, power, tailscale
    var id: Int { rawValue }

    var title: String {
        switch self {
        case .ethernet: "Connected by Ethernet cable"
        case .fileVault: "FileVault turned off"
        case .ssh: "Remote Login turned on"
        case .screenSharing: "Remote Management turned on"
        case .power: "Never sleeps, restarts after a power cut"
        case .tailscale: "Tailscale connected"
        }
    }

    var fix: Fix {
        switch self {
        case .ethernet:
            .settings(url: "x-apple.systempreferences:com.apple.Network-Settings.extension",
                      button: "Open Network",
                      hint: "Plug an Ethernet cable from the router into the back of the Mac Studio.")
        case .fileVault:
            .settings(url: "x-apple.systempreferences:com.apple.preference.security?FileVault",
                      button: "Open Settings",
                      hint: "Click “Turn Off…” next to FileVault, enter your password, keep the Mac on until it finishes.")
        case .ssh:
            .settings(url: "x-apple.systempreferences:com.apple.preferences.sharing?Services_RemoteLogin",
                      button: "Open Sharing",
                      hint: "Turn on “Remote Login”, click ⓘ, turn on “Allow full disk access for remote users”.")
        case .screenSharing:
            .settings(url: "x-apple.systempreferences:com.apple.preferences.sharing?Services_ARDService",
                      button: "Open Sharing",
                      hint: "Turn on “Remote Management”, tick every box in the window that appears, click OK.")
        case .power:
            .admin(button: "Apply",
                   hint: "Click Apply and enter your Mac password. Nothing else to do.")
        case .tailscale:
            .tailscale(hint: "Paste the key the team sent you (it starts with tskey-auth-), click Connect, enter your Mac password.")
        }
    }
}

struct ProbeResult {
    var results: [CheckID: CheckResult] = [:]
    var tsIP = ""
    var tsName = ""
    var lanIP = ""
}

enum Probe {
    static let tsDaemonPlist = "/Library/LaunchDaemons/com.tailscale.tailscaled.plist"
    static let tsCLIs = ["/usr/local/bin/tailscale",
                         "/opt/homebrew/bin/tailscale",
                         "/Applications/Tailscale.app/Contents/MacOS/Tailscale"]

    static func run() -> ProbeResult {
        var r = ProbeResult()
        let group = DispatchGroup()
        let lock = NSLock()
        func job(_ work: @escaping () -> Void) {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async { work(); group.leave() }
        }
        job { let (c, ip) = network(); lock.lock(); r.results[.ethernet] = c; r.lanIP = ip; lock.unlock() }
        job { let c = fileVault(); lock.lock(); r.results[.fileVault] = c; lock.unlock() }
        job { let c = ssh(); lock.lock(); r.results[.ssh] = c; lock.unlock() }
        job { let c = screenSharing(); lock.lock(); r.results[.screenSharing] = c; lock.unlock() }
        job { let c = power(); lock.lock(); r.results[.power] = c; lock.unlock() }
        job {
            let (c, ip, name) = tailscale()
            lock.lock(); r.results[.tailscale] = c; r.tsIP = ip; r.tsName = name; lock.unlock()
        }
        group.wait()
        return r
    }

    /// Hardware port name per device, from `networksetup -listallhardwareports`.
    static func hardwarePorts() -> [(name: String, device: String)] {
        var ports: [(String, String)] = []
        var name: String?
        for line in sh("/usr/sbin/networksetup", ["-listallhardwareports"]).out.lines {
            if line.hasPrefix("Hardware Port:") {
                name = String(line.dropFirst("Hardware Port:".count)).trimmed
            } else if line.hasPrefix("Device:"), let n = name {
                ports.append((n, String(line.dropFirst("Device:".count)).trimmed))
                name = nil
            }
        }
        return ports
    }

    static func isWired(_ name: String) -> Bool {
        let skip = ["Wi-Fi", "AirPort", "Bluetooth", "Thunderbolt Bridge", "iPhone", "iPad"]
        if skip.contains(where: { name.contains($0) }) { return false }
        // Bare "Thunderbolt 1..n" ports are bridge members, not Ethernet.
        if name.range(of: #"^Thunderbolt \d+$"#, options: .regularExpression) != nil { return false }
        return true
    }

    static func activeIPv4(_ device: String) -> String? {
        guard sh("/sbin/ifconfig", [device]).out.contains("status: active") else { return nil }
        let ip = sh("/usr/sbin/ipconfig", ["getifaddr", device]).out.trimmed
        return ip.isEmpty ? nil : ip
    }

    static func network() -> (CheckResult, String) {
        let ports = hardwarePorts()
        for p in ports where isWired(p.name) {
            if let ip = activeIPv4(p.device) {
                return (CheckResult(state: .pass, detail: "\(p.name) (\(p.device)) · \(ip)"), ip)
            }
        }
        for p in ports where p.name.contains("Wi-Fi") {
            if let ip = activeIPv4(p.device) {
                return (CheckResult(state: .warn,
                                    detail: "Wi-Fi only (\(ip))"), ip)
            }
        }
        return (CheckResult(state: .fail, detail: "Not connected to any network"), "")
    }

    static func fileVault() -> CheckResult {
        let out = sh("/usr/bin/fdesetup", ["status"]).out
        if out.contains("Decryption in progress") {
            let pct = out.range(of: #"Percent completed = [\d.]+"#, options: .regularExpression)
                .map { String(out[$0]).replacingOccurrences(of: "Percent completed = ", with: "") }
            return CheckResult(state: .progress,
                               detail: "Turning off\(pct.map { ", \($0)% done" } ?? "")")
        }
        if out.contains("Deferred") || out.contains("will be enabled") {
            return CheckResult(state: .fail, detail: "Set to turn on at the next restart")
        }
        if out.contains("FileVault is Off") { return CheckResult(state: .pass, detail: "Off") }
        if out.contains("FileVault is On") { return CheckResult(state: .fail, detail: "On") }
        return CheckResult(state: .unknown, detail: out.trimmed.isEmpty ? "Could not read status." : out.trimmed)
    }

    static func ssh() -> CheckResult {
        portOpen(22) ? CheckResult(state: .pass, detail: "On (port 22)")
                     : CheckResult(state: .fail, detail: "Off")
    }

    static func screenSharing() -> CheckResult {
        guard portOpen(5900) else {
            return CheckResult(state: .fail, detail: "Off")
        }
        let ard = sh("/usr/bin/pgrep", ["-x", "ARDAgent"]).status == 0
        return CheckResult(state: .pass,
                           detail: ard ? "Remote Management on (port 5900)"
                                       : "Screen Sharing on (port 5900)")
    }

    static func power() -> CheckResult {
        var values: [String: String] = [:]
        for line in sh("/usr/bin/pmset", ["-g"]).out.lines {
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            if parts.count >= 2 { values[String(parts[0])] = String(parts[1]) }
        }
        let wanted = [("sleep", "0"), ("disksleep", "0"), ("autorestart", "1")]
        let wrong = wanted.filter { values[$0.0] != $0.1 }
            .map { "\($0.0)=\(values[$0.0] ?? "missing")" }
        return wrong.isEmpty
            ? CheckResult(state: .pass, detail: "sleep 0 · disksleep 0 · autorestart 1")
            : CheckResult(state: .fail, detail: "Not set: " + wrong.joined(separator: ", "))
    }

    static func tailscale() -> (CheckResult, String, String) {
        guard let cli = tsCLIs.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            return (CheckResult(state: .fail, detail: "Not installed"), "", "")
        }
        let daemon = FileManager.default.fileExists(atPath: tsDaemonPlist)
        let variant = daemon ? "starts before login" : "Tailscale app, team must enable Unattended mode"
        let r = sh(cli, ["status", "--json"], timeout: 4)
        guard let data = r.out.data(using: .utf8),
              let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (CheckResult(state: .fail, detail: "Installed, not running"), "", "")
        }
        let state = j["BackendState"] as? String ?? "?"
        let me = j["Self"] as? [String: Any]
        let ip = (me?["TailscaleIPs"] as? [String] ?? []).first { $0.hasPrefix("100.") } ?? ""
        let name = (me?["DNSName"] as? String ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "."))
        switch state {
        case "Running" where !ip.isEmpty:
            return (CheckResult(state: .pass, detail: "Online · \(ip) · \(variant)"), ip, name)
        case "NeedsLogin":
            return (CheckResult(state: .fail, detail: "Installed, waiting for the key"), "", "")
        case "Starting":
            return (CheckResult(state: .progress, detail: "Connecting"), ip, name)
        case "NeedsMachineAuth":
            return (CheckResult(state: .fail, detail: "Waiting for the team to approve this Mac"), ip, name)
        default:
            return (CheckResult(state: .fail, detail: "Not connected (\(state))"), ip, name)
        }
    }
}

struct MachineInfo {
    var user = NSUserName()
    var fullName = NSFullUserName()
    var computerName = sh("/usr/sbin/scutil", ["--get", "ComputerName"]).out.trimmed
    var macOS = ProcessInfo.processInfo.operatingSystemVersionString
    var serial: String = {
        let out = sh("/usr/sbin/ioreg", ["-rd1", "-c", "IOPlatformExpertDevice"]).out
        for line in out.lines where line.contains("IOPlatformSerialNumber") {
            return line.components(separatedBy: "\"").dropLast().last ?? ""
        }
        return ""
    }()
}

func report(_ p: ProbeResult, _ info: MachineInfo) -> String {
    let done = CheckID.allCases.allSatisfy { p.results[$0]?.state.ok == true }
    var s = "Mac Studio setup report (\(done ? "ready" : "not finished"))\n"
    s += "Tailscale IP:   \(p.tsIP.isEmpty ? "-" : p.tsIP)\n"
    s += "Tailscale name: \(p.tsName.isEmpty ? "-" : p.tsName)\n"
    s += "macOS user:     \(info.user) (\(info.fullName))\n"
    s += "Computer name:  \(info.computerName)\n"
    s += "Serial number:  \(info.serial)\n"
    s += "macOS:          \(info.macOS)\n"
    s += "LAN IP:         \(p.lanIP.isEmpty ? "-" : p.lanIP)\n"
    if !p.tsIP.isEmpty {
        s += "SSH:            ssh \(info.user)@\(p.tsIP)\n"
        s += "Screen Sharing: vnc://\(p.tsIP)\n"
    }
    s += "Checklist:\n"
    for id in CheckID.allCases {
        let r = p.results[id] ?? CheckResult()
        s += "\(r.state.label) \(id.title): \(r.detail)\n"
    }
    let f = ISO8601DateFormatter()
    f.timeZone = .current
    s += "Time: \(f.string(from: Date()))"
    return s
}

// MARK: - Model

final class Model: ObservableObject {
    @Published var probe = ProbeResult()
    @Published var busy: CheckID?
    @Published var notes: [CheckID: String] = [:]
    @Published var authKey: String
    @Published var copied = false
    @Published var selected: CheckID?
    let hostname: String
    let info = MachineInfo()
    private var probing = false
    private var timer: Timer?

    init() {
        let args = CommandLine.arguments
        func arg(_ name: String) -> String? {
            guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        let env = ProcessInfo.processInfo.environment
        authKey = arg("--authkey") ?? env["TS_AUTHKEY"] ?? ""
        hostname = arg("--hostname") ?? env["TS_HOSTNAME"] ?? ""
        refresh()
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    var allDone: Bool { CheckID.allCases.allSatisfy { probe.results[$0]?.state.ok == true } }
    var passCount: Int { CheckID.allCases.filter { probe.results[$0]?.state.ok == true }.count }
    var summary: String { report(probe, info) }

    func refresh() {
        guard !probing else { return }
        probing = true
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Probe.run()
            DispatchQueue.main.async {
                self.probe = p
                self.probing = false
            }
        }
    }

    func open(_ id: CheckID, url: String) {
        if let u = URL(string: url) { NSWorkspace.shared.open(u) }
        notes[id] = nil
    }

    func copySummary() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(summary, forType: .string)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.copied = false }
    }

    func fixPower() {
        runHelper(.power, ["power"], prompt: "Mac Studio Setup needs your password to change power settings.")
    }

    func connectTailscale() {
        let key = authKey.trimmed
        guard key.hasPrefix("tskey-") else {
            notes[.tailscale] = "That does not look like a Tailscale key (it starts with tskey-auth-)."
            return
        }
        guard let res = Bundle.main.resourcePath else { return }
        // Hand the key over in a private file so it never appears in a process list.
        let keyFile = NSTemporaryDirectory() + "ts-authkey-\(UUID().uuidString)"
        FileManager.default.createFile(atPath: keyFile, contents: Data(key.utf8),
                                       attributes: [.posixPermissions: 0o600])
        runHelper(.tailscale, ["tailscale", res, keyFile, hostname],
                  prompt: "Mac Studio Setup needs your password to install Tailscale.") {
            try? FileManager.default.removeItem(atPath: keyFile)
        }
    }

    /// Runs Resources/helper.sh as root through the standard macOS password dialog.
    private func runHelper(_ id: CheckID, _ args: [String], prompt: String, cleanup: (() -> Void)? = nil) {
        guard busy == nil, let helper = Bundle.main.path(forResource: "helper", ofType: "sh") else { return }
        busy = id
        notes[id] = nil
        let script = [
            "on run argv",
            "set cmd to \"/bin/bash\"",
            "repeat with a in argv",
            "set cmd to cmd & \" \" & quoted form of (a as text)",
            "end repeat",
            "do shell script cmd with prompt \"\(prompt)\" with administrator privileges",
            "end run",
        ]
        let osaArgs = script.flatMap { ["-e", $0] } + [helper] + args
        DispatchQueue.global(qos: .userInitiated).async {
            let r = sh("/usr/bin/osascript", osaArgs, timeout: 300)
            cleanup?()
            DispatchQueue.main.async {
                self.busy = nil
                if r.status != 0 {
                    let msg = r.err.trimmed
                        .replacingOccurrences(of: #"^.*execution error: "#, with: "", options: .regularExpression)
                        .replacingOccurrences(of: #" \(-?\d+\)$"#, with: "", options: .regularExpression)
                    self.notes[id] = msg.contains("User canceled") ? "Cancelled." : "Failed: \(msg)"
                }
                self.refresh()
            }
        }
    }
}

// MARK: - UI

extension CheckState {
    var color: Color {
        switch self {
        case .pass: .green
        case .warn: .orange
        case .progress, .fail, .unknown: .secondary
        }
    }
}

extension Model {
    /// The one step the person should work on: their pick, else the first unfinished one.
    var activeStep: CheckID? {
        let open = CheckID.allCases.filter { probe.results[$0].map { !$0.state.ok && $0.state != .unknown } ?? false }
        if let s = selected, open.contains(s) { return s }
        return open.first
    }
}

struct StatusIcon: View {
    let state: CheckState
    let active: Bool

    var body: some View {
        Group {
            switch state {
            case .pass: Image(systemName: "checkmark.circle.fill")
            case .warn: Image(systemName: "exclamationmark.circle.fill")
            case .progress: ProgressView().controlSize(.small)
            case .fail: Image(systemName: active ? "circle.circle" : "circle")
            case .unknown: Image(systemName: "circle.dotted")
            }
        }
        .font(.system(size: 18))
        .foregroundStyle(active && state == .fail ? Color.accentColor : state.color)
        .frame(width: 22, height: 22)
    }
}

struct StepRow: View {
    @ObservedObject var model: Model
    let id: CheckID

    var body: some View {
        let r = model.probe.results[id] ?? CheckResult()
        let active = model.activeStep == id
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                StatusIcon(state: r.state, active: active)
                VStack(alignment: .leading, spacing: 2) {
                    Text(id.title)
                        .font(.system(size: 13, weight: active ? .semibold : .regular))
                        .foregroundStyle(r.state == .pass ? .secondary : .primary)
                    Text("Now: \(r.detail)")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                Spacer()
                if !active && !r.state.ok && r.state != .unknown {
                    Image(systemName: "chevron.right").font(.system(size: 11)).foregroundStyle(.tertiary)
                        .frame(height: 22)
                }
            }
            .padding(.vertical, 10)
            .padding(.horizontal, 14)
            .contentShape(Rectangle())
            .onTapGesture { if !r.state.ok { model.selected = id } }

            if active { nextStep(r) }
            if r.state == .warn && id == .ethernet {
                Text("Recommended: plug an Ethernet cable from the router into the back of the Mac Studio.")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .padding(.leading, 48).padding(.trailing, 14).padding(.bottom, 10)
            }
        }
        .background(active ? Color.accentColor.opacity(0.06) : Color.clear)
    }

    @ViewBuilder private func nextStep(_ r: CheckResult) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Next step").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
            Text(r.state == .progress ? "Nothing to do. Keep the Mac on; this updates by itself." : hint)
                .font(.system(size: 13))
                .fixedSize(horizontal: false, vertical: true)
            if r.state != .progress {
                HStack(spacing: 8) {
                    if case .tailscale = id.fix {
                        SecureField("tskey-auth-…", text: $model.authKey)
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 320)
                    }
                    actionButton
                }
            }
            if let note = model.notes[id] {
                Text(note).font(.system(size: 12)).foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.leading, 48)
        .padding(.trailing, 14)
        .padding(.bottom, 14)
    }

    private var hint: String {
        switch id.fix {
        case .settings(_, _, let h), .admin(_, let h), .tailscale(let h): h
        }
    }

    @ViewBuilder private var actionButton: some View {
        if model.busy == id {
            ProgressView().controlSize(.small).padding(.horizontal, 12)
        } else {
            switch id.fix {
            case .settings(let url, let title, _):
                Button(title) { model.open(id, url: url) }
                    .buttonStyle(.borderedProminent)
            case .admin(let title, _):
                Button(title) { model.fixPower() }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.busy != nil)
            case .tailscale:
                Button("Connect") { model.connectTailscale() }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.busy != nil || model.authKey.trimmed.isEmpty)
            }
        }
    }
}

struct ContentView: View {
    @StateObject var model = Model()

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            header
            if model.allDone { donePanel }
            VStack(spacing: 0) {
                ForEach(CheckID.allCases) { id in
                    StepRow(model: model, id: id)
                    if id != CheckID.allCases.last { Divider().padding(.leading, 48) }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.2)))
            if !model.allDone {
                HStack {
                    Text("Stuck? Copy the status and send it to the team.")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                    Spacer()
                    Button(model.copied ? "Copied" : "Copy status") { model.copySummary() }
                        .controlSize(.small)
                }
            }
        }
        .padding(24)
        .frame(width: 600)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Set up remote access").font(.system(size: 20, weight: .semibold))
            Text(model.allDone
                 ? "Everything is ready."
                 : "Finish each step below. The list checks itself every 2 seconds.")
                .font(.system(size: 13)).foregroundStyle(.secondary)
            HStack(spacing: 10) {
                ProgressView(value: Double(model.passCount), total: Double(CheckID.allCases.count))
                Text("\(model.passCount) of \(CheckID.allCases.count)")
                    .font(.system(size: 12)).monospacedDigit().foregroundStyle(.secondary)
            }
        }
    }

    private var donePanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Send this to the team").font(.system(size: 13, weight: .semibold))
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
                GridRow {
                    Text("Tailscale IP").foregroundStyle(.secondary)
                    Text(model.probe.tsIP).font(.system(size: 13, design: .monospaced)).textSelection(.enabled)
                }
                GridRow {
                    Text("Mac user").foregroundStyle(.secondary)
                    Text(model.info.user).font(.system(size: 13, design: .monospaced)).textSelection(.enabled)
                }
            }
            .font(.system(size: 13))
            Button(model.copied ? "Copied" : "Copy report") { model.copySummary() }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            Text("Send your Mac password separately, not in the same message.")
                .font(.system(size: 12)).foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.06)))
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.activate(ignoringOtherApps: true)
    }
}

@main
struct SetupApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

    init() {
        if CommandLine.arguments.contains("--check") {
            print(report(Probe.run(), MachineInfo()))
            exit(0)
        }
    }

    var body: some Scene {
        WindowGroup("Mac Studio Setup") { ContentView() }
            .windowResizability(.contentSize)
    }
}
