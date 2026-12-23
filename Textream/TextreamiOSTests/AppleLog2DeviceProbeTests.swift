@preconcurrency import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import Testing
import VideoToolbox
import XCTest
@testable import TextreamiOS

nonisolated final class AppleLog2DeviceProbeTests: XCTestCase {
    func testFrontCameraMovieOutput() async throws {
        try await probe(.front, named: "front")
    }

    func testRearCameraMovieOutput() async throws {
        try await probe(.back, named: "rear")
    }

    private func probe(_ position: AVCaptureDevice.Position, named name: String) async throws {
        try XCTSkipIf(Self.isSimulator, "The Apple Log 2 probe requires a physical iPhone.")
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["TEXTREAM_LOG2_PROBE"] == "1",
            "Set TEXTREAM_LOG2_PROBE=1 to record a short diagnostic clip."
        )
        let granted = await AVCaptureDevice.requestAccess(for: .video)
        try XCTSkipUnless(granted, "Allow Textream Personal to access the camera and rerun.")

        let directory = try AppleLog2ProbeFiles.makeDirectory()
        defer { AppleLog2ProbeFiles.cleanUp(directory) }
        let url = directory.appendingPathComponent("textream-log2-\(name).mov")

        let source: AppleLog2MovieProbe.Source
        do {
            source = try await AppleLog2MovieProbe().record(position: position, to: url)
        } catch {
            let cause = error as NSError
            XCTFail("Could not record on the \(name) camera. \(cause.localizedDescription) (\(cause.domain) \(cause.code))")
            return
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            XCTFail("The \(name) camera reported a completed take but did not write a movie.")
            return
        }
        let attachment = XCTAttachment(data: try Data(contentsOf: url), uniformTypeIdentifier: "com.apple.quicktime-movie")
        attachment.name = "Textream Log 2 probe - \(name).mov"
        attachment.lifetime = .keepAlways
        add(attachment)

        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let descriptions = try await track.load(.formatDescriptions)
        let frameRate = try await track.load(.nominalFrameRate)
        let transform = try await track.load(.preferredTransform)
        XCTAssertEqual(frameRate, Float(TripodRecording.framesPerSecond), accuracy: 0.05)
        XCTAssertFalse(descriptions.isEmpty, "The movie has no video format descriptions.")

        XCTAssertTrue(source.isTenBit, "The camera format could not be confirmed as 10-bit. \(source.report)")
        var report = [source.report, "Movie nominal frame rate: \(frameRate)"]
        for description in descriptions {
            let size = CMVideoFormatDescriptionGetDimensions(description)
            let displayedSize = CGRect(x: 0, y: 0, width: CGFloat(size.width), height: CGFloat(size.height))
                .applying(transform).size
            let codec = CMFormatDescriptionGetMediaSubType(description)
            let logTag = CMFormatDescriptionGetExtension(
                description, extensionKey: kCMFormatDescriptionExtension_LogTransferFunction
            ) as? String
            let atoms = CMFormatDescriptionGetExtension(
                description, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms
            ) as? [String: Any]
            let configuration = atoms?["hvcC"] as? Data
            let bitDepth = configuration.flatMap(HEVCConfiguration.bitDepth)
            report.append(
                "Movie format: \(size.width)x\(size.height) stored, "
                    + "\(displayedSize.width)x\(displayedSize.height) displayed, codec \(codec), log tag \(logTag ?? "absent"), HEVC bit depth \(String(describing: bitDepth))"
            )

            XCTAssertEqual(displayedSize.width, 3840, accuracy: 0.5)
            XCTAssertEqual(displayedSize.height, 2160, accuracy: 0.5)
            XCTAssertEqual(codec, kCMVideoCodecType_HEVC)
            XCTAssertEqual(logTag, kCVImageBufferLogTransferFunction_AppleLog2 as String)
            XCTAssertEqual(bitDepth, .init(luma: 10, chroma: 10),
                           "If Core Media hides hvcC, verify the attached original with ffprobe.")
        }
        let evidence = XCTAttachment(string: report.joined(separator: "\n"))
        evidence.name = "Apple Log 2 evidence - \(name)"
        evidence.lifetime = .keepAlways
        add(evidence)
    }

    private static var isSimulator: Bool {
        #if targetEnvironment(simulator)
        true
        #else
        false
        #endif
    }
}

private nonisolated enum AppleLog2ProbeFiles {
    static func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("textream-log2-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    static func cleanUp(_ directory: URL) {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        try? FileManager.default.removeItem(at: directory)
    }
}

@Test
func log2ProbeCanCleanUpBeforeAnyMovieIsWritten() throws {
    let directory = try AppleLog2ProbeFiles.makeDirectory()
    defer { AppleLog2ProbeFiles.cleanUp(directory) }
    let movie = directory.appendingPathComponent("textream-log2-front.mov")

    #expect(FileManager.default.fileExists(atPath: directory.path))
    #expect(!FileManager.default.fileExists(atPath: movie.path))
    AppleLog2ProbeFiles.cleanUp(directory)
    #expect(!FileManager.default.fileExists(atPath: directory.path))
}

private nonisolated final class AppleLog2MovieProbe: NSObject, AVCaptureFileOutputRecordingDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "net.textream.personal.log2-probe")
    private let session = AVCaptureSession()
    private let output = AVCaptureMovieFileOutput()

    // Accessed only on the probe queue.
    private var completion: CheckedContinuation<Source, Error>?
    private var source: Source?
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?

    struct Source: Sendable {
        let isTenBit: Bool
        var report: String
    }

    func record(position: AVCaptureDevice.Position, to url: URL) async throws -> Source {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                completion = continuation
                do {
                    source = try configure(position: position)
                    queue.asyncAfter(deadline: .now() + .milliseconds(400)) { [self] in
                        do {
                            try startMovie(to: url)
                        } catch {
                            finish(.failure(error))
                        }
                    }
                } catch {
                    finish(.failure(error))
                }
            }
        }
    }

    private func startMovie(to url: URL) throws {
        guard let device = (session.inputs.first as? AVCaptureDeviceInput)?.device else {
            throw ProbeFailure("The camera input is unavailable.")
        }
        try verifyRecordingSettings(on: device)
        guard let connection = output.connection(with: .video),
              let rotationCoordinator,
              let angle = TripodRecording.snappedCaptureAngle(
                near: rotationCoordinator.videoRotationAngleForHorizonLevelCapture
              ),
              connection.isVideoRotationAngleSupported(angle) else {
            throw ProbeFailure("The camera’s recording orientation is unavailable.")
        }
        connection.videoRotationAngle = angle
        output.startRecording(to: url, recordingDelegate: self)
        queue.asyncAfter(deadline: .now() + .seconds(10)) { [self] in
            finish(.failure(ProbeFailure("Timed out waiting for the movie to finish.")))
        }
    }

    private func configure(position: AVCaptureDevice.Position) throws -> Source {
        let devices = AVCaptureDevice.DiscoverySession(
            deviceTypes: CaptureController.preferredCameraDeviceTypes, mediaType: .video, position: position
        ).devices
        guard let device = devices.first else { throw ProbeFailure("Camera is unavailable.") }
        rotationCoordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
        let tenBitFormat = TripodRecording.format(for: .appleLog2, on: device, matching: Self.isTenBit)
        guard let format = tenBitFormat ?? TripodRecording.format(for: .appleLog2, on: device) else {
            throw ProbeFailure("\(device.localizedName) has no matching Apple Log 2 movie format at 4K/25/1⁄50.")
        }
        let input = try AVCaptureDeviceInput(device: device)
        try configureSession(device: device, input: input, format: format)
        session.startRunning()
        guard session.isRunning else { throw ProbeFailure("The camera session could not start.") }
        try applyLiveSettings(to: device)

        guard let connection = output.connection(with: .video), connection.isActive else {
            throw ProbeFailure("The Apple Log 2 video connection is inactive.")
        }
        guard output.availableVideoCodecTypes.contains(.hevc) else {
            let codecs = output.availableVideoCodecTypes.map(\.rawValue).joined(separator: ", ")
            throw ProbeFailure("Movie file output does not offer HEVC with Apple Log 2. Available codecs: \(codecs.isEmpty ? "none" : codecs).")
        }
        let keys = output.supportedOutputSettingsKeys(for: connection)
        guard keys.contains(AVVideoCodecKey) else {
            throw ProbeFailure("Movie file output does not allow choosing HEVC on this format.")
        }
        if connection.isVideoStabilizationSupported { connection.preferredVideoStabilizationMode = .off }
        var settings: [String: Any] = [AVVideoCodecKey: AVVideoCodecType.hevc]
        let canRequestProfile = keys.contains(AVVideoCompressionPropertiesKey)
        if canRequestProfile {
            settings[AVVideoCompressionPropertiesKey] = [
                AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main10_AutoLevel,
            ]
        }
        output.setOutputSettings(settings, for: connection)

        // The active hardware format is evidence about the camera input.
        // The compressed file is checked separately after the recording finishes.
        let subtype = CMFormatDescriptionGetMediaSubType(device.activeFormat.formatDescription)
        let sourceFourCC = String(bytes: [
            UInt8(truncatingIfNeeded: subtype >> 24), UInt8(truncatingIfNeeded: subtype >> 16),
            UInt8(truncatingIfNeeded: subtype >> 8), UInt8(truncatingIfNeeded: subtype),
        ], encoding: .ascii) ?? String(subtype)
        return Source(
            isTenBit: Self.isTenBit(device.activeFormat),
            report: "\(device.localizedName), active colour space Apple Log 2, camera format \(sourceFourCC), "
                + (canRequestProfile ? "Main 10 requested" : "encoder profile automatic")
        )
    }

    private static func isTenBit(_ format: AVCaptureDevice.Format) -> Bool {
        let description = format.formatDescription
        let bits = CMFormatDescriptionGetExtension(
            description, extensionKey: kCMFormatDescriptionExtension_BitsPerComponent
        ) as? Int
        if let bits { return bits == 10 }

        switch CMFormatDescriptionGetMediaSubType(description) {
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
             kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
             kCVPixelFormatType_444YpCbCr10BiPlanarFullRange,
             kCVPixelFormatType_Lossless_420YpCbCr10PackedBiPlanarVideoRange,
             kCVPixelFormatType_Lossless_422YpCbCr10PackedBiPlanarVideoRange,
             kCVPixelFormatType_Lossless_420YpCbCr10PackedBiPlanarFullRange,
             kCVPixelFormatType_Lossy_420YpCbCr10PackedBiPlanarVideoRange,
             kCVPixelFormatType_Lossy_422YpCbCr10PackedBiPlanarVideoRange:
            return true
        default:
            return false
        }
    }

    private func configureSession(
        device: AVCaptureDevice, input: AVCaptureDeviceInput, format: AVCaptureDevice.Format
    ) throws {
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.automaticallyConfiguresCaptureDeviceForWideColor = false
        guard session.canAddInput(input) else { throw ProbeFailure("Could not add the camera input.") }
        session.addInput(input)
        try configureDevice(device, format: format)
        guard session.canAddOutput(output) else {
            throw ProbeFailure("Movie output cannot use the selected Apple Log 2 format.")
        }
        session.addOutput(output)
    }

    private func configureDevice(_ device: AVCaptureDevice, format: AVCaptureDevice.Format) throws {
        try device.lockForConfiguration()
        defer { device.unlockForConfiguration() }
        device.activeFormat = format
        device.activeColorSpace = .appleLog2
    }

    private func applyLiveSettings(to device: AVCaptureDevice) throws {
        try device.lockForConfiguration()
        defer { device.unlockForConfiguration() }
        let format = device.activeFormat
        let fps = Double(TripodRecording.framesPerSecond)
        guard format.supportedColorSpaces.contains(.appleLog2),
              format.videoSupportedFrameRateRanges.contains(where: { $0.minFrameRate <= fps && fps <= $0.maxFrameRate }) else {
            throw ProbeFailure("The running camera format does not support Apple Log 2 at 25 fps.")
        }
        if device.isCenterStageActive, let range = format.videoFrameRateRangeForCenterStage,
           fps < range.minFrameRate || fps > range.maxFrameRate {
            throw ProbeFailure("Center Stage is limiting the frame rate. Turn it off in Control Center to test at 25 fps.")
        }
        if device.activeColorSpace != .appleLog2 { device.activeColorSpace = .appleLog2 }
        if device.isAutoVideoFrameRateEnabled { device.isAutoVideoFrameRateEnabled = false }
        device.activeVideoMinFrameDuration = TripodRecording.frameDuration
        device.activeVideoMaxFrameDuration = TripodRecording.frameDuration
        guard device.isExposureModeSupported(.custom),
              format.minExposureDuration <= TripodRecording.shutter,
              format.maxExposureDuration >= TripodRecording.shutter else {
            throw ProbeFailure("This camera does not support a custom shutter in Apple Log 2.")
        }
        device.setExposureModeCustom(
            duration: TripodRecording.shutter,
            iso: TripodRecording.clampISO(TripodRecording.defaultISO, to: format.minISO...format.maxISO),
            completionHandler: nil
        )
    }

    private func verifyRecordingSettings(on device: AVCaptureDevice) throws {
        guard device.activeColorSpace == .appleLog2 else {
            throw ProbeFailure("The active camera colour space switched away from Apple Log 2.")
        }
        let minDuration = device.activeVideoMinFrameDuration.seconds
        let maxDuration = device.activeVideoMaxFrameDuration.seconds
        guard TripodRecording.matchesFrameDuration(minDuration),
              TripodRecording.matchesFrameDuration(maxDuration) else {
            let rates = String(format: "%.2f–%.2f fps", 1 / maxDuration, 1 / minDuration)
            throw ProbeFailure("The camera reports \(rates). The probe needs a fixed 25 fps.")
        }
        guard device.exposureMode == .custom, TripodRecording.matchesShutter(device.exposureDuration.seconds) else {
            let shutter = String(format: "%.2f ms", device.exposureDuration.seconds * 1000)
            throw ProbeFailure("The camera reports a \(shutter) shutter. The probe needs a fixed 1/50 s.")
        }
    }

    func fileOutput(
        _ output: AVCaptureFileOutput,
        didStartRecordingTo fileURL: URL,
        from connections: [AVCaptureConnection]
    ) {
        queue.asyncAfter(deadline: .now() + .seconds(2)) { [self] in
            if self.output.isRecording { self.output.stopRecording() }
        }
    }

    func fileOutput(
        _ output: AVCaptureFileOutput,
        didFinishRecordingTo outputFileURL: URL,
        from connections: [AVCaptureConnection],
        error: Error?
    ) {
        queue.async { [self] in
            if let error,
               (error as NSError).userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool != true {
                finish(.failure(error))
                return
            }
            do {
                guard var source, let device = (session.inputs.first as? AVCaptureDeviceInput)?.device else {
                    throw ProbeFailure("The camera input is unavailable.")
                }
                try verifyRecordingSettings(on: device)
                source.report += ", shutter \(device.exposureDuration.seconds) s"
                finish(.success(source))
            } catch {
                finish(.failure(error))
            }
        }
    }

    private func finish(_ result: Result<Source, Error>) {
        guard let completion else { return }
        self.completion = nil
        if output.isRecording { output.stopRecording() }
        if session.isRunning { session.stopRunning() }
        completion.resume(with: result)
    }

    private struct ProbeFailure: LocalizedError {
        let detail: String

        init(_ detail: String) { self.detail = detail }

        var errorDescription: String? { detail }
    }
}
