import SwiftUI
import AppKit
import Combine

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
    let minimumRPM: Double?
    let maximumRPM: Double?
    let sensors: [Sensor]
    static func capture() -> Self {
        func read(_ key: String, _ range: ClosedRange<Double>) -> Double? {
            var v = 0.0
            return key.withCString { readTelemetry($0, &v) } && range.contains(v) ? v : nil
        }
        let map = [("Te05", "CPU efficiency 1"), ("Te09", "CPU efficiency 3"),
                   ("Tp01", "CPU performance 1"), ("Tp05", "CPU performance 2"),
                   ("Tp09", "CPU performance 3"), ("Tp0D", "CPU performance 4"),
                   ("Tp0V", "CPU performance 5"), ("Tp0Y", "CPU performance 6"),
                   ("Tg0G", "GPU sensor 1"), ("Tg0H", "GPU sensor 2"),
                   ("Tg0K", "GPU sensor 3"), ("Tg0L", "GPU sensor 4"), ("Tm0p", "Memory proximity")]
        let status: String
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: status = "Nominal"
        case .fair: status = "Fair"
        case .serious: status = "Serious"
        case .critical: status = "Critical"
        @unknown default: status = "Unknown"
        }
        return .init(timestamp: .now, thermalState: status, fanCount: read("FNum", 0...16).map { Int($0) },
                     rpm: read("F0Ac", 0...15000), minimumRPM: read("F0Mn", 0...15000),
                     maximumRPM: read("F0Mx", 0...15000),
                     sensors: map.map { id, name in
                         Sensor(id: id, name: name, celsius: read(id, 1...130))
                     })
    }
    var peakCPU: Double? { sensors.filter { $0.name.hasPrefix("CPU") }.compactMap(\.celsius).max() }
}
@MainActor final class Monitor: ObservableObject {
    @Published private(set) var sample: Sample?
    private var pending = false
    func refresh() {
        guard !pending else { return }
        pending = true
        Task {
            let latest = await Task.detached(priority: .utility) { Sample.capture() }.value
            self.sample = latest
            self.pending = false
        }
    }
}
struct Dashboard: View {
    @ObservedObject var monitor: Monitor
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
    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Mac Fan Scope").font(.largeTitle.bold())
                    Label("Read-only · No fan settings changed", systemImage: "lock.shield")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer()
                Picker("Temperature units", selection: $fahrenheit) {
                    Text("°C").tag(false)
                    Text("°F").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 90)
                Button { monitor.refresh() } label: { Image(systemName: "arrow.clockwise") }
                    .accessibilityLabel("Refresh readings").help("Refresh readings")
            }
            HStack(spacing: 12) {
                tile("Fan speed", rpm(sample?.rpm), "fan")
                tile("Hottest monitored CPU sensor", temp(sample?.peakCPU), "thermometer.medium")
                tile("macOS thermal state", sample?.thermalState ?? "Reading…", "gauge.with.dots.needle.33percent")
            }
            HStack {
                Text("Fan 1 rated range")
                Spacer()
                Text(sample?.minimumRPM != nil && sample?.maximumRPM != nil
                     ? rpm(sample?.minimumRPM) + " to " + rpm(sample?.maximumRPM) : "Unavailable")
            }
            .font(.callout).foregroundStyle(.secondary)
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
            HStack {
                Text("Unavailable means this sensor did not return a valid reading.")
                Spacer()
                if let timestamp = sample?.timestamp {
                    Text("Updated \(timestamp.formatted(date: .omitted, time: .standard))")
                }
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .padding(24).frame(minWidth: 650, minHeight: 470)
        .onAppear { monitor.refresh() }.onReceive(timer) { _ in monitor.refresh() }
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
@main struct MacFanScopeApp: App {
    @StateObject private var monitor = Monitor()
    init() {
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
        Window("Mac Fan Scope", id: "dashboard") { Dashboard(monitor: monitor) }
            .defaultSize(width: 760, height: 570)
    }
}
