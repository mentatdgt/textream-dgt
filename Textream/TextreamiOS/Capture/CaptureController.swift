@preconcurrency import AVFoundation
import Foundation
import Observation
import Photos
import UIKit

private final class SavedAssetIdentifier: @unchecked Sendable {
    private let lock = NSLock()
    nonisolated(unsafe) private var storedValue: String?

    nonisolated var value: String? {
        get { lock.withLock { storedValue } }
        set { lock.withLock { storedValue = newValue } }
    }
}

final class AudioLevelCoalescer: @unchecked Sendable {
    private let lock = NSLock()
    nonisolated(unsafe) private var maximumLevel: CGFloat = 0
    nonisolated(unsafe) private var lastPublicationTime = -TimeInterval.infinity

    nonisolated func levelToPublish(_ level: CGFloat, at timestamp: TimeInterval) -> CGFloat? {
        lock.withLock {
            maximumLevel = max(maximumLevel, level)
            guard timestamp - lastPublicationTime >= 1.0 / 15.0 else { return nil }
            lastPublicationTime = timestamp
            defer { maximumLevel = 0 }
            return maximumLevel
        }
    }
}

enum CaptureRecordingState: Equatable {
    case idle
    case starting
    case recording
    case stopping
    case saving

    /// A recording owns an additional idle-timer lease while media capture is
    /// actively starting or running. It shares the process-wide coordinator
    /// with the fullscreen prompter, so overlapping owners restore safely.
    var preventsIdleSleep: Bool {
        self == .starting || self == .recording
    }
}

enum CaptureIssue: LocalizedError {
    case cameraPermissionDenied
    case microphonePermissionDenied
    case cameraUnavailable
    case microphoneUnavailable
    case configurationFailed(String)
    case recordingUnavailable
    case recordingSetupFailed(String)
    case photosPermissionDenied
    case saveFailed(String)

    var errorDescription: String? {
        switch self {
        case .cameraPermissionDenied:
            "Camera access is turned off for Textream."
        case .microphonePermissionDenied:
            "Microphone access is turned off for Textream."
        case .cameraUnavailable:
            "A camera is not available on this device."
        case .microphoneUnavailable:
            "A microphone is not available on this device."
        case .configurationFailed(let detail):
            "Camera setup failed: \(detail)"
        case .recordingUnavailable:
            "Video recording is not available."
        case .recordingSetupFailed(let detail):
            detail
        case .photosPermissionDenied:
            "Photos access is required to save this video."
        case .saveFailed(let detail):
            "The video could not be saved: \(detail)"
        }
    }
}

@Observable
@MainActor
final class CaptureController: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, AVCaptureVideoDataOutputSampleBufferDelegate,
    AVCaptureFileOutputRecordingDelegate, @unchecked Sendable
{
    private(set) var isSessionRunning = false
    private(set) var isCameraAvailable = false
    private(set) var isAudioAvailable = false
    private(set) var recordingState: CaptureRecordingState = .idle {
        didSet {
            idleTimerCoordinator.update(
                isActive: recordingState.preventsIdleSleep,
                owner: recordingIdleTimerOwner
            )
        }
    }
    private(set) var cameraPosition: AVCaptureDevice.Position = .front
    private(set) var activeVideoDevice: AVCaptureDevice?
    private(set) var elapsedRecordingTime: TimeInterval = 0
    private(set) var lastSavedMessage: String?
    private(set) var errorMessage: String?
    private(set) var isInterrupted = false
    private(set) var failedRecordingURL: URL?
    private(set) var isPhotosAccessReady = false
    private(set) var lastSavedRecording: SavedRecording?
    private(set) var isSwitchingCamera = false
    private(set) var isAudioAnalysisEnabled = false
    private(set) var tripodConfigurationIssue: String?
    private(set) var appleLog2UnavailableReason: String?
    private(set) var recordingMode = TripodRecording.preferredMode()
    private(set) var isoRange: ClosedRange<Float>?
    private(set) var iso = TripodRecording.defaultISO
    private(set) var microphoneWarning: String?

    @ObservationIgnored nonisolated private let usesTripodRecording: Bool

    @ObservationIgnored let savedRecordingsStore = SavedRecordingsStore()

    var isRecording: Bool {
        switch recordingState {
        case .starting, .recording, .stopping: true
        case .idle, .saving: false
        }
    }

    var isActivelyRecording: Bool {
        recordingState == .recording || recordingState == .stopping
    }

    var isSaving: Bool { recordingState == .saving }
    var canRetrySave: Bool { failedRecordingURL != nil && recordingState == .idle }

    @ObservationIgnored nonisolated let session = AVCaptureSession()
    @ObservationIgnored nonisolated private let sessionQueue = DispatchQueue(
        label: "dev.fka.textream.ios.capture.session",
        qos: .userInitiated
    )
    @ObservationIgnored nonisolated private let sampleQueue = DispatchQueue(
        label: "dev.fka.textream.ios.capture.samples",
        qos: .userInitiated
    )
    @ObservationIgnored nonisolated(unsafe) private let movieOutput = AVCaptureMovieFileOutput()
    @ObservationIgnored nonisolated(unsafe) private let logVideoOutput = AVCaptureVideoDataOutput()
    @ObservationIgnored nonisolated(unsafe) private let audioDataOutput = AVCaptureAudioDataOutput()
    @ObservationIgnored nonisolated(unsafe) private var configuredRecordingMode: TripodRecording.Mode = .standard
    @ObservationIgnored nonisolated(unsafe) private var logRecorder: AppleLog2Recorder?
    @ObservationIgnored nonisolated(unsafe) private var videoInput: AVCaptureDeviceInput?
    @ObservationIgnored nonisolated(unsafe) private var audioInput: AVCaptureDeviceInput?
    @ObservationIgnored nonisolated(unsafe) private var captureRotationAngle: CGFloat?
    @ObservationIgnored nonisolated(unsafe) private weak var speechFollower: SpeechFollower?
    @ObservationIgnored nonisolated private let audioLevelCoalescer = AudioLevelCoalescer()
    @ObservationIgnored private var elapsedTimer: Timer?
    @ObservationIgnored private var recordingStartedAt: Date?
    @ObservationIgnored private var notificationTokens: [NSObjectProtocol] = []
    /// Name of the microphone currently feeding the session, for the UI.
    private(set) var activeMicrophoneName: String?
    @ObservationIgnored private var missingMicrophoneUID: String?
    @ObservationIgnored private var configurationGeneration = 0
    @ObservationIgnored private var stopRequested = false
    @ObservationIgnored private var recordingAttemptURL: URL?
    @ObservationIgnored private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private let idleTimerCoordinator = PromptSessionIdleTimerCoordinator.shared
    @ObservationIgnored private let recordingIdleTimerOwner = UUID()

    init(usesTripodRecording: Bool) {
        self.usesTripodRecording = usesTripodRecording
        super.init()
        failedRecordingURL = Self.recoverablePendingRecordingURL()
        installSessionObservers()
    }

    deinit {
        for token in notificationTokens { NotificationCenter.default.removeObserver(token) }
    }

    func connectSpeechFollower(_ follower: SpeechFollower) {
        speechFollower = follower
    }

    @discardableResult
    func prepare(
        cameraEnabled: Bool,
        audioEnabled: Bool,
        audioAnalysisEnabled: Bool,
        cameraRequired: Bool = false
    ) async -> Bool {
        configurationGeneration &+= 1
        let generation = configurationGeneration
        errorMessage = nil
        lastSavedMessage = nil

        var mayUseCamera = cameraEnabled
        var mayUseAudio = audioEnabled
        var mayAnalyzeAudio = Self.shouldInstallAudioAnalysisOutput(
            audioEnabled: audioEnabled,
            audioAnalysisEnabled: audioAnalysisEnabled
        )

        if !cameraEnabled, !audioEnabled {
            return await disableCaptureSession(generation: generation)
        }

        if cameraEnabled {
            let cameraExists = Self.cameraDevice(position: cameraPosition) != nil
                || Self.cameraDevice(position: cameraPosition == .front ? .back : .front) != nil
            if cameraExists {
                let granted = await Self.requestCaptureAccess(for: .video)
                guard generation == configurationGeneration, !Task.isCancelled else { return false }
                if !granted {
                    errorMessage = CaptureIssue.cameraPermissionDenied.localizedDescription
                    mayUseCamera = false
                }
            } else {
                errorMessage = CaptureIssue.cameraUnavailable.localizedDescription
                mayUseCamera = false
            }
        }

        if cameraRequired, !mayUseCamera {
            _ = await disableCaptureSession(generation: generation)
            return false
        }

        if audioEnabled {
            guard AVCaptureDevice.default(for: .audio) != nil else {
                errorMessage = CaptureIssue.microphoneUnavailable.localizedDescription
                mayUseAudio = false
                _ = await configureAndStart(
                    cameraEnabled: mayUseCamera,
                    audioEnabled: false,
                    audioAnalysisEnabled: false,
                    generation: generation
                )
                return false
            }
            let granted = await Self.requestCaptureAccess(for: .audio)
            guard generation == configurationGeneration, !Task.isCancelled else { return false }
            if !granted {
                errorMessage = CaptureIssue.microphonePermissionDenied.localizedDescription
                mayUseAudio = false
                mayAnalyzeAudio = false
            }
        }

        guard generation == configurationGeneration, !Task.isCancelled else { return false }
        let configured = await configureAndStart(
            cameraEnabled: mayUseCamera,
            audioEnabled: mayUseAudio,
            audioAnalysisEnabled: mayAnalyzeAudio,
            generation: generation
        )
        return configured
            && (!cameraEnabled || isCameraAvailable)
            && (!audioEnabled || isAudioAvailable)
    }

    func stopSession() {
        configurationGeneration &+= 1
        if isRecording { stopRecording() }
        idleTimerCoordinator.release(owner: recordingIdleTimerOwner)
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.session.isRunning { self.session.stopRunning() }
            Task { @MainActor [weak self] in self?.isSessionRunning = false }
        }
    }

    func preparePhotosAccessForRecording() async -> Bool {
        let ready = await requestPhotosAddPermission()
        guard !Task.isCancelled else { return false }
        isPhotosAccessReady = ready
        if !ready { errorMessage = CaptureIssue.photosPermissionDenied.localizedDescription }
        return ready
    }

    func switchCamera() {
        guard recordingState == .idle, isCameraAvailable, !isSwitchingCamera else { return }
        isSwitchingCamera = true
        let target: AVCaptureDevice.Position = cameraPosition == .front ? .back : .front
        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard let device = Self.cameraDevice(position: target),
                  let newInput = try? AVCaptureDeviceInput(device: device) else {
                Task { @MainActor [weak self] in self?.isSwitchingCamera = false }
                return
            }

            self.session.beginConfiguration()
            let previousInput = self.videoInput
            if let previousInput { self.session.removeInput(previousInput) }
            if self.session.canAddInput(newInput) {
                self.session.addInput(newInput)
                self.videoInput = newInput
                self.captureRotationAngle = nil
                let issue = self.configureTripodCamera(device)
                    ?? self.configureLogVideoOutput()
                self.session.commitConfiguration()
                self.applyMovieConnectionSettings()
                let movieIssue = issue ?? self.tripodMovieOutputIssue
                Task { @MainActor [weak self] in
                    self?.errorMessage = nil
                    self?.cameraPosition = target
                    self?.activeVideoDevice = device
                    self?.updateTripodControls(device: device, issue: movieIssue)
                    self?.isSwitchingCamera = false
                }
            } else {
                if let previousInput, self.session.canAddInput(previousInput) {
                    self.session.addInput(previousInput)
                }
                self.session.commitConfiguration()
                Task { @MainActor [weak self] in self?.isSwitchingCamera = false }
            }
        }
    }

    func setRecordingMode(_ mode: TripodRecording.Mode, audioAnalysisEnabled: Bool) async {
        guard usesTripodRecording, recordingState == .idle, !isSwitchingCamera,
              AVCaptureDevice.authorizationStatus(for: .video) == .authorized, mode != recordingMode,
              mode != .appleLog2 || appleLog2UnavailableReason == nil else { return }
        isSwitchingCamera = true
        recordingMode = mode
        TripodRecording.saveMode(mode)
        errorMessage = nil
        configurationGeneration &+= 1
        let generation = configurationGeneration
        let captureReady = await configureAndStart(
            cameraEnabled: true, audioEnabled: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
            audioAnalysisEnabled: audioAnalysisEnabled, generation: generation
        )
        if captureReady, !isPhotosAccessReady, tripodConfigurationIssue == nil {
            _ = await preparePhotosAccessForRecording()
        }
        isSwitchingCamera = false
    }

    func setCaptureRotationAngle(_ angle: CGFloat) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.captureRotationAngle = angle
            if !self.usesTripodRecording,
               Self.shouldApplyCaptureRotationImmediately(isRecording: self.movieOutput.isRecording) {
                self.applyMovieConnectionSettings()
            }
        }
    }

    func setISO(_ requestedISO: Float) {
        guard recordingState == .idle, !isSwitchingCamera, let isoRange else { return }
        let value = TripodRecording.clampISO(requestedISO, to: isoRange)
        iso = value
        TripodRecording.saveISO(value)
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoInput?.device else { return }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                try self.applyTripodExposure(to: device, iso: value)
            } catch {
                Task { @MainActor [weak self] in self?.errorMessage = error.localizedDescription }
            }
        }
    }

    func startRecording(isLandscape: Bool) async -> Bool {
        guard isCameraAvailable,
              isAudioAvailable,
              isSessionRunning,
              !isInterrupted,
              !isSwitchingCamera,
              tripodConfigurationIssue == nil,
              isPhotosAccessReady,
              recordingState == .idle,
              failedRecordingURL == nil else {
            errorMessage = CaptureIssue.recordingUnavailable.localizedDescription
            return false
        }
        guard !usesTripodRecording || isLandscape else {
            errorMessage = "Turn your iPhone to landscape to record."
            return false
        }
        let url: URL
        do {
            url = try Self.makePendingRecordingURL()
        } catch {
            errorMessage = CaptureIssue.recordingUnavailable.localizedDescription + " \(error.localizedDescription)"
            return false
        }
        errorMessage = nil
        lastSavedMessage = nil
        stopRequested = false
        recordingAttemptURL = url
        recordingState = .starting

        if usesTripodRecording {
            guard await prepareTripodTake(for: url, iso: iso) else { return false }
        }

        sessionQueue.async { [weak self, url] in
            guard let self, self.session.isRunning else {
                Task { @MainActor [weak self, url] in
                    self?.failRecordingStart(
                        for: url,
                        message: CaptureIssue.recordingUnavailable.localizedDescription
                    )
                }
                return
            }
            do {
                if self.configuredRecordingMode == .appleLog2 {
                    let appliedISO = try self.verifyTripodTake(colorSpace: .appleLog2)
                    try self.startAppleLog2Recording(to: url)
                    Task { @MainActor [weak self] in
                        guard let self, self.recordingAttemptURL == url else { return }
                        self.iso = appliedISO
                    }
                    return
                }
                guard self.movieOutput.connection(with: .video) != nil else { throw CaptureIssue.recordingUnavailable }
                if let appliedISO = try self.configureTripodMovie() {
                    Task { @MainActor [weak self] in
                        guard let self, self.recordingAttemptURL == url else { return }
                        self.iso = appliedISO
                    }
                }
                self.applyMovieConnectionSettings()
                self.movieOutput.startRecording(to: url, recordingDelegate: self)
            } catch {
                Task { @MainActor [weak self] in
                    self?.failRecordingStart(for: url, message: error.localizedDescription)
                }
            }
        }

        let deadline = Date().addingTimeInterval(5)
        while recordingState == .starting, Date() < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(40))
        }
        if Task.isCancelled {
            stopRecording()
            return false
        }
        if recordingState == .starting {
            errorMessage = CaptureIssue.recordingUnavailable.localizedDescription
            stopRecording()
            return false
        }
        return recordingState == .recording
    }

    func stopRecording() {
        guard recordingState == .starting || recordingState == .recording else { return }
        let wasStarting = recordingState == .starting
        let attemptURL = recordingAttemptURL
        stopRequested = true
        beginBackgroundTaskIfNeeded()
        recordingState = .stopping
        stopActiveRecordingOutput()
        if wasStarting, recordingMode == .standard, let attemptURL {
            scheduleStartingStopFailsafe(for: attemptURL)
        }
    }

    private func stopActiveRecordingOutput() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.configuredRecordingMode == .appleLog2 {
                self.sampleQueue.async { [weak self] in self?.logRecorder?.stop() }
            } else if self.movieOutput.isRecording {
                self.movieOutput.stopRecording()
            }
        }
    }

    func retrySaving() async {
        guard recordingState == .idle, let failedRecordingURL else { return }
        recordingState = .saving
        errorMessage = nil
        beginBackgroundTaskIfNeeded()
        await persistRecording(at: failedRecordingURL)
    }

    func discardPendingRecording() {
        guard recordingState == .idle, let failedRecordingURL else { return }
        do {
            try FileManager.default.removeItem(at: failedRecordingURL)
            self.failedRecordingURL = nil
            errorMessage = nil
        } catch {
            errorMessage = "The pending recording could not be deleted: \(error.localizedDescription)"
        }
    }

    nonisolated func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        if output === logVideoOutput {
            logRecorder?.receiveVideo(sampleBuffer)
            return
        }
        guard output === audioDataOutput else { return }
        logRecorder?.receiveAudio(sampleBuffer)
        speechFollower?.consumeAudioSampleBuffer(sampleBuffer)

        let level = AudioSampleLevelMeter.normalizedRMS(from: sampleBuffer) ?? {
            let decibels = connection.audioChannels.map(\.averagePowerLevel).max() ?? -80
            let clamped = max(-80, min(0, Double(decibels)))
            return CGFloat(pow(10, clamped / 20))
        }()
        let now = ProcessInfo.processInfo.systemUptime
        guard let publishedLevel = audioLevelCoalescer.levelToPublish(level, at: now) else { return }
        Task { @MainActor [weak self] in
            self?.speechFollower?.processAudioLevel(publishedLevel, at: now)
        }
    }

    nonisolated func fileOutput(
        _ output: AVCaptureFileOutput,
        didStartRecordingTo fileURL: URL,
        from connections: [AVCaptureConnection]
    ) {
        Task { @MainActor [weak self] in self?.recordingDidStart(at: fileURL) }
    }

    private func recordingDidStart(at url: URL) {
        guard recordingAttemptURL == url else { return }
        recordingStartedAt = Date()
        startElapsedTimer()
        if stopRequested || recordingState != .starting {
            beginBackgroundTaskIfNeeded()
            recordingState = .stopping
            stopActiveRecordingOutput()
        } else {
            recordingState = .recording
        }
    }

    nonisolated private func startAppleLog2Recording(to url: URL) throws {
        guard let captureRotationAngle, logVideoOutput.connection(with: .video) != nil,
              audioDataOutput.connection(with: .audio) != nil else {
            throw CaptureIssue.recordingSetupFailed("The Apple Log 2 video or microphone connection is unavailable.")
        }
        sampleQueue.async { [weak self] in
            guard let self else { return }
            do {
                guard let audioSettings = self.audioDataOutput.recommendedAudioSettingsForAssetWriter(writingTo: .mov) else {
                    throw CaptureIssue.recordingSetupFailed("Could not configure audio for the active microphone.")
                }
                self.logRecorder = try AppleLog2Recorder(
                    destination: url, angle: captureRotationAngle, audioSettings: audioSettings, queue: self.sampleQueue,
                    didStart: { [weak self] in
                        Task { @MainActor [weak self] in self?.recordingDidStart(at: url) }
                    },
                    didFinish: { [weak self] result in
                        if self?.logRecorder?.destination == url { self?.logRecorder = nil }
                        Task { @MainActor [weak self] in
                            if let self {
                                await self.finishAppleLog2Recording(at: url, result: result)
                            } else if case .success(let temporaryURL) = result {
                                try? FileManager.default.removeItem(at: temporaryURL)
                            }
                        }
                    }
                )
            } catch {
                let message = error.localizedDescription
                Task { @MainActor [weak self] in self?.failRecordingStart(for: url, message: message) }
            }
        }
    }

    private func finishAppleLog2Recording(at url: URL, result: Result<URL, Error>) async {
        switch result {
        case .success(let temporaryURL):
            defer { try? FileManager.default.removeItem(at: temporaryURL) }
            guard recordingAttemptURL == url else { return }
            do {
                let fps = try await AppleLog2Recorder.validateAndQueue(temporaryURL: temporaryURL, destination: url)
                if abs(fps - Float(TripodRecording.framesPerSecond)) > 0.05 {
                    errorMessage = String(format: "Apple Log 2 saved, but the video averaged %.2f fps.", fps)
                }
                await completeRecording(at: url, failure: nil)
            } catch {
                await completeRecording(at: url, failure: error.localizedDescription)
            }
        case .failure(let error):
            await completeRecording(at: url, failure: error.localizedDescription)
        }
    }

    nonisolated func fileOutput(
        _ output: AVCaptureFileOutput,
        didFinishRecordingTo outputFileURL: URL,
        from connections: [AVCaptureConnection],
        error: Error?
    ) {
        let recordingSucceeded = error == nil
            || (error as NSError?)?.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool == true
        let failure = recordingSucceeded ? nil : error?.localizedDescription
        Task { @MainActor [weak self] in await self?.completeRecording(at: outputFileURL, failure: failure) }
    }

    private func completeRecording(at url: URL, failure: String?) async {
        guard recordingAttemptURL?.standardizedFileURL == url.standardizedFileURL else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        recordingAttemptURL = nil
        restoreTripodWhiteBalance()
        if usesTripodRecording, session.isRunning, isAudioAvailable {
            MicrophoneSelection.apply(MicrophoneSelection.load())
            MicrophoneSelection.prefer48KHz()
            updateActiveMicrophone()
        }
        stopElapsedTimer()
        stopRequested = false
        if let failure {
            recordingState = .idle
            errorMessage = CaptureIssue.saveFailed(failure).localizedDescription
            try? FileManager.default.removeItem(at: url)
            endBackgroundTask()
            return
        }
        recordingState = .saving
        beginBackgroundTaskIfNeeded()
        await persistRecording(at: url)
    }

    private func failRecordingStart(for url: URL, message: String?) {
        guard recordingAttemptURL?.standardizedFileURL == url.standardizedFileURL else { return }
        recordingAttemptURL = nil
        restoreTripodWhiteBalance()
        stopRequested = false
        recordingState = .idle
        errorMessage = message
        try? FileManager.default.removeItem(at: url)
        endBackgroundTask()
    }

    private func scheduleStartingStopFailsafe(for url: URL) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, let self,
                  self.recordingAttemptURL?.standardizedFileURL == url.standardizedFileURL,
                  self.recordingState == .stopping else { return }
            let outputIsRecording: Bool = await withCheckedContinuation { continuation in
                self.sessionQueue.async { [weak self] in
                    continuation.resume(returning: self?.movieOutput.isRecording == true)
                }
            }
            guard self.recordingAttemptURL?.standardizedFileURL == url.standardizedFileURL,
                  self.recordingState == .stopping else { return }
            if outputIsRecording {
                self.sessionQueue.async { [weak self] in
                    guard let self, self.movieOutput.isRecording else { return }
                    self.movieOutput.stopRecording()
                }
            } else {
                self.failRecordingStart(
                    for: url,
                    message: self.errorMessage ?? CaptureIssue.recordingUnavailable.localizedDescription
                )
            }
        }
    }

    private func configureAndStart(
        cameraEnabled: Bool,
        audioEnabled: Bool,
        audioAnalysisEnabled: Bool,
        generation: Int
    ) async -> Bool {
        if !cameraEnabled, !audioEnabled {
            return await disableCaptureSession(generation: generation)
        }

        let requestedPosition = cameraPosition
        let mode: TripodRecording.Mode = usesTripodRecording ? recordingMode : .standard
        let result: Result<(AVCaptureDevice?, Bool, String?), Error> = await withCheckedContinuation { continuation in
            sessionQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: .failure(CaptureIssue.configurationFailed("Session ended.")))
                    return
                }
                do {
                    let (device, issue) = try self.configureSession(
                        cameraEnabled: cameraEnabled,
                        audioEnabled: audioEnabled,
                        audioAnalysisEnabled: audioAnalysisEnabled,
                        cameraPosition: requestedPosition,
                        mode: mode
                    )
                    if !self.session.isRunning, cameraEnabled || audioEnabled {
                        self.session.startRunning()
                    }
                    if audioEnabled {
                        // The capture session has now configured the audio
                        // session; route the input to the chosen microphone.
                        MicrophoneSelection.apply(MicrophoneSelection.load())
                        if self.usesTripodRecording { MicrophoneSelection.prefer48KHz() }
                    }
                    let hasRecordingAudio = !cameraEnabled || (mode == .appleLog2
                        ? self.audioDataOutput.connection(with: .audio) != nil
                        : self.movieOutput.connection(with: .audio) != nil)
                    continuation.resume(
                        returning: .success((
                            device, audioEnabled && self.audioInput != nil && hasRecordingAudio,
                            issue ?? self.tripodMovieOutputIssue
                        ))
                    )
                } catch {
                    continuation.resume(returning: .failure(error))
                }
            }
        }

        guard generation == configurationGeneration, !Task.isCancelled else {
            return false
        }

        switch result {
        case .success(let (device, audioConfigured, issue)):
            activeVideoDevice = device
            isCameraAvailable = device != nil
            isAudioAvailable = audioConfigured
            isAudioAnalysisEnabled = audioConfigured && audioAnalysisEnabled
            if audioConfigured {
                updateActiveMicrophone()
            } else {
                activeMicrophoneName = nil
                microphoneWarning = nil
                missingMicrophoneUID = nil
            }
            updateTripodControls(device: device, issue: issue)
            isSessionRunning = session.isRunning
            if let device { cameraPosition = device.position }
            return (cameraEnabled ? device != nil : true) && (audioEnabled ? audioConfigured : true)
        case .failure(let error):
            errorMessage = error.localizedDescription
            isSessionRunning = false
            isCameraAvailable = false
            isAudioAvailable = false
            isAudioAnalysisEnabled = false
            isoRange = nil
            if usesTripodRecording, mode == .appleLog2 {
                appleLog2UnavailableReason = error.localizedDescription
            }
            return false
        }
    }

    private func disableCaptureSession(generation: Int) async -> Bool {
        await withCheckedContinuation { continuation in
            sessionQueue.async { [weak self] in
                if let self, self.session.isRunning { self.session.stopRunning() }
                continuation.resume()
            }
        }
        guard generation == configurationGeneration, !Task.isCancelled else { return false }
        activeVideoDevice = nil
        isCameraAvailable = false
        isAudioAvailable = false
        isAudioAnalysisEnabled = false
        isSessionRunning = false
        activeMicrophoneName = nil
        microphoneWarning = nil
        missingMicrophoneUID = nil
        return true
    }

    nonisolated private func configureSession(
        cameraEnabled: Bool,
        audioEnabled: Bool,
        audioAnalysisEnabled: Bool,
        cameraPosition: AVCaptureDevice.Position,
        mode: TripodRecording.Mode
    ) throws -> (AVCaptureDevice?, String?) {
        if session.isRunning { session.stopRunning() }
        session.beginConfiguration()
        defer { session.commitConfiguration() }

        if session.canSetSessionPreset(.high) { session.sessionPreset = .high }
        audioDataOutput.setSampleBufferDelegate(nil, queue: nil)
        logVideoOutput.setSampleBufferDelegate(nil, queue: nil)
        let previousCameraID = videoInput?.device.uniqueID
        for input in session.inputs { session.removeInput(input) }
        for output in session.outputs { session.removeOutput(output) }
        videoInput = nil
        audioInput = nil
        configuredRecordingMode = mode
        session.automaticallyConfiguresCaptureDeviceForWideColor = !usesTripodRecording

        var configuredVideoDevice: AVCaptureDevice?
        var tripodIssue: String?
        if cameraEnabled {
            let preferred = Self.cameraDevice(position: cameraPosition)
                ?? Self.cameraDevice(position: cameraPosition == .front ? .back : .front)
            guard let preferred else { throw CaptureIssue.cameraUnavailable }
            let input = try AVCaptureDeviceInput(device: preferred)
            guard session.canAddInput(input) else {
                throw CaptureIssue.configurationFailed("Video input could not be added.")
            }
            session.addInput(input)
            videoInput = input
            configuredVideoDevice = preferred
            tripodIssue = configureTripodCamera(preferred)
        }

        if audioEnabled {
            guard let device = AVCaptureDevice.default(for: .audio) else {
                throw CaptureIssue.microphoneUnavailable
            }
            let input = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(input) else {
                throw CaptureIssue.configurationFailed("Audio input could not be added.")
            }
            session.addInput(input)
            audioInput = input
        }

        if previousCameraID != configuredVideoDevice?.uniqueID { captureRotationAngle = nil }

        if configuredVideoDevice != nil, mode == .appleLog2 {
            if session.canAddOutput(logVideoOutput) {
                session.addOutput(logVideoOutput)
                tripodIssue = tripodIssue ?? configureLogVideoOutput()
                logVideoOutput.setSampleBufferDelegate(self, queue: sampleQueue)
            } else if tripodIssue == nil {
                tripodIssue = "The Apple Log 2 video output could not be added."
            }
        } else if configuredVideoDevice != nil {
            guard session.canAddOutput(movieOutput) else {
                throw CaptureIssue.configurationFailed("Movie output could not be added.")
            }
            session.addOutput(movieOutput)
        }

        if Self.shouldInstallAudioAnalysisOutput(
            audioEnabled: audioEnabled,
            audioAnalysisEnabled: audioAnalysisEnabled
        ) || (audioEnabled && mode == .appleLog2) {
            guard session.canAddOutput(audioDataOutput) else {
                throw CaptureIssue.configurationFailed("Audio monitoring output could not be added.")
            }
            session.addOutput(audioDataOutput)
            audioDataOutput.setSampleBufferDelegate(self, queue: sampleQueue)
        }

        if audioEnabled {
            session.usesApplicationAudioSession = true
            session.automaticallyConfiguresApplicationAudioSession = true
            session.configuresApplicationAudioSessionForBluetoothHighQualityRecording = true
        }
        applyMovieConnectionSettings()
        return (configuredVideoDevice, tripodIssue)
    }

    // These recording settings are applied only in Record sessions. Read
    // sessions retain the upstream preview and audio analysis behavior.
    nonisolated private func configureTripodCamera(_ device: AVCaptureDevice) -> String? {
        guard usesTripodRecording else { return nil }
        let mode = configuredRecordingMode
        if mode == .appleLog2, !AppleLog2Encoding.isAvailable { return "Apple Log 2 recording requires iOS 27 and an Xcode 27 build." }
        guard let format = TripodRecording.format(forMode: mode, on: device) else {
            return "This camera has no \(mode.rawValue) format at 4K, 25 fps and 1/50 s."
        }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            device.activeFormat = format
            try applyTripodColorAndTiming(to: device)
            if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
            guard device.isExposureModeSupported(.custom),
                  device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance),
                  device.isWhiteBalanceModeSupported(.locked) else {
                return "This camera cannot lock exposure and white balance for recording."
            }
            device.whiteBalanceMode = .continuousAutoWhiteBalance
            let range = format.minISO...format.maxISO
            try applyTripodExposure(to: device, iso: TripodRecording.clampISO(TripodRecording.preferredISO(), to: range))
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    // Call while holding the device configuration lock. Reapply after the
    // session is running in case the camera changed preview settings on start.
    nonisolated private func applyTripodColorAndTiming(to device: AVCaptureDevice) throws {
        let format = device.activeFormat
        let mode = configuredRecordingMode
        let colorSpace: AVCaptureColorSpace = mode == .standard ? .sRGB : .appleLog2
        guard format.supportedColorSpaces.contains(colorSpace) else {
            throw CaptureIssue.recordingSetupFailed("The active camera format cannot record \(mode.rawValue).")
        }
        let fps = Double(TripodRecording.framesPerSecond)
        guard format.videoSupportedFrameRateRanges.contains(where: { $0.minFrameRate <= fps && fps <= $0.maxFrameRate }) else {
            throw CaptureIssue.recordingSetupFailed("The active camera format does not support 25 fps.")
        }
        if device.isCenterStageActive, let range = format.videoFrameRateRangeForCenterStage,
           fps < range.minFrameRate || fps > range.maxFrameRate {
            throw CaptureIssue.recordingSetupFailed("Center Stage is limiting the frame rate. Turn it off in Control Center to record at 25 fps.")
        }

        if device.activeColorSpace != colorSpace { device.activeColorSpace = colorSpace }
        if mode == .standard {
            device.automaticallyAdjustsVideoHDREnabled = false
            if format.isVideoHDRSupported, device.isVideoHDREnabled { device.isVideoHDREnabled = false }
        }
        if device.isAutoVideoFrameRateEnabled { device.isAutoVideoFrameRateEnabled = false }
        if device.activeVideoMinFrameDuration != TripodRecording.frameDuration {
            device.activeVideoMinFrameDuration = TripodRecording.frameDuration
        }
        if device.activeVideoMaxFrameDuration != TripodRecording.frameDuration {
            device.activeVideoMaxFrameDuration = TripodRecording.frameDuration
        }
    }

    nonisolated private func applyTripodExposure(to device: AVCaptureDevice, iso: Float) throws {
        let format = device.activeFormat
        guard device.isExposureModeSupported(.custom),
              format.minExposureDuration <= TripodRecording.shutter,
              format.maxExposureDuration >= TripodRecording.shutter else {
            throw CaptureIssue.recordingSetupFailed("The active camera format does not support a fixed 1/50 s shutter.")
        }
        device.setExposureModeCustom(
            duration: TripodRecording.shutter,
            iso: TripodRecording.clampISO(iso, to: format.minISO...format.maxISO),
            completionHandler: nil
        )
    }

    nonisolated private var tripodMovieOutputIssue: String? {
        guard usesTripodRecording, configuredRecordingMode == .standard, videoInput != nil else { return nil }
        guard let connection = movieOutput.connection(with: .video),
              movieOutput.availableVideoCodecTypes.contains(.hevc),
              movieOutput.supportedOutputSettingsKeys(for: connection).contains(AVVideoCodecKey) else {
            return "HEVC recording is unavailable with this camera configuration."
        }
        return nil
    }

    nonisolated private func configureLogVideoOutput() -> String? {
        guard configuredRecordingMode == .appleLog2 else { return nil }
        do {
            try AppleLog2Encoding.configure(logVideoOutput)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private func updateTripodControls(device: AVCaptureDevice?, issue: String?) {
        guard usesTripodRecording, let device else { return }
        tripodConfigurationIssue = issue
        if !AppleLog2Encoding.isAvailable {
            appleLog2UnavailableReason = "Apple Log 2 recording requires iOS 27 and an Xcode 27 build."
        } else if TripodRecording.format(forMode: .appleLog2, on: device) == nil {
            appleLog2UnavailableReason = "This camera offers no Apple Log 2 format at 4K, 25 fps and 1/50 s."
        } else {
            appleLog2UnavailableReason = recordingMode == .appleLog2 ? issue : nil
        }
        if issue == nil {
            let format = device.activeFormat
            let range = format.minISO...format.maxISO
            isoRange = range
            iso = TripodRecording.clampISO(TripodRecording.preferredISO(), to: range)
        } else {
            isoRange = nil
            errorMessage = issue
        }
    }

    private func prepareTripodTake(for url: URL, iso: Float) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(3)
        var needsSettings = true
        // Require a short stable period before locking the gains. It also
        // gives the ISP time to apply a just-changed ISO before the first frame.
        var stableSince: ContinuousClock.Instant?
        while recordingState == .starting, !Task.isCancelled, ContinuousClock.now < deadline {
            let shouldLock = stableSince.map { ContinuousClock.now - $0 >= .milliseconds(200) } ?? false
            let shouldApplySettings = needsSettings
            let status: Result<Bool, Error> = await withCheckedContinuation { continuation in
                sessionQueue.async { [weak self] in
                    guard let self, self.session.isRunning, let device = self.videoInput?.device else {
                        continuation.resume(returning: .failure(CaptureIssue.recordingUnavailable))
                        return
                    }
                    do {
                        if shouldApplySettings {
                            try device.lockForConfiguration()
                            defer { device.unlockForConfiguration() }
                            try self.applyTripodColorAndTiming(to: device)
                            try self.applyTripodExposure(to: device, iso: iso)
                            continuation.resume(returning: .success(false))
                            return
                        }
                        let settled = !device.isAdjustingWhiteBalance
                        if settled, shouldLock {
                            try device.lockForConfiguration()
                            defer { device.unlockForConfiguration() }
                            device.whiteBalanceMode = .locked
                        }
                        continuation.resume(returning: .success(settled))
                    } catch {
                        continuation.resume(returning: .failure(error))
                    }
                }
            }
            guard recordingState == .starting, !Task.isCancelled else { break }
            needsSettings = false
            switch status {
            case .success(true):
                if shouldLock { return true }
                if stableSince == nil { stableSince = .now }
            case .success(false):
                stableSince = nil
            case .failure(let error):
                failRecordingStart(for: url, message: error.localizedDescription)
                return false
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        let message = recordingState == .starting && !Task.isCancelled
            ? "White balance did not settle. Check the lighting and try again."
            : nil
        failRecordingStart(for: url, message: message)
        return false
    }

    private func restoreTripodWhiteBalance() {
        guard usesTripodRecording else { return }
        sessionQueue.async { [weak self] in
            guard let device = self?.videoInput?.device,
                  device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) else { return }
            do {
                try device.lockForConfiguration()
                device.whiteBalanceMode = .continuousAutoWhiteBalance
                device.unlockForConfiguration()
            } catch {
                Task { @MainActor [weak self] in self?.errorMessage = error.localizedDescription }
            }
        }
    }

    nonisolated private func configureTripodMovie() throws -> Float? {
        guard usesTripodRecording else { return nil }
        guard let connection = movieOutput.connection(with: .video) else {
            throw CaptureIssue.recordingUnavailable
        }
        // The interface determines landscape. The coordinator's angle is
        // relative to the sensor, which is mounted differently on the iPhone 17 front camera.
        guard let captureRotationAngle,
              let angle = TripodRecording.snappedCaptureAngle(near: captureRotationAngle),
              connection.isVideoRotationAngleSupported(angle) else {
            throw CaptureIssue.recordingSetupFailed("Camera orientation is unavailable. Try reopening the camera.")
        }
        if let issue = tripodMovieOutputIssue { throw CaptureIssue.recordingSetupFailed(issue) }
        let appliedISO = try verifyTripodTake(colorSpace: .sRGB)
        connection.videoRotationAngle = angle
        movieOutput.setOutputSettings([AVVideoCodecKey: AVVideoCodecType.hevc], for: connection)
        return appliedISO
    }

    nonisolated private func verifyTripodTake(colorSpace: AVCaptureColorSpace) throws -> Float {
        guard let device = videoInput?.device else { throw CaptureIssue.recordingUnavailable }
        let dimensions = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        guard dimensions.width == 3840, dimensions.height == 2160 else {
            throw CaptureIssue.recordingSetupFailed("The camera switched to \(dimensions.width) × \(dimensions.height). Recording needs 4K.")
        }
        guard device.activeColorSpace == colorSpace, colorSpace != .sRGB || !device.isVideoHDREnabled else {
            throw CaptureIssue.recordingSetupFailed("The camera switched out of \(configuredRecordingMode.rawValue).")
        }
        let minDuration = device.activeVideoMinFrameDuration.seconds
        let maxDuration = device.activeVideoMaxFrameDuration.seconds
        guard TripodRecording.matchesFrameDuration(minDuration), TripodRecording.matchesFrameDuration(maxDuration) else {
            let rates = String(format: "%.2f–%.2f fps", 1 / maxDuration, 1 / minDuration)
            throw CaptureIssue.recordingSetupFailed("The camera reports \(rates). Recording needs a fixed 25 fps.")
        }
        let shutterSeconds = device.exposureDuration.seconds
        let appliedISO = device.iso
        guard device.exposureMode == .custom, TripodRecording.matchesShutter(shutterSeconds),
              appliedISO.isFinite, appliedISO > 0 else {
            let shutter = String(format: "%.2f ms", shutterSeconds * 1000)
            throw CaptureIssue.recordingSetupFailed("The camera reports a \(shutter) shutter. Recording needs a fixed 1/50 s.")
        }
        guard device.whiteBalanceMode == .locked else {
            throw CaptureIssue.recordingSetupFailed("The camera could not lock white balance.")
        }
        return appliedISO
    }

    nonisolated static func shouldInstallAudioAnalysisOutput(
        audioEnabled: Bool,
        audioAnalysisEnabled: Bool
    ) -> Bool {
        audioEnabled && audioAnalysisEnabled
    }

    nonisolated static func shouldApplyCaptureRotationImmediately(isRecording: Bool) -> Bool {
        !isRecording
    }

    nonisolated private func applyMovieConnectionSettings() {
        guard let connection = movieOutput.connection(with: .video) else { return }
        if !usesTripodRecording {
            let angle = captureRotationAngle ?? 90
            if connection.isVideoRotationAngleSupported(angle) { connection.videoRotationAngle = angle }
        }
        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = false
        }
        if usesTripodRecording {
            if connection.isVideoStabilizationSupported {
                connection.preferredVideoStabilizationMode = .off
            }
            return
        }
        // A connection records without stabilization unless the app asks for it,
        // unlike the Camera app. Only the file is stabilized, not the preview.
        if connection.isVideoStabilizationSupported,
           let format = videoInput?.device.activeFormat,
           let mode = Self.videoStabilizationMode(isSupported: format.isVideoStabilizationModeSupported) {
            connection.preferredVideoStabilizationMode = mode
        }
    }

    /// The smoothest stabilization the camera's format supports. Each step
    /// crops the frame a little more, which suits a hand-held recording.
    nonisolated static func videoStabilizationMode(
        isSupported: (AVCaptureVideoStabilizationMode) -> Bool
    ) -> AVCaptureVideoStabilizationMode? {
        [.cinematicExtended, .cinematic, .standard].first(where: isSupported)
    }

    // Photos invokes both handlers on an arbitrary serial queue. Keep this bridge
    // nonisolated so Swift doesn't attach the app's default MainActor executor.
    nonisolated private static func saveVideoToPhotos(_ url: URL) async throws -> String {
        let status = await photosAddAuthorizationStatus()
        guard status == .authorized || status == .limited else {
            throw CaptureIssue.photosPermissionDenied
        }

        return try await withCheckedThrowingContinuation { continuation in
            let identifier = SavedAssetIdentifier()
            PHPhotoLibrary.shared().performChanges({
                let request = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
                identifier.value = request?.placeholderForCreatedAsset?.localIdentifier
            }, completionHandler: { success, error in
                if success, let assetIdentifier = identifier.value {
                    continuation.resume(returning: assetIdentifier)
                } else {
                    continuation.resume(
                        throwing: CaptureIssue.saveFailed(
                            error?.localizedDescription ?? "Photos did not save the recording."
                        )
                    )
                }
            })
        }
    }

    nonisolated private static func photosAddAuthorizationStatus() async -> PHAuthorizationStatus {
        let existing = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        guard existing == .notDetermined else { return existing }

        return await withCheckedContinuation { continuation in
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                continuation.resume(returning: status)
            }
        }
    }

    private func requestPhotosAddPermission() async -> Bool {
        let status = await Self.photosAddAuthorizationStatus()
        return status == .authorized || status == .limited
    }

    private func persistRecording(at url: URL) async {
        do {
            let thumbnail = await Self.makeVideoThumbnail(at: url)
            let duration = await Self.videoDuration(at: url)
            let assetIdentifier = try await Self.saveVideoToPhotos(url)
            failedRecordingURL = nil
            lastSavedMessage = "Saved to Photos"
            savedRecordingsStore.remember(assetIdentifier: assetIdentifier)
            lastSavedRecording = SavedRecording(
                assetIdentifier: assetIdentifier,
                thumbnail: thumbnail ?? UIImage(systemName: "video.fill") ?? UIImage(),
                createdAt: Date(),
                duration: duration
            )
            try? FileManager.default.removeItem(at: url)
        } catch {
            failedRecordingURL = url
            errorMessage = "\(error.localizedDescription) The recording is kept so you can retry."
        }
        recordingState = .idle
        endBackgroundTask()
    }

    nonisolated private static func makeVideoThumbnail(at url: URL) async -> UIImage? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 720, height: 720)
        do {
            let (image, _) = try await generator.image(at: CMTime(seconds: 0.1, preferredTimescale: 600))
            return UIImage(cgImage: image)
        } catch {
            return nil
        }
    }

    nonisolated private static func videoDuration(at url: URL) async -> TimeInterval {
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration), duration.isNumeric else { return 0 }
        return max(0, duration.seconds)
    }

    private func beginBackgroundTaskIfNeeded() {
        guard backgroundTaskID == .invalid else { return }
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "Finish Textream Recording") {
            Task { @MainActor [weak self] in self?.endBackgroundTask() }
        }
    }

    private func endBackgroundTask() {
        guard backgroundTaskID != .invalid else { return }
        let identifier = backgroundTaskID
        backgroundTaskID = .invalid
        UIApplication.shared.endBackgroundTask(identifier)
    }

    // AVFoundation also completes permission requests on an arbitrary queue.
    // This bridge must not inherit CaptureController's MainActor isolation.
    nonisolated private static func requestCaptureAccess(for mediaType: AVMediaType) async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: mediaType) {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: mediaType) { granted in
                    continuation.resume(returning: granted)
                }
            }
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    /// Camera types in order of preference. A discovery session returns its
    /// devices in this order, so a wide angle camera wins wherever one exists.
    nonisolated static let preferredCameraDeviceTypes: [AVCaptureDevice.DeviceType] = [
        .builtInWideAngleCamera,
        .builtInUltraWideCamera
    ]

    nonisolated private static func cameraDevice(position: AVCaptureDevice.Position) -> AVCaptureDevice? {
        // iPhone Duo's front camera is a virtual device that follows whichever
        // of the inner and outer cameras faces the person. Only a discovery
        // session finds it, because `AVCaptureDevice.default(_:for:position:)`
        // never returns an ultra wide camera.
        AVCaptureDevice.DiscoverySession(
            deviceTypes: preferredCameraDeviceTypes,
            mediaType: .video,
            position: position
        ).devices.first
    }

    nonisolated private static func makePendingRecordingURL() throws -> URL {
        let baseURL = try pendingRecordingsDirectory(createIfNeeded: true)
        return baseURL
            .appendingPathComponent("Textream-\(UUID().uuidString)")
            .appendingPathExtension("mov")
    }

    nonisolated private static func recoverablePendingRecordingURL() -> URL? {
        guard let directory = try? pendingRecordingsDirectory(createIfNeeded: false),
              let candidates = try? FileManager.default.contentsOfDirectory(
                  at: directory,
                  includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
                  options: [.skipsHiddenFiles]
              ) else { return nil }

        return candidates
            .filter { url in
                guard url.pathExtension.lowercased() == "mov",
                      let values = try? url.resourceValues(forKeys: [.fileSizeKey]) else { return false }
                return (values.fileSize ?? 0) > 0
            }
            .max { first, second in
                let firstDate = (try? first.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                    ?? .distantPast
                let secondDate = (try? second.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                    ?? .distantPast
                return firstDate < secondDate
            }
    }

    nonisolated private static func pendingRecordingsDirectory(createIfNeeded: Bool) throws -> URL {
        var directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Pending Recordings", isDirectory: true)
        if createIfNeeded {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? directory.setResourceValues(values)
        }
        return directory
    }

    private func startElapsedTimer() {
        elapsedTimer?.invalidate()
        elapsedRecordingTime = 0
        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let recordingStartedAt = self.recordingStartedAt else { return }
                self.elapsedRecordingTime = Date().timeIntervalSince(recordingStartedAt)
            }
        }
    }

    private func stopElapsedTimer() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        recordingStartedAt = nil
    }

    private func updateActiveMicrophone(disconnectedUID: String? = nil) {
        let audioSession = AVAudioSession.sharedInstance()
        let active = audioSession.currentRoute.inputs.first
        let available = audioSession.availableInputs ?? []
        if let uid = disconnectedUID, !available.contains(where: { $0.uid == uid }) {
            missingMicrophoneUID = uid
        }
        if let uid = missingMicrophoneUID, available.contains(where: { $0.uid == uid }) {
            missingMicrophoneUID = nil
        }
        activeMicrophoneName = active?.portName
        if active == nil {
            microphoneWarning = "No active microphone."
        } else if missingMicrophoneUID != nil {
            microphoneWarning = "External microphone disconnected."
        } else if case .port(let uid) = MicrophoneSelection.load(),
                  !available.contains(where: { $0.uid == uid }) {
            microphoneWarning = "Selected microphone is unavailable."
        } else {
            microphoneWarning = nil
        }
    }

    private func installSessionObservers() {
        notificationTokens.append(
            NotificationCenter.default.addObserver(
                forName: AVAudioSession.routeChangeNotification,
                object: nil,
                queue: nil
            ) { [weak self] notification in
                let reason = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt)
                    .flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
                let deviceChanged = reason == .newDeviceAvailable || reason == .oldDeviceUnavailable
                let previousRoute = notification.userInfo?[AVAudioSessionRouteChangePreviousRouteKey]
                    as? AVAudioSessionRouteDescription
                let disconnectedUID = reason == .oldDeviceUnavailable
                    ? previousRoute?.inputs.first(where: { $0.portType != .builtInMic })?.uid
                    : nil
                Task { @MainActor [weak self] in
                    guard let self, self.session.isRunning, self.isAudioAvailable else { return }
                    // Leave an in-flight take on the system route if the
                    // receiver drops. Show the actual replacement input.
                    if deviceChanged, !self.usesTripodRecording || self.recordingState == .idle {
                        MicrophoneSelection.apply(MicrophoneSelection.load())
                        if self.usesTripodRecording { MicrophoneSelection.prefer48KHz() }
                    }
                    self.updateActiveMicrophone(disconnectedUID: disconnectedUID)
                }
            }
        )
        notificationTokens.append(
            NotificationCenter.default.addObserver(
                forName: AVCaptureSession.wasInterruptedNotification,
                object: session,
                queue: nil
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isInterrupted = true
                    if self.recordingMode == .appleLog2 { self.stopRecording() }
                }
            }
        )
        notificationTokens.append(
            NotificationCenter.default.addObserver(
                forName: AVCaptureSession.interruptionEndedNotification,
                object: session,
                queue: nil
            ) { [weak self] _ in
                Task { @MainActor [weak self] in self?.isInterrupted = false }
            }
        )
        notificationTokens.append(
            NotificationCenter.default.addObserver(
                forName: AVCaptureSession.runtimeErrorNotification,
                object: session,
                queue: nil
            ) { [weak self] notification in
                let message = (notification.userInfo?[AVCaptureSessionErrorKey] as? Error)?.localizedDescription
                    ?? "The capture session stopped unexpectedly."
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.errorMessage = message
                    if self.recordingMode == .appleLog2 { self.stopRecording() }
                }
            }
        )
    }
}
