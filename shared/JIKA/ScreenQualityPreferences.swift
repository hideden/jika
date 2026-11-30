import CoreGraphics
import Foundation

struct ScreenVideoViewport: Equatable, Sendable {
    private static let maximumDimension = 8192
    let width: Int
    let height: Int

    init?(width: Int, height: Int) {
        guard (2...Self.maximumDimension).contains(width), (2...Self.maximumDimension).contains(height) else { return nil }
        self.width = width
        self.height = height
    }

    init?(points: CGSize, displayScale: CGFloat, zoom: CGFloat = 1) {
        guard displayScale > 0, zoom >= 1 else { return nil }
        let width = (points.width * displayScale * zoom).rounded(.up)
        let height = (points.height * displayScale * zoom).rounded(.up)
        guard width.isFinite, height.isFinite, width >= 2, height >= 2 else { return nil }
        let limit = CGFloat(Self.maximumDimension)
        self.init(width: Int(min(width, limit)), height: Int(min(height, limit)))
    }

    init?(wireValue: String) {
        guard wireValue.utf8.count <= 9 else { return nil }
        let parts = wireValue.split(separator: "x")
        guard parts.count == 2, let width = Int(parts[0]), let height = Int(parts[1]),
              wireValue == "\(width)x\(height)" else { return nil }
        self.init(width: width, height: height)
    }

    var wireValue: String { "\(width)x\(height)" }
}

struct ScreenVideoPreference: Equatable, Sendable {
    let quality: GuestVideoQuality
    let minimumFPS: Double

    init(quality: GuestVideoQuality = .high, minimumFPS: Double = ScreenQualityPreferences.defaultMinimumFPS) {
        self.quality = quality
        self.minimumFPS = ScreenQualityPreferences.normalizedMinimumFPS(minimumFPS)
    }

    init?(wireValue: String) {
        let fields = wireValue.split(separator: ":", omittingEmptySubsequences: false)
        guard let first = fields.first, let quality = GuestVideoQuality(rawValue: String(first)) else { return nil }
        if fields.count == 1 {
            self.init(quality: quality)
        } else {
            guard fields.count == 2, let fps = Double(fields[1]),
                  ScreenQualityPreferences.minimumFPSRange.contains(fps),
                  ScreenQualityPreferences.normalizedMinimumFPS(fps) == fps,
                  Self.frameRateToken(fps) == fields[1] else { return nil }
            self.init(quality: quality, minimumFPS: fps)
        }
    }

    var wireValue: String {
        minimumFPS == ScreenQualityPreferences.defaultMinimumFPS ? quality.rawValue : "\(quality.rawValue):\(Self.frameRateToken(minimumFPS))"
    }

    private static func frameRateToken(_ fps: Double) -> String {
        fps.rounded() == fps ? String(Int(fps)) : String(fps)
    }
}

enum ScreenQualityPreferences {
    enum Direction {
        case receive, send

        var key: String {
            switch self {
            case .receive: "screen.video.receiveQuality"
            case .send: "screen.video.sendQualityLimit"
            }
        }
    }

    static let didChange = Notification.Name("jika.screenQualityDidChange")
    static let minimumFPSKey = "screen.video.receiveMinimumFPS"
    static let minimumFPSRange = 0.5...30.0
    static let minimumFPSStep = 0.5
    static let defaultMinimumFPS = 10.0

    static func normalizedMinimumFPS(_ value: Double) -> Double {
        guard value.isFinite else { return defaultMinimumFPS }
        let clamped = min(minimumFPSRange.upperBound, max(minimumFPSRange.lowerBound, value))
        return (clamped / minimumFPSStep).rounded() * minimumFPSStep
    }

    static func minimumFPS(in defaults: UserDefaults = .standard) -> Double {
        guard let value = defaults.object(forKey: minimumFPSKey) as? NSNumber else { return defaultMinimumFPS }
        return normalizedMinimumFPS(value.doubleValue)
    }

    static func saveMinimumFPS(_ value: Double, in defaults: UserDefaults = .standard) {
        let fps = normalizedMinimumFPS(value)
        guard (defaults.object(forKey: minimumFPSKey) as? NSNumber)?.doubleValue != fps else { return }
        defaults.set(fps, forKey: minimumFPSKey)
        NotificationCenter.default.post(name: didChange, object: nil)
    }

    static func receivePreference(in defaults: UserDefaults) -> ScreenVideoPreference {
        ScreenVideoPreference(quality: quality(for: .receive, in: defaults), minimumFPS: minimumFPS(in: defaults))
    }

    static func quality(for direction: Direction, in defaults: UserDefaults = .standard) -> GuestVideoQuality {
        defaults.string(forKey: direction.key).flatMap(GuestVideoQuality.init(rawValue:)) ?? .high
    }

    static func save(_ quality: GuestVideoQuality, for direction: Direction = .receive,
                     in defaults: UserDefaults = .standard) {
        guard Self.quality(for: direction, in: defaults) != quality else { return }
        defaults.set(quality.rawValue, forKey: direction.key)
        NotificationCenter.default.post(name: didChange, object: nil)
    }
}
