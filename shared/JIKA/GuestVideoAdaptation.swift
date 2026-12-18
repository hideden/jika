import Foundation

enum GuestVideoDelivery: String, Sendable {
    case delivered
    case waitingForKeyframe
    case congested
}

struct GuestVideoProfile: Equatable, Sendable {
    let quality: GuestVideoQuality
    let framesPerSecond: Double

    var frameInterval: TimeInterval { 1 / framesPerSecond }
    // Three consecutive losses can span four seconds at the 0.5 fps floor.
    var pressureWindow: TimeInterval { max(2, 2.5 * frameInterval) }
}

/// Measures actual evictions while the sender is suspended in a slow WebKit call.
struct GuestVideoQueuePressure {
    enum Feedback { case none, overflow, sustained }

    private var firstDrop: TimeInterval?
    private var lastDrop: TimeInterval?
    private var count = 0
    private var hasNewDrop = false
    private let window: TimeInterval

    init(window: TimeInterval = 2) { self.window = window }

    mutating func recordDrop(at time: TimeInterval) {
        if lastDrop.map({ time - $0 > window }) ?? true {
            firstDrop = time
            count = 0
        }
        hasNewDrop = true
        lastDrop = time
        count = min(count + 1, GuestVideoAdaptation.minimumOverflows)
    }

    mutating func consume(at time: TimeInterval) -> Feedback {
        guard hasNewDrop, let firstDrop, let lastDrop,
              time - lastDrop <= window else {
            self = Self(window: window)
            return .none
        }
        hasNewDrop = false
        if count >= GuestVideoAdaptation.minimumOverflows,
           lastDrop - firstDrop >= GuestVideoAdaptation.minimumPressureDuration {
            self = Self(window: window)
            return .sustained
        }
        return .overflow
    }
}

struct GuestVideoAdaptation {
    fileprivate static let minimumPressureDuration: TimeInterval = 0.45
    fileprivate static let minimumOverflows = 3
    private static let downgradeCooldown: TimeInterval = 1.5
    private static let retryDuration: TimeInterval = 12
    private static let recoveryDuration: TimeInterval = 3

    let preference: ScreenVideoPreference
    private let profiles: [GuestVideoProfile]
    private var level = 0
    var profile: GuestVideoProfile { profiles[level] }
    private var lastObservation: TimeInterval?
    private var lastChange: TimeInterval?
    private var lastUpgrade: TimeInterval?
    private var retrySlowly = false
    private var pressureStartedAt: TimeInterval?
    private var overflowCount = 0
    private var recoveryStartedAt: TimeInterval?
    private var recentDeliveries: [TimeInterval] = []

    init(preference: ScreenVideoPreference = ScreenVideoPreference()) {
        self.preference = preference
        let quality = preference.quality
        let floor = preference.minimumFPS
        let lowerResolutions: [GuestVideoQuality]
        switch quality {
        case .high: lowerResolutions = [.medium, .low]
        case .medium: lowerResolutions = [.low]
        case .low: lowerResolutions = []
        }
        // Desktop text keeps its original detail until even the lowest cadence is congested.
        let rates = [Double(quality.framesPerSecond), 30, 20, 15, 10, 5, 2.5, 1].filter { $0 > floor } + [floor]
        profiles = rates.map { GuestVideoProfile(quality: quality, framesPerSecond: $0) }
            + lowerResolutions.map { GuestVideoProfile(quality: $0, framesPerSecond: floor) }
    }

    mutating func setPreference(_ selection: ScreenVideoPreference) {
        guard selection != preference else { return }
        let previousPreference = preference
        let previousProfile = profile
        self = Self(preference: selection)
        if selection.quality == previousPreference.quality {
            // Changing only the floor must not jump to full resolution on an already congested link.
            let targetFPS = max(previousProfile.framesPerSecond, selection.minimumFPS)
            level = profiles.firstIndex {
                $0.quality == previousProfile.quality && $0.framesPerSecond <= targetFPS
            } ?? 0
        }
    }

    mutating func recordDelivery(_ delivery: GuestVideoDelivery, at time: TimeInterval,
                                 queuePressure: GuestVideoQueuePressure.Feedback = .none) -> GuestVideoProfile? {
        guard time.isFinite, lastObservation.map({ time >= $0 }) ?? true else { return nil }
        lastObservation = time
        if queuePressure != .none {
            return recordCongestion(at: time, sustainedEvictions: queuePressure == .sustained)
        }
        switch delivery {
        case .congested:
            return recordCongestion(at: time)
        case .waitingForKeyframe:
            return nil
        case .delivered:
            return recordSuccess(at: time)
        }
    }

    private mutating func recordCongestion(at time: TimeInterval, sustainedEvictions: Bool = false) -> GuestVideoProfile? {
        clearRecovery()
        guard level + 1 < profiles.count else { return nil }
        if pressureStartedAt.map({ time - $0 > profile.pressureWindow }) ?? true {
            pressureStartedAt = time
            overflowCount = 0
        }
        overflowCount += 1
        let sustainedFeedback = overflowCount >= Self.minimumOverflows
            && pressureStartedAt.map { time - $0 >= Self.minimumPressureDuration } == true
        guard sustainedFeedback || sustainedEvictions,
              lastChange.map({ time - $0 >= Self.downgradeCooldown }) ?? true else { return nil }
        // Wait longer before retrying a profile that quickly caused congestion.
        if let upgrade = lastUpgrade, time - upgrade < Self.retryDuration {
            retrySlowly = true
        }
        lastUpgrade = nil
        return changeLevel(to: level + 1, at: time)
    }

    private mutating func recordSuccess(at time: TimeInterval) -> GuestVideoProfile? {
        guard level > 0 else { return nil }
        // Allow at least three frame intervals at very low FPS, including some timing jitter.
        let duration = retrySlowly ? Self.retryDuration : max(Self.recoveryDuration, 3 * profile.frameInterval)
        let maximumDeliveryGap = max(0.75, 1.5 * profile.frameInterval)
        // Require sustained motion, but do not demand more samples than this profile can produce.
        let minimumRecentDeliveries = max(3, Int(min(4, 0.8 * profile.framesPerSecond) * duration))
        if recentDeliveries.last.map({ time - $0 > maximumDeliveryGap }) ?? true {
            clearRecovery()
            recoveryStartedAt = time
        }
        if recentDeliveries.count == minimumRecentDeliveries { recentDeliveries.removeFirst() }
        recentDeliveries.append(time)
        guard let recoveryStartedAt, let earliestRecent = recentDeliveries.first,
              time - recoveryStartedAt >= duration, time - earliestRecent <= duration,
              recentDeliveries.count >= minimumRecentDeliveries else { return nil }
        lastUpgrade = time
        retrySlowly = false
        return changeLevel(to: level - 1, at: time)
    }

    private mutating func clearRecovery() {
        recoveryStartedAt = nil
        recentDeliveries.removeAll(keepingCapacity: true)
    }

    private mutating func changeLevel(to newLevel: Int, at time: TimeInterval) -> GuestVideoProfile {
        level = newLevel
        lastChange = time
        pressureStartedAt = nil
        overflowCount = 0
        clearRecovery()
        return profile
    }
}
