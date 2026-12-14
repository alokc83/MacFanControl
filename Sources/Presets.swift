import Foundation

enum Preset: String, CaseIterable, Identifiable {
    case auto, silent, balanced, performance, max

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: "Automatic (macOS)"
        case .silent: "Silent"
        case .balanced: "Balanced"
        case .performance: "Performance"
        case .max: "Max"
        }
    }

    var detail: String {
        switch self {
        case .auto: "macOS manages the fans"
        case .silent: "Quiet until things get hot"
        case .balanced: "The default macfan curve"
        case .performance: "Cooler, louder"
        case .max: "All fans at full speed"
        }
    }

    /// Curve points (°C, % of each fan's range); nil for presets that are not curves.
    var points: [CurvePoint]? {
        switch self {
        case .silent: [.init(temp: 55, pct: 0), .init(temp: 75, pct: 30), .init(temp: 90, pct: 70), .init(temp: 100, pct: 100)]
        case .balanced: CurveStore.defaults
        case .performance: [.init(temp: 40, pct: 45), .init(temp: 60, pct: 75), .init(temp: 80, pct: 100)]
        case .auto, .max: nil
        }
    }

    @MainActor func apply(agent: Agent, curve: CurveStore) {
        switch self {
        case .auto:
            agent.curveOff()
            agent.setAuto("all")
        case .max:
            agent.curveOff()
            agent.setManualLinked(fraction: 1)
        default:
            guard let pts = points else { return }
            curve.replace(with: pts)
            agent.applyCurve(curve.points)
        }
    }
}
