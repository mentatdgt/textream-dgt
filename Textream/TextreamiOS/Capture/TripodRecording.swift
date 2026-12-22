import Foundation

nonisolated enum TripodRecording {
    static let framesPerSecond: Int32 = 25
    static let shutterDenominator: Int32 = 50
    static let isoKey = "ios.tripodISO"
    static let defaultISO: Float = 100

    static func supportsTiming(
        width: Int32,
        height: Int32,
        frameRateRanges: [ClosedRange<Double>],
        minExposureSeconds: Double,
        maxExposureSeconds: Double
    ) -> Bool {
        let shutterSeconds = 1 / Double(shutterDenominator)
        return width == 3840 && height == 2160
            && frameRateRanges.contains { $0.contains(Double(framesPerSecond)) }
            && minExposureSeconds <= shutterSeconds && shutterSeconds <= maxExposureSeconds
    }

    static func landscapeAngle(near angle: CGFloat) -> CGFloat? {
        guard angle.isFinite else { return nil }
        let normalized = (angle.truncatingRemainder(dividingBy: 360) + 360)
            .truncatingRemainder(dividingBy: 360)
        if normalized < 45 || normalized > 315 { return 0 }
        if normalized > 135 && normalized < 225 { return 180 }
        return nil
    }

    static func clampISO(_ iso: Float, to range: ClosedRange<Float>) -> Float {
        min(max(iso.isFinite ? iso : defaultISO, range.lowerBound), range.upperBound)
    }

    static func preferredISO(from defaults: UserDefaults = .standard) -> Float {
        (defaults.object(forKey: isoKey) as? NSNumber)?.floatValue ?? defaultISO
    }

    static func saveISO(_ iso: Float, to defaults: UserDefaults = .standard) {
        defaults.set(iso, forKey: isoKey)
    }

    static func logUnavailableReason(hasCompatibleFormat: Bool) -> String {
        if hasCompatibleFormat {
            return "This camera offers Apple Log 2, but 10-bit Log 2 export is unverified in Textream’s movie pipeline."
        }
        return "This camera has no Apple Log 2 movie format at 4K, 25 fps and 1/50 s."
    }
}
