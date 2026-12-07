import Foundation

enum FanControlProtocol {
    static let version = 6
    static let graphPayloadLimit = 2048
}

// The helper's entire surface. Replies are nil on success or the reason for refusal.
@objc(FanControlRPC) protocol FanControlRPC {
    func version(reply: @escaping (Int) -> Void)
    func fixed(_ rpm: Int, reply: @escaping (String?) -> Void)
    func curve(_ sensor: String, _ startC: Int, _ fullC: Int, reply: @escaping (String?) -> Void)
    /// JSON-encoded array of FanCurvePoint, checked by the helper before use.
    func graph(_ sensor: String, _ points: Data, reply: @escaping (String?) -> Void)
    /// Also renews the connection watchdog. JSON-encoded FanHelperStatus.
    func status(reply: @escaping (String) -> Void)
    func automatic(reply: @escaping (String?) -> Void)
}
