import AppKit
import Combine
import Foundation
import ServiceManagement

/// App-level controller: owns the helper connection and the user's chosen plan for as long as the
/// app runs, whether or not a window is open. Fresh launches always start in Automatic.
@MainActor final class FanController: ObservableObject {
    static let service = "com.popl.macfanscope.fancontrol"
    @Published private(set) var ready = false
    @Published private(set) var busy = false
    @Published private(set) var message = "Starting…"
    @Published private(set) var helper = FanHelperStatus()
    /// The last selection the helper accepted, including the name as applied.
    @Published private(set) var intent: FanSelection?
    @Published private(set) var lastCommandReply: Date?
    private var connection: NSXPCConnection?
    private var generation = UUID()
    private var request: UUID?
    private var needsReapply = false
    private var upgradeTried = false
    /// Bumped whenever a command is sent or answered; a status reply from an older epoch is stale.
    private var epoch = 0
    private var reapplyTimes: [Date] = []
    private var activity: NSObjectProtocol?
    private let daemon = SMAppService.daemon(plistName: service + ".plist")

    var activeSelection: FanSelection? {
        guard ready, helper.active, let plan = helper.plan else { return nil }
        if let intent, intent.plan == plan { return intent }
        return FanSelection(plan: plan)
    }

    private var teamID: String? {
        guard let team = Bundle.main.object(forInfoDictionaryKey: "FanControlTeamIdentifier") as? String,
              team.range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil,
              FileManager.default.fileExists(atPath: Bundle.main.bundleURL
                .appending(path: "Contents/Library/LaunchDaemons/\(Self.service).plist").path(percentEncoded: false))
        else { return nil }
        return team
    }
    var isPackaged: Bool { teamID != nil }

    init() {
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.woke() }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.disconnect() }
        }
        connect()
    }
    /// Registers the bundled helper and sends the user to the normal approval screen if macOS needs it.
    func setup() {
        guard isPackaged else { return }
        do {
            let status = daemon.status
            if status == .notRegistered || status == .notFound { try daemon.register() }
        } catch {
            // macOS can record an approval request before register() reports an error.
            let status = daemon.status
            if status != .requiresApproval && status != .enabled {
                let e = error as NSError
                message = "macOS didn’t register the controller: \(e.localizedDescription) (\(e.domain) \(e.code))"
                return
            }
        }
        if daemon.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        connect()
    }
    func disconnect() {
        generation = UUID()
        invalidate("Controller disconnected.")
    }
    func connect() {
        generation = UUID()
        invalidate("Fan control is not included in this build.")
        guard let team = teamID else { return }
        guard daemon.status == .enabled else {
            message = daemon.status == .requiresApproval
                ? "Approve Mac Fan Scope in System Settings › General › Login Items & Extensions, then reconnect."
                : "The signed fan controller has not been enabled. Use Enable Fan Controller."
            return
        }
        let token = generation
        let c = NSXPCConnection(machServiceName: Self.service, options: .privileged)
        c.remoteObjectInterface = NSXPCInterface(with: FanControlRPC.self)
        c.setCodeSigningRequirement("anchor apple generic and identifier \"\(Self.service)\" and certificate leaf[subject.OU] = \"\(team)\"")
        c.interruptionHandler = { [weak self] in Task { @MainActor in self?.lost(token) } }
        c.invalidationHandler = c.interruptionHandler
        connection = c
        message = "Connecting to the signed fan controller…"
        c.resume()
        proxy(token)?.version { [weak self] version in
            Task { @MainActor in
                guard let self, self.generation == token else { return }
                guard version == FanControlProtocol.version else {
                    // One restart per launch: a second mismatch means the installed copy itself is stale.
                    guard !self.upgradeTried else {
                        self.invalidate("The fan controller is version \(version); this app needs \(FanControlProtocol.version). Reinstall Mac Fan Scope, then reconnect.")
                        return
                    }
                    self.upgradeTried = true
                    self.upgradeHelper(); return
                }
                self.ready = true
                self.message = "Fan controller connected. Automatic until you apply a plan."
                self.beginActivity()
                self.poll(token)
            }
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, self.generation == token, !self.ready else { return }
            self.lost(token)
        }
    }
    /// An older helper binary is still running after the app was replaced: restart it through the normal service API.
    private func upgradeHelper() {
        generation = UUID()
        invalidate("Updating the fan controller…")
        Task { @MainActor in
            do {
                try await daemon.unregister()
                // Registering straight after unregistering was refused on hardware (Operation not permitted)
                // while the same call seconds later succeeded: give Service Management a moment, then retry.
                var failure: Error?
                for _ in 0..<5 {
                    try? await Task.sleep(for: .seconds(2))
                    do { try daemon.register(); failure = nil; break } catch { failure = error }
                }
                if let failure { throw failure }
                if daemon.status == .requiresApproval {
                    SMAppService.openSystemSettingsLoginItems()
                    message = "Approve Mac Fan Scope in System Settings › General › Login Items & Extensions, then reconnect."
                } else {
                    try? await Task.sleep(for: .seconds(1))
                    connect()
                }
            } catch {
                message = "The fan controller could not be updated: \((error as NSError).localizedDescription) Use Enable Fan Controller to try again."
            }
        }
    }
    private func beginActivity() {
        // The helper holds the fan, but this app renews its watchdog: keep App Nap from throttling that.
        if activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep, reason: "Fan control watchdog")
        }
    }
    private func proxy(_ token: UUID) -> FanControlRPC? {
        connection?.remoteObjectProxyWithErrorHandler { [weak self] _ in
            Task { @MainActor in self?.lost(token) }
        } as? FanControlRPC
    }
    private func woke() { if intent != nil { needsReapply = true } }

    /// Status doubles as the heartbeat. Runs every 2 s while connected; an unanswered poll counts as a lost connection.
    private func poll(_ token: UUID, onReply: (() -> Void)? = nil) {
        guard generation == token, ready, let object = proxy(token) else { return }
        nextPoll?.cancel()
        nextPoll = nil
        let sent = epoch, call = UUID()
        pollCall = call
        object.status { [weak self] json in
            Task { @MainActor in
                guard let self, self.generation == token, self.pollCall == call else { return }
                self.pollCall = nil
                if sent == self.epoch {
                    onReply?()
                    self.apply(status: FanHelperStatus.decode(json))
                }
                self.nextPoll = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(2))
                    guard let self, !Task.isCancelled else { return }
                    self.nextPoll = nil
                    self.poll(token)
                }
            }
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard let self, self.generation == token, self.pollCall == call else { return }
            self.lost(token)
        }
    }
    private var pollCall: UUID?
    private var nextPoll: Task<Void, Never>?

    func manualOwner(observedAt: Date) -> String {
        if busy || (!ready && isPackaged) || lastCommandReply.map({ observedAt < $0 }) == true {
            return "checking ownership"
        }
        return helper.active ? "Mac Fan Scope" : "another app"
    }

    private func apply(status s: FanHelperStatus) {
        helper = s
        guard let wanted = intent, !s.active, !busy else { return }
        // The helper handed the fan back. Re-apply once after a wake or helper restart; otherwise respect it.
        if needsReapply, reapplyTimes.filter({ $0 > .now.addingTimeInterval(-60) }).count < 3 {
            needsReapply = false
            reapplyTimes.append(.now)
            send(wanted, announce: "Re-applied \(wanted.summary) after wake or reconnect.")
        } else {
            needsReapply = false
            intent = nil
            message = s.released ?? "macOS has the fan again."
        }
    }
    private func lost(_ token: UUID) {
        guard generation == token else { return }
        generation = UUID()
        if intent != nil { needsReapply = true }
        invalidate("Controller unavailable. The helper returns the fan to Automatic when it loses this app. Reconnecting…")
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard let self, !self.ready, self.connection == nil else { return }
            self.connect()
        }
    }
    private func invalidate(_ reason: String) {
        connection?.invalidate()
        connection = nil
        nextPoll?.cancel()
        nextPoll = nil
        pollCall = nil
        request = nil
        ready = false
        helper = FanHelperStatus()
        busy = false
        message = reason
    }

    func apply(_ selection: FanSelection) {
        // A second name for the exact running plan requires no hardware write.
        if !busy, activeSelection?.plan == selection.plan {
            intent = selection
            message = "Applied \(selection.title)."
        } else {
            send(selection, announce: nil)
        }
    }

    private func send(_ selection: FanSelection, announce: String?) {
        run(success: { [weak self] in self?.intent = selection; return announce ?? "Applied \(selection.title). Compare requested and measured RPM above." },
            failure: { [weak self] in if announce != nil { self?.intent = nil } }) { proxy, reply in
            switch selection.plan {
            case let .fixed(rpm): proxy.fixed(rpm, reply: reply)
            case let .sensor(id, s, f): proxy.curve(id, s, f, reply: reply)
            case let .graph(id, points):
                guard let payload = try? JSONEncoder().encode(points) else {
                    reply("The graph curve could not be encoded.")
                    return
                }
                proxy.graph(id, payload, reply: reply)
            }
        }
    }
    func automatic() {
        run(success: { [weak self] in self?.intent = nil; return "Automatic restored; firmware mode read back." }) { $0.automatic(reply: $1) }
    }
    private func run(success: @escaping () -> String, failure: @escaping () -> Void = {},
                     _ command: (FanControlRPC, @escaping (String?) -> Void) -> Void) {
        guard ready, !busy, let object = proxy(generation) else { return }
        let token = generation, call = UUID()
        request = call
        busy = true
        epoch += 1
        command(object) { [weak self] rejection in
            Task { @MainActor in
                guard let self, self.generation == token, self.request == call else { return }
                self.request = nil
                self.lastCommandReply = .now
                self.epoch += 1
                let message: String
                if let rejection {
                    failure()
                    message = rejection
                } else {
                    message = success()
                }
                // Resolve the command against fresh helper state before showing its result.
                self.poll(token) { [weak self] in
                    self?.busy = false
                    self?.message = message
                }
            }
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard let self, self.generation == token, self.request == call, self.busy else { return }
            self.lost(token)
        }
    }
}

extension FanHelperStatus {
    static func decode(_ json: String) -> FanHelperStatus {
        (try? JSONDecoder().decode(FanHelperStatus.self, from: Data(json.utf8))) ?? FanHelperStatus()
    }
}
