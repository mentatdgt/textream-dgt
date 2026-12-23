@preconcurrency import AVFoundation
import CoreMedia
import Foundation

// All recording state is confined to the capture sample queue.
nonisolated final class AppleLog2Recorder: @unchecked Sendable {
    let destination: URL
    private let temporaryURL: URL
    private let queue: DispatchQueue
    private let angle: CGFloat
    private let writer: AVAssetWriter
    private let audioInput: AVAssetWriterInput
    private let didStart: @Sendable () -> Void
    private let didFinish: @Sendable (Result<URL, Error>) -> Void
    private var videoInput: AVAssetWriterInput?
    private var startAfter = DispatchTime.distantFuture
    private var firstVideoTime: CMTime?
    private var lastVideoTime: CMTime?
    private var hasAudio = false
    private var isFinishing = false

    init(
        destination: URL,
        angle: CGFloat,
        audioSettings: [String: Any],
        queue: DispatchQueue,
        didStart: @escaping @Sendable () -> Void,
        didFinish: @escaping @Sendable (Result<URL, Error>) -> Void
    ) throws {
        self.destination = destination
        self.angle = angle
        self.queue = queue
        self.didStart = didStart
        self.didFinish = didFinish
        temporaryURL = FileManager.default.temporaryDirectory.appendingPathComponent(destination.lastPathComponent)
        writer = try AVAssetWriter(outputURL: temporaryURL, fileType: .mov)
        guard writer.canApply(outputSettings: audioSettings, forMediaType: .audio) else {
            throw AppleLog2Encoding.Failure("Apple Log 2 recording could not configure the active microphone's audio encoder.")
        }
        audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        audioInput.expectsMediaDataInRealTime = true
        guard writer.canAdd(audioInput) else {
            throw AppleLog2Encoding.Failure("Apple Log 2 recording could not add the audio track.")
        }
        writer.add(audioInput)
    }

    func receiveVideo(_ sample: CMSampleBuffer) {
        guard !isFinishing else { return }
        do {
            _ = try AppleLog2Encoding.validateSource(sample)
            let timestamp = CMSampleBufferGetPresentationTimeStamp(sample)
            guard timestamp.isNumeric else { throw AppleLog2Encoding.Failure("The camera frame has no valid timestamp.") }
            guard let videoInput else {
                self.videoInput = try AppleLog2Encoding.videoInput(for: writer, sample: sample, suggestedAngle: angle)
                guard writer.startWriting() else { throw writerError }
                startAfter = .now() + .milliseconds(200)
                return
            }
            guard writer.status == .writing else { throw writerError }
            if firstVideoTime == nil {
                guard DispatchTime.now() >= startAfter else { return }
                writer.startSession(atSourceTime: timestamp)
                firstVideoTime = timestamp
            }
            guard videoInput.isReadyForMoreMediaData else { return }
            guard videoInput.append(sample) else { throw writerError }
            let isFirstFrame = lastVideoTime == nil
            lastVideoTime = timestamp
            if isFirstFrame { didStart() }
        } catch {
            fail(error)
        }
    }

    func receiveAudio(_ sample: CMSampleBuffer) {
        guard !isFinishing, let firstVideoTime, lastVideoTime != nil else { return }
        let timestamp = CMSampleBufferGetPresentationTimeStamp(sample)
        guard timestamp.isNumeric, timestamp >= firstVideoTime else { return }
        guard writer.status == .writing else { return fail(writerError) }
        guard audioInput.isReadyForMoreMediaData else { return }
        guard audioInput.append(sample) else { return fail(writerError) }
        hasAudio = true
    }

    func stop() {
        guard !isFinishing else { return }
        guard let videoInput, let lastVideoTime, hasAudio, writer.status == .writing else {
            fail(writer.error ?? AppleLog2Encoding.Failure("Apple Log 2 recording ended before both video and microphone audio arrived."))
            return
        }
        isFinishing = true
        writer.endSession(atSourceTime: lastVideoTime + TripodRecording.frameDuration)
        videoInput.markAsFinished()
        audioInput.markAsFinished()
        writer.finishWriting { [self] in
            queue.async { [self] in
                if writer.status == .completed {
                    didFinish(.success(temporaryURL))
                } else {
                    try? FileManager.default.removeItem(at: temporaryURL)
                    didFinish(.failure(writerError))
                }
            }
        }
    }

    private var writerError: Error {
        writer.error ?? AppleLog2Encoding.Failure("The 10-bit HEVC writer could not finish the Apple Log 2 recording.")
    }

    private func fail(_ error: Error) {
        guard !isFinishing else { return }
        isFinishing = true
        if writer.status == .writing { writer.cancelWriting() }
        try? FileManager.default.removeItem(at: temporaryURL)
        didFinish(.failure(error))
    }

    // The existing Photos recovery queue sees the file only after its colour and depth are verified.
    static func validateAndQueue(temporaryURL: URL, destination: URL) async throws -> Float {
        let asset = AVURLAsset(url: temporaryURL)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        guard !audioTracks.isEmpty, let video = try await asset.loadTracks(withMediaType: .video).first else {
            throw AppleLog2Encoding.Failure("The Apple Log 2 file is missing its video or microphone track.")
        }
        let descriptions = try await video.load(.formatDescriptions)
        let transform = try await video.load(.preferredTransform)
        let frameRate = try await video.load(.nominalFrameRate)
        guard !descriptions.isEmpty else {
            throw AppleLog2Encoding.Failure("The Apple Log 2 file is missing its video format information.")
        }
        for description in descriptions {
            if let issue = AppleLog2Encoding.videoIssue(description, transform: transform) {
                throw AppleLog2Encoding.Failure(issue)
            }
        }
        try FileManager.default.moveItem(at: temporaryURL, to: destination)
        return frameRate
    }
}
