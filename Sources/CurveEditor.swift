import SwiftUI
import Charts
import Observation

/// The user's fan curve: always sorted by temperature with distinct temperatures,
/// saved between runs, with an undo stack.
@MainActor @Observable
final class CurveStore {
    static let shared = CurveStore()
    nonisolated static let defaults = [CurvePoint(temp: 40, pct: 30), CurvePoint(temp: 60, pct: 60), CurvePoint(temp: 90, pct: 100)]
    nonisolated static let tempRange = 20.0...110.0

    private(set) var points: [CurvePoint]
    private var undoStack: [[CurvePoint]] = []
    var locked = UserDefaults.standard.bool(forKey: "curveLocked") {
        didSet { UserDefaults.standard.set(locked, forKey: "curveLocked") }
    }
    var canUndo: Bool { !undoStack.isEmpty }

    init() {
        let data = UserDefaults.standard.data(forKey: "curvePoints") ?? Data()
        points = (try? JSONDecoder().decode([CurvePoint].self, from: data)) ?? Self.defaults
        if points.count < 2 { points = Self.defaults }
    }

    func checkpoint() {
        undoStack.append(points)
        if undoStack.count > 50 { undoStack.removeFirst() }
    }

    func undo() {
        guard let last = undoStack.popLast() else { return }
        points = last
        save()
    }

    func replace(with new: [CurvePoint]) {
        checkpoint()
        points = new.sorted { $0.temp < $1.temp }
        save()
    }

    /// Moves a point, keeping it at least 1 °C away from its neighbours so order never changes.
    func move(_ id: UUID, temp: Double, pct: Double) {
        guard let i = points.firstIndex(where: { $0.id == id }) else { return }
        let lo = i > 0 ? points[i - 1].temp + 1 : Self.tempRange.lowerBound
        let hi = i < points.count - 1 ? points[i + 1].temp - 1 : Self.tempRange.upperBound
        points[i].temp = Swift.min(hi, Swift.max(lo, temp.rounded()))
        points[i].pct = Swift.min(100, Swift.max(0, pct.rounded()))
        save()
    }

    @discardableResult
    func insert(temp: Double, pct: Double) -> UUID? {
        let t = temp.rounded()
        guard Self.tempRange.contains(t), !points.contains(where: { abs($0.temp - t) < 1 }) else { return nil }
        checkpoint()
        let p = CurvePoint(temp: t, pct: Swift.min(100, Swift.max(0, pct.rounded())))
        points.append(p)
        points.sort { $0.temp < $1.temp }
        save()
        return p.id
    }

    func remove(_ id: UUID) {
        guard points.count > 2 else { return }
        checkpoint()
        points.removeAll { $0.id == id }
        save()
    }

    private func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(points), forKey: "curvePoints")
    }
}

struct CurveEditor: View {
    @Environment(Agent.self) var agent
    @Environment(CurveStore.self) var store
    @State private var dragging: UUID?
    @State private var hovered: UUID?

    private var active: Bool { agent.state.fans.contains { $0.want == "curve" } }

    static let sourceNames = [("cpu", "CPU cores (average)"), ("gpu", "GPU (average)"),
                              ("top5", "Hottest 5 sensors (average)"), ("average", "All sensors (average)"),
                              ("hottest", "Single hottest sensor")]

    var body: some View {
        @Bindable var store = store
        Card {
            HStack {
                Text("Fan curve").font(.headline)
                if active { Badge(text: "curve") }
                Spacer()
                Button { store.undo(); liveApply() } label: { Image(systemName: "arrow.uturn.backward") }
                    .help("Undo").disabled(!store.canUndo)
                Toggle(isOn: $store.locked) { Image(systemName: store.locked ? "lock.fill" : "lock.open") }
                    .toggleStyle(.button).help("Lock the plot against accidental edits")
                Button("Reset") { store.replace(with: CurveStore.defaults); liveApply() }
            }
            .controlSize(.small)

            Text("Fan speed (% of each fan's min–max range) by smoothed temperature of the chosen input. Drag points to move them, click empty space to add one, double-click a point to delete it.")
                .font(.caption).foregroundStyle(.secondary)

            Picker("Follow", selection: Binding(get: { agent.state.source }, set: { agent.source = $0 })) {
                ForEach(CurveEditor.sourceNames, id: \.0) { key, label in
                    let v = agent.state.sources[key].map { String(format: " — %.0f°C", $0) } ?? " — n/a"
                    Text(label + v).tag(key)
                }
            }
            .help("Following one hottest sensor makes fans jumpy; CPU or GPU averages track real load.")

            chart

            HStack {
                Text(store.points.map { "\(Int($0.temp))°→\(Int($0.pct))%" }.joined(separator: "  "))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Spacer()
                if active { Button("Stop curve") { agent.curveOff(); agent.setAuto("all") } }
                Button(active ? "Update curve" : "Follow curve") { agent.applyCurve(store.points) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!agent.state.root)
            }
        }
    }

    private var chart: some View {
        Chart {
            ForEach(store.points) { p in
                LineMark(x: .value("°C", p.temp), y: .value("%", p.pct))
                    .interpolationMethod(.linear)
            }
            ForEach(store.points) { p in
                PointMark(x: .value("°C", p.temp), y: .value("%", p.pct))
                    .symbolSize(p.id == dragging || p.id == hovered ? 160 : 70)
                    .foregroundStyle(p.id == dragging ? Color.orange : Color.accentColor)
            }
            if let s = agent.state.smoothed {
                RuleMark(x: .value("now", s))
                    .foregroundStyle(.red.opacity(0.7))
                    .annotation(position: .top) { Text(String(format: "%.0f°C", s)).font(.caption2) }
            }
        }
        .chartXScale(domain: CurveStore.tempRange)
        .chartYScale(domain: 0...100)
        .chartXAxisLabel("°C")
        .chartYAxisLabel("%")
        .frame(height: 200)
        .chartOverlay { proxy in
            GeometryReader { geo in
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .onContinuousHover { phase in
                        if case .active(let loc) = phase { hovered = nearest(loc, proxy, geo) } else { hovered = nil }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { g in
                                guard !store.locked else { return }
                                if dragging == nil {
                                    guard let id = nearest(g.startLocation, proxy, geo) else { return }
                                    store.checkpoint()
                                    dragging = id
                                }
                                if let id = dragging, let (t, p) = value(at: g.location, proxy, geo) {
                                    store.move(id, temp: t, pct: p)
                                }
                            }
                            .onEnded { g in
                                defer { dragging = nil }
                                guard !store.locked else { return }
                                if dragging == nil, hypot(g.translation.width, g.translation.height) < 3,
                                   let (t, p) = value(at: g.location, proxy, geo) {
                                    store.insert(temp: t, pct: p)
                                }
                                liveApply()
                            }
                    )
                    .simultaneousGesture(
                        SpatialTapGesture(count: 2).onEnded { e in
                            guard !store.locked, let id = nearest(e.location, proxy, geo) else { return }
                            store.remove(id)
                            liveApply()
                        }
                    )
            }
        }
    }

    /// While a curve is running, edits take effect immediately.
    private func liveApply() {
        if active && agent.state.root { agent.applyCurve(store.points) }
    }

    private func value(at loc: CGPoint, _ proxy: ChartProxy, _ geo: GeometryProxy) -> (Double, Double)? {
        guard let frame = proxy.plotFrame else { return nil }
        let origin = geo[frame].origin
        guard let t: Double = proxy.value(atX: loc.x - origin.x),
              let p: Double = proxy.value(atY: loc.y - origin.y) else { return nil }
        return (t, p)
    }

    private func nearest(_ loc: CGPoint, _ proxy: ChartProxy, _ geo: GeometryProxy) -> UUID? {
        guard let frame = proxy.plotFrame else { return nil }
        let origin = geo[frame].origin
        var best: (UUID, CGFloat)?
        for p in store.points {
            guard let x = proxy.position(forX: p.temp), let y = proxy.position(forY: p.pct) else { continue }
            let d = hypot(x + origin.x - loc.x, y + origin.y - loc.y)
            if d < 14, d < (best?.1 ?? .infinity) { best = (p.id, d) }
        }
        return best?.0
    }
}
