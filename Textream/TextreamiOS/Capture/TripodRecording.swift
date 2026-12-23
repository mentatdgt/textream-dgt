import Foundation

nonisolated enum TripodRecording {
    enum Mode: String, CaseIterable, Sendable {
        case standard = "Standard SDR"
        case appleLog2 = "Apple Log 2"
    }

    static let framesPerSecond: Int32 = 25
    static let shutterDenominator: Int32 = 50
    static let isoKey = "ios.tripodISO"
    static let modeKey = "ios.tripodRecordingMode"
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

    static func matchesFrameDuration(_ seconds: Double) -> Bool {
        seconds > 0 && abs(1 / seconds - Double(framesPerSecond)) <= 0.05
    }

    static func matchesShutter(_ seconds: Double) -> Bool {
        // The sensor may round exposure to its nearest line time.
        abs(seconds - 1 / Double(shutterDenominator)) <= 0.00025
    }

    static func snappedCaptureAngle(near angle: CGFloat) -> CGFloat? {
        guard angle.isFinite else { return nil }
        let normalized = (angle.truncatingRemainder(dividingBy: 360) + 360)
            .truncatingRemainder(dividingBy: 360)
        return ((normalized / 90).rounded() * 90).truncatingRemainder(dividingBy: 360)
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

    static func preferredMode(from defaults: UserDefaults = .standard) -> Mode {
        defaults.string(forKey: modeKey).flatMap(Mode.init(rawValue:)) ?? .standard
    }

    static func saveMode(_ mode: Mode, to defaults: UserDefaults = .standard) {
        defaults.set(mode.rawValue, forKey: modeKey)
    }
}
