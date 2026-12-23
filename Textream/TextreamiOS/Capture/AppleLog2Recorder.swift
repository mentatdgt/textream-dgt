@preconcurrency import AVFoundation
import CoreMedia
import Foundation

// All recording state is confined to the capture sample queue.
nonisolated final class AppleLog2Recorder: @unchecked Sendable {
    let destination: URL
    private let temporaryURL: URL
    private let queue: DispatchQueue
    private let angle: CGFloat
    private let audioSettings: [String: Any]
    private let writer: AVAssetWriter
    private let didStart: @Sendable () -> Void
    private let didFinish: @Sendable (Result<URL, Error>) -> Void
    private var audioInput: AVAssetWriterInput?
    private var videoInput: AVAssetWriterInput?
    private var startAfter = DispatchTime.distantFuture
    private var sessionStart: CMTime?
    private var microphoneSample: CMSampleBuffer?
    private var lastAudioTime: CMTime?
    private var lastVideoTime: CMTime?
    private var lastWrittenVideoTime: CMTime?
    private var receivedAudio = 0
    private var writtenAudio = 0
    private var writtenVideo = 0
    private var isStarted = false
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
        self.audioSettings = audioSettings
        self.queue = queue
        self.didStart = didStart
        self.didFinish = didFinish
        temporaryURL = FileManager.default.temporaryDirectory.appendingPathComponent(destination.lastPathComponent)
        writer = try AVAssetWriter(outputURL: temporaryURL, fileType: .mov)
    }

    func receiveVideo(_ sample: CMSampleBuffer) {
        guard !isFinishing else { return }
        do {
            _ = try AppleLog2Encoding.validateSource(sample)
            let timestamp = CMSampleBufferGetPresentationTimeStamp(sample)
            guard timestamp.isNumeric else { throw AppleLog2Encoding.Failure("The camera frame has no valid timestamp.") }
            lastVideoTime = timestamp
            guard let videoInput else {
                guard let microphoneSample else { return }
                try prepareAudio(from: microphoneSample)
                self.videoInput = try AppleLog2Encoding.videoInput(for: writer, sample: sample, suggestedAngle: angle)
                guard writer.startWriting() else { throw writerError }
                startAfter = .now() + .milliseconds(200)
                return
            }
            guard writer.status == .writing else { throw writerError }
            if sessionStart == nil {
                guard DispatchTime.now() >= startAfter, let microphoneSample, let lastAudioTime,
                      let start = Self.sharedStart(video: timestamp, audio: lastAudioTime) else { return }
                writer.startSession(atSourceTime: start)
                sessionStart = start
                self.microphoneSample = nil
                try appendAudio(microphoneSample, at: lastAudioTime)
            }
            guard videoInput.isReadyForMoreMediaData else { return }
            guard videoInput.append(sample) else { throw writerError }
            lastWrittenVideoTime = timestamp
            writtenVideo += 1
            publishStartIfReady()
        } catch {
            fail(error)
        }
    }

    func receiveAudio(_ sample: CMSampleBuffer) {
        guard !isFinishing else { return }
        receivedAudio += 1
        let timestamp = CMSampleBufferGetPresentationTimeStamp(sample)
        guard timestamp.isNumeric, CMSampleBufferGetNumSamples(sample) > 0 else { return }
        lastAudioTime = timestamp
        guard sessionStart != nil else {
            microphoneSample = sample
            return
        }
        do {
            try appendAudio(sample, at: timestamp)
            publishStartIfReady()
        } catch {
            fail(error)
        }
    }

    private func prepareAudio(from sample: CMSampleBuffer) throws {
        guard let format = CMSampleBufferGetFormatDescription(sample),
              writer.canApply(outputSettings: audioSettings, forMediaType: .audio) else {
            throw AppleLog2Encoding.Failure("The encoder could not configure audio for the active microphone.")
        }
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings, sourceFormatHint: format)
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else { throw AppleLog2Encoding.Failure("The encoder could not add the microphone track.") }
        writer.add(input)
        audioInput = input
    }

    private func appendAudio(_ sample: CMSampleBuffer, at timestamp: CMTime) throws {
        guard let audioInput, let sessionStart, timestamp >= sessionStart else { return }
        guard writer.status == .writing else { throw writerError }
        guard audioInput.isReadyForMoreMediaData else { return }
        guard audioInput.append(sample) else { throw writerError }
        writtenAudio += 1
    }

    private func publishStartIfReady() {
        guard !isStarted, writtenAudio > 0, writtenVideo > 0 else { return }
        isStarted = true
        didStart()
    }

    static func sharedStart(video: CMTime, audio: CMTime) -> CMTime? {
        // Both outputs come from the same capture session. Keep the original
        // timestamps, and wait for a microphone packet near the first frame.
        guard video.isNumeric, audio.isNumeric, video.epoch == audio.epoch,
              abs((video - audio).seconds) <= 0.25 else { return nil }
        return min(video, audio)
    }

    func stop() {
        guard !isFinishing else { return }
        guard let videoInput, let audioInput, let lastWrittenVideoTime, isStarted, writer.status == .writing else {
            let counts = "\(writtenVideo) video frames and \(writtenAudio)/\(receivedAudio) microphone packets written"
            let clockOffset = if let lastAudioTime, let lastVideoTime {
                String(format: ", audio–video offset %.3f s", lastAudioTime.seconds - lastVideoTime.seconds)
            } else {
                ""
            }
            fail(writer.error ?? AppleLog2Encoding.Failure("Apple Log 2 could not start synced recording (\(counts)\(clockOffset))."))
            return
        }
        isFinishing = true
        writer.endSession(atSourceTime: lastWrittenVideoTime + TripodRecording.frameDuration)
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
