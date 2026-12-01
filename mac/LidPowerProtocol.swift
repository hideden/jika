import Foundation

enum JIKALidPowerService {
    static let name = "dev.hideden.jika.lid-power"
}

@objc(JIKALidPowerProtocol)
protocol JIKALidPowerProtocol {
    func setHeld(_ held: Bool, withReply reply: @escaping (Bool) -> Void)
}
