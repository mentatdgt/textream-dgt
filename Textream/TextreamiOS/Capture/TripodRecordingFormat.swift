@preconcurrency import AVFoundation

extension TripodRecording {
    nonisolated static let frameDuration = CMTime(value: 1, timescale: framesPerSecond)
    nonisolated static let shutter = CMTime(value: 1, timescale: shutterDenominator)

    nonisolated static func format(forMode mode: Mode, on device: AVCaptureDevice) -> AVCaptureDevice.Format? {
        switch mode {
        case .standard: format(for: .sRGB, on: device)
        case .appleLog2: format(for: .appleLog2, on: device, outputClass: AVCaptureVideoDataOutput.self)
        }
    }

    nonisolated static func format(
        for colorSpace: AVCaptureColorSpace,
        on device: AVCaptureDevice,
        outputClass: AnyClass = AVCaptureMovieFileOutput.self,
        matching isEligible: (AVCaptureDevice.Format) -> Bool = { _ in true }
    ) -> AVCaptureDevice.Format? {
        device.formats.filter { format in
            let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return isEligible(format) && format.supportedColorSpaces.contains(colorSpace)
                && !format.unsupportedCaptureOutputClasses.contains { $0 == outputClass }
                && supportsTiming(
                    width: dimensions.width,
                    height: dimensions.height,
                    frameRateRanges: format.videoSupportedFrameRateRanges.map { $0.minFrameRate...$0.maxFrameRate },
                    minExposureSeconds: format.minExposureDuration.seconds,
                    maxExposureSeconds: format.maxExposureDuration.seconds
                )
        }.min { first, second in
            // Prefer an autofocus format without automatic subject framing.
            let firstHasFocus = first.autoFocusSystem != .none
            let secondHasFocus = second.autoFocusSystem != .none
            if firstHasFocus != secondHasFocus { return firstHasFocus }
            return !first.isCenterStageSupported && second.isCenterStageSupported
        }
    }
}
