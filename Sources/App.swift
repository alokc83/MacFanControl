import SwiftUI
import Charts

@main
struct MacFanControlApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @State private var agent = Agent()

    var body: some Scene {
        Window("MacFanControl", id: "main") {
            ContentView()
                .environment(agent)
                .onAppear { AppDelegate.agent = agent; if !agent.connected { agent.startReadOnly() } }
        }
        .defaultSize(width: 560, height: 720)

        MenuBarExtra {
            MenuContent().environment(agent)
        } label: {
            Image(systemName: "fan")
            if let f = agent.state.fans.first { Text("\(Int(f.actual))") }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor static var agent: Agent?
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    @MainActor func applicationWillTerminate(_ notification: Notification) {
        // Tells the agent to restore automatic control. Even without this, the agent
        // sees EOF on its command pipe when we exit and restores on its own.
        AppDelegate.agent?.stop()
    }
}

// MARK: - Menu bar

struct MenuContent: View {
    @Environment(Agent.self) var agent
    @Environment(\.openWindow) var openWindow
    var body: some View {
        ForEach(agent.state.fans) { f in
            Text("\(f.name): \(Int(f.actual)) RPM · \(f.want.uppercased())")
        }
        if let h = agent.state.hottest { Text(String(format: "Hottest %.1f°C", h)) }
        Divider()
        Button("All Fans Auto") { agent.setAuto("all"); agent.curveOff() }.disabled(!agent.state.root)
        Button("Full Blast") {
            for (i, f) in agent.state.fans.enumerated() { agent.setManual("\(i)", rpm: f.max) }
        }.disabled(!agent.state.root)
        Divider()
        Button("Open MacFanControl…") { openWindow(id: "main"); NSApp.activate(ignoringOtherApps: true) }
        Button("Quit (restore auto)") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}

// MARK: - Main window

struct ContentView: View {
    @Environment(Agent.self) var agent
    @AppStorage("linked") private var linked = true

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                if let e = agent.state.error { Banner(text: e, color: .red) }
                if let e = agent.lastError { Banner(text: e, color: .orange) }
                if !agent.state.msg.isEmpty && agent.state.root { Banner(text: agent.state.msg, color: .secondary) }
                if agent.state.fans.count > 1 {
                    Toggle("Link fans (adjust all together)", isOn: $linked).disabled(!agent.state.root)
                }
                ForEach(Array(agent.state.fans.enumerated()), id: \.offset) { i, f in
                    FanCard(index: i, fan: f, linked: linked,
                            history: i < agent.rpmHistory.count ? agent.rpmHistory[i] : [])
                }
                ThermalsCard()
                CurveEditor()
                Text("Fans return to automatic control when MacFanControl quits.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .padding(20)
        }
        .frame(minWidth: 480, minHeight: 500)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text("MacFanControl").font(.largeTitle.bold())
                Text(agent.state.model.isEmpty ? "Connecting…" : agent.state.model)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if agent.state.root {
                Label("Control enabled", systemImage: "lock.open.fill")
                    .foregroundStyle(.green)
            } else {
                Button {
                    agent.enableControl()
                } label: {
                    Label(agent.elevating ? "Waiting…" : "Enable Control", systemImage: "lock.fill")
                }
                .buttonStyle(.borderedProminent)
                .disabled(agent.elevating)
                .help("Fan speeds can only be changed as administrator. Reading never needs it.")
            }
            Circle().fill(agent.connected ? .green : .red).frame(width: 8, height: 8)
                .help(agent.connected ? "Live" : "Agent not responding")
        }
    }
}

struct Banner: View {
    let text: String
    let color: Color
    var body: some View {
        Text(text).font(.callout).padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }
}

struct Card<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 10) { content }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
    }
}

// MARK: - Fan

struct FanCard: View {
    @Environment(Agent.self) var agent
    let index: Int
    let fan: FanState
    let linked: Bool
    let history: [Double]
    @State private var slider: Double = 0
    @State private var editing = false

    private var which: String { linked ? "all" : "\(index)" }

    private func apply(_ rpm: Double) {
        if linked {
            agent.setManualLinked(fraction: (rpm - fan.min) / Swift.max(1, fan.max - fan.min))
        } else {
            agent.setManual("\(index)", rpm: rpm)
        }
    }

    var body: some View {
        Card {
            HStack {
                Text(fan.name).font(.headline)
                Badge(text: fan.want == "auto" && fan.mode != "auto" ? fan.mode : fan.want)
                Spacer()
                Text("min \(Int(fan.min)) · max \(Int(fan.max))").font(.caption).foregroundStyle(.secondary)
            }
            HStack(alignment: .firstTextBaseline) {
                Text("\(Int(fan.actual))").font(.system(size: 40, weight: .semibold, design: .rounded))
                    .monospacedDigit().contentTransition(.numericText())
                Text("RPM").foregroundStyle(.secondary)
                Spacer()
                Text("target \(Int(fan.target))").foregroundStyle(.secondary).monospacedDigit()
            }
            ProgressView(value: max(0, min(1, (fan.actual - fan.min) / max(1, fan.max - fan.min))))
                .tint(.accentColor)

            if history.count > 1 {
                Chart(Array(history.enumerated()), id: \.offset) { i, v in
                    AreaMark(x: .value("t", i), y: .value("rpm", v))
                        .foregroundStyle(.linearGradient(colors: [.accentColor.opacity(0.35), .clear],
                                                         startPoint: .top, endPoint: .bottom))
                    LineMark(x: .value("t", i), y: .value("rpm", v))
                }
                .chartXAxis(.hidden)
                .chartYScale(domain: 0...max(fan.max, 1))
                .frame(height: 60)
            }

            Picker("Mode", selection: Binding(
                get: { fan.want },
                set: { new in
                    switch new {
                    case "auto": agent.curveOff(); agent.setAuto(which)
                    case "manual": apply(max(fan.actual, fan.min))
                    default: break
                    }
                })) {
                Text("Auto").tag("auto")
                Text("Manual").tag("manual")
                if fan.want == "curve" { Text("Curve").tag("curve") }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(!agent.state.root)

            if fan.want == "manual" {
                HStack {
                    Slider(value: $slider, in: fan.min...max(fan.max, fan.min + 1), step: 50) { e in
                        editing = e
                        if !e { apply(slider) }
                    }
                    Text("\(Int(slider))").monospacedDigit().frame(width: 50, alignment: .trailing)
                }
                HStack {
                    Button("Min") { slider = fan.min; apply(fan.min) }
                    Button("−500") { slider = max(fan.min, slider - 500); apply(slider) }
                    Button("+500") { slider = min(fan.max, slider + 500); apply(slider) }
                    Button("Max") { slider = fan.max; apply(fan.max) }
                }
                .controlSize(.small)
            }
        }
        .onAppear { slider = fan.target }
        .onChange(of: fan.target) { _, t in if !editing { slider = t } }
    }
}

struct Badge: View {
    let text: String
    var body: some View {
        let color: Color = switch text {
        case "manual": .orange
        case "curve": .purple
        case "system": .gray
        default: .green
        }
        Text(text.uppercased()).font(.caption2.bold())
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(color.opacity(0.2), in: Capsule())
            .foregroundStyle(color)
    }
}

// MARK: - Thermals

struct ThermalsCard: View {
    @Environment(Agent.self) var agent
    var body: some View {
        Card {
            Text("Thermals").font(.headline)
            HStack(spacing: 24) {
                stat("Average", agent.state.avg)
                stat("Hottest", agent.state.hottest, sub: agent.state.hottestKey)
                stat("Curve input", agent.state.smoothed)
                VStack(alignment: .leading) {
                    Text("\(agent.state.sensors)").font(.title2.bold()).monospacedDigit()
                    Text("sensors").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func stat(_ label: String, _ v: Double?, sub: String? = nil) -> some View {
        VStack(alignment: .leading) {
            Text(v.map { String(format: "%.1f°C", $0) } ?? "—").font(.title2.bold()).monospacedDigit()
            Text(sub.map { "\(label) (\($0))" } ?? label).font(.caption).foregroundStyle(.secondary)
        }
    }
}

// MARK: - Curve

struct CurveEditor: View {
    @Environment(Agent.self) var agent
    @AppStorage("curvePoints") private var stored: Data = Data()
    @State private var points: [CurvePoint] = []

    private var active: Bool { agent.state.fans.contains { $0.want == "curve" } }

    var body: some View {
        Card {
            HStack {
                Text("Fan curve").font(.headline)
                if active { Badge(text: "curve") }
                Spacer()
                Button("Reset") { points = Self.defaults; save() }.controlSize(.small)
            }
            Text("Fan speed (% of each fan's min–max range) by smoothed temperature of the chosen input.")
                .font(.caption).foregroundStyle(.secondary)
            Picker("Follow", selection: Binding(get: { agent.state.source }, set: { agent.source = $0 })) {
                ForEach(CurveEditor.sourceNames, id: \.0) { key, label in
                    let v = agent.state.sources[key].map { String(format: " — %.0f°C", $0) } ?? " — n/a"
                    Text(label + v).tag(key)
                }
            }
            .help("Following one hottest sensor makes fans jumpy; CPU or GPU averages track real load.")

            Chart {
                ForEach(points.sorted { $0.temp < $1.temp }) { p in
                    LineMark(x: .value("°C", p.temp), y: .value("%", p.pct))
                    PointMark(x: .value("°C", p.temp), y: .value("%", p.pct))
                }
                if let s = agent.state.smoothed {
                    RuleMark(x: .value("now", s))
                        .foregroundStyle(.red.opacity(0.7))
                        .annotation(position: .top) { Text(String(format: "%.0f°C", s)).font(.caption2) }
                }
            }
            .chartXScale(domain: 20...110)
            .chartYScale(domain: 0...100)
            .frame(height: 160)

            ForEach($points) { $p in
                HStack {
                    Stepper(value: $p.temp, in: 20...110, step: 1) {
                        Text("\(Int(p.temp))°C").monospacedDigit().frame(width: 50, alignment: .leading)
                    }
                    Stepper(value: $p.pct, in: 0...100, step: 5) {
                        Text("\(Int(p.pct))%").monospacedDigit().frame(width: 44, alignment: .leading)
                    }
                    Spacer()
                    Button(role: .destructive) { points.removeAll { $0.id == p.id } } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .disabled(points.count <= 2)
                }
            }
            HStack {
                Button("Add point") {
                    let last = points.max { $0.temp < $1.temp }
                    points.append(CurvePoint(temp: min(110, (last?.temp ?? 50) + 5), pct: min(100, (last?.pct ?? 50) + 5)))
                }
                Spacer()
                if active {
                    Button("Stop curve") { agent.curveOff() }
                }
                Button(active ? "Update curve" : "Follow curve") { save(); agent.applyCurve(points) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!agent.state.root || points.count < 2)
            }
        }
        .onAppear {
            points = (try? JSONDecoder().decode([CurvePoint].self, from: stored)) ?? Self.defaults
        }
        .onChange(of: points) { _, _ in save() }
    }

    private func save() { stored = (try? JSONEncoder().encode(points)) ?? Data() }

    static let sourceNames = [("cpu", "CPU cores (average)"), ("gpu", "GPU (average)"),
                              ("top5", "Hottest 5 sensors (average)"), ("average", "All sensors (average)"),
                              ("hottest", "Single hottest sensor")]

    static let defaults = [CurvePoint(temp: 40, pct: 30), CurvePoint(temp: 60, pct: 60), CurvePoint(temp: 90, pct: 100)]
}
