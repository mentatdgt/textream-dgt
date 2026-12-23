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
    func testFrontCameraHEVCWriter() async throws {
        try await probe(.front, named: "front")
    }

    func testRearCameraHEVCWriter() async throws {
        try await probe(.back, named: "rear")
    }

    private func probe(_ position: AVCaptureDevice.Position, named name: String) async throws {
        try XCTSkipIf(Self.isSimulator, "The Apple Log 2 probe requires a physical iPhone.")
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["TEXTREAM_LOG2_PROBE"] == "1",
            "Set TEXTREAM_LOG2_PROBE=1 to record a short diagnostic clip."
        )
        let granted = await AVCaptureDevice.requestAccess(for: .video)
        try XCTSkipUnless(granted, "Allow Textream Log 2 Lab to access the camera and rerun.")

        let directory = try AppleLog2ProbeFiles.makeDirectory()
        defer { AppleLog2ProbeFiles.cleanUp(directory) }
        let url = directory.appendingPathComponent("textream-log2-\(name).mov")

        let source: String
        do {
            source = try await AppleLog2WriterProbe().record(position: position, to: url)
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
        let duration = try await track.load(.timeRange).duration.seconds
        let transform = try await track.load(.preferredTransform)
        XCTAssertEqual(frameRate, Float(TripodRecording.framesPerSecond), accuracy: 0.05, source)
        XCTAssertEqual(duration, 2, accuracy: 0.02, source)
        XCTAssertFalse(descriptions.isEmpty, "The movie has no video format descriptions.")

        var report = [source, "Movie nominal frame rate: \(frameRate), video duration: \(duration) s"]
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

            if let issue = AppleLog2Encoding.videoIssue(description, transform: transform) { XCTFail(issue) }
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

@Test
func log2ProbeTurnsNative4KRastersToLandscape() {
    #expect(AppleLog2Encoding.landscapeAngle(width: 2160, height: 3840, suggestedAngle: 0) == 90)
    #expect(AppleLog2Encoding.landscapeAngle(width: 2160, height: 3840, suggestedAngle: 270) == 270)
    #expect(AppleLog2Encoding.landscapeAngle(width: 3840, height: 2160, suggestedAngle: 180) == 180)
    #expect(AppleLog2Encoding.landscapeAngle(width: 3840, height: 2160, suggestedAngle: 90) == 180)
    #expect(AppleLog2Encoding.landscapeAngle(width: 1920, height: 1080, suggestedAngle: 0) == nil)
}

@Test
func log2RecorderStartsWithNearbyOriginalCameraAndMicrophoneTimes() {
    let video = CMTime(value: 1000, timescale: 1000)
    let earlyAudio = CMTime(value: 47_040, timescale: 48_000)
    let lateAudio = CMTime(value: 48_960, timescale: 48_000)
    #expect(AppleLog2Recorder.sharedStart(video: video, audio: earlyAudio) == earlyAudio)
    #expect(AppleLog2Recorder.sharedStart(video: video, audio: lateAudio) == video)
    #expect(AppleLog2Recorder.sharedStart(video: video, audio: .zero) == nil)
    #expect(AppleLog2Recorder.sharedStart(video: video, audio: .invalid) == nil)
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
