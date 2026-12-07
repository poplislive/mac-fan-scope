import Foundation

// The helper's session and recovery logic, without XPC, queues or files, so the software checks
// can drive it with a fake fan. The helper calls one instance from one serial queue.

/// The only fan operations a session needs. The helper backs these with the SMC bridge.
protocol FanHardware {
    func read() -> FanTelemetry?
    func claim(expectedAuto: Int, requested: Int) -> Bool
    func adjust(previous: Int, requested: Int) -> Bool
    func automatic(lastTarget: Int) -> Bool
}

/// Written before every Manual write so a restarted helper can recognise and undo its own state.
struct RecoveryRecord: Codable, Equatable {
    let before: Int
    let next: Int
}
protocol RecoveryJournal {
    func write(_ record: RecoveryRecord) -> Bool
    func remove() -> Bool
}

final class FanSession {
    static let watchdog: Duration = .seconds(12)   // crash backstop; a healthy app renews it every poll
    private struct Lease { let owner: UUID; var governor: FanGovernor; var expiry: ContinuousClock.Instant }
    private let hardware: FanHardware
    private let journal: RecoveryJournal
    private var lease: Lease?
    private(set) var pending: RecoveryRecord?
    private(set) var status = FanHelperStatus()

    /// `pending` is a journal left by an earlier helper process: undo it now if the fan is still ours.
    init(hardware: FanHardware, journal: RecoveryJournal, pending: RecoveryRecord?) {
        self.hardware = hardware
        self.journal = journal
        self.pending = pending
        if pending != nil { _ = stop("The helper restarted; returned to Automatic.") }
    }

    private func record(_ r: RecoveryRecord) -> Bool {
        guard journal.write(r) else { return false }
        pending = r
        return true
    }
    private func forgetJournal() -> Bool {
        guard pending != nil else { return true }
        guard journal.remove() else { return false }
        pending = nil
        return true
    }
    /// Ends any session and reports true only after reading the firmware back in Automatic.
    /// A fan some other controller holds is left alone.
    @discardableResult func stop(_ why: String?) -> Bool {
        lease = nil
        status = .init(released: why ?? status.released)
        guard let h = hardware.read() else { status.recoveryFailed = pending != nil; return false }
        if !h.automatic {
            guard let journal = pending,
                  [journal.before, journal.next].contains(where: { abs($0 - h.target) <= 2 }) else {
                _ = forgetJournal()   // not ours: do not take it over
                return false
            }
            guard hardware.automatic(lastTarget: h.target),
                  let after = hardware.read(), after.automatic else {
                status.recoveryFailed = true
                return false
            }
        }
        return forgetJournal()
    }
    /// Nil on success, otherwise the reason shown to the user.
    func start(owner: UUID, plan: FanPlan, now: ContinuousClock.Instant) -> String? {
        if let old = lease {
            guard old.owner == owner else { return "Another Mac Fan Scope connection controls the fan." }
            guard stop(nil) else { return "Automatic could not be verified before switching plans." }
        }
        guard pending == nil else { return "An earlier recovery is still pending." }
        guard let t = hardware.read() else { return FanRefusal.noTelemetry.description }
        do {
            let governor = try FanGovernor(plan: plan, telemetry: t, now: now)
            guard record(.init(before: t.target, next: governor.lastTarget)) else {
                return "Could not record a safe recovery point."
            }
            guard hardware.claim(expectedAuto: t.target, requested: governor.lastTarget) else {
                return stop(nil) ? "The firmware rejected the request; Automatic was verified."
                                 : "The request failed and Automatic could not be verified."
            }
            lease = Lease(owner: owner, governor: governor, expiry: now + Self.watchdog)
            status = .init(active: true, plan: plan, requested: governor.lastTarget, note: governor.note)
            return nil
        } catch { return (error as? FanRefusal)?.description ?? "The request was refused." }
    }
    /// Status doubles as the owner's heartbeat.
    func report(owner: UUID, now: ContinuousClock.Instant) -> FanHelperStatus {
        if var l = lease, l.owner == owner { l.expiry = now + Self.watchdog; lease = l }
        return status
    }
    func automatic(owner: UUID) -> String? {
        if let lease, lease.owner != owner { return "Another connection owns fan control." }
        if lease == nil, pending == nil, let h = hardware.read(), h.mode == 1 {
            return FanRefusal.externalControl.description
        }
        guard stop("Returned to Automatic by request.") else {
            return "Automatic could not be verified. If another app controls the fan, return it to Automatic there."
        }
        return nil
    }
    func disconnected(_ owner: UUID) {
        if lease?.owner == owner { stop("The app disconnected; returned to Automatic.") }
    }
    func tick(now: ContinuousClock.Instant) {
        guard var l = lease else {
            if pending != nil { stop(nil) }
            return
        }
        guard now < l.expiry else { stop("The connection watchdog expired; returned to Automatic."); return }
        switch l.governor.next(hardware.read(), now: now) {
        case .hold:
            status.note = l.governor.note
            lease = l
        case let .set(rpm, note):
            guard record(.init(before: l.governor.lastTarget, next: rpm)),
                  hardware.adjust(previous: l.governor.lastTarget, requested: rpm) else {
                stop("A fan write failed; returned to Automatic."); return
            }
            l.governor.accepted(rpm, now: now)
            lease = l
            status.requested = rpm
            status.note = note
        case let .restore(why): stop(why + " Returned to Automatic.")
        case let .stepAside(why):
            lease = nil
            _ = forgetJournal()
            status = .init(released: why)
        }
    }
    func terminate() {
        if pending != nil || lease != nil { stop(nil) }
    }
}
