import SwiftUI
import AppKit
import Charts
import Combine
import IOKit.pwr_mgt
import OSLog

// Use the property wrapper when the standalone Command Line Tools lack the SwiftUI State macro plugin.
private typealias ViewState<Value> = SwiftUI.State<Value>

private let dashboardLog = Logger(subsystem: "com.popl.macfanscope", category: "dashboard")

struct Sensor: Identifiable, Codable {
    let id: String
    let name: String
    let celsius: Double?
}
struct Sample: Codable {
    let timestamp: Date
    let thermalState: String
    let fanCount: Int?
    let rpm: Double?
    let targetRPM: Double?
    let firmwareFanMode: String
    let rawFanMode: Int?
    let minimumRPM: Double?
    let maximumRPM: Double?
    let sensors: [Sensor]
    static func capture() -> Self {
        func read(_ key: String, _ range: ClosedRange<Double>) -> Double? {
            var v = 0.0
            return key.withCString { readTelemetry($0, &v) } && range.contains(v) ? v : nil
        }
        let map = FanSensors.all
        let status: String
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: status = "Nominal"
        case .fair: status = "Fair"
        case .serious: status = "Serious"
        case .critical: status = "Critical"
        @unknown default: status = "Unknown"
        }
        let reportedMode: String
        let rawMode = read("F0Md", 0...255).map { Int($0) }
        switch rawMode.map(Double.init) {
        case 0?, 3?: reportedMode = "Automatic"
        case 1?: reportedMode = "Manual"
        default: reportedMode = "Unknown"
        }
        return .init(timestamp: .now, thermalState: status, fanCount: read("FNum", 0...16).map { Int($0) },
                     rpm: read("F0Ac", 0...15000), targetRPM: read("F0Tg", 0...15000),
                     firmwareFanMode: reportedMode, rawFanMode: rawMode, minimumRPM: read("F0Mn", 0...15000),
                     maximumRPM: read("F0Mx", 0...15000),
                     sensors: map.map { id, name in
                         Sensor(id: id, name: name, celsius: read(id, 1...130))
                     })
    }
    var peakCPU: Double? { sensors.filter { $0.name.hasPrefix("CPU") }.compactMap(\.celsius).max() }
    var temps: [String: Double] {
        Dictionary(uniqueKeysWithValues: sensors.compactMap { s in s.celsius.map { (s.id, $0) } })
    }
    /// Same shape the helper evaluates, so previews match what the helper will compute.
    var telemetry: FanTelemetry? {
        guard let mode = rawFanMode, let lo = minimumRPM, let hi = maximumRPM, hi > lo else { return nil }
        return .init(mode: mode, minimum: Int(lo), maximum: Int(hi), target: Int((targetRPM ?? lo).rounded()),
                     measured: rpm ?? 0, temps: temps)
    }
}
struct HistoryPoint: Identifiable {
    let id = UUID()
    let time: Date
    let rpm: Double?
    let celsius: Double?
    let target: Double?   // firmware target while the fan is in Manual; nil in Automatic
}
@MainActor final class Monitor: ObservableObject {
    @Published private(set) var sample: Sample?
    @Published private(set) var history: [HistoryPoint] = []
    private var pending = false
    private var timer: Timer?
    init() {
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }
    func refresh() {
        guard !pending else { return }
        pending = true
        Task {
            let latest = await Task.detached(priority: .utility) { Sample.capture() }.value
            self.sample = latest
            self.history.append(.init(time: latest.timestamp, rpm: latest.rpm, celsius: latest.sensors.compactMap(\.celsius).max(),
                                      target: latest.rawFanMode == 1 ? latest.targetRPM : nil))
            if self.history.count > 330 { self.history.removeFirst(self.history.count - 330) }   // the 10 min window at 2 s
            self.pending = false
        }
    }
}
@MainActor final class WorkSession: ObservableObject {
    @Published private(set) var until: Date?
    @Published private(set) var error: String?
    private var assertion = IOPMAssertionID(0)
    func start(minutes: Int) {
        stop()
        var id = IOPMAssertionID(0)
        let result = IOPMAssertionCreateWithDescription(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            "Mac Fan Scope: Work session" as CFString, nil, nil, nil,
            Double(minutes * 60), kIOPMAssertionTimeoutActionRelease as CFString, &id)
        guard result == kIOReturnSuccess else {
            error = "macOS did not start the work session."
            return
        }
        assertion = id
        until = .now.addingTimeInterval(Double(minutes * 60))
    }
    func stop() {
        if assertion != 0 { IOPMAssertionRelease(assertion) }
        assertion = 0
        until = nil
        error = nil
    }
    func clearExpired() {
        if let until, until <= .now { stop() }
    }
}
@MainActor final class PresetModel: ObservableObject {
    @Published private(set) var store = PresetStore()
    private let key = "fanPresets.v6"
    init() {
        // Keep the previous store readable by app builds that predate graph presets.
        if let data = UserDefaults.standard.data(forKey: key) ?? UserDefaults.standard.data(forKey: "fanPresets"),
           let saved = try? JSONDecoder().decode(PresetStore.self, from: data) { store = saved }
    }
    func save(name: String, plan: FanPlan, id: UUID?) -> FanPreset? {
        guard let saved = store.save(name: name, plan: plan, id: id) else { return nil }
        persist()
        return saved
    }
    func delete(_ id: UUID) { store.delete(id); persist() }
    private func persist() {
        UserDefaults.standard.set(try? JSONEncoder().encode(store), forKey: key)
    }
}
struct ControlPanel: View {
    let sample: Sample?
    @ObservedObject var session: WorkSession
    @ObservedObject var fan: FanController
    @ObservedObject var presets: PresetModel
    @Binding var draft: FanDraft
    @ViewState private var presetName = ""
    @ViewState private var editing: UUID?
    @ViewState private var minutes = 30
    private var range: ClosedRange<Int>? {
        guard let t = sample?.telemetry else { return nil }
        return t.minimum...t.maximum
    }
    private var activeMode: String {
        if fan.busy { return "Updating…" }
        if let selection = fan.activeSelection { return "Manual · " + selection.title }
        if let sample, sample.rawFanMode == 1 {
            return "Manual (" + fan.manualOwner(observedAt: sample.timestamp) + ")"
        }
        return "Automatic"
    }
    private var validationMessage: String? {
        guard draft.kind != .automatic else { return nil }
        guard let plan = draft.plan else { return "Enter a whole number for the fan speed." }
        guard let t = sample?.telemetry else { return FanRefusal.noTelemetry.description }
        do {
            try FanPolicy.validate(plan, t)
            if let id = plan.sensorID,
               (id == FanSensors.hottest ? t.hottest : t.temps[id]) == nil {
                return FanRefusal.sensorUnavailable.description
            }
            return nil
        } catch {
            return String(describing: error)
        }
    }
    private var pending: Bool { !draft.matches(fan.activeSelection) }
    private func rpm(_ v: Int) -> String { v.formatted() + " RPM" }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            status.padding(.bottom, 10)
            Picker("Mode", selection: $draft.kind) {
                ForEach(FanDraft.Kind.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().accessibilityLabel("Fan mode to apply")
            Form {
                if draft.kind == .sensor { curvePresets }
                settings
                presetSection
                workSection
            }
            .formStyle(.grouped)
            actions.padding(.top, 8)
        }
    }
    private var status: some View {
        VStack(alignment: .leading, spacing: 6) {
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 4) {
                GridRow {
                    Text("Active now").foregroundStyle(.secondary)
                    Text(activeMode).bold()
                    Text(fan.helper.active ? fan.helper.requested.map { "helper target " + rpm($0) } ?? "" : "macOS decides")
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                GridRow {
                    Text("Your selection").foregroundStyle(.secondary)
                    Text(draft.selection?.summary ?? draft.kind.rawValue)
                    if pending {
                        Label("Pending, not applied", systemImage: "exclamationmark.circle.fill").foregroundStyle(.orange)
                    } else {
                        Label("Same as active", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
                GridRow {
                    Text("Measured").foregroundStyle(.secondary)
                    Text(sample?.rpm.map { rpm(Int($0.rounded())) } ?? "Unavailable").monospacedDigit()
                    Text("firmware " + (sample?.firmwareFanMode ?? "unknown")
                         + (sample?.targetRPM.map { ", target " + rpm(Int($0.rounded())) } ?? ""))
                        .foregroundStyle(.secondary).monospacedDigit()
                }
                .accessibilityElement(children: .combine)
            }
            if let note = fan.helper.note { Label(note, systemImage: "thermometer.high").foregroundStyle(.orange) }
            else if case let .fixed(r)? = fan.activeSelection?.plan, let t = fan.helper.requested, t != r {
                Text("Settling toward \(rpm(r)): decreases are limited to 300 RPM every 5 s.").foregroundStyle(.secondary)
            }
            if fan.helper.recoveryFailed {
                Label("Automatic could not be verified after the last session. Check the fan before running another controller.",
                      systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
            }
            Text(fan.message).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .font(.callout)
    }
    @ViewBuilder private var settings: some View {
        Section(draft.kind.rawValue + " settings") {
            switch draft.kind {
            case .automatic:
                Text("macOS controls the fan.").foregroundStyle(.secondary)
            case .fixed:
                if let range {
                    LabeledContent("Fixed RPM") {
                        TextField("Fixed RPM", text: $draft.rpmText).labelsHidden().frame(width: 75)
                        Slider(value: Binding(get: {
                            Double(min(max(draft.rpm ?? range.lowerBound, range.lowerBound), range.upperBound))
                        }, set: {
                            let rounded = Int(($0 / 50).rounded()) * 50
                            draft.rpmText = min(max(rounded, range.lowerBound), range.upperBound).formatted()
                        }),
                               in: Double(range.lowerBound)...Double(range.upperBound))
                            .accessibilityLabel("Fixed RPM").accessibilityValue(draft.rpm.map(rpm) ?? "Invalid RPM")
                    }
                    Text("This Mac’s fan accepts \(range.lowerBound)–\(range.upperBound) RPM.")
                        .font(.caption).foregroundStyle(.secondary)
                } else { Text("Fan range unavailable.") }
            case .sensor:
                let t = sample?.telemetry
                Picker("Sensor", selection: $draft.sensor) {
                    Text("Hottest sensor").tag(FanSensors.hottest)
                    ForEach(FanSensors.all.filter { $0.id == draft.sensor || sample?.temps[$0.id] != nil }, id: \.id) { s in
                        let reading = sample?.temps[s.id].map { "\(Int($0))°C" } ?? "Unavailable"
                        Text("\(s.name) · \(reading)").tag(s.id)
                    }
                }
                Picker("Curve type", selection: $draft.curveStyle) {
                    ForEach(FanDraft.CurveStyle.allCases, id: \.self) { style in
                        Text(style.rawValue).tag(style)
                    }
                }
                .pickerStyle(.segmented)
                let reading = draft.sensor == FanSensors.hottest ? t?.hottest : t?.temps[draft.sensor]
                switch draft.curveStyle {
                case .linear:
                    Stepper("Start ramp: \(draft.start)°C",
                            value: Binding(get: { draft.start }, set: { draft.setCurveStart($0) }), in: 20...90)
                    Stepper("Full speed: \(draft.full)°C", value: $draft.full, in: (min(max(draft.start, 20), 90) + 5)...105)
                    Text("Full speed stays at least 5°C above the start.").font(.caption).foregroundStyle(.secondary)
                case .graph:
                    FanGraphEditor(draft: $draft, reading: reading)
                }
                if t != nil {
                    LabeledContent("Selected sensor now", value: reading.map { String(format: "%.1f°C", $0) } ?? "Unavailable")
                }
            }
            if let validationMessage {
                Text(validationMessage).foregroundStyle(.orange)
            } else if let t = sample?.telemetry, let plan = draft.plan, let target = FanPolicy.desired(plan, t) {
                LabeledContent("Estimated target now", value: rpm(target.rpm))
                if let note = target.note { Text(note).font(.caption).foregroundStyle(.secondary) }
            }
        }
    }
    private var curvePresets: some View {
        Section("Curve presets") {
            HStack {
                ForEach(FanCurvePreset.allCases, id: \.self) { preset in
                    Button(preset.rawValue) {
                        draft.select(preset.plan, presetName: preset.rawValue)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("Use \(preset.rawValue) curve")
                    .help(preset.plan.summary)
                }
            }
            .accessibilityElement(children: .contain)
            if let t = sample?.telemetry {
                let targets = FanCurvePreset.allCases.compactMap { preset in
                    FanPolicy.desired(preset.plan, t).map { "\(preset.rawValue) \(rpm($0.rpm))" }
                }
                if !targets.isEmpty {
                    LabeledContent("Estimated targets", value: targets.joined(separator: " · "))
                        .font(.caption).monospacedDigit()
                }
            }
            Text("At \(Int(FanPolicy.floorFull))°C or hotter, the safety floor gives every preset the same maximum target.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
    private var presetSection: some View {
        Section("Presets") {
            ForEach(presets.store.presets) { preset in
                HStack {
                    VStack(alignment: .leading) {
                        Text(preset.name)
                        Text(preset.plan.summary).font(.caption).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    Spacer()
                    Button("Recall") { draft.select(preset.plan, presetName: preset.name) }
                        .accessibilityLabel("Recall \(preset.name)")
                    Button("Edit") {
                        draft.select(preset.plan, presetName: preset.name)
                        presetName = preset.name
                        editing = preset.id
                    }
                        .accessibilityLabel("Edit \(preset.name)")
                    Button("Delete", role: .destructive) { presets.delete(preset.id) }
                        .accessibilityLabel("Delete \(preset.name)")
                }
            }
            HStack {
                TextField("Preset name", text: $presetName)
                Button(editing == nil ? "Save selection as preset" : "Update preset") {
                    if let plan = draft.plan, let saved = presets.save(name: presetName, plan: plan, id: editing) {
                        draft.select(saved.plan, presetName: saved.name)
                    }
                    presetName = ""; editing = nil
                }
                .disabled(draft.plan == nil || validationMessage != nil || presetName.trimmingCharacters(in: .whitespaces).isEmpty)
                if editing != nil { Button("Cancel") { presetName = ""; editing = nil } }
            }
            Text("Recalling a preset only fills in the selection; nothing changes until you press Apply.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
    private var workSection: some View {
        Section("Work session") {
            Text("Keep the Mac awake for a build or render. The display can still turn off.")
                .foregroundStyle(.secondary)
            if let until = session.until {
                Text("Idle sleep held until \(until.formatted(date: .omitted, time: .shortened))")
                Button("End work session") { session.stop() }
            } else {
                Picker("Duration", selection: $minutes) {
                    Text("15 minutes").tag(15)
                    Text("30 minutes").tag(30)
                    Text("60 minutes").tag(60)
                }
                Button("Start work session") { session.start(minutes: minutes) }
            }
            if let error = session.error { Text(error).foregroundStyle(.red) }
            Text("Low Power Mode: \(ProcessInfo.processInfo.isLowPowerModeEnabled ? "On" : "Off")")
        }
    }
    private var actions: some View {
        HStack {
            Button(draft.kind == .automatic ? "Apply Automatic" : "Apply \(draft.kind.rawValue)") {
                if draft.kind == .automatic { fan.automatic() }
                else if validationMessage == nil, let selection = draft.selection { fan.apply(selection) }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.return, modifiers: .command)
            .help("Apply the selection (⌘↩)")
            .disabled(!fan.ready || fan.busy || validationMessage != nil || !pending)
            Button("Back to Automatic") {
                draft.select(nil)
                fan.automatic()
            }
                .keyboardShortcut("a", modifiers: [.command, .shift])
                .help("Return the fan to macOS (⇧⌘A)")
                .disabled(!fan.ready || fan.busy)
            if pending {
                Button("Discard") {
                    draft = fan.activeSelection.map(FanDraft.init(selection:)) ?? FanDraft()
                }
            }
            if fan.busy { ProgressView().controlSize(.small).accessibilityLabel("Waiting for the fan controller") }
            Spacer()
            if fan.isPackaged && !fan.ready { Button("Enable Fan Controller") { fan.setup() } }
            Button("Reconnect") { fan.connect() }
        }
    }
}
struct FanGraphEditor: View {
    private struct PointDrag {
        let index: Int
        let position: CGPoint
    }

    @Binding var draft: FanDraft
    let reading: Double?
    @ViewState private var selection = 0
    @ViewState private var dragStart: PointDrag?
    @GestureState private var dragging = false

    var body: some View {
        if FanPolicy.validGraph(draft.graphPoints) {
            Chart {
                ForEach(draft.graphPoints.indices, id: \.self) { index in
                    let point = draft.graphPoints[index]
                    LineMark(x: .value("Temperature", Double(point.temperature)), y: .value("Speed", Double(point.percent)))
                        .foregroundStyle(Color.accentColor)
                    PointMark(x: .value("Temperature", Double(point.temperature)), y: .value("Speed", Double(point.percent)))
                        .foregroundStyle(Color.accentColor)
                        .symbolSize(index == selection ? 110 : 50)
                }
                if let reading, (20...105).contains(reading) {
                    RuleMark(x: .value("Current sensor", reading))
                        .foregroundStyle(.secondary)
                        .lineStyle(StrokeStyle(dash: [4, 3]))
                }
            }
            .chartXScale(domain: 20.0...105.0)
            .chartYScale(domain: 0.0...100.0)
            .chartXAxisLabel("Sensor temperature (°C)")
            .chartYAxisLabel("Fan range (%)")
            .chartOverlay { proxy in
                GeometryReader { geometry in
                    if let anchor = proxy.plotFrame {
                        let frame = geometry[anchor]
                        Rectangle().fill(.clear).contentShape(Rectangle())
                            .gesture(
                                DragGesture(minimumDistance: 0)
                                    .updating($dragging) { _, active, _ in active = true }
                                    .onChanged { updateDrag($0, frame: frame, proxy: proxy) }
                                    .onEnded { _ in dragStart = nil }
                            )
                            .accessibilityHidden(true)
                    }
                }
            }
            .frame(height: 150)
            .accessibilityLabel("Fan curve graph")
            .onChange(of: dragging) { _, active in
                if !active { dragStart = nil }
            }
        }
        if draft.graphPoints.indices.contains(selection) {
            Picker("Curve point", selection: $selection) {
                ForEach(draft.graphPoints.indices, id: \.self) { index in
                    let point = draft.graphPoints[index]
                    Text("\(index + 1) · \(point.temperature)°C · \(point.percent)%").tag(index)
                }
            }
            Stepper("Point temperature: \(draft.graphPoints[selection].temperature)°C",
                    value: $draft.graphPoints[selection].temperature, in: FanCurvePoint.temperatureRange)
            Stepper("Point speed: \(draft.graphPoints[selection].percent)%",
                    value: $draft.graphPoints[selection].percent, in: FanCurvePoint.percentRange)
        }
        HStack {
            Button("Add Point") {
                if let index = draft.insertGraphPoint() { selection = index }
            }
            .disabled(draft.graphInsertionIndex == nil)
            Button("Remove Point") {
                guard draft.graphPoints.indices.contains(selection),
                      draft.graphPoints.count > FanCurvePoint.countRange.lowerBound else { return }
                draft.graphPoints.remove(at: selection)
                selection = min(selection, draft.graphPoints.count - 1)
            }
            .disabled(draft.graphPoints.count <= FanCurvePoint.countRange.lowerBound)
        }
        Text("Drag a point on the graph to adjust it. 0% is this Mac’s minimum speed. 100% is its maximum.")
            .font(.caption).foregroundStyle(.secondary)
            .onChange(of: draft.graphPoints.count) { _, count in
                if count > 0 { selection = min(selection, count - 1) }
            }
    }

    private func updateDrag(_ value: DragGesture.Value, frame: CGRect, proxy: ChartProxy) {
        if dragStart == nil {
            let x = value.startLocation.x - frame.minX
            let y = value.startLocation.y - frame.minY
            // Pick the closest point to where the pointer went down, even when markers are close.
            var closest: CGFloat = 16
            for (index, point) in draft.graphPoints.enumerated() {
                guard let position = proxy.position(for: (x: Double(point.temperature), y: Double(point.percent))) else {
                    continue
                }
                let distance = hypot(position.x - x, position.y - y)
                if distance <= closest {
                    closest = distance
                    dragStart = .init(index: index, position: position)
                }
            }
            if let dragStart { selection = dragStart.index }
        }
        guard let dragStart else { return }
        let x = min(max(dragStart.position.x + value.translation.width, 0), frame.width)
        let y = min(max(dragStart.position.y + value.translation.height, 0), frame.height)
        guard let temperature = proxy.value(atX: x, as: Double.self),
              let percent = proxy.value(atY: y, as: Double.self),
              temperature.isFinite, percent.isFinite else { return }
        draft.moveGraphPoint(at: dragStart.index, to: .init(temperature: Int(temperature.rounded()),
                                                          percent: Int(percent.rounded())))
    }
}

struct HistoryStrip: View {
    let points: [HistoryPoint]
    let fahrenheit: Bool
    let maxRPM: Double?
    static let window: TimeInterval = 600
    var body: some View {
        let end = points.last?.time ?? .now
        let domain = end.addingTimeInterval(-Self.window)...end
        let shown = points.filter { $0.time >= domain.lowerBound }
        HStack(spacing: 16) {
            rpmChart(shown, domain)
            tempChart(shown, domain)
        }
        .frame(height: 112)
    }
    private func axes<C: View>(_ chart: C, _ domain: ClosedRange<Date>) -> some View {
        chart
            .chartXScale(domain: domain)
            .chartXAxis {
                AxisMarks(values: .stride(by: .minute, count: 2)) { _ in
                    AxisGridLine(); AxisValueLabel(format: .dateTime.hour().minute())
                }
            }
            .chartYAxis { AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) }
    }
    private func summary(_ values: [Double], _ unit: String) -> String {
        guard let last = values.last, let lo = values.min(), let hi = values.max() else { return "No data yet" }
        return "Last 10 minutes. Now \(Int(last.rounded())) \(unit), low \(Int(lo.rounded())), high \(Int(hi.rounded()))."
    }
    private func rpmChart(_ shown: [HistoryPoint], _ domain: ClosedRange<Date>) -> some View {
        // Each Manual stretch is its own series so the dashed target line is not drawn across Automatic gaps.
        var segment = 0, wasManual = false
        let targets: [(Date, Double, Int)] = shown.compactMap { p in
            guard let t = p.target else { wasManual = false; return nil }
            if !wasManual { segment += 1; wasManual = true }
            return (p.time, t, segment)
        }
        return VStack(alignment: .leading, spacing: 2) {
            Text("Fan RPM, last 10 min · measured (solid), applied target (dashed)").font(.caption).foregroundStyle(.secondary)
            axes(Chart {
                ForEach(shown) { p in
                    if let v = p.rpm { LineMark(x: .value("Time", p.time), y: .value("RPM", v), series: .value("Line", "Measured")) }
                }
                .foregroundStyle(.blue)
                ForEach(targets, id: \.0) { t in
                    LineMark(x: .value("Time", t.0), y: .value("RPM", t.1), series: .value("Line", "Target \(t.2)"))
                        .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                }
                .foregroundStyle(.purple)
            }
            .chartYScale(domain: 0...(maxRPM ?? 5000)), domain)
            .accessibilityLabel("Fan speed history")
            .accessibilityValue(summary(shown.compactMap(\.rpm), "RPM") + (targets.isEmpty ? " No applied target." : " Applied target now \(Int(targets.last!.1)) RPM."))
        }
        .frame(maxWidth: .infinity)
    }
    private func tempChart(_ shown: [HistoryPoint], _ domain: ClosedRange<Date>) -> some View {
        let unit = fahrenheit ? "°F" : "°C"
        let values = shown.compactMap { p in p.celsius.map { (p.time, fahrenheit ? $0 * 1.8 + 32 : $0) } }
        return VStack(alignment: .leading, spacing: 2) {
            Text("Hottest sensor \(unit), last 10 min").font(.caption).foregroundStyle(.secondary)
            axes(Chart(values, id: \.0) { v in LineMark(x: .value("Time", v.0), y: .value(unit, v.1)) }
                .chartYScale(domain: .automatic(includesZero: false))
                .foregroundStyle(.orange), domain)
            .accessibilityLabel("Hottest sensor history")
            .accessibilityValue(summary(values.map(\.1), unit))
        }
        .frame(maxWidth: .infinity)
    }
}
struct Dashboard: View {
    @ObservedObject var monitor: Monitor
    @ObservedObject var fan: FanController
    @ObservedObject var presets: PresetModel
    @Binding var draft: FanDraft
    @StateObject private var session = WorkSession()
    @ViewState private var controls = false
    @AppStorage("fahrenheit") var fahrenheit = false
    private let timer = Timer.publish(every: 3, on: .main, in: .common).autoconnect()
    private var sample: Sample? { monitor.sample }
    private func temp(_ value: Double?) -> String {
        guard let value else { return "Unavailable" }
        return String(format: "%.1f°%@", fahrenheit ? value * 1.8 + 32 : value, fahrenheit ? "F" : "C")
    }
    private func rpm(_ value: Double?) -> String {
        value.map { Int($0.rounded()).formatted() + " RPM" } ?? "Unavailable"
    }
    private var controlSummary: String {
        if fan.busy { return "Updating fan control…" }
        if let selection = fan.activeSelection { return "Manual · " + selection.title }
        if let sample, sample.rawFanMode == 1 {
            return "Manual (" + fan.manualOwner(observedAt: sample.timestamp) + ")"
        }
        return "Automatic · macOS controls the fan"
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Mac Fan Scope").font(.largeTitle.bold())
                    Label(controlSummary, systemImage: "fan")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer()
                Picker("Temperature units", selection: $fahrenheit) {
                    Text("°C").tag(false)
                    Text("°F").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 90)
                Picker("Panel", selection: $controls) {
                    Text("Sensors").tag(false)
                    Text("Controls").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 160)
                .accessibilityLabel("Show sensors or fan controls")
                Button { monitor.refresh() } label: { Image(systemName: "arrow.clockwise") }
                    .accessibilityLabel("Refresh readings").help("Refresh readings")
            }
            HStack(spacing: 12) {
                tile("Fan speed", rpm(sample?.rpm), "fan")
                tile("Hottest monitored CPU sensor", temp(sample?.peakCPU), "thermometer.medium")
                tile("macOS thermal state", sample?.thermalState ?? "Reading…", "gauge.with.dots.needle.33percent")
            }
            HStack {
                if let sample, sample.rawFanMode == 1 {
                    Text("Fan 1 · Manual (" + fan.manualOwner(observedAt: sample.timestamp) + ")")
                } else {
                    Text("Fan 1 · " + (sample?.firmwareFanMode ?? "Reading…"))
                }
                Spacer()
                Text(sample?.minimumRPM != nil && sample?.maximumRPM != nil
                     ? rpm(sample?.minimumRPM) + " to " + rpm(sample?.maximumRPM) : "Unavailable")
            }
            .font(.callout).foregroundStyle(.secondary)
            HistoryStrip(points: monitor.history, fahrenheit: fahrenheit, maxRPM: sample?.maximumRPM)
            if controls { ControlPanel(sample: sample, session: session, fan: fan, presets: presets, draft: $draft) } else {
            Text("Temperature sensors").font(.headline)
            List(sample?.sensors ?? []) { sensor in
                HStack {
                    VStack(alignment: .leading) {
                        Text(sensor.name)
                        Text(sensor.id).font(.caption.monospaced()).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(temp(sensor.celsius)).monospacedDigit()
                        .foregroundStyle(sensor.celsius == nil ? .secondary : .primary)
                }
            }
            .listStyle(.inset(alternatesRowBackgrounds: true))
            }
            HStack {
                Text("Unavailable means this sensor did not return a valid reading.")
                Spacer()
                if let timestamp = sample?.timestamp {
                    Text("Updated \(timestamp.formatted(date: .omitted, time: .standard))")
                }
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .padding(20).frame(minWidth: 700, minHeight: controls ? 760 : 560)
        .onAppear {
            dashboardLog.notice("Dashboard opened.")
            monitor.refresh()
        }
        .onChange(of: fan.message) { monitor.refresh() }.onChange(of: fan.lastCommandReply) { monitor.refresh() }
        .onReceive(timer) { _ in session.clearExpired() }
    }
    private func tile(_ title: String, _ value: String, _ symbol: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: symbol).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title2.weight(.semibold)).monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(14)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .combine)
    }
}
final class AppDelegate: NSObject, NSApplicationDelegate {
    // The chosen fan mode keeps running with the window closed; Quit hands the fan back.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        dashboardLog.notice("Last dashboard window closed.")
        return false
    }
}
struct MenuContent: View {
    @ObservedObject var fan: FanController
    @ObservedObject var monitor: Monitor
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        if fan.busy {
            Text("Updating fan control…")
        } else if let selection = fan.activeSelection {
            Text("Manual · " + selection.title)
        } else if let sample = monitor.sample, sample.rawFanMode == 1 {
            Text("Manual (" + fan.manualOwner(observedAt: sample.timestamp) + ")")
        } else {
            Text("Automatic")
        }
        Text("Measured " + (monitor.sample?.rpm.map { "\(Int($0.rounded())) RPM" } ?? "unavailable")
             + (fan.helper.active ? fan.helper.requested.map { " · target \($0) RPM" } ?? "" : ""))
        Button("Open Mac Fan Scope") { openWindow(id: "dashboard"); NSApp.activate() }
        Button("Back to Automatic") { fan.automatic() }.disabled(!fan.ready || fan.busy)
        Divider()
        Button("Quit (returns fan to Automatic)") { NSApp.terminate(nil) }
    }
}
@main struct MacFanScopeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var monitor = Monitor()
    @StateObject private var fan = FanController()
    @StateObject private var presets = PresetModel()
    @ViewState private var draft = FanDraft()
    init() {
        if CommandLine.arguments.contains("--self-test") {
            let pass = FanPolicy.curve(70, start: 50, full: 90, minimum: 1000, maximum: 5000) == 3000
            print(pass ? "fan curve check passed" : "fan curve check failed")
            exit(pass ? 0 : 1)
        }
        if CommandLine.arguments.contains("--snapshot") {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            do {
                let data = try encoder.encode(Sample.capture())
                print(String(decoding: data, as: UTF8.self))
                exit(0)
            } catch {
                fputs("Snapshot encoding failed\n", stderr)
                exit(1)
            }
        }
    }
    var body: some Scene {
        Window("Mac Fan Scope", id: "dashboard") {
            Dashboard(monitor: monitor, fan: fan, presets: presets, draft: $draft)
        }
            .defaultSize(width: 820, height: 800)
            .windowResizability(.contentMinSize)
            .onChange(of: fan.activeSelection) { old, new in
                draft.followActiveChange(from: old, to: new)
            }
        MenuBarExtra {
            MenuContent(fan: fan, monitor: monitor)
        } label: {
            Label(monitor.sample?.rpm.map { "\(Int($0.rounded())) RPM" } ?? "Fan", systemImage: "fan")
        }
    }
}
