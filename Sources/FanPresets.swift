import Foundation

enum FanCurvePreset: String, CaseIterable {
    case quiet = "Quiet"
    case balanced = "Balanced"
    case performance = "Performance"

    var points: [FanCurvePoint] {
        let values: [(Int, Int)]
        switch self {
        case .quiet: values = [(50, 0), (65, 12), (75, 30), (85, 50), (90, 66), (95, 100)]
        case .balanced: values = [(45, 0), (60, 18), (72, 40), (84, 64), (92, 88), (95, 100)]
        case .performance: values = [(45, 15), (60, 40), (70, 65), (80, 100)]
        }
        return values.map { FanCurvePoint(temperature: $0.0, percent: $0.1) }
    }

    var plan: FanPlan { .graph(FanSensors.hottest, points: points) }
}

struct FanPreset: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
    var plan: FanPlan
}

struct FanSelection: Equatable {
    let plan: FanPlan
    var presetName: String? = nil

    var title: String {
        if let presetName { return presetName }
        return plan.sensorID == nil ? plan.summary : "Custom"
    }

    var summary: String {
        presetName != nil || plan.sensorID != nil ? title + " · " + plan.summary : plan.summary
    }
}

struct PresetStore: Codable, Equatable {
    private(set) var presets: [FanPreset] = []
    /// Same id edits in place; a new id appends. Names are trimmed and must be non-empty.
    @discardableResult mutating func save(name: String, plan: FanPlan, id: UUID? = nil) -> FanPreset? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        if let id, let i = presets.firstIndex(where: { $0.id == id }) {
            presets[i].name = name; presets[i].plan = plan
            return presets[i]
        }
        let preset = FanPreset(name: name, plan: plan)
        presets.append(preset)
        return preset
    }
    mutating func delete(_ id: UUID) { presets.removeAll { $0.id == id } }
}

/// What the form shows. Recalling a preset only fills this in; nothing is applied until the user applies it.
struct FanDraft: Equatable {
    enum Kind: String, CaseIterable { case automatic = "Automatic", fixed = "Fixed RPM", sensor = "Sensor-based" }
    enum CurveStyle: String, CaseIterable { case linear = "Linear", graph = "Graph" }
    var kind = Kind.automatic
    var rpmText = 2500.formatted()
    var sensor = FanSensors.hottest
    var curveStyle = CurveStyle.linear
    var start = 55
    var full = 85
    var graphPoints = FanCurvePreset.balanced.points
    private var preset: FanSelection?
    init() {}
    init(selection: FanSelection) { select(selection.plan, presetName: selection.presetName) }
    init(plan: FanPlan) { select(plan) }

    var rpm: Int? {
        let input = rpmText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let value = Int(input) { return value }
        // Foundation can parse a numeric prefix. Require the entire localized value to match.
        guard let value = try? Int(input, format: .number, lenient: false),
              input == value.formatted() || input == value.formatted(.number.grouping(.never)) else { return nil }
        return value
    }

    mutating func select(_ plan: FanPlan?, presetName: String? = nil) {
        if let plan {
            preset = presetName.map { FanSelection(plan: plan, presetName: $0) }
        }
        switch plan {
        case nil:
            kind = .automatic
        case let .fixed(r):
            kind = .fixed
            rpmText = r.formatted()
        case let .sensor(id, s, f):
            kind = .sensor
            curveStyle = .linear
            sensor = id
            start = s
            full = f
        case let .graph(id, points):
            kind = .sensor
            curveStyle = .graph
            sensor = id
            graphPoints = points
        }
    }

    mutating func setCurveStart(_ temperature: Int) {
        start = temperature
        full = max(full, temperature + 5)
    }

    // Adding a point divides the widest gap, leaving the shape approximately unchanged until edited.
    var graphInsertionIndex: Int? {
        guard graphPoints.count < FanCurvePoint.countRange.upperBound,
              FanPolicy.validGraph(graphPoints) else { return nil }
        func gap(at index: Int) -> Int {
            graphPoints[index].temperature - graphPoints[index - 1].temperature
        }
        return (1..<graphPoints.count).filter { gap(at: $0) > 1 }.max { gap(at: $0) < gap(at: $1) }
    }

    @discardableResult mutating func insertGraphPoint() -> Int? {
        guard let index = graphInsertionIndex else { return nil }
        let lower = graphPoints[index - 1], upper = graphPoints[index]
        let temperature = (lower.temperature + upper.temperature) / 2
        let fraction = Double(temperature - lower.temperature) / Double(upper.temperature - lower.temperature)
        let percent = lower.percent + Int((fraction * Double(upper.percent - lower.percent)).rounded())
        graphPoints.insert(.init(temperature: temperature, percent: percent), at: index)
        return index
    }

    mutating func moveGraphPoint(at index: Int, to proposed: FanCurvePoint) {
        guard graphPoints.indices.contains(index), FanPolicy.validGraph(graphPoints) else { return }
        let previous = index > 0 ? graphPoints[index - 1] : nil
        let next = index + 1 < graphPoints.count ? graphPoints[index + 1] : nil
        let minimumTemperature = previous.map { $0.temperature + 1 } ?? FanCurvePoint.temperatureRange.lowerBound
        let maximumTemperature = next.map { $0.temperature - 1 } ?? FanCurvePoint.temperatureRange.upperBound
        let minimumSpeed = previous?.percent ?? FanCurvePoint.percentRange.lowerBound
        let maximumSpeed = next?.percent ?? FanCurvePoint.percentRange.upperBound
        let point = FanCurvePoint(temperature: min(max(proposed.temperature, minimumTemperature), maximumTemperature),
                                  percent: min(max(proposed.percent, minimumSpeed), maximumSpeed))
        if graphPoints[index] != point { graphPoints[index] = point }
    }

    var selection: FanSelection? {
        guard let plan else { return nil }
        if let preset, preset.plan == plan { return preset }
        return FanSelection(plan: plan)
    }

    func matches(_ active: FanSelection?) -> Bool {
        if kind == .automatic { return active == nil }
        guard let selection else { return false }
        return selection == active
    }

    mutating func followActiveChange(from old: FanSelection?, to new: FanSelection?) {
        if matches(old) { select(new?.plan, presetName: new?.presetName) }
    }

    var plan: FanPlan? {
        switch kind {
        case .automatic: return nil
        case .fixed: return rpm.map(FanPlan.fixed)
        case .sensor:
            switch curveStyle {
            case .linear: return .sensor(sensor, start: start, full: full)
            case .graph: return .graph(sensor, points: graphPoints)
            }
        }
    }
}
