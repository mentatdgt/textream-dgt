@preconcurrency import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox
@testable import TextreamiOS

nonisolated final class AppleLog2WriterProbe: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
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
        try AppleLog2Encoding.configure(output)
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
            let pixelFormat = try AppleLog2Encoding.validateSource(sampleBuffer)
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
        guard let rotationCoordinator else { throw ProbeFailure("The camera orientation is unavailable.") }
        videoInput = try AppleLog2Encoding.videoInput(
            for: writer, sample: firstSample, suggestedAngle: rotationCoordinator.videoRotationAngleForHorizonLevelCapture
        )
        guard writer.startWriting() else { throw writer.error ?? ProbeFailure("HEVC encoding could not start.") }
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
