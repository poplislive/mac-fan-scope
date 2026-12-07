import Darwin
import Foundation
import Security

private let name = "com.popl.macfanscope.fancontrol"

/// The real fan, through the private SMC bridge.
private struct SMCFan: FanHardware {
    func read() -> FanTelemetry? {
        var r = ScopeHardwareReading()
        guard scope_hardware_read(&r) else { return nil }
        var temps = [String: Double]()
        for sensor in FanSensors.all {
            var v = 0.0
            if readTelemetry(sensor.id, &v), (1.0...130.0).contains(v) { temps[sensor.id] = v }
        }
        return .init(mode: Int(r.mode), minimum: Int(r.minimum), maximum: Int(r.maximum),
                     target: Int(r.target), measured: r.measured, temps: temps)
    }
    func claim(expectedAuto: Int, requested: Int) -> Bool { scope_hardware_claim(Int32(expectedAuto), Int32(requested)) }
    func adjust(previous: Int, requested: Int) -> Bool { scope_hardware_adjust(Int32(previous), Int32(requested)) }
    func automatic(lastTarget: Int) -> Bool { scope_hardware_automatic(Int32(lastTarget)) }
}
private struct FileJournal: RecoveryJournal {
    let file: URL
    func write(_ r: RecoveryRecord) -> Bool {
        do { try JSONEncoder().encode(r).write(to: file, options: .atomic); return true } catch { return false }
    }
    func remove() -> Bool { (try? FileManager.default.removeItem(at: file)) != nil }
}

private final class Controller {
    private let queue = DispatchQueue(label: "com.popl.macfanscope.session")
    private let directory = URL(fileURLWithPath: "/private/var/db/com.popl.macfanscope", isDirectory: true)
    private var file: URL { directory.appendingPathComponent("recovery.json") }
    /// Nil when the protected recovery file cannot be trusted; then nothing is ever written to the fan.
    private var session: FanSession?
    private let unavailable = "The controller could not initialize its protected recovery file."

    init() {
        guard mkdir(directory.path, 0o700) == 0 || errno == EEXIST else { return }
        var st = stat()
        guard lstat(directory.path,&st) == 0, st.st_uid == 0,
              st.st_mode & S_IFMT == S_IFDIR, st.st_mode & 0o077 == 0 else { return }
        var pending: RecoveryRecord?
        if lstat(file.path,&st) == 0 {
            guard st.st_uid == 0, st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1,
                  st.st_size > 0, st.st_size <= 1024,
                  let bytes = try? Data(contentsOf: file),
                  let record = try? JSONDecoder().decode(RecoveryRecord.self, from: bytes),
                  (500...7000).contains(record.before), (500...7000).contains(record.next) else { return }
            pending = record
        } else if errno != ENOENT { return }
        session = FanSession(hardware: SMCFan(), journal: FileJournal(file: file), pending: pending)
    }
    func start(owner: UUID, plan: FanPlan, reply: @escaping (String?) -> Void) {
        queue.async { reply(self.session.map { $0.start(owner: owner, plan: plan, now: .now) } ?? self.unavailable) }
    }
    func report(owner: UUID, reply: @escaping (String) -> Void) {
        queue.async {
            let status = self.session?.report(owner: owner, now: .now) ?? FanHelperStatus()
            reply(String(decoding: (try? JSONEncoder().encode(status)) ?? Data(), as: UTF8.self))
        }
    }
    func automatic(owner: UUID, reply: @escaping (String?) -> Void) {
        queue.async { reply(self.session.map { $0.automatic(owner: owner) } ?? self.unavailable) }
    }
    func disconnected(_ owner: UUID) { queue.async { self.session?.disconnected(owner) } }
    func tick() { queue.async { self.session?.tick(now: .now) } }
    func terminate() {
        queue.async {
            self.session?.terminate()
            Darwin.exit(0)
        }
    }
}

private final class Peer: NSObject, FanControlRPC {
    let id = UUID()
    let controller: Controller
    init(_ controller: Controller) { self.controller=controller }
    func version(reply: @escaping (Int) -> Void) { reply(FanControlProtocol.version) }
    func fixed(_ rpm: Int, reply: @escaping (String?) -> Void) { controller.start(owner:id,plan:.fixed(rpm),reply:reply) }
    func curve(_ sensor: String, _ startC: Int, _ fullC: Int, reply: @escaping (String?) -> Void) {
        controller.start(owner:id,plan:.sensor(sensor,start:startC,full:fullC),reply:reply)
    }
    func graph(_ sensor: String, _ data: Data, reply: @escaping (String?) -> Void) {
        guard data.count <= FanControlProtocol.graphPayloadLimit,
              let points = try? JSONDecoder().decode([FanCurvePoint].self, from: data),
              FanPolicy.validGraph(points) else {
            reply(FanRefusal.badGraph.description)
            return
        }
        controller.start(owner: id, plan: .graph(sensor, points: points), reply: reply)
    }
    func status(reply: @escaping (String) -> Void) { controller.report(owner:id,reply:reply) }
    func automatic(reply: @escaping (String?) -> Void) { controller.automatic(owner:id,reply:reply) }
}
private final class Delegate: NSObject, NSXPCListenerDelegate {
    let controller: Controller
    init(_ controller: Controller) { self.controller=controller }
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection conn: NSXPCConnection) -> Bool {
        let peer=Peer(controller)
        conn.exportedObject=peer
        conn.exportedInterface=NSXPCInterface(with:FanControlRPC.self)
        let disconnect: @Sendable () -> Void = { [controller, id=peer.id] in controller.disconnected(id) }
        conn.invalidationHandler=disconnect
        conn.interruptionHandler=disconnect
        conn.resume()
        return true
    }
}
@main enum FanService {
    static func main() {
        var me: SecCode?
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        guard geteuid()==0,
              SecCodeCopySelf([], &me)==errSecSuccess, let me,
              SecCodeCopyStaticCode(me, [], &staticCode)==errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode,SecCSFlags(rawValue:kSecCSSigningInformation),&info)==errSecSuccess,
              let fields=info as? [String:Any], let team=fields[kSecCodeInfoTeamIdentifier as String] as? String,
              team.range(of:"^[A-Z0-9]{10}$",options:.regularExpression) != nil else {
            fputs("Refused: this service requires an Apple-signed identity and administrator enrollment.\n",stderr)
            return
        }
        let driver=Controller()
        let delegate=Delegate(driver)
        let listener=NSXPCListener(machServiceName:name)
        listener.setConnectionCodeSigningRequirement("anchor apple generic and identifier \"com.popl.macfanscope\" and certificate leaf[subject.OU] = \"\(team)\"")
        listener.delegate=delegate
        let timer=DispatchSource.makeTimerSource(queue:.global(qos:.utility))
        timer.schedule(deadline:.now(),repeating:.milliseconds(1000),leeway:.milliseconds(50))
        timer.setEventHandler { driver.tick() }
        timer.resume()
        signal(SIGTERM,SIG_IGN)
        let termination=DispatchSource.makeSignalSource(signal:SIGTERM,queue:.global(qos:.utility))
        termination.setEventHandler { driver.terminate() }
        termination.resume()
        listener.resume()
        withExtendedLifetime((delegate,listener,timer,termination)) { RunLoop.current.run() }
    }
}
