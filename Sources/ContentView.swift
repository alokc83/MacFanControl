import SwiftUI
import Charts

struct ContentView: View {
    @Environment(Agent.self) var agent
    @Environment(CurveStore.self) var curve
    @AppStorage("linked") private var linked = true
    @AppStorage(Prefs.keepOnQuit) private var keepOnQuit = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                if let e = agent.state.error { Banner(text: e, color: .red) }
                if let e = agent.lastError { Banner(text: e, color: .orange) }
                if !agent.state.msg.isEmpty && agent.state.root { Banner(text: agent.state.msg, color: .secondary) }
                presets
                if agent.state.fans.count > 1 {
                    Toggle("Link fans (same % of each fan's range)", isOn: $linked).disabled(!agent.state.root)
                }
                ForEach(Array(agent.state.fans.enumerated()), id: \.offset) { i, f in
                    FanCard(index: i, fan: f, linked: linked,
                            history: i < agent.rpmHistory.count ? agent.rpmHistory[i] : [])
                }
                ThermalsCard()
                CurveEditor()
                SensorList()
                Text(keepOnQuit
                     ? "Fan settings stay as they are when MacFanControl quits (change in Settings)."
                     : "Fans return to automatic control when MacFanControl quits.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .padding(20)
        }
        .frame(minWidth: 500, minHeight: 520)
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
                .help(agent.connected ? "Live" : "Helper not responding")
        }
    }

    private var presets: some View {
        HStack(spacing: 8) {
            ForEach(Preset.allCases) { p in
                Button { p.apply(agent: agent, curve: curve) } label: {
                    Text(p == .auto ? "Auto" : p.title).frame(maxWidth: .infinity)
                }
                .help(p.detail)
            }
        }
        .controlSize(.large)
        .disabled(!agent.state.root)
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

// MARK: - Fan

struct FanCard: View {
    @Environment(Agent.self) var agent
    let index: Int
    let fan: FanState
    let linked: Bool
    let history: [Double]
    @State private var slider: Double = 0
    @State private var editing = false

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
            ProgressView(value: Swift.max(0, Swift.min(1, (fan.actual - fan.min) / Swift.max(1, fan.max - fan.min))))

            if history.count > 1 {
                Chart(Array(history.enumerated()), id: \.offset) { i, v in
                    AreaMark(x: .value("t", i), y: .value("rpm", v))
                        .foregroundStyle(.linearGradient(colors: [.accentColor.opacity(0.35), .clear],
                                                         startPoint: .top, endPoint: .bottom))
                    LineMark(x: .value("t", i), y: .value("rpm", v))
                }
                .chartXAxis(.hidden)
                .chartYScale(domain: 0...Swift.max(fan.max, 1))
                .frame(height: 60)
            }

            Picker("Mode", selection: Binding(
                get: { fan.want },
                set: { new in
                    switch new {
                    case "auto": agent.curveOff(); agent.setAuto(linked ? "all" : "\(index)")
                    case "manual": apply(Swift.max(fan.actual, fan.min))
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
                    Slider(value: $slider, in: fan.min...Swift.max(fan.max, fan.min + 1), step: 50) { e in
                        editing = e
                        if !e { apply(slider) }
                    }
                    Text("\(Int(slider))").monospacedDigit().frame(width: 50, alignment: .trailing)
                }
                HStack {
                    Button("Min") { slider = fan.min; apply(fan.min) }
                    Button("−500") { slider = Swift.max(fan.min, slider - 500); apply(slider) }
                    Button("+500") { slider = Swift.min(fan.max, slider + 500); apply(slider) }
                    Button("Max") { slider = fan.max; apply(fan.max) }
                }
                .controlSize(.small)
            }
        }
        .onAppear { slider = fan.target }
        .onChange(of: fan.target) { _, t in if !editing { slider = t } }
    }
}

// MARK: - Thermals

struct ThermalsCard: View {
    @Environment(Agent.self) var agent
    var body: some View {
        Card {
            Text("Thermals").font(.headline)
            HStack(spacing: 24) {
                stat("CPU", agent.state.sources["cpu"])
                stat("GPU", agent.state.sources["gpu"])
                stat("Average", agent.state.avg)
                stat("Curve input", agent.state.smoothed)
                VStack(alignment: .leading) {
                    Text("\(agent.state.sensors)").font(.title2.bold()).monospacedDigit()
                    Text("sensors").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func stat(_ label: String, _ v: Double?) -> some View {
        VStack(alignment: .leading) {
            Text(v.map { String(format: "%.1f°C", $0) } ?? "—").font(.title2.bold()).monospacedDigit()
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
    }
}

// MARK: - Sensors

struct SensorList: View {
    @Environment(Agent.self) var agent
    @AppStorage("showSensors") private var expanded = false

    var body: some View {
        Card {
            DisclosureGroup(isExpanded: $expanded) {
                VStack(spacing: 6) {
                    ForEach(agent.state.top) { s in
                        HStack {
                            VStack(alignment: .leading, spacing: 0) {
                                Text(SensorNames.name(for: s.key))
                                Text(s.key).font(.caption2.monospaced()).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if let h = agent.sensorHistory[s.key], h.count > 1 {
                                Chart(Array(h.enumerated()), id: \.offset) { i, v in
                                    LineMark(x: .value("t", i), y: .value("°C", v))
                                }
                                .chartXAxis(.hidden).chartYAxis(.hidden)
                                .chartYScale(domain: .automatic(includesZero: false))
                                .frame(width: 120, height: 24)
                            }
                            Text(String(format: "%.1f°C", s.t)).monospacedDigit().frame(width: 64, alignment: .trailing)
                                .foregroundStyle(s.t >= 95 ? .red : s.t >= 80 ? .orange : .primary)
                        }
                    }
                }
                .padding(.top, 6)
            } label: {
                Text("Hottest sensors").font(.headline)
            }
        }
    }
}

enum SensorNames {
    /// Best-effort names for SMC temperature keys by prefix. Apple does not document these;
    /// the raw key is always shown underneath.
    private static let prefixes: [(String, String)] = [
        ("Tp", "CPU performance core"), ("Te", "CPU efficiency core"), ("TC", "CPU"),
        ("Tg", "GPU"), ("TG", "GPU"), ("Tm", "Memory"), ("TM", "Memory"),
        ("TB", "Battery"), ("TW", "Wi-Fi"), ("TH", "SSD"), ("TN", "Neural Engine"),
        ("TA", "Ambient / airflow"), ("Ta", "Ambient / airflow"), ("Ts", "Chassis surface"),
        ("TP", "Power supply"), ("TV", "Voltage regulator"), ("Tf", "Thermal zone"),
        ("TR", "Charger"), ("TI", "Thunderbolt / I/O"), ("TS", "SoC"),
    ]

    static func name(for key: String) -> String {
        prefixes.first { key.hasPrefix($0.0) }?.1 ?? "Sensor"
    }
}
