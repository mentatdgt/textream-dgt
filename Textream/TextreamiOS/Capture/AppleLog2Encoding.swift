@preconcurrency import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

nonisolated enum AppleLog2Encoding {
    private static let pixelFormats: [OSType] = [
        kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
        kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
        kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
        kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
    ]

    static let tag = kCVImageBufferLogTransferFunction_AppleLog2 as String

    static var isAvailable: Bool {
        #if TEXTREAM_IOS26_SDK
        false
        #else
        if #available(iOS 27, *) { true } else { false }
        #endif
    }

    static func configure(_ output: AVCaptureVideoDataOutput) throws {
        let available = output.availableVideoPixelFormatTypes
        guard let pixelFormat = pixelFormats.first(where: available.contains),
              let connection = output.connection(with: .video), connection.isVideoRotationAngleSupported(0) else {
            throw Failure("This camera has no native 10-bit video output for Apple Log 2.")
        }
        output.automaticallyConfiguresOutputBufferDimensions = false
        output.deliversPreviewSizedOutputBuffers = false
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: pixelFormat]
        output.alwaysDiscardsLateVideoFrames = true
        connection.videoRotationAngle = 0
        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = false
        }
        if connection.isVideoStabilizationSupported { connection.preferredVideoStabilizationMode = .off }
    }

    static func validateSource(_ sample: CMSampleBuffer) throws -> OSType {
        guard let image = CMSampleBufferGetImageBuffer(sample) else {
            throw Failure("The camera delivered a sample without image pixels.")
        }
        let pixelFormat = CVPixelBufferGetPixelFormatType(image)
        guard pixelFormats.contains(pixelFormat) else { throw Failure("The camera stopped delivering 10-bit video.") }
        let logTag = CVBufferCopyAttachment(image, kCVImageBufferLogTransferFunctionKey, nil) as? String
        guard logTag == tag else {
            throw Failure("The camera frame does not carry the Apple Log 2 tag (\(logTag ?? "absent")).")
        }
        return pixelFormat
    }

    static func videoInput(
        for writer: AVAssetWriter, sample: CMSampleBuffer, suggestedAngle: CGFloat
    ) throws -> AVAssetWriterInput {
        guard let format = CMSampleBufferGetFormatDescription(sample) else {
            throw Failure("The video source format is unavailable.")
        }
        let size = CMVideoFormatDescriptionGetDimensions(format)
        guard let angle = landscapeAngle(width: size.width, height: size.height, suggestedAngle: suggestedAngle) else {
            throw Failure("The source is \(size.width) × \(size.height); Apple Log 2 needs native 4K landscape video.")
        }
        var compression: [String: Any] = [
            AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main10_AutoLevel,
            AVVideoAllowFrameReorderingKey: false,
            kVTCompressionPropertyKey_ExpectedFrameRate as String: TripodRecording.framesPerSecond,
        ]
        #if !TEXTREAM_IOS26_SDK
        if #available(iOS 27, *) {
            compression[kVTCompressionPropertyKey_LogTransferFunction as String] = kCVImageBufferLogTransferFunction_AppleLog2
        }
        #endif
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc.rawValue,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
            AVVideoCompressionPropertiesKey: compression,
        ]
        guard writer.canApply(outputSettings: settings, forMediaType: .video) else {
            throw Failure("AVAssetWriter rejected the 4K HEVC Main 10 settings.")
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings, sourceFormatHint: format)
        input.expectsMediaDataInRealTime = true
        input.transform = CGAffineTransform(rotationAngle: angle * .pi / 180)
        guard writer.canAdd(input) else { throw Failure("AVAssetWriter could not add the HEVC input.") }
        writer.add(input)
        return input
    }

    static func landscapeAngle(width: Int32, height: Int32, suggestedAngle: CGFloat) -> CGFloat? {
        guard let angle = TripodRecording.snappedCaptureAngle(near: suggestedAngle),
              (width == 3840 && height == 2160) || (width == 2160 && height == 3840) else { return nil }
        let quarterTurn = angle == 90 || angle == 270
        let portraitRaster = width < height
        // The front camera can deliver a portrait-shaped native frame at 0°.
        return quarterTurn == portraitRaster ? angle : (angle + 90).truncatingRemainder(dividingBy: 360)
    }

    static func videoIssue(_ format: CMFormatDescription, transform: CGAffineTransform) -> String? {
        let size = CMVideoFormatDescriptionGetDimensions(format)
        let displayed = CGRect(x: 0, y: 0, width: CGFloat(size.width), height: CGFloat(size.height))
            .applying(transform).size
        guard abs(displayed.width - 3840) < 0.5, abs(displayed.height - 2160) < 0.5 else {
            return "The written video is not landscape 4K."
        }
        guard CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_HEVC else {
            return "The written video is not HEVC."
        }
        let logTag = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_LogTransferFunction) as? String
        guard logTag == tag else { return "The written video does not carry the Apple Log 2 tag." }
        let atoms = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any]
        guard (atoms?["hvcC"] as? Data).flatMap(HEVCConfiguration.bitDepth) == .init(luma: 10, chroma: 10) else {
            return "The written HEVC file could not be verified as 10-bit."
        }
        return nil
    }

    struct Failure: LocalizedError {
        let detail: String
        init(_ detail: String) { self.detail = detail }
        var errorDescription: String? { detail }
    }
}

nonisolated enum HEVCConfiguration {
    struct BitDepth: Equatable {
        let luma: Int
        let chroma: Int
    }

    static func bitDepth(_ data: Data) -> BitDepth? {
        // HEVCDecoderConfigurationRecord stores bitDepthMinus8 in these two bytes.
        guard data.count >= 23, data.first == 1 else { return nil }
        return BitDepth(
            luma: 8 + Int(data[data.startIndex + 17] & 7),
            chroma: 8 + Int(data[data.startIndex + 18] & 7)
        )
    }
}
