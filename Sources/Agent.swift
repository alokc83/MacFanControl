import Foundation
import Observation

struct FanState: Decodable, Identifiable, Equatable {
    var name: String
    var min: Double
    var max: Double
    var actual: Double
    var target: Double
    var mode: String   // SMC mode: auto | manual | system
    var want: String   // what the app asked for: auto | manual | curve
    var id: String { name }
}

struct AgentState: Decodable, Equatable {
    var root: Bool = false
    var model: String = ""
    var fans: [FanState] = []
    var avg: Double? = nil
    var sensors: Int = 0
    var hottest: Double? = nil
    var hottestKey: String? = nil
    var smoothed: Double? = nil
    var curve: String = ""
    var msg: String = ""
    var error: String? = nil
}

/// Owns the `macfan-agent` process and the two FIFOs used to talk to it.
@MainActor @Observable
final class Agent {
    private(set) var state = AgentState()
    private(set) var connected = false
    private(set) var elevating = false
    var lastError: String?
    private(set) var rpmHistory: [[Double]] = []

    private var dir: URL?
    private var cmdHandle: FileHandle?
    private var outHandle: FileHandle?
    private var process: Process?
    private var buffer = Data()
    private var lastUpdate = Date.distantPast
    private var watchdog: Timer?

    private var agentURL: URL {
        Bundle.main.url(forAuxiliaryExecutable: "macfan-agent")
            ?? URL(fileURLWithPath: "/usr/local/bin/macfan-agent")
    }

    init() {
        watchdog = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.connected = Date().timeIntervalSince(self.lastUpdate) < 4
            }
        }
    }

    // MARK: lifecycle

    func startReadOnly() {
        stop()
        guard let (cmd, out) = makePipes() else { return }
        let p = Process()
        p.executableURL = agentURL
        p.arguments = ["--cmd", cmd.path, "--out", out.path]
        do {
            try p.run()
            process = p
        } catch {
            lastError = "Could not start agent: \(error.localizedDescription)"
        }
    }

    /// Relaunches the agent as root through the standard macOS admin password prompt.
    func enableControl() {
        guard !elevating else { return }
        elevating = true
        stop()
        guard let (cmd, out) = makePipes() else { elevating = false; return }
        let shell = [agentURL.path, "--cmd", cmd.path, "--out", out.path]
            .map(Self.shellQuote).joined(separator: " ") + " >/dev/null 2>&1 &"
        let script = "do shell script \"\(Self.appleScriptEscape(shell))\" with administrator privileges"
            + " with prompt \"MacFanControl needs administrator access to change fan speeds.\""
        let osa = Process()
        osa.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        osa.arguments = ["-e", script]
        let err = Pipe()
        osa.standardError = err
        osa.terminationHandler = { proc in
            let status = proc.terminationStatus
            let text = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            Task { @MainActor in
                self.elevating = false
                if status != 0 {
                    self.lastError = text.contains("-128") ? nil : "Authorization failed: \(text)"
                    self.startReadOnly()
                }
            }
        }
        do { try osa.run() } catch {
            elevating = false
            lastError = error.localizedDescription
            startReadOnly()
        }
    }

    func stop() {
        send("quit")
        outHandle?.readabilityHandler = nil
        try? cmdHandle?.close()
        try? outHandle?.close()
        cmdHandle = nil
        outHandle = nil
        process = nil
        buffer.removeAll()
        if let dir { try? FileManager.default.removeItem(at: dir) }
        dir = nil
        connected = false
        rpmHistory = []
    }

    // MARK: commands

    func send(_ line: String) {
        guard let cmdHandle else { return }
        try? cmdHandle.write(contentsOf: Data((line + "\n").utf8))
    }

    func setManual(_ which: String, rpm: Double) { send("manual \(which) \(Int(rpm.rounded()))") }
    func setAuto(_ which: String) { send("auto \(which)") }
    func applyCurve(_ points: [CurvePoint]) {
        let spec = points.sorted { $0.temp < $1.temp }
            .map { "\(Int($0.temp)):\(Int($0.pct))" }.joined(separator: ",")
        send("curve \(spec)")
    }
    func curveOff() { send("curve off") }

    // MARK: plumbing

    private func makePipes() -> (URL, URL)? {
        let d = FileManager.default.temporaryDirectory
            .appendingPathComponent("macfan-\(UUID().uuidString.prefix(8))")
        do {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            lastError = "Could not create pipes: \(error.localizedDescription)"
            return nil
        }
        let cmd = d.appendingPathComponent("cmd"), out = d.appendingPathComponent("out")
        guard mkfifo(cmd.path, 0o600) == 0, mkfifo(out.path, 0o600) == 0 else {
            lastError = "mkfifo failed"
            return nil
        }
        // O_RDWR never blocks on a FIFO and keeps both ends valid while the agent starts.
        // When this app exits, the kernel closes our write end; the agent sees EOF and
        // restores automatic fan control.
        let cfd = open(cmd.path, O_RDWR), ofd = open(out.path, O_RDWR)
        guard cfd >= 0, ofd >= 0 else { lastError = "open fifo failed"; return nil }
        dir = d
        cmdHandle = FileHandle(fileDescriptor: cfd, closeOnDealloc: true)
        let oh = FileHandle(fileDescriptor: ofd, closeOnDealloc: true)
        outHandle = oh
        oh.readabilityHandler = { [weak self] h in
            let data = h.availableData
            guard !data.isEmpty else { return }
            Task { @MainActor in self?.ingest(data) }
        }
        return (cmd, out)
    }

    private func ingest(_ data: Data) {
        buffer.append(data)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<nl]
            buffer.removeSubrange(buffer.startIndex...nl)
            guard let s = try? JSONDecoder().decode(AgentState.self, from: Data(line)) else { continue }
            state = s
            lastUpdate = Date()
            connected = true
            if s.root { lastError = nil }
            if rpmHistory.count != s.fans.count { rpmHistory = Array(repeating: [], count: s.fans.count) }
            for (i, f) in s.fans.enumerated() {
                rpmHistory[i].append(f.actual)
                if rpmHistory[i].count > 240 { rpmHistory[i].removeFirst() }
            }
        }
    }

    static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func appleScriptEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }
}

struct CurvePoint: Identifiable, Codable, Equatable {
    var id = UUID()
    var temp: Double
    var pct: Double
}
