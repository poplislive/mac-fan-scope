import Foundation

// Software checks for the control policy. No hardware is touched.
var count = 0
func check(_ ok: Bool, _ what: String, line: Int = #line) {
    guard ok else { fputs("FAILED line \(line): \(what)\n", stderr); exit(1) }
    count += 1
}
func refused(_ expected: FanRefusal, _ f: () throws -> Void, line: Int = #line) {
    do { try f(); fputs("FAILED line \(line): expected \(expected)\n", stderr); exit(1) }
    catch { check(error as? FanRefusal == expected, "refusal \(expected) got \(error)", line: line) }
}
let now = ContinuousClock().now
func tele(mode: Int = 0, target: Int = 1000, measured: Double = 1000, _ temps: [String: Double] = ["Tp01": 50, "Tg0G": 45]) -> FanTelemetry {
    .init(mode: mode, minimum: 1000, maximum: 4900, target: target, measured: measured, temps: temps)
}

// Target selection
check(FanPolicy.curve(55, start: 55, full: 85, minimum: 1000, maximum: 4900) == 1000, "at start = min")
check(FanPolicy.curve(70, start: 55, full: 85, minimum: 1000, maximum: 4900) == 2950, "midpoint")
check(FanPolicy.curve(120, start: 55, full: 85, minimum: 1000, maximum: 4900) == 4900, "capped to hardware max")
check(FanPolicy.curve(.nan, start: 55, full: 85, minimum: 1000, maximum: 4900) == 1000, "NaN safe")
let selected = FanPlan.sensor("Tg0G", start: 40, full: 80)
check(FanPolicy.desired(selected, tele())!.rpm == 1000 + Int((5.0/40 * 3900).rounded(.up)), "uses the selected sensor")
check(FanPolicy.desired(.sensor("hottest", start: 40, full: 80), tele(["Tp01": 60, "Tg0G": 45]))!.rpm == 2950, "hottest sensor id follows the hottest reading")
check(FanPolicy.desired(.fixed(3000), tele())!.rpm == 3000, "fixed target")
refused(.outOfRange(1000, 4900)) { _ = try FanGovernor(plan: .fixed(900), telemetry: tele(), now: now) }
refused(.outOfRange(1000, 4900)) { _ = try FanGovernor(plan: .fixed(5000), telemetry: tele(), now: now) }
refused(.unsupportedSensor) { _ = try FanGovernor(plan: .sensor("Zzzz", start: 40, full: 80), telemetry: tele(), now: now) }
refused(.badCurve) { _ = try FanGovernor(plan: .sensor("Tp01", start: 80, full: 82), telemetry: tele(), now: now) }

// Missing / stale sensors
refused(.sensorUnavailable) { _ = try FanGovernor(plan: .sensor("Tp0Y", start: 40, full: 80), telemetry: tele(), now: now) }
var g = try FanGovernor(plan: .sensor("Tg0G", start: 40, full: 80), telemetry: tele(), now: now)
var running = tele(mode: 1, target: g.lastTarget, measured: 1200, ["Tp01": 78])   // selected sensor gone, CPU hot
if case let .set(rpm, note) = g.next(running, now: now) {
    check(rpm > g.lastTarget && note != nil, "falls back to hottest sensor and says so")
} else { check(false, "expected fallback set") }
var cool = try FanGovernor(plan: .fixed(2000), telemetry: tele(), now: now)
running = tele(mode: 1, target: 2000, measured: 2000, [:])
check(cool.next(nil, now: now) == .hold && cool.next(running, now: now) == .hold, "two blind ticks hold")
if case .restore = cool.next(running, now: now) { check(true, "") } else { check(false, "third blind tick returns to Automatic") }
refused(.noTemperature) { _ = try FanGovernor(plan: .fixed(1100), telemetry: tele(target: 2000, measured: 2000, [:]), now: now) }
_ = try FanGovernor(plan: .fixed(4000), telemetry: tele(target: 2000, measured: 2000, [:]), now: now) // raising needs no sensors

// Cool selected sensor cannot hide a hot system
g = try FanGovernor(plan: .sensor("Tg0G", start: 40, full: 80), telemetry: tele(), now: now)
running = tele(mode: 1, target: g.lastTarget, measured: 1300, ["Tg0G": 41, "Tp01": 95])
if case let .set(rpm, _) = g.next(running, now: now) { check(rpm == 4900, "safety floor reaches max at 95°C") } else { check(false, "floor must act") }

// Another controller
refused(.externalControl) { _ = try FanGovernor(plan: .fixed(2000), telemetry: tele(mode: 1), now: now) }
g = try FanGovernor(plan: .fixed(2000), telemetry: tele(), now: now)
if case .stepAside = g.next(tele(mode: 1, target: 3500, measured: 3000), now: now) { check(true, "") } else { check(false, "target changed by another app") }
if case .stepAside = g.next(tele(mode: 0, target: 1000), now: now) { check(true, "") } else { check(false, "fan left Manual") }

// Hot system: adding cooling is allowed, decreases are refused
let hotAuto = tele(target: 2000, measured: 2000, ["Tp01": 95.6])
_ = try FanGovernor(plan: .fixed(4900), telemetry: hotAuto, now: now)
_ = try FanGovernor(plan: .fixed(2100), telemetry: hotAuto, now: now)
let hotRunning = tele(target: 3000, measured: 3000, ["Tp01": 80])
refused(.unsafeDecrease(requested: 2000, current: 3000, celsius: 80)) { _ = try FanGovernor(plan: .fixed(2000), telemetry: hotRunning, now: now) }
_ = try FanGovernor(plan: .fixed(2000), telemetry: tele(target: 3000, measured: 3000, ["Tp01": 55]), now: now) // cool Mac may go lower
_ = try FanGovernor(plan: .fixed(1500), telemetry: hotAuto, now: now) // 95.6°C: floor lifts it, so it is not a decrease

// Anti-oscillation and return-to-Auto
g = try FanGovernor(plan: .sensor("Tp01", start: 40, full: 80), telemetry: tele(["Tp01": 60]), now: now)
let base = g.lastTarget
running = tele(mode: 1, target: base, measured: Double(base), ["Tp01": 60.5])
check(g.next(running, now: now) == .hold, "deadband holds small changes")
running = tele(mode: 1, target: base, measured: Double(base), ["Tp01": 40])
check(g.next(running, now: now.advanced(by: .seconds(1))) == .hold, "decrease waits 5 s")
if case let .set(rpm, _) = g.next(running, now: now.advanced(by: .seconds(6))) { check(rpm == base - 300, "decrease limited to 300 RPM") } else { check(false, "decrease after 5 s") }
g = try FanGovernor(plan: .fixed(2000), telemetry: tele(), now: now)
check(g.next(nil, now: now) == .hold, "one unreadable tick holds")

// Presets
var store = PresetStore()
let a = store.save(name: " Quiet ", plan: .fixed(1500))!
check(a.name == "Quiet" && store.save(name: "  ", plan: .fixed(1)) == nil, "names trimmed, empty refused")
store.save(name: "Quiet", plan: .fixed(1800), id: a.id)
check(store.presets.count == 1 && store.presets[0].plan == .fixed(1800), "edit in place")
let b = store.save(name: "Render", plan: .sensor("Tp01", start: 50, full: 85))!
let round = try JSONDecoder().decode(PresetStore.self, from: JSONEncoder().encode(store))
check(round == store, "presets survive encoding")
let draft = FanDraft(plan: b.plan)
check(draft.kind == .sensor && draft.start == 50 && draft.plan == b.plan, "recall fills the draft with the same plan")
check(FanDraft().plan == nil, "fresh draft is Automatic")
let balanced = FanCurvePreset.balanced.plan
let performance = FanCurvePreset.performance.plan
let warm = tele(["Tp01": 50, "Tg0G": 65])
var presetDraft = FanDraft()
presetDraft.kind = .sensor
check(presetDraft.plan == .sensor(FanSensors.hottest, start: 55, full: 85), "existing linear defaults are preserved")
presetDraft.select(performance)
check(presetDraft.curveStyle == .graph && presetDraft.plan == performance, "Performance fills in the graph points")
check(FanCurvePreset.allCases.allSatisfy { (try? FanPolicy.validate($0.plan, warm)) != nil }, "all built-in graphs validate")
let targets = FanCurvePreset.allCases.compactMap { FanPolicy.desired($0.plan, warm)?.rpm }
check(targets.count == 3 && targets[0] < targets[1] && targets[1] < targets[2], "presets offer distinct cooling at 65°C")
let hot = tele(["Tp01": 80])
check(FanPolicy.desired(performance, hot)?.rpm == hot.maximum, "Performance reaches the hardware maximum at 80°C")
check(FanPolicy.desired(balanced, hot)!.rpm < hot.maximum, "Balanced continues to ramp above 80°C")
let sustained = tele(["Tp01": 90])
check(FanCurvePreset.allCases.compactMap { FanPolicy.desired($0.plan, sustained)?.rpm } == [3600, 4198, 4900],
      "presets still differ at 90°C after applying the safety floor")
let nearlyMax = tele(["Tp01": 92])
check(FanCurvePreset.allCases.compactMap { FanPolicy.desired($0.plan, nearlyMax)?.rpm } == [4120, 4432, 4900],
      "presets stay distinct near the maximum safety temperature")
let safetyMaximum = tele(["Tp01": 95])
check(FanCurvePreset.allCases.allSatisfy { FanPolicy.desired($0.plan, safetyMaximum)?.rpm == safetyMaximum.maximum },
      "all presets target full speed once the safety floor reaches the hardware maximum")
let graphPoints: [FanCurvePoint] = [
    .init(temperature: 40, percent: 0), .init(temperature: 60, percent: 25),
    .init(temperature: 70, percent: 70), .init(temperature: 80, percent: 80)
]
let graph = FanPlan.graph("Tg0G", points: graphPoints)
var dragged = FanDraft(plan: graph)
dragged.moveGraphPoint(at: 1, to: .init(temperature: 62, percent: 37))
check(dragged.graphPoints[1] == .init(temperature: 62, percent: 37), "drag moves both axes within the neighboring points")
dragged.moveGraphPoint(at: 1, to: .init(temperature: 105, percent: 100))
check(dragged.graphPoints[1] == .init(temperature: 69, percent: 70), "drag stops before the next temperature")
dragged.moveGraphPoint(at: 1, to: .init(temperature: 20, percent: -1))
check(dragged.graphPoints[1] == .init(temperature: 41, percent: 0), "drag stops after the previous temperature")
check(dragged.graphPoints[0] == graphPoints[0] && Array(dragged.graphPoints.dropFirst(2)) == Array(graphPoints.dropFirst(2)),
      "drag leaves other points unchanged")
dragged.moveGraphPoint(at: 3, to: .init(temperature: 200, percent: 120))
check(dragged.graphPoints[3] == .init(temperature: 105, percent: 100) && FanPolicy.validGraph(dragged.graphPoints),
      "drag at the end of the curve respects chart and policy bounds")
check(FanPolicy.desired(graph, tele(["Tg0G": 30]))?.rpm == 1000, "graph holds the first point below its range")
check(FanPolicy.desired(graph, warm)?.rpm == 2853, "graph interpolates the segment around the selected temperature")
check(FanPolicy.desired(graph, tele(["Tg0G": 85]))?.rpm == 4120, "graph holds the last point above its range")
check(FanPolicy.desired(graph, tele(["Tp01": 58]))?.note != nil, "a running graph can fall back to the hottest sensor")
check(FanPolicy.desired(graph, tele(["Tp01": 95, "Tg0G": 50]))?.rpm == 4900, "the hottest sensor safety floor overrides a graph")
refused(.sensorUnavailable) { _ = try FanGovernor(plan: graph, telemetry: tele(["Tp01": 52]), now: now) }
refused(.badGraph) { try FanPolicy.validate(.graph("Tg0G", points: [graphPoints[1], graphPoints[0]]), warm) }
refused(.badGraph) {
    let lowerSpeed = FanCurvePoint(temperature: 75, percent: 10)
    try FanPolicy.validate(.graph("Tg0G", points: [graphPoints[2], lowerSpeed]), warm)
}
refused(.badGraph) {
    let invalid = FanCurvePoint(temperature: 90, percent: 101)
    try FanPolicy.validate(.graph("Tg0G", points: [graphPoints[0], invalid]), warm)
}
refused(.badGraph) { try FanPolicy.validate(.graph("Tg0G", points: [graphPoints[0], graphPoints[0]]), warm) }
check(try JSONDecoder().decode(FanPlan.self, from: JSONEncoder().encode(graph)) == graph, "graph presets round-trip")
presetDraft.select(graph)
check(presetDraft.insertGraphPoint() == 1 &&
      presetDraft.graphPoints[1] == .init(temperature: 50, percent: 13) &&
      FanPolicy.validGraph(presetDraft.graphPoints), "adding a point divides the largest gap")
let previousLinear = try JSONDecoder().decode(FanPlan.self, from: Data(#"{"sensor":{"_0":"Tp01","start":55,"full":85}}"#.utf8))
check(previousLinear == .sensor("Tp01", start: 55, full: 85), "existing linear presets decode unchanged")
var edited = FanDraft(plan: .fixed(2500))
edited.rpmText = "3250"
check(edited.plan == .fixed(3250), "typed RPM is the pending target")
edited.rpmText = 3250.formatted()
check(edited.plan == .fixed(3250), "formatted RPM is accepted")
edited.rpmText = "3250abc"
check(edited.plan == nil && !edited.matches(nil), "invalid text cannot apply the previous RPM or Automatic")
edited.rpmText = "3" + (Locale.current.decimalSeparator ?? ".") + "5"
check(edited.plan == nil, "fractional RPM is refused")
edited.rpmText = "3250"
edited.followActiveChange(from: FanSelection(plan: .fixed(2500)), to: nil)
check(edited.plan == .fixed(3250), "helper release preserves an edited RPM")
edited.select(.sensor(FanSensors.hottest, start: 55, full: 85))
edited.setCurveStart(84)
check(edited.plan == .sensor(FanSensors.hottest, start: 84, full: 89), "raising curve start keeps a valid span")
edited.select(nil)
edited.kind = .sensor
check(edited.start == 84 && edited.full == 89, "returning to the curve retains its settings")
edited.kind = .fixed
check(edited.plan == .fixed(3250), "switching back to Fixed retains its settings")
edited.followActiveChange(from: FanSelection(plan: .fixed(3250)), to: nil)
check(edited.matches(nil), "untouched selection follows a helper release")
let named = FanSelection(plan: balanced, presetName: "Balanced")
var namedDraft = FanDraft(selection: named)
check(namedDraft.selection?.title == "Balanced" && namedDraft.matches(named), "an unchanged preset keeps its name")
namedDraft.moveGraphPoint(at: 0, to: .init(temperature: 46, percent: 1))
check(namedDraft.selection?.title == "Custom" && !namedDraft.matches(named), "an edit is a pending custom curve")
let custom = namedDraft.selection
namedDraft.followActiveChange(from: named, to: custom)
check(namedDraft.matches(custom) && named.title == "Balanced", "applied custom and original preset retain separate labels")
namedDraft.moveGraphPoint(at: 0, to: FanCurvePreset.balanced.points[0])
check(namedDraft.matches(named), "restoring the original points restores the preset label")
let alias = FanSelection(plan: balanced, presetName: "My Desk Curve")
check(!namedDraft.matches(alias) && FanDraft(selection: alias).selection?.title == "My Desk Curve",
      "identical plans can be distinguished by the preset the user chose")
namedDraft.select(nil)
namedDraft.kind = .sensor
check(namedDraft.matches(named), "switching to Automatic preserves the named draft for later")
store.delete(a.id)
check(store.presets.map(\.name) == ["Render"], "delete")

// Helper recovery, driven through FanSession with a fake fan and journal
final class FakeFan: FanHardware {
    var mode = 0, target = 1000, temps: [String: Double] = ["Tp01": 50]
    var readable = true, failWrites = false, automaticIgnored = false
    func read() -> FanTelemetry? {
        readable ? .init(mode: mode, minimum: 1000, maximum: 4900, target: target, measured: Double(target), temps: temps) : nil
    }
    func claim(expectedAuto: Int, requested: Int) -> Bool {
        guard !failWrites, mode == 0 || mode == 3, abs(target - expectedAuto) <= 2 else { return false }
        mode = 1; target = requested; return true
    }
    func adjust(previous: Int, requested: Int) -> Bool {
        guard !failWrites, mode == 1, abs(target - previous) <= 2 else { return false }
        target = requested; return true
    }
    func automatic(lastTarget: Int) -> Bool {
        if mode == 0 || mode == 3 { return true }
        guard mode == 1, abs(target - lastTarget) <= 2 else { return false }
        if !automaticIgnored { mode = 0; target = 1000 }
        return true   // a command that "succeeds" must still be confirmed by reading the mode back
    }
}
final class FakeJournal: RecoveryJournal {
    var saved: RecoveryRecord?
    var failWrite = false, failRemove = false
    func write(_ r: RecoveryRecord) -> Bool { guard !failWrite else { return false }; saved = r; return true }
    func remove() -> Bool { guard !failRemove else { return false }; saved = nil; return true }
}
let app = UUID(), other = UUID()
func session(_ fan: FakeFan, _ journal: FakeJournal = FakeJournal(), pending: RecoveryRecord? = nil) -> FanSession {
    FanSession(hardware: fan, journal: journal, pending: pending)
}

// Start, heartbeat, verified Automatic
var fan = FakeFan(), journal = FakeJournal()
var s = session(fan, journal)
check(s.start(owner: app, plan: .fixed(2500), now: now) == nil && fan.mode == 1 && fan.target == 2500, "fixed plan claims the fan")
check(journal.saved == RecoveryRecord(before: 1000, next: 2500) && s.status.active, "journal written before the write")
check(s.start(owner: other, plan: .fixed(3000), now: now) != nil && fan.target == 2500, "a second connection is refused")
check(s.automatic(owner: other) != nil && fan.mode == 1, "a second connection cannot release it")
check(s.automatic(owner: app) == nil && fan.mode == 0 && journal.saved == nil && !s.status.active, "Automatic verified by readback")

// Watchdog: renewed by status, expires without it
fan = FakeFan(); journal = FakeJournal(); s = session(fan, journal)
_ = s.start(owner: app, plan: .fixed(2500), now: now)
_ = s.report(owner: app, now: now.advanced(by: .seconds(10)))
s.tick(now: now.advanced(by: .seconds(20)))
check(fan.mode == 1, "a renewed watchdog keeps the plan")
s.tick(now: now.advanced(by: .seconds(23)))
check(fan.mode == 0 && journal.saved == nil && s.status.released?.contains("watchdog") == true, "watchdog expiry returns to Automatic")

// Disconnect
fan = FakeFan(); s = session(fan)
_ = s.start(owner: app, plan: .fixed(2500), now: now)
s.disconnected(other)
check(fan.mode == 1, "another connection closing changes nothing")
s.disconnected(app)
check(fan.mode == 0 && s.status.released?.contains("disconnected") == true, "owner disconnect returns to Automatic")

// Write failures
fan = FakeFan(); journal = FakeJournal(); s = session(fan, journal)
fan.failWrites = true
check(s.start(owner: app, plan: .fixed(2500), now: now) == "The firmware rejected the request; Automatic was verified." && fan.mode == 0 && journal.saved == nil, "rejected claim leaves Automatic and no journal")
fan.failWrites = false; journal.failWrite = true
check(s.start(owner: app, plan: .fixed(2500), now: now) == "Could not record a safe recovery point." && fan.mode == 0, "no journal, no write")
journal.failWrite = false
_ = s.start(owner: app, plan: .sensor("Tp01", start: 40, full: 80), now: now)
fan.temps = ["Tp01": 78]; fan.failWrites = true
s.tick(now: now.advanced(by: .seconds(1)))
check(fan.mode == 0 && s.status.released?.contains("write failed") == true && journal.saved == nil, "failed adjust returns to Automatic")
fan = FakeFan(); s = session(fan)
_ = s.start(owner: app, plan: .fixed(2500), now: now)
fan.automaticIgnored = true
check(s.automatic(owner: app) != nil && s.status.recoveryFailed && fan.mode == 1, "unconfirmed Automatic is reported, not assumed")
fan = FakeFan(); s = session(fan)
_ = s.start(owner: app, plan: .fixed(2500), now: now)
fan.readable = false
check(s.automatic(owner: app) != nil && s.status.recoveryFailed, "unreadable fan during recovery is reported")

// Helper restart with a journal left behind
fan = FakeFan(); fan.mode = 1; fan.target = 2500; journal = FakeJournal(); journal.saved = .init(before: 1000, next: 2500)
s = session(fan, journal, pending: journal.saved)
check(fan.mode == 0 && journal.saved == nil && s.pending == nil && s.status.released?.contains("restarted") == true, "restart undoes our own Manual state")
fan = FakeFan(); fan.mode = 1; fan.target = 3700; journal = FakeJournal(); journal.saved = .init(before: 1000, next: 2500)
s = session(fan, journal, pending: journal.saved)
check(fan.mode == 1 && fan.target == 3700 && journal.saved == nil, "restart leaves another controller's Manual state alone")
fan = FakeFan(); fan.mode = 1; fan.target = 2500; fan.readable = false; journal = FakeJournal(); journal.saved = .init(before: 1000, next: 2500)
s = session(fan, journal, pending: journal.saved)
check(s.pending != nil && s.status.recoveryFailed && s.start(owner: app, plan: .fixed(3000), now: now) != nil, "unreadable after restart: recovery stays pending, nothing new starts")
fan.readable = true
s.tick(now: now)
check(fan.mode == 0 && s.pending == nil, "pending recovery completes on a later tick")

// Another controller takes over mid-session
fan = FakeFan(); journal = FakeJournal(); s = session(fan, journal)
_ = s.start(owner: app, plan: .fixed(2500), now: now)
fan.target = 3500
s.tick(now: now.advanced(by: .seconds(1)))
check(fan.mode == 1 && fan.target == 3500 && journal.saved == nil && !s.status.active, "steps aside without touching the fan")
check(s.automatic(owner: app) == FanRefusal.externalControl.description && fan.target == 3500, "does not override the other controller")

// SIGTERM
fan = FakeFan(); s = session(fan)
_ = s.start(owner: app, plan: .fixed(2500), now: now)
s.terminate()
check(fan.mode == 0, "terminate returns to Automatic")
print("\(count) fan policy and recovery checks passed; no hardware accessed")
