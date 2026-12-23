import Foundation
import Testing
@testable import TextreamiOS

@Suite("Tripod recording")
struct TripodRecordingTests {
    @Test
    func requiresExactResolutionAndSupportedFrameAndExposureDurations() {
        #expect(TripodRecording.supportsTiming(
            width: 3840, height: 2160, frameRateRanges: [24...60],
            minExposureSeconds: 1.0 / 1000, maxExposureSeconds: 1.0 / 25
        ))
        #expect(!TripodRecording.supportsTiming(
            width: 1920, height: 1080, frameRateRanges: [24...60],
            minExposureSeconds: 1.0 / 1000, maxExposureSeconds: 1.0 / 25
        ))
        #expect(!TripodRecording.supportsTiming(
            width: 3840, height: 2160, frameRateRanges: [30...30, 60...60],
            minExposureSeconds: 1.0 / 1000, maxExposureSeconds: 1.0 / 25
        ))
        #expect(!TripodRecording.supportsTiming(
            width: 3840, height: 2160, frameRateRanges: [24...60],
            minExposureSeconds: 1.0 / 500, maxExposureSeconds: 1.0 / 60
        ))
    }

    @Test
    func allowsSmallTimingRoundingWithoutAllowingDifferentCameraSettings() {
        #expect(TripodRecording.matchesFrameDuration(1.0 / 25.01))
        #expect(!TripodRecording.matchesFrameDuration(1.0 / 24))
        #expect(!TripodRecording.matchesFrameDuration(1.0 / 30))
        #expect(!TripodRecording.matchesFrameDuration(.nan))
        #expect(TripodRecording.matchesShutter(0.0198))
        #expect(!TripodRecording.matchesShutter(1.0 / 60))
        #expect(!TripodRecording.matchesShutter(.nan))
    }

    @Test
    func snapsCaptureAnglesForBothFrontCameraSensorMounts() {
        // Older front cameras use 0° and 180° in landscape. The iPhone 17
        // front camera uses 90° and 270° for the same device orientations.
        #expect(TripodRecording.snappedCaptureAngle(near: 358) == 0)
        #expect(TripodRecording.snappedCaptureAngle(near: 183) == 180)
        #expect(TripodRecording.snappedCaptureAngle(near: 92) == 90)
        #expect(TripodRecording.snappedCaptureAngle(near: -91) == 270)
        #expect(TripodRecording.snappedCaptureAngle(near: .nan) == nil)
    }

    @Test
    func persistsUserISOAndClampsToTheCurrentFormat() throws {
        let suite = "TripodRecordingTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(TripodRecording.preferredISO(from: defaults) == 100)
        TripodRecording.saveISO(640, to: defaults)
        #expect(TripodRecording.preferredISO(from: defaults) == 640)
        #expect(TripodRecording.clampISO(640, to: 40...400) == 400)
        #expect(TripodRecording.clampISO(10, to: 40...400) == 40)
        #expect(TripodRecording.clampISO(.nan, to: 40...400) == 100)
        #expect(TripodRecording.preferredISO(from: defaults) == 640)
    }

    @Test
    func defaultsToStandardAndRemembersTheChosenMode() throws {
        let suite = "TripodRecordingModeTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(TripodRecording.preferredMode(from: defaults) == .standard)
        TripodRecording.saveMode(.appleLog2, to: defaults)
        #expect(TripodRecording.preferredMode(from: defaults) == .appleLog2)
        defaults.set("unknown profile", forKey: TripodRecording.modeKey)
        #expect(TripodRecording.preferredMode(from: defaults) == .standard)
    }
}
