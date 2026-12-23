@preconcurrency import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox
@testable import TextreamiOS

nonisolated final class AppleLog2WriterProbe: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private static let tenBitPixelFormats: [OSType] = [
        kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
        kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
        kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
        kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
    ]

    private static let expectedLogTag = kCVImageBufferLogTransferFunction_AppleLog2 as String
    private static let targetFrameCount = Int(TripodRecording.framesPerSecond) * 2
    private let queue = DispatchQueue(label: "net.textream.personal.log2lab.capture")
    private let session = AVCaptureSession()
    private let output = AVCaptureVideoDataOutput()

    // Session, writer, and completion state are accessed on the capture queue.
    private var completion: CheckedContinuation<String, Error>?
    private var device: AVCaptureDevice?
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var measurementStart = DispatchTime.distantFuture
    private var firstTimestamp: CMTime?
    private var sourceFrameCount = 0
    private var droppedFrameCount = 0
    private var writerBusyCount = 0
    private var frameCount = 0
    private var acceptingFrames = false
    private var sourceReport = ""

    func record(position: AVCaptureDevice.Position, to url: URL) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                completion = continuation
                do {
                    writer = try AVAssetWriter(outputURL: url, fileType: .mov)
                    try startSession(position: position)
                    queue.asyncAfter(deadline: .now() + .milliseconds(400)) { [self] in
                        acceptingFrames = true
                        output.setSampleBufferDelegate(self, queue: queue)
                    }
                    queue.asyncAfter(deadline: .now() + .seconds(12)) { [self] in
                        finish(.failure(ProbeFailure("The HEVC writer timed out after accepting \(frameCount) frames.")))
                    }
                } catch {
                    finish(.failure(error))
                }
            }
        }
    }

    private func startSession(position: AVCaptureDevice.Position) throws {
        let cameras = AVCaptureDevice.DiscoverySession(
            deviceTypes: CaptureController.preferredCameraDeviceTypes, mediaType: .video, position: position
        ).devices
        guard let camera = cameras.first else { throw ProbeFailure("Camera is unavailable.") }
        guard let format = TripodRecording.format(
            for: .appleLog2, on: camera, outputClass: AVCaptureVideoDataOutput.self
        ) else {
            throw ProbeFailure("\(camera.localizedName) has no Apple Log 2 sample-buffer format at 4K, 25 fps and 1/50 s.")
        }

        device = camera
        rotationCoordinator = AVCaptureDevice.RotationCoordinator(device: camera, previewLayer: nil)
        try configureSession(camera, format: format)
        session.startRunning()
        guard session.isRunning else { throw ProbeFailure("The video sample session could not start.") }
        try applyLiveSettings(to: camera)
    }

    private func configureSession(_ camera: AVCaptureDevice, format: AVCaptureDevice.Format) throws {
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.automaticallyConfiguresCaptureDeviceForWideColor = false
        let captureInput = try AVCaptureDeviceInput(device: camera)
        guard session.canAddInput(captureInput) else { throw ProbeFailure("Could not add the camera input.") }
        session.addInput(captureInput)
        do {
            try camera.lockForConfiguration()
            defer { camera.unlockForConfiguration() }
            camera.activeFormat = format
            camera.activeColorSpace = .appleLog2
        }

        guard session.canAddOutput(output) else { throw ProbeFailure("Could not add the video sample output.") }
        session.addOutput(output)
        let available = output.availableVideoPixelFormatTypes
        guard let selectedPixelFormat = Self.tenBitPixelFormats.first(where: available.contains) else {
            throw ProbeFailure("The Apple Log 2 video output offers no supported 10-bit YCbCr buffer format.")
        }
        output.automaticallyConfiguresOutputBufferDimensions = false
        output.deliversPreviewSizedOutputBuffers = false
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: selectedPixelFormat]
        output.alwaysDiscardsLateVideoFrames = true

        // Leave pixels in the native sensor orientation and rotate playback
        // using the writer's track transform. The iPhone 17 front sensor is mounted sideways.
        guard let connection = output.connection(with: .video), connection.isVideoRotationAngleSupported(0) else {
            throw ProbeFailure("The video output cannot retain native sensor orientation.")
        }
        connection.videoRotationAngle = 0
        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = false
        }
        if connection.isVideoStabilizationSupported { connection.preferredVideoStabilizationMode = .off }
    }

    private func applyLiveSettings(to camera: AVCaptureDevice) throws {
        try camera.lockForConfiguration()
        defer { camera.unlockForConfiguration() }
        let format = camera.activeFormat
        let fps = Double(TripodRecording.framesPerSecond)
        guard format.supportedColorSpaces.contains(.appleLog2),
              format.videoSupportedFrameRateRanges.contains(where: { $0.minFrameRate <= fps && fps <= $0.maxFrameRate }) else {
            throw ProbeFailure("The running camera format does not support Apple Log 2 at 25 fps.")
        }
        if camera.isCenterStageActive, let range = format.videoFrameRateRangeForCenterStage,
           fps < range.minFrameRate || fps > range.maxFrameRate {
            throw ProbeFailure("Center Stage is limiting the frame rate. Turn it off in Control Center to test at 25 fps.")
        }
        if camera.activeColorSpace != .appleLog2 { camera.activeColorSpace = .appleLog2 }
        if camera.isAutoVideoFrameRateEnabled { camera.isAutoVideoFrameRateEnabled = false }
        camera.activeVideoMinFrameDuration = TripodRecording.frameDuration
        camera.activeVideoMaxFrameDuration = TripodRecording.frameDuration
        guard camera.isExposureModeSupported(.custom),
              format.minExposureDuration <= TripodRecording.shutter,
              format.maxExposureDuration >= TripodRecording.shutter else {
            throw ProbeFailure("This camera does not support a fixed 1/50 s shutter in Apple Log 2.")
        }
        camera.setExposureModeCustom(
            duration: TripodRecording.shutter,
            iso: TripodRecording.clampISO(TripodRecording.defaultISO, to: format.minISO...format.maxISO),
            completionHandler: nil
        )
    }

    func captureOutput(
        _ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection
    ) {
        guard acceptingFrames, let writer, let device else { return }
        do {
            guard let image = CMSampleBufferGetImageBuffer(sampleBuffer) else {
                throw ProbeFailure("The camera delivered a sample without image pixels.")
            }
            let pixelFormat = CVPixelBufferGetPixelFormatType(image)
            guard Self.tenBitPixelFormats.contains(pixelFormat) else {
                throw ProbeFailure("The camera delivered an unexpected pixel format: \(Self.fourCC(pixelFormat)).")
            }
            let logTag = CVBufferCopyAttachment(image, kCVImageBufferLogTransferFunctionKey, nil) as? String
            guard logTag == Self.expectedLogTag else {
                throw ProbeFailure("The source buffer's Apple Log 2 tag is missing or different (\(logTag ?? "absent")).")
            }
            let timestamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            guard timestamp.isNumeric else { throw ProbeFailure("The camera sample has no valid timestamp.") }

            if videoInput == nil {
                try prepareWriter(writer, from: sampleBuffer)
                // Let capture callbacks drain after synchronous writer setup.
                measurementStart = .now() + .milliseconds(200)
                return
            }
            guard let videoInput else { return }
            if firstTimestamp == nil {
                guard DispatchTime.now() >= measurementStart else { return }
                try verifyRecordingSettings(on: device)
                sourceReport = "\(device.localizedName), native \(Self.fourCC(pixelFormat)) 10-bit Apple Log 2, "
                    + "shutter \(device.exposureDuration.seconds) s"
                writer.startSession(atSourceTime: timestamp)
                firstTimestamp = timestamp
            }
            sourceFrameCount += 1

            if videoInput.isReadyForMoreMediaData {
                guard videoInput.append(sampleBuffer) else {
                    throw writer.error ?? ProbeFailure("The HEVC writer rejected a 10-bit Log 2 camera sample.")
                }
                frameCount += 1
            } else if writer.status == .failed {
                throw writer.error ?? ProbeFailure("HEVC encoding failed.")
            } else {
                writerBusyCount += 1
            }

            if frameCount == Self.targetFrameCount, let firstTimestamp {
                try verifyRecordingSettings(on: device)
                acceptingFrames = false
                let endTimestamp = timestamp + TripodRecording.frameDuration
                let duration = (endTimestamp - firstTimestamp).seconds
                sourceReport += String(format: ", %d frames written in %.3f s", frameCount, duration)
                    + "; capture delivered \(sourceFrameCount), reported \(droppedFrameCount) drops, encoder busy for \(writerBusyCount)"
                writer.endSession(atSourceTime: endTimestamp)
                videoInput.markAsFinished()
                writer.finishWriting { [self] in
                    queue.async { [self] in
                        guard let writer = self.writer, writer.status == .completed else {
                            finish(.failure(self.writer?.error ?? ProbeFailure("The HEVC writer did not complete the file.")))
                            return
                        }
                        finish(.success(sourceReport))
                    }
                }
            }
        } catch {
            acceptingFrames = false
            queue.async { [self] in finish(.failure(error)) }
        }
    }

    func captureOutput(
        _ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection
    ) {
        if acceptingFrames, firstTimestamp != nil { droppedFrameCount += 1 }
    }

    private func prepareWriter(_ writer: AVAssetWriter, from firstSample: CMSampleBuffer) throws {
        guard let format = CMSampleBufferGetFormatDescription(firstSample), let rotationCoordinator else {
            throw ProbeFailure("The video source format or camera orientation is unavailable.")
        }
        let size = CMVideoFormatDescriptionGetDimensions(format)
        guard let angle = Self.landscapeAngle(
            width: size.width, height: size.height,
            suggestedAngle: rotationCoordinator.videoRotationAngleForHorizonLevelCapture
        ) else {
            throw ProbeFailure("The source is \(size.width) × \(size.height); the probe needs native 4K frames.")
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
            throw ProbeFailure("AVAssetWriter rejected the 4K HEVC Main 10 settings.")
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings, sourceFormatHint: format)
        input.expectsMediaDataInRealTime = true
        input.transform = CGAffineTransform(rotationAngle: angle * .pi / 180)
        guard writer.canAdd(input) else { throw ProbeFailure("AVAssetWriter could not add the HEVC input.") }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? ProbeFailure("HEVC encoding could not start.") }
        videoInput = input
    }

    static func landscapeAngle(width: Int32, height: Int32, suggestedAngle: CGFloat) -> CGFloat? {
        guard let angle = TripodRecording.snappedCaptureAngle(near: suggestedAngle),
              (width == 3840 && height == 2160) || (width == 2160 && height == 3840) else { return nil }
        let quarterTurn = angle == 90 || angle == 270
        let portraitRaster = width < height
        // The headless hardware probe always writes landscape. The front camera
        // can supply portrait-shaped native pixels even when its reported angle is 0°.
        return quarterTurn == portraitRaster ? angle : (angle + 90).truncatingRemainder(dividingBy: 360)
    }

    private func verifyRecordingSettings(on camera: AVCaptureDevice) throws {
        guard camera.activeColorSpace == .appleLog2 else {
            throw ProbeFailure("The active camera colour space switched away from Apple Log 2.")
        }
        let minDuration = camera.activeVideoMinFrameDuration.seconds
        let maxDuration = camera.activeVideoMaxFrameDuration.seconds
        guard TripodRecording.matchesFrameDuration(minDuration),
              TripodRecording.matchesFrameDuration(maxDuration) else {
            let rates = String(format: "%.2f–%.2f fps", 1 / maxDuration, 1 / minDuration)
            throw ProbeFailure("The camera reports \(rates). The probe needs a fixed 25 fps.")
        }
        guard camera.exposureMode == .custom, TripodRecording.matchesShutter(camera.exposureDuration.seconds) else {
            let shutter = String(format: "%.2f ms", camera.exposureDuration.seconds * 1000)
            throw ProbeFailure("The camera reports a \(shutter) shutter. The probe needs a fixed 1/50 s.")
        }
    }

    private func finish(_ result: Result<String, Error>) {
        guard let completion else { return }
        self.completion = nil
        acceptingFrames = false
        output.setSampleBufferDelegate(nil, queue: nil)
        if session.isRunning { session.stopRunning() }
        if case .failure = result, writer?.status == .writing { writer?.cancelWriting() }
        completion.resume(with: result)
    }

    private static func fourCC(_ value: OSType) -> String {
        String(bytes: [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> $0) }, encoding: .ascii)
            ?? String(value)
    }

    private struct ProbeFailure: LocalizedError {
        let detail: String

        init(_ detail: String) { self.detail = detail }

        var errorDescription: String? { detail }
    }
}
