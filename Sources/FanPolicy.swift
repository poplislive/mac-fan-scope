import Foundation

// Pure control policy shared by the app, the signed helper and the software checks.
// No hardware access lives here.
enum FanSensors {
    static let hottest = "hottest"
    static let all: [(id: String, name: String)] = [
        ("Te05", "CPU efficiency 1"), ("Te09", "CPU efficiency 3"),
        ("Tp01", "CPU performance 1"), ("Tp05", "CPU performance 2"), ("Tp09", "CPU performance 3"),
        ("Tp0D", "CPU performance 4"), ("Tp0V", "CPU performance 5"), ("Tp0Y", "CPU performance 6"),
        ("Tg0G", "GPU sensor 1"), ("Tg0H", "GPU sensor 2"), ("Tg0K", "GPU sensor 3"), ("Tg0L", "GPU sensor 4"),
        ("Tm0p", "Memory proximity")]
    static func isSupported(_ id: String) -> Bool { id == hottest || all.contains { $0.id == id } }
    static func name(_ id: String) -> String {
        id == hottest ? "Hottest sensor" : all.first { $0.id == id }?.name ?? id
    }
}

struct FanCurvePoint: Codable, Equatable {
    static let countRange = 2...8
    static let temperatureRange = 20...105
    static let percentRange = 0...100

    var temperature: Int
    var percent: Int
}

enum FanPlan: Codable, Equatable {
    case fixed(Int)
    case sensor(String, start: Int, full: Int)
    case graph(String, points: [FanCurvePoint])

    var sensorID: String? {
        switch self {
        case .fixed: return nil
        case let .sensor(id, _, _), let .graph(id, _): return id
        }
    }

    var summary: String {
        switch self {
        case let .fixed(rpm): return "Fixed \(rpm) RPM"
        case let .sensor(id, s, f): return "\(FanSensors.name(id)) · \(s)–\(f)°C"
        case let .graph(id, points):
            guard let first = points.first, let last = points.last else { return "Graph curve" }
            return "\(FanSensors.name(id)) · \(points.count) points (\(first.temperature)–\(last.temperature)°C)"
        }
    }
}

struct FanTelemetry: Equatable {
    var mode: Int, minimum: Int, maximum: Int, target: Int
    var measured: Double
    var temps: [String: Double]
    var automatic: Bool { mode == 0 || mode == 3 }
    var hottest: Double? { temps.values.max() }
    /// What the fan is effectively doing now; the reference for "is this a decrease?".
    var current: Int { max(target, Int(measured.rounded())) }
}

enum FanRefusal: Error, Equatable, CustomStringConvertible {
    case externalControl, noTelemetry, unsupportedSensor, badCurve, badGraph, sensorUnavailable, noTemperature
    case outOfRange(Int, Int)
    case unsafeDecrease(requested: Int, current: Int, celsius: Int)
    var description: String {
        switch self {
        case .externalControl:
            return "Another controller (for example Macs Fan Control) holds the fan in Manual. Return it to Automatic there first; Mac Fan Scope will not override it."
        case .noTelemetry: return "Fan telemetry could not be read."
        case .unsupportedSensor: return "That temperature sensor is not supported."
        case .badCurve: return "Start must be 20–90°C and full speed at least 5°C higher (up to 105°C)."
        case .badGraph: return "Use 2–8 points from 20–105°C and 0–100%. Temperatures must rise from point to point and fan speeds must stay level or rise."
        case .sensorUnavailable: return "The selected sensor has no valid reading right now."
        case .noTemperature: return "No temperature sensor is readable, so lowering the fan is refused. Raising it is still allowed."
        case let .outOfRange(lo, hi): return "This Mac's fan accepts \(lo)–\(hi) RPM."
        case let .unsafeDecrease(r, c, t):
            return "Refused: the Mac is at \(t)°C and the fan is running \(c) RPM; \(r) RPM would lower cooling. Choose \(c) RPM or more, or go back to Automatic."
        }
    }
}

enum FanPolicy {
    static let hotDecreaseLimit = 70.0            // at or above this, lowering the fan is refused
    static let floorStart = 80.0, floorFull = 95.0 // safety floor ramps from minimum to maximum RPM

    static func curve(_ temp: Double, start: Double, full: Double, minimum: Int, maximum: Int) -> Int {
        guard temp.isFinite, full > start else { return minimum }
        let f = max(0, min(1, (temp - start) / (full - start)))
        return Int((Double(minimum) + f * Double(maximum - minimum)).rounded(.up))
    }
    static func validGraph(_ points: [FanCurvePoint]) -> Bool {
        guard FanCurvePoint.countRange.contains(points.count),
              points.allSatisfy({
                  FanCurvePoint.temperatureRange.contains($0.temperature) && FanCurvePoint.percentRange.contains($0.percent)
              }) else { return false }
        return zip(points, points.dropFirst()).allSatisfy {
            $0.temperature < $1.temperature && $0.percent <= $1.percent
        }
    }

    private static func graphRPM(_ temperature: Double, points: [FanCurvePoint], minimum: Int, maximum: Int) -> Int? {
        guard temperature.isFinite, validGraph(points), let first = points.first, let last = points.last else { return nil }
        let percent: Double
        if temperature <= Double(first.temperature) {
            percent = Double(first.percent)
        } else if let (lower, upper) = zip(points, points.dropFirst()).first(where: { temperature <= Double($1.temperature) }) {
            let fraction = (temperature - Double(lower.temperature)) / Double(upper.temperature - lower.temperature)
            percent = Double(lower.percent) + fraction * Double(upper.percent - lower.percent)
        } else {
            percent = Double(last.percent)
        }
        return minimum + Int((percent * Double(maximum - minimum) / 100).rounded(.up))
    }
    /// Independent of the selected plan and sensor: the hottest sensor of all can always raise the fan.
    static func safetyFloor(_ hot: Double?, minimum: Int, maximum: Int) -> Int {
        guard let hot else { return minimum }
        return curve(hot, start: floorStart, full: floorFull, minimum: minimum, maximum: maximum)
    }
    static func validate(_ plan: FanPlan, _ t: FanTelemetry) throws {
        if let id = plan.sensorID, !FanSensors.isSupported(id) { throw FanRefusal.unsupportedSensor }
        switch plan {
        case let .fixed(rpm):
            guard (t.minimum...t.maximum).contains(rpm) else { throw FanRefusal.outOfRange(t.minimum, t.maximum) }
        case let .sensor(_, s, f):
            guard (20...90).contains(s), f >= s + 5, f <= 105 else { throw FanRefusal.badCurve }
        case let .graph(_, points):
            guard validGraph(points) else { throw FanRefusal.badGraph }
        }
    }
    /// Target the plan wants right now, after the safety floor. Nil only when a sensor plan has no temperature at all.
    static func desired(_ plan: FanPlan, _ t: FanTelemetry) -> (rpm: Int, note: String?)? {
        let hot = t.hottest
        var note: String?
        let selectedTemperature: Double?
        if let id = plan.sensorID, id != FanSensors.hottest {
            selectedTemperature = t.temps[id] ?? hot
            if t.temps[id] == nil { note = "Selected sensor unavailable; following the hottest sensor." }
        } else {
            selectedTemperature = hot
        }
        var rpm: Int
        switch plan {
        case let .fixed(r): rpm = r
        case let .sensor(_, s, f):
            guard let temp = selectedTemperature else { return nil }
            rpm = curve(temp, start: Double(s), full: Double(f), minimum: t.minimum, maximum: t.maximum)
        case let .graph(_, points):
            guard let temp = selectedTemperature,
                  let target = graphRPM(temp, points: points, minimum: t.minimum, maximum: t.maximum) else { return nil }
            rpm = target
        }
        let floor = safetyFloor(hot, minimum: t.minimum, maximum: t.maximum)
        if floor > rpm { rpm = floor; note = "Temperature safety floor is raising the fan above the selected plan." }
        return (min(max(rpm, t.minimum), t.maximum), note)
    }
}

struct FanHelperStatus: Codable, Equatable {
    var active = false
    var plan: FanPlan?
    var requested: Int?
    var note: String?
    var released: String?        // why control last went back to macOS
    var recoveryFailed = false
}

/// One manual session. The helper ticks it; it never writes anything itself.
struct FanGovernor {
    enum Decision: Equatable { case hold, set(Int, String?), restore(String), stepAside(String) }
    let plan: FanPlan
    private(set) var lastTarget: Int
    private(set) var note: String?
    private var lastDecrease: ContinuousClock.Instant
    private var blind = 0

    init(plan: FanPlan, telemetry t: FanTelemetry, now: ContinuousClock.Instant) throws {
        guard t.automatic else { throw FanRefusal.externalControl }
        try FanPolicy.validate(plan, t)
        if let id = plan.sensorID, id != FanSensors.hottest, t.temps[id] == nil {
            throw FanRefusal.sensorUnavailable
        }
        guard let d = FanPolicy.desired(plan, t) else { throw FanRefusal.sensorUnavailable }
        if d.rpm < t.current - 50 {   // only decreases need temperature knowledge; increases never do
            guard let hot = t.hottest else { throw FanRefusal.noTemperature }
            if hot >= FanPolicy.hotDecreaseLimit {
                throw FanRefusal.unsafeDecrease(requested: d.rpm, current: t.current, celsius: Int(hot.rounded()))
            }
        }
        self.plan = plan; lastTarget = d.rpm; note = d.note; lastDecrease = now
    }

    mutating func next(_ t: FanTelemetry?, now: ContinuousClock.Instant) -> Decision {
        guard let t else { return blindTick("Fan telemetry is unreadable.") }
        guard t.mode == 1 else { return .stepAside("The fan left Manual outside Mac Fan Scope (wake, or another app).") }
        guard abs(t.target - lastTarget) <= 2 else {
            return .stepAside("Another app changed the fan target; Mac Fan Scope stepped aside.")
        }
        guard t.hottest != nil, let d = FanPolicy.desired(plan, t) else {
            return blindTick("No temperature sensor is readable.")
        }
        blind = 0
        note = d.note
        // Anti-oscillation: 100 RPM deadband, decreases at most every 5 s and 300 RPM at a time.
        if d.rpm >= lastTarget + 100 || (d.rpm > lastTarget && d.rpm == t.maximum) { return .set(d.rpm, d.note) }
        if (d.rpm <= lastTarget - 100 || (d.rpm < lastTarget && d.rpm == t.minimum)),
           now - lastDecrease >= .seconds(5) {
            return .set(max(d.rpm, lastTarget - 300, t.minimum), d.note)
        }
        return .hold
    }
    mutating func accepted(_ target: Int, now: ContinuousClock.Instant) {
        if target < lastTarget { lastDecrease = now }
        lastTarget = target
    }
    private mutating func blindTick(_ why: String) -> Decision {
        blind += 1
        return blind >= 3 ? .restore(why) : .hold
    }
}
