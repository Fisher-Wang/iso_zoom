import AppKit
import AVFoundation
import CoreAudio
import Foundation

enum TapLifecycleAction: Equatable {
    case keepIdle
    case createOrUpdateTap
    case holdDuringGracePeriod
    case teardownTap(reason: String)
}

/// Decides when to create, hold, or destroy the CoreAudio Process Tap so macOS never shows
/// the persistent "System Audio Recording" indicator while IsoZoom is idle / not in a meeting.
struct TapLifecyclePolicy {
    let idleTeardownDelay: TimeInterval
    private(set) var idleOutputStoppedAt: Date? = nil
    private(set) var suppressStuckOutputAfterMeetingEnd: Bool = false
    private var pendingImmediateEndTeardown: Bool = false

    init(idleTeardownDelay: TimeInterval = 3.0) {
        self.idleTeardownDelay = idleTeardownDelay
    }

    mutating func reset() {
        idleOutputStoppedAt = nil
        suppressStuckOutputAfterMeetingEnd = false
        pendingImmediateEndTeardown = false
    }

    mutating func didTeardownTap() {
        idleOutputStoppedAt = nil
        pendingImmediateEndTeardown = false
    }

    mutating func markMeetingEnded() {
        suppressStuckOutputAfterMeetingEnd = true
        pendingImmediateEndTeardown = true
        idleOutputStoppedAt = nil
    }

    mutating func clearMeetingEndSuppression() {
        suppressStuckOutputAfterMeetingEnd = false
        pendingImmediateEndTeardown = false
    }

    mutating func evaluate(
        hasProcessObjects: Bool,
        anyRunningOutput: Bool,
        isRecordingOrStarting: Bool,
        isSpeaking: Bool,
        tapCurrentlyActive: Bool,
        now: Date
    ) -> TapLifecycleAction {
        guard hasProcessObjects else {
            reset()
            return tapCurrentlyActive ? .teardownTap(reason: "target audio processes empty") : .keepIdle
        }

        let immediateEnd = pendingImmediateEndTeardown
        pendingImmediateEndTeardown = false

        if !anyRunningOutput || isRecordingOrStarting || isSpeaking {
            suppressStuckOutputAfterMeetingEnd = false
        }

        let effectiveRunningOutput = anyRunningOutput && !suppressStuckOutputAfterMeetingEnd
        let activelyNeeded = isRecordingOrStarting || isSpeaking || effectiveRunningOutput

        if activelyNeeded {
            idleOutputStoppedAt = nil
            return .createOrUpdateTap
        }

        guard tapCurrentlyActive else {
            idleOutputStoppedAt = nil
            return .keepIdle
        }

        if immediateEnd || suppressStuckOutputAfterMeetingEnd {
            idleOutputStoppedAt = nil
            return .teardownTap(reason: "meeting ended")
        }

        if let stoppedAt = idleOutputStoppedAt {
            if now.timeIntervalSince(stoppedAt) >= idleTeardownDelay {
                idleOutputStoppedAt = nil
                return .teardownTap(reason: "target audio output idle")
            }
            return .holdDuringGracePeriod
        } else {
            idleOutputStoppedAt = now
            if idleTeardownDelay <= 0 {
                idleOutputStoppedAt = nil
                return .teardownTap(reason: "target audio output idle")
            }
            return .holdDuringGracePeriod
        }
    }
}

enum TargetMode: String {
    case isolatedChrome = "isolated_chrome"
    case nativeZoom = "native_zoom"

    var displayName: String {
        switch self {
        case .isolatedChrome: return "隔离 Chrome（支持双开 Zoom）"
        case .nativeZoom: return "原生 Zoom 客户端（备用）"
        }
    }
}

struct AudioEngineStatus: Equatable {
    var targetMode: TargetMode = .isolatedChrome
    var targetRunning: Bool = false
    var targetPID: pid_t? = nil
    var matchedAudioProcessCount: Int = 0
    var targetProducingAudio: Bool = false
    var tapActive: Bool = false
    var isListeningIn: Bool = false // false = 静音挂机, true = 临时偷听
    var isSpeaking: Bool = false    // true = 临时发言中（真实麦 -> BlackHole 2ch）
    var activeSpeakMicName: String? = nil
    var micLevel: Float = 0
    var blackHoleAvailable: Bool = false
    var blackHoleInstalledOnDisk: Bool = false
    var chromeUsingFakeDevices: Bool = false
    var chromeActiveInputDeviceName: String? = nil
    var mixOwnVoiceIntoRecording: Bool = true
    var syncZoomMuteOnSpeak: Bool = true
    var preferredMicUID: String = "auto"
    var isRecording: Bool = false
    var recordingDuration: TimeInterval = 0
    var recordedBytes: Int64 = 0
    var silentDurationWhileRecording: TimeInterval = 0
    var autoStopOnMeetingEnd: Bool = true
    var autoCloseChromeOnMeetingEnd: Bool = false
    var autoStopSilenceTimeout: TimeInterval = 0
    var meetingState: MeetingLifecycleState = .idle
    var currentRecordingURL: URL? = nil
    var lastRecordingURL: URL? = nil
    var currentLevel: Float = 0 // 0.0 ... 1.0
    var possiblePermissionIssue: Bool = false
    var statusNotice: String? = nil
    var lastError: String? = nil
}

/// Captures and selectively mutes/unmutes audio from ONLY the target process tree
/// (either the isolated Chrome instance or native Zoom) using macOS CoreAudio Process Taps.
///
/// Key properties:
/// - Switching between Muted (AFK) and Listen-In (临时偷听) updates `CATapDescription.muteBehavior`
///   live without stopping or splitting the `.m4a` recording.
/// - Recording file writing happens asynchronously on a dedicated serial queue.
final class AudioTapEngine {
    let chromeManager: ChromeManager
    let recordings: RecordingLibrary
    let meetingMonitor: ZoomMeetingMonitor
    let transcriptionEngine: TranscriptionEngine
    let micBridge = MicBridgeEngine()

    var autoMuteOnStart: Bool = true
    var autoRecordOnAudio: Bool {
        didSet {
            UserDefaults.standard.set(autoRecordOnAudio, forKey: Self.prefAutoRecordKey)
        }
    }
    /// Smart mode: detect actual Zoom Web meeting end via isolated Chrome CDP (immune to 20-min silent breaks!).
    var autoStopOnMeetingEnd: Bool {
        didSet {
            UserDefaults.standard.set(autoStopOnMeetingEnd, forKey: Self.prefAutoStopMeetingEndKey)
            controlQueue.async { [weak self] in self?.emitStatus() }
        }
    }
    /// Optionally close isolated Chrome after smart meeting-end detection stops recording.
    var autoCloseChromeOnMeetingEnd: Bool {
        didSet {
            UserDefaults.standard.set(autoCloseChromeOnMeetingEnd, forKey: Self.prefAutoCloseChromeKey)
            controlQueue.async { [weak self] in self?.emitStatus() }
        }
    }
    /// Optional fallback: seconds of continuous silence before auto-stopping (0 = disabled, default 0).
    var autoStopSilenceTimeout: TimeInterval {
        didSet {
            UserDefaults.standard.set(autoStopSilenceTimeout, forKey: Self.prefAutoStopTimeoutKey)
            controlQueue.async { [weak self] in self?.emitStatus() }
        }
    }
    /// Mix the user's own spoken voice into the `.m4a` recording during Speak mode.
    var mixOwnVoiceIntoRecording: Bool {
        didSet {
            UserDefaults.standard.set(mixOwnVoiceIntoRecording, forKey: Self.prefMixOwnVoiceKey)
            controlQueue.async { [weak self] in self?.emitStatus() }
        }
    }
    /// Automatically click Zoom Web's Unmute/Mute button via CDP when entering/leaving Speak mode.
    var syncZoomMuteOnSpeak: Bool {
        didSet {
            UserDefaults.standard.set(syncZoomMuteOnSpeak, forKey: Self.prefSyncZoomMuteKey)
            controlQueue.async { [weak self] in self?.emitStatus() }
        }
    }
    /// Preferred real microphone UID for Speak mode ("auto" = prefer built-in Mac mic to protect AirPods A2DP).
    var preferredMicUID: String {
        didSet {
            UserDefaults.standard.set(preferredMicUID, forKey: Self.prefMicUIDKey)
            controlQueue.async { [weak self] in self?.emitStatus() }
        }
    }
    var onStatusChanged: ((AudioEngineStatus) -> Void)?

    private static let prefAutoRecordKey = "IsoZoom.autoRecordOnAudio"
    private static let prefAutoStopMeetingEndKey = "IsoZoom.autoStopOnMeetingEnd"
    private static let prefAutoCloseChromeKey = "IsoZoom.autoCloseChromeOnMeetingEnd"
    private static let prefAutoStopTimeoutKey = "IsoZoom.autoStopSilenceTimeout"
    private static let prefMixOwnVoiceKey = "IsoZoom.mixOwnVoiceIntoRecording"
    private static let prefSyncZoomMuteKey = "IsoZoom.syncZoomMuteOnSpeak"
    private static let prefMicUIDKey = "IsoZoom.preferredMicUID"
    /// Linear peak amplitude threshold (~ -60 dB) distinguishing real meeting audio from digital silence/noise floor.
    private static let audioActivityThreshold: Float = 0.001

    private let controlQueue = DispatchQueue(label: "com.isozoom.audio.control", qos: .userInitiated)
    private let ioQueue = DispatchQueue(label: "com.isozoom.audio.io", qos: .userInteractive)
    private let writerQueue = DispatchQueue(label: "com.isozoom.audio.writer", qos: .utility)

    // CoreAudio state (accessed on controlQueue)
    private var targetMode: TargetMode = .isolatedChrome
    private var isListeningIn: Bool = false
    private var wasListeningBeforeSpeak: Bool = false
    private var lastChromeActiveInputDeviceName: String? = nil
    private var lastBlackHoleAvailable: Bool = false
    private var lastChromeUsingFakeDevices: Bool = false
    private var tapID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var tapDescription: CATapDescription?
    private var aggregateDeviceID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var tappedProcessObjectIDs: [AudioObjectID] = []
    private var monitoredProcessObjectIDs: Set<AudioObjectID> = []
    private var processListListenerBlock: AudioObjectPropertyListenerBlock?
    private var processActivityListenerBlock: AudioObjectPropertyListenerBlock?
    private var devicesListListenerBlock: AudioObjectPropertyListenerBlock?
    private var appTerminationObserver: NSObjectProtocol?
    private var reconcileTimer: DispatchSourceTimer?
    private var tapPolicy = TapLifecyclePolicy()
    private var lastEmittedStatus: AudioEngineStatus?

    // Recording state (accessed on writerQueue, mirrored via lock)
    private let stateLock = NSLock()
    private var _isRecording: Bool = false
    private var _isStartingRecording: Bool = false
    private var _recordingStartDate: Date?
    private var _currentRecordingURL: URL?
    private var _lastRecordingURL: URL?
    private var _currentLevel: Float = 0
    private var _lastNonZeroAudioTime: Date = .distantPast
    private var _lastActivityWhileRecording: Date = .distantPast
    private var _lastIOCallbackTime: Date = .distantPast
    private var _tapCreatedAt: Date = .distantPast
    private var _consecutiveWatchdogRebuilds: Int = 0
    private var _lastWatchdogRebuildAt: Date = .distantPast
    private var _recordedBytes: Int64 = 0
    private var _targetActiveSince: Date?
    private var _possiblePermissionIssue: Bool = false
    private var _userManuallyStoppedRecording: Bool = false
    private var _meetingState: MeetingLifecycleState = .idle
    private var _statusNotice: String?
    private var _lastError: String?

    private let logFileURL: URL
    private let logQueue = DispatchQueue(label: "com.isozoom.logger", qos: .background)

    private var audioFile: AVAudioFile?
    private var liveDownsampler = LiveMonoDownsampler()
    private var audioConverter: AVAudioConverter?
    private var converterInputFormat: AVAudioFormat?
    private var tapAVFormat: AVAudioFormat?
    private var tapASBD = AudioStreamBasicDescription()
    /// Buffered 48kHz stereo voice samples from MicBridgeEngine to mix into the `.m4a` recording.
    private let micMixRing = StereoFloatRingBuffer(capacityFrames: 16_384)
    private var micMixScratch: [Float] = []

    private var lastTargetRunning = false
    private var lastTargetPID: pid_t?
    private var lastMatchedCount = 0
    private var lastTargetProducingAudio = false

    init(chromeManager: ChromeManager) {
        self.chromeManager = chromeManager
        self.recordings = RecordingLibrary(baseDirectory: chromeManager.baseDirectory)
        self.meetingMonitor = ZoomMeetingMonitor(chromeManager: chromeManager)
        self.transcriptionEngine = TranscriptionEngine(baseDirectory: chromeManager.baseDirectory)
        self.logFileURL = chromeManager.profileDirectory.appendingPathComponent("isozoom.log")
        let defaults = UserDefaults.standard
        self.autoRecordOnAudio = defaults.object(forKey: Self.prefAutoRecordKey) as? Bool ?? true
        self.autoStopOnMeetingEnd = defaults.object(forKey: Self.prefAutoStopMeetingEndKey) as? Bool ?? true
        self.autoCloseChromeOnMeetingEnd = defaults.object(forKey: Self.prefAutoCloseChromeKey) as? Bool ?? false
        self.autoStopSilenceTimeout = defaults.object(forKey: Self.prefAutoStopTimeoutKey) as? TimeInterval ?? 0
        self.mixOwnVoiceIntoRecording = defaults.object(forKey: Self.prefMixOwnVoiceKey) as? Bool ?? true
        self.syncZoomMuteOnSpeak = defaults.object(forKey: Self.prefSyncZoomMuteKey) as? Bool ?? true
        self.preferredMicUID = defaults.string(forKey: Self.prefMicUIDKey) ?? "auto"
        try? recordings.prepareDirectory()

        micBridge.onVoiceSamples48kStereo = { [weak self] ptr, frameCount in
            guard let self, self.mixOwnVoiceIntoRecording else { return }
            self.stateLock.lock()
            let recording = self._isRecording
            self.stateLock.unlock()
            if recording {
                self.micMixRing.writeInterleaved(frames: ptr, frameCount: frameCount)
            }
        }
        micBridge.onStateChanged = { [weak self] in
            self?.controlQueue.async {
                self?.reconcileTargetProcesses()
            }
        }

        meetingMonitor.onStateChanged = { [weak self] newState in
            guard let self else { return }
            self.stateLock.lock()
            self._meetingState = newState
            let rec = self._isRecording || self._isStartingRecording
            self.stateLock.unlock()
            self.log("Meeting state -> \(newState.displayText)")
            self.controlQueue.async { [weak self] in
                guard let self else { return }
                switch newState {
                case .waitingOrLobby, .inMeeting:
                    self.tapPolicy.clearMeetingEndSuppression()
                case .ended:
                    if !rec && !self.micBridge.isRunning {
                        self.tapPolicy.markMeetingEnded()
                    }
                default:
                    break
                }
                self.reconcileTargetProcesses()
            }
        }

        meetingMonitor.onMeetingEnded = { [weak self] reason in
            guard let self else { return }
            self.log("Smart detector: meeting ended (\(reason))")
            guard self.autoStopOnMeetingEnd, self.targetMode == .isolatedChrome else { return }

            self.stateLock.lock()
            let wasRecording = self._isRecording
            self.stateLock.unlock()

            if self.micBridge.isRunning {
                self.stopSpeaking()
            }

            if wasRecording {
                self.stopRecording(
                    manual: false,
                    endedMeeting: true,
                    reasonNotice: "会议已结束（\(reason)），已自动停止并保存录音"
                )
            } else {
                self.stateLock.lock()
                self._statusNotice = "检测到会议已结束（\(reason)）"
                self.stateLock.unlock()
                self.controlQueue.async { [weak self] in
                    guard let self else { return }
                    self.tapPolicy.markMeetingEnded()
                    self.reconcileTargetProcesses()
                }
            }

            if self.autoCloseChromeOnMeetingEnd {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                    self?.chromeManager.terminateIsolatedChrome()
                }
            }
        }

        transcriptionEngine.onLog = { [weak self] msg in
            self?.log(msg)
        }

        log("AudioTapEngine initialized (recordings=\(recordings.directory.path), smartEnd=\(autoStopOnMeetingEnd), silenceFallback=\(Int(autoStopSilenceTimeout))s)")
    }

    private func log(_ msg: String) {
        let df = ISO8601DateFormatter()
        df.formatOptions = [.withFullTime, .withFractionalSeconds]
        let line = "[\(df.string(from: Date()))] \(msg)\n"
        logQueue.async { [logFileURL] in
            if let data = line.data(using: .utf8) {
                if FileManager.default.fileExists(atPath: logFileURL.path) {
                    if let attrs = try? FileManager.default.attributesOfItem(atPath: logFileURL.path),
                       let size = attrs[.size] as? Int64, size > 512_000 {
                        try? data.write(to: logFileURL)
                        return
                    }
                    if let fh = try? FileHandle(forWritingTo: logFileURL) {
                        fh.seekToEndOfFile()
                        fh.write(data)
                        try? fh.close()
                    }
                } else {
                    try? data.write(to: logFileURL)
                }
            }
        }
    }

    deinit {
        shutdown()
    }

    func startMonitoringProcesses() {
        meetingMonitor.start()
        if appTerminationObserver == nil {
            appTerminationObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didTerminateApplicationNotification,
                object: nil,
                queue: nil
            ) { [weak self] note in
                guard let self else { return }
                let endedPID = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
                self.controlQueue.async {
                    guard self.lastTargetRunning else { return }
                    if endedPID == nil || endedPID == self.lastTargetPID || self.targetMode == .nativeZoom {
                        self.reconcileTargetProcesses()
                    }
                }
            }
        }
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.lastBlackHoleAvailable = AudioDeviceDiscovery.isBlackHoleAvailable
            self.installProcessListListener()
            self.installDevicesListListener()
            self.reconcileTargetProcesses()
        }
    }

    func shutdown() {
        if let obs = appTerminationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            appTerminationObserver = nil
        }
        meetingMonitor.stop()
        micBridge.stop()
        micMixRing.reset()
        let sem = DispatchSemaphore(value: 0)
        controlQueue.async { [weak self] in
            guard let self else { sem.signal(); return }
            self.stopReconcileTimerLocked()
            self.removeAllProcessActivityListenersLocked()
            self.removeProcessListListener()
            self.removeDevicesListListener()
            self.tapPolicy.reset()
            self.teardownTapAndAggregate()
            sem.signal()
        }
        sem.wait()

        // Synchronously finalize any open recording file so the MP4 moov atom is intact
        writerQueue.sync {
            self.stateLock.lock()
            let activeURL = self._currentRecordingURL
            self.stateLock.unlock()
            self.audioFile = nil
            self.audioConverter = nil
            self.converterInputFormat = nil
            if let activeURL {
                self.transcriptionEngine.finishLiveSession(recordingURL: activeURL)
            }
        }
        transcriptionEngine.shutdown()
    }

    func setTargetMode(_ mode: TargetMode) {
        controlQueue.async { [weak self] in
            guard let self else { return }
            guard self.targetMode != mode else { return }
            self.targetMode = mode
            self.stateLock.lock()
            self._userManuallyStoppedRecording = false
            self._targetActiveSince = nil
            self._possiblePermissionIssue = false
            self._lastError = nil
            self.stateLock.unlock()

            self.removeAllProcessActivityListenersLocked()
            self.tapPolicy.reset()
            self.teardownTapAndAggregate()
            self.reconcileTargetProcesses()
        }
    }

    func resetManualStopFlag() {
        stateLock.lock()
        _userManuallyStoppedRecording = false
        stateLock.unlock()
        controlQueue.async { [weak self] in
            self?.tapPolicy.clearMeetingEndSuppression()
        }
    }

    func setListeningIn(_ listen: Bool) {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.isListeningIn = listen
            self.applyTapMuteBehaviorLocked()
            self.emitStatus()
        }
    }

    func toggleListeningIn() {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.isListeningIn.toggle()
            self.applyTapMuteBehaviorLocked()
            self.emitStatus()
        }
    }

    /// Enters Speak mode:
    /// 1) Enables Listen-In so you hear the meeting
    /// 2) Opens real mic -> BlackHole 2ch bridge (zero AirPods HFP when using built-in mic!)
    /// 3) Optionally unmutes Zoom Web's mute button via CDP
    func startSpeaking(completion: ((Result<String, Error>) -> Void)? = nil) {
        controlQueue.async { [weak self] in
            guard let self else { return }
            if self.micBridge.isRunning {
                DispatchQueue.main.async { completion?(.success(self.micBridge.activeMicName ?? "")) }
                return
            }
            self.wasListeningBeforeSpeak = self.isListeningIn
            if !self.isListeningIn {
                self.isListeningIn = true
                self.applyTapMuteBehaviorLocked()
            }
            self.micMixRing.reset()
            let micUID = self.preferredMicUID
            self.micBridge.start(preferredMicUID: micUID) { [weak self] result in
                guard let self else { return }
                switch result {
                case .success(let micName):
                    self.log("Speak mode ON: bridging '\(micName)' -> BlackHole 2ch")
                    self.setError(nil)
                    if self.syncZoomMuteOnSpeak && self.targetMode == .isolatedChrome {
                        self.meetingMonitor.setZoomMuted(false)
                    }
                    self.controlQueue.async {
                        self.tapPolicy.clearMeetingEndSuppression()
                        self.reconcileTargetProcesses()
                    }
                    completion?(.success(micName))
                case .failure(let err):
                    self.log("Speak mode FAILED: \(err.localizedDescription)")
                    self.setError(err.localizedDescription)
                    self.controlQueue.async {
                        self.isListeningIn = self.wasListeningBeforeSpeak
                        self.applyTapMuteBehaviorLocked()
                        self.emitStatus()
                    }
                    completion?(.failure(err))
                }
            }
        }
    }

    /// Exits Speak mode immediately:
    /// 1) Stops real mic bridge (physically frees Mac mic & restores pure silence on BlackHole 2ch)
    /// 2) Optionally re-mutes Zoom Web via CDP
    /// 3) Restores previous Listen-In / Muted AFK state
    func stopSpeaking() {
        micBridge.stop()
        micMixRing.reset()
        log("Speak mode OFF: released real microphone")
        if syncZoomMuteOnSpeak && targetMode == .isolatedChrome {
            meetingMonitor.setZoomMuted(true)
        }
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.isListeningIn = self.wasListeningBeforeSpeak
            self.applyTapMuteBehaviorLocked()
            self.reconcileTargetProcesses()
        }
    }

    func toggleSpeaking(completion: ((Result<Bool, Error>) -> Void)? = nil) {
        if micBridge.isRunning {
            stopSpeaking()
            completion?(.success(false))
        } else {
            startSpeaking { result in
                switch result {
                case .success: completion?(.success(true))
                case .failure(let err): completion?(.failure(err))
                }
            }
        }
    }

    func startRecording(label: String? = nil) {
        stateLock.lock()
        if _isRecording || _isStartingRecording {
            stateLock.unlock()
            return
        }
        _isStartingRecording = true
        stateLock.unlock()

        writerQueue.async { [weak self] in
            guard let self else { return }

            let url = self.makeRecordingURL(label: label)
            do {
                try self.recordings.prepareDirectory()
                let settings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 48_000.0,
                    AVNumberOfChannelsKey: 2,
                    AVEncoderBitRateKey: 64_000
                ]
                let file = try AVAudioFile(
                    forWriting: url,
                    settings: settings,
                    commonFormat: .pcmFormatFloat32,
                    interleaved: false
                )
                self.audioFile = file
                self.liveDownsampler = LiveMonoDownsampler()
                self.audioConverter = nil
                self.converterInputFormat = nil

                let startedAt = Date()
                self.stateLock.lock()
                self._isStartingRecording = false
                self._isRecording = true
                self._recordingStartDate = startedAt
                self._lastActivityWhileRecording = startedAt
                self._currentRecordingURL = url
                self._recordedBytes = 0
                self._userManuallyStoppedRecording = false
                self._statusNotice = nil
                self._lastError = nil
                let currentlyEnded = {
                    if case .ended = self._meetingState { return true }
                    return false
                }()
                self.stateLock.unlock()
                // Only re-arm meeting-ended notification if we are NOT currently looking at an ended dialog
                // (prevents rapid stop/start loops if stray audio plays after a meeting ends).
                if !currentlyEnded {
                    self.meetingMonitor.clearEndedNotificationFlag()
                }
                self.log("Recording started: \(url.lastPathComponent)")
                self.transcriptionEngine.beginLiveSession(recordingURL: url)
            } catch {
                self.stateLock.lock()
                self._isStartingRecording = false
                self._lastError = "创建录音文件失败：\(error.localizedDescription)"
                self.stateLock.unlock()
                self.log("Recording start FAILED: \(error.localizedDescription)")
            }

            self.controlQueue.async {
                self.tapPolicy.clearMeetingEndSuppression()
                self.reconcileTargetProcesses()
            }
        }
    }

    func stopRecording(manual: Bool = true, endedMeeting: Bool = false, reasonNotice: String? = nil) {
        writerQueue.async { [weak self] in
            guard let self else { return }
            self.audioFile = nil
            self.audioConverter = nil
            self.converterInputFormat = nil

            self.stateLock.lock()
            let finishedURL = self._currentRecordingURL
            self._isRecording = false
            self._recordingStartDate = nil
            self._currentRecordingURL = nil
            self._recordedBytes = 0
            if let finishedURL {
                self._lastRecordingURL = finishedURL
            }
            if manual {
                self._userManuallyStoppedRecording = true
            }
            if let reasonNotice {
                self._statusNotice = reasonNotice
            }
            self.stateLock.unlock()
            self.log("Recording stopped (manual=\(manual), file=\(finishedURL?.lastPathComponent ?? "none"), notice=\(reasonNotice ?? ""))")
            if let finishedURL {
                self.transcriptionEngine.finishLiveSession(recordingURL: finishedURL)
            }

            self.controlQueue.async {
                if endedMeeting {
                    self.tapPolicy.markMeetingEnded()
                }
                self.reconcileTargetProcesses()
            }
        }
    }

    func toggleRecording() {
        stateLock.lock()
        let recording = _isRecording
        stateLock.unlock()
        if recording {
            stopRecording(manual: true)
        } else {
            startRecording()
        }
    }

    func forceReconcile() {
        controlQueue.async { [weak self] in
            self?.reconcileTargetProcesses()
        }
    }

    /// Called when isolated Chrome is launched or navigated so CDP fast-burst & reconcile wake immediately.
    func notifyChromeActivity() {
        meetingMonitor.wakeForChromeActivity(fastBurstSeconds: 18)
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.tapPolicy.clearMeetingEndSuppression()
            self.reconcileTargetProcesses()
        }
    }

    /// Manually refreshes cached CoreAudio device availability (e.g. after installing BlackHole 2ch).
    func refreshAudioDeviceCache() {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.lastBlackHoleAvailable = AudioDeviceDiscovery.isBlackHoleAvailable
            self.reconcileTargetProcesses()
        }
    }

    func snapshotStatus() -> AudioEngineStatus {
        stateLock.lock()
        let isRec = _isRecording
        let duration = _recordingStartDate.map { Date().timeIntervalSince($0) } ?? 0
        let silentDur = isRec ? max(0, Date().timeIntervalSince(_lastActivityWhileRecording)) : 0
        let recBytes = _recordedBytes
        let curURL = _currentRecordingURL
        let lastURL = _lastRecordingURL
        let level = _currentLevel
        let permIssue = _possiblePermissionIssue
        let mState = _meetingState
        let notice = _statusNotice
        let err = _lastError
        stateLock.unlock()

        return AudioEngineStatus(
            targetMode: targetMode,
            targetRunning: lastTargetRunning,
            targetPID: lastTargetPID,
            matchedAudioProcessCount: lastMatchedCount,
            targetProducingAudio: lastTargetProducingAudio,
            tapActive: tapID != AudioObjectID(kAudioObjectUnknown) && aggregateDeviceID != AudioObjectID(kAudioObjectUnknown),
            isListeningIn: isListeningIn,
            isSpeaking: micBridge.isRunning,
            activeSpeakMicName: micBridge.activeMicName,
            micLevel: micBridge.micLevel,
            blackHoleAvailable: lastBlackHoleAvailable,
            blackHoleInstalledOnDisk: AudioDeviceDiscovery.isBlackHoleInstalledOnDisk,
            chromeUsingFakeDevices: lastChromeUsingFakeDevices,
            chromeActiveInputDeviceName: lastChromeActiveInputDeviceName,
            mixOwnVoiceIntoRecording: mixOwnVoiceIntoRecording,
            syncZoomMuteOnSpeak: syncZoomMuteOnSpeak,
            preferredMicUID: preferredMicUID,
            isRecording: isRec,
            recordingDuration: duration,
            recordedBytes: recBytes,
            silentDurationWhileRecording: silentDur,
            autoStopOnMeetingEnd: autoStopOnMeetingEnd,
            autoCloseChromeOnMeetingEnd: autoCloseChromeOnMeetingEnd,
            autoStopSilenceTimeout: autoStopSilenceTimeout,
            meetingState: mState,
            currentRecordingURL: curURL,
            lastRecordingURL: lastURL,
            currentLevel: level,
            possiblePermissionIssue: permIssue,
            statusNotice: notice,
            lastError: err
        )
    }

    // MARK: - Process Discovery & Monitoring (controlQueue)

    private func installProcessListListener() {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.controlQueue.async {
                self?.reconcileTargetProcesses()
            }
        }
        processListListenerBlock = block
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, controlQueue, block)
    }

    private func removeProcessListListener() {
        guard let block = processListListenerBlock else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, controlQueue, block)
        processListListenerBlock = nil
    }

    private func installDevicesListListener() {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.controlQueue.async {
                guard let self else { return }
                self.lastBlackHoleAvailable = AudioDeviceDiscovery.isBlackHoleAvailable
                self.emitStatus()
            }
        }
        devicesListListenerBlock = block
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, controlQueue, block)
    }

    private func removeDevicesListListener() {
        guard let block = devicesListListenerBlock else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, controlQueue, block)
        devicesListListenerBlock = nil
    }

    private func syncProcessActivityListenersLocked(for objectIDs: [AudioObjectID]) -> Bool {
        let newSet = Set(objectIDs)
        if newSet == monitoredProcessObjectIDs && processActivityListenerBlock != nil {
            return false
        }

        if processActivityListenerBlock == nil {
            processActivityListenerBlock = { [weak self] _, _ in
                self?.controlQueue.async {
                    self?.reconcileTargetProcesses()
                }
            }
        }
        guard let block = processActivityListenerBlock else { return false }

        var outAddr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningOutput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var inAddr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningInput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let removed = monitoredProcessObjectIDs.subtracting(newSet)
        for id in removed {
            AudioObjectRemovePropertyListenerBlock(id, &outAddr, controlQueue, block)
            AudioObjectRemovePropertyListenerBlock(id, &inAddr, controlQueue, block)
        }

        let added = newSet.subtracting(monitoredProcessObjectIDs)
        for id in added {
            AudioObjectAddPropertyListenerBlock(id, &outAddr, controlQueue, block)
            AudioObjectAddPropertyListenerBlock(id, &inAddr, controlQueue, block)
        }

        monitoredProcessObjectIDs = newSet
        return !added.isEmpty
    }

    private func removeAllProcessActivityListenersLocked() {
        guard let block = processActivityListenerBlock else {
            monitoredProcessObjectIDs.removeAll()
            return
        }
        var outAddr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningOutput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var inAddr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningInput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        for id in monitoredProcessObjectIDs {
            AudioObjectRemovePropertyListenerBlock(id, &outAddr, controlQueue, block)
            AudioObjectRemovePropertyListenerBlock(id, &inAddr, controlQueue, block)
        }
        monitoredProcessObjectIDs.removeAll()
        processActivityListenerBlock = nil
    }

    private func updateReconcileTimerLocked(active: Bool) {
        if active {
            guard reconcileTimer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: controlQueue)
            timer.schedule(deadline: .now() + 2.0, repeating: 2.0, leeway: .milliseconds(500))
            timer.setEventHandler { [weak self] in
                self?.reconcileTargetProcesses()
            }
            timer.resume()
            reconcileTimer = timer
        } else {
            stopReconcileTimerLocked()
        }
    }

    private func stopReconcileTimerLocked() {
        reconcileTimer?.cancel()
        reconcileTimer = nil
    }

    private func reconcileTargetProcesses() {
        let wasTargetRunning = lastTargetRunning
        let wasProducingAudio = lastTargetProducingAudio
        var discovery = discoverTargetAudioProcesses()

        // Attach event-driven CoreAudio output/input state listeners to every target AudioProcess
        // object, and re-read once after registration so no 0 -> 1 transition can slip through.
        if syncProcessActivityListenersLocked(for: discovery.objectIDs) {
            var refreshedOut = discovery.anyRunningOutput
            var refreshedIn = discovery.activeInputDeviceName
            for obj in discovery.objectIDs {
                if !refreshedOut && readProcessIsRunningOutput(obj) {
                    refreshedOut = true
                }
                if refreshedIn == nil, let inName = readProcessActiveInputDeviceName(obj) {
                    refreshedIn = inName
                }
            }
            discovery = TargetDiscovery(
                targetRunning: discovery.targetRunning,
                rootPID: discovery.rootPID,
                objectIDs: discovery.objectIDs,
                anyRunningOutput: refreshedOut,
                activeInputDeviceName: refreshedIn
            )
        }

        lastTargetRunning = discovery.targetRunning
        lastTargetPID = discovery.rootPID
        lastMatchedCount = discovery.objectIDs.count
        lastTargetProducingAudio = discovery.anyRunningOutput
        lastChromeActiveInputDeviceName = discovery.activeInputDeviceName
        lastChromeUsingFakeDevices = (targetMode == .isolatedChrome) ? chromeManager.isRunningChromeUsingFakeDevices() : false

        // Wake CDP monitor immediately when isolated Chrome newly appears or begins audio output
        if targetMode == .isolatedChrome &&
            ((!wasTargetRunning && discovery.targetRunning) || (!wasProducingAudio && discovery.anyRunningOutput)) {
            meetingMonitor.wakeForChromeActivity(fastBurstSeconds: 18)
        }

        // If isolated Chrome already opened a non-BlackHole mic before the WebRTC hook attached,
        // automatically attempt a one-time switch to BlackHole 2ch in Zoom's audio menu.
        if targetMode == .isolatedChrome,
           lastBlackHoleAvailable,
           !lastChromeUsingFakeDevices,
           let activeIn = discovery.activeInputDeviceName,
           !activeIn.lowercased().contains("blackhole") {
            meetingMonitor.trySwitchActiveZoomMicToBlackHoleIfNeeded()
        }

        // Refresh current recording file size, stalled-IOProc watchdog, and optional silence-fallback auto-stop
        var shouldWatchdogRebuild = false
        var shouldSilenceAutoStop = false
        var silentSecondsElapsed: TimeInterval = 0
        let now = Date()
        stateLock.lock()
        if let recURL = _currentRecordingURL,
           let attrs = try? FileManager.default.attributesOfItem(atPath: recURL.path),
           let sz = attrs[.size] as? Int64 {
            _recordedBytes = sz
        }
        if _isRecording && autoStopSilenceTimeout > 0 {
            silentSecondsElapsed = now.timeIntervalSince(_lastActivityWhileRecording)
            if silentSecondsElapsed >= autoStopSilenceTimeout {
                shouldSilenceAutoStop = true
            }
        }
        if discovery.anyRunningOutput && tapID != AudioObjectID(kAudioObjectUnknown) {
            if _targetActiveSince == nil {
                _targetActiveSince = now
            }
            let ioStalled = now.timeIntervalSince(_tapCreatedAt) > 3.0 &&
                            now.timeIntervalSince(_lastIOCallbackTime) > 3.0
            if ioStalled && now.timeIntervalSince(_lastWatchdogRebuildAt) > 5.0 {
                shouldWatchdogRebuild = true
                _lastWatchdogRebuildAt = now
                _consecutiveWatchdogRebuilds += 1
            }

            if !ioStalled,
               let since = _targetActiveSince,
               now.timeIntervalSince(since) > 4.0,
               now.timeIntervalSince(_lastNonZeroAudioTime) > 4.0 {
                _possiblePermissionIssue = true
            } else if now.timeIntervalSince(_lastNonZeroAudioTime) <= 4.0 {
                _possiblePermissionIssue = false
            }
        } else {
            _targetActiveSince = nil
            if !discovery.anyRunningOutput {
                _currentLevel *= 0.5
                if _currentLevel < 0.001 { _currentLevel = 0 }
            }
        }
        let currentlyRec = _isRecording
        let isRecordingOrStarting = _isRecording || _isStartingRecording
        let useClockFallback = _consecutiveWatchdogRebuilds >= 2
        stateLock.unlock()

        if shouldSilenceAutoStop {
            let mins = max(1, Int((autoStopSilenceTimeout / 60.0).rounded()))
            log("Silence fallback triggered after \(Int(silentSecondsElapsed))s; auto-stopping recording")
            stopRecording(manual: false, reasonNotice: "连续无声超过 \(mins) 分钟（兜底停录），已保存录音")
        }

        // Auto-finalize recording if the target WAS running and just exited
        if wasTargetRunning && !discovery.targetRunning && currentlyRec {
            stopRecording(manual: false)
        }

        let tapCurrentlyActive = tapID != AudioObjectID(kAudioObjectUnknown)
        let action = tapPolicy.evaluate(
            hasProcessObjects: !discovery.objectIDs.isEmpty,
            anyRunningOutput: discovery.anyRunningOutput,
            isRecordingOrStarting: isRecordingOrStarting,
            isSpeaking: micBridge.isRunning,
            tapCurrentlyActive: tapCurrentlyActive,
            now: now
        )

        switch action {
        case .keepIdle, .holdDuringGracePeriod:
            break
        case .teardownTap(let reason):
            log("Tearing down tap (\(reason); targetRunning=\(discovery.targetRunning), anyOut=\(discovery.anyRunningOutput))")
            teardownTapAndAggregate()
        case .createOrUpdateTap:
            if tapID == AudioObjectID(kAudioObjectUnknown) {
                log("Creating on-demand tap for rootPID=\(discovery.rootPID ?? 0) objects=\(discovery.objectIDs) anyOut=\(discovery.anyRunningOutput) rec=\(isRecordingOrStarting)")
                setupTapAndAggregate(processObjectIDs: discovery.objectIDs, preferClockSubDevice: useClockFallback)
            } else if Set(discovery.objectIDs) != Set(tappedProcessObjectIDs) {
                log("Target audio process set changed \(tappedProcessObjectIDs) -> \(discovery.objectIDs); rebuilding tap cleanly")
                setupTapAndAggregate(processObjectIDs: discovery.objectIDs, preferClockSubDevice: useClockFallback)
            } else if shouldWatchdogRebuild {
                log("Watchdog: target producing audio (objects=\(discovery.objectIDs)) but IOProc stalled >3s; rebuilding tap (clockFallback=\(useClockFallback))")
                setupTapAndAggregate(processObjectIDs: discovery.objectIDs, preferClockSubDevice: useClockFallback)
            }
        }

        let needPeriodicReconcile = (tapID != AudioObjectID(kAudioObjectUnknown)) || isRecordingOrStarting
        updateReconcileTimerLocked(active: needPeriodicReconcile)
        emitStatus()
    }

    private struct TargetDiscovery {
        let targetRunning: Bool
        let rootPID: pid_t?
        let objectIDs: [AudioObjectID]
        let anyRunningOutput: Bool
        let activeInputDeviceName: String?
    }

    private func discoverTargetAudioProcesses() -> TargetDiscovery {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize) == noErr,
              dataSize > 0 else {
            return TargetDiscovery(targetRunning: false, rootPID: nil, objectIDs: [], anyRunningOutput: false, activeInputDeviceName: nil)
        }

        let count = Int(dataSize) / MemoryLayout<AudioObjectID>.size
        var allIDs = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize, &allIDs) == noErr else {
            return TargetDiscovery(targetRunning: false, rootPID: nil, objectIDs: [], anyRunningOutput: false, activeInputDeviceName: nil)
        }

        switch targetMode {
        case .isolatedChrome:
            guard let rootPID = chromeManager.currentAliveRootPID() else {
                return TargetDiscovery(targetRunning: false, rootPID: nil, objectIDs: [], anyRunningOutput: false, activeInputDeviceName: nil)
            }
            var matched: [AudioObjectID] = []
            var anyOut = false
            var inputDevName: String? = nil
            for obj in allIDs {
                guard let pid = readProcessPID(obj) else { continue }
                if ChromeManager.isDescendant(pid: pid, of: rootPID) {
                    matched.append(obj)
                    if readProcessIsRunningOutput(obj) {
                        anyOut = true
                    }
                    if inputDevName == nil, let inName = readProcessActiveInputDeviceName(obj) {
                        inputDevName = inName
                    }
                }
            }
            return TargetDiscovery(targetRunning: true, rootPID: rootPID, objectIDs: matched, anyRunningOutput: anyOut, activeInputDeviceName: inputDevName)

        case .nativeZoom:
            var matched: [AudioObjectID] = []
            var anyOut = false
            var zoomRootPID: pid_t? = nil
            var inputDevName: String? = nil
            for obj in allIDs {
                let bundle = readProcessBundleID(obj)
                if bundle == "us.zoom.xos" || bundle == "us.zoom.caphost" || bundle.hasPrefix("us.zoom.") {
                    matched.append(obj)
                    if bundle == "us.zoom.xos", let pid = readProcessPID(obj) {
                        zoomRootPID = pid
                    }
                    if readProcessIsRunningOutput(obj) {
                        anyOut = true
                    }
                    if inputDevName == nil, let inName = readProcessActiveInputDeviceName(obj) {
                        inputDevName = inName
                    }
                }
            }
            let running = zoomRootPID != nil || !matched.isEmpty
            return TargetDiscovery(targetRunning: running, rootPID: zoomRootPID, objectIDs: matched, anyRunningOutput: anyOut, activeInputDeviceName: inputDevName)
        }
    }

    // MARK: - CoreAudio Tap & Aggregate Device (controlQueue)

    private func setupTapAndAggregate(processObjectIDs: [AudioObjectID], preferClockSubDevice: Bool = false) {
        teardownTapAndAggregate(preserveWatchdogCounter: true)

        let desc = CATapDescription(stereoMixdownOfProcesses: processObjectIDs)
        desc.uuid = UUID()
        desc.name = "IsoZoom Process Tap"
        desc.isPrivate = true
        desc.isExclusive = false
        desc.muteBehavior = isListeningIn ? .unmuted : .muted

        var newTapID = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(desc, &newTapID)
        guard tapStatus == noErr, newTapID != AudioObjectID(kAudioObjectUnknown) else {
            log("AudioHardwareCreateProcessTap FAILED: OSStatus \(tapStatus)")
            setError("创建系统音频拦截失败 (OSStatus \(tapStatus))")
            return
        }

        // Query tap stream format
        var format = AudioStreamBasicDescription()
        var formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var formatAddr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let fmtStatus = AudioObjectGetPropertyData(newTapID, &formatAddr, 0, nil, &formatSize, &format)
        guard fmtStatus == noErr else {
            AudioHardwareDestroyProcessTap(newTapID)
            log("kAudioTapPropertyFormat FAILED: OSStatus \(fmtStatus)")
            setError("读取音频流格式失败 (OSStatus \(fmtStatus))")
            return
        }

        guard let avFormat = AVAudioFormat(streamDescription: &format) else {
            AudioHardwareDestroyProcessTap(newTapID)
            setError("无法构建 AVAudioFormat")
            return
        }

        let tapUID = desc.uuid.uuidString
        guard let aggID = createAggregateDevice(tapUID: tapUID, preferClockSubDevice: preferClockSubDevice) else {
            AudioHardwareDestroyProcessTap(newTapID)
            return
        }

        var procID: AudioDeviceIOProcID?
        let ioStatus = AudioDeviceCreateIOProcIDWithBlock(&procID, aggID, ioQueue) { [weak self] _, inInputData, _, _, _ in
            self?.handleIOBuffer(inInputData, format: avFormat)
        }
        guard ioStatus == noErr, let createdProcID = procID else {
            AudioHardwareDestroyAggregateDevice(aggID)
            AudioHardwareDestroyProcessTap(newTapID)
            log("AudioDeviceCreateIOProcIDWithBlock FAILED: OSStatus \(ioStatus)")
            setError("创建音频采集回调失败 (OSStatus \(ioStatus))")
            return
        }

        let startStatus = AudioDeviceStart(aggID, createdProcID)
        guard startStatus == noErr else {
            AudioDeviceDestroyIOProcID(aggID, createdProcID)
            AudioHardwareDestroyAggregateDevice(aggID)
            AudioHardwareDestroyProcessTap(newTapID)
            log("AudioDeviceStart FAILED: OSStatus \(startStatus)")
            setError("启动音频采集失败 (OSStatus \(startStatus))")
            return
        }

        self.tapID = newTapID
        self.tapDescription = desc
        self.aggregateDeviceID = aggID
        self.ioProcID = createdProcID
        self.tappedProcessObjectIDs = processObjectIDs
        self.tapASBD = format
        self.tapAVFormat = avFormat

        stateLock.lock()
        self._tapCreatedAt = Date()
        stateLock.unlock()

        log("Tap active: tapID=\(newTapID) aggID=\(aggID) rate=\(format.mSampleRate) ch=\(format.mChannelsPerFrame) mute=\(desc.muteBehavior.rawValue) clockFallback=\(preferClockSubDevice)")
        setError(nil)
    }

    private func createAggregateDevice(tapUID: String, preferClockSubDevice: Bool = false) -> AudioObjectID? {
        func tryTapOnly() -> (AudioObjectID?, OSStatus) {
            let tapOnlyDesc: [String: Any] = [
                kAudioAggregateDeviceNameKey: "IsoZoom Tap Device",
                kAudioAggregateDeviceUIDKey: "com.isozoom.agg.\(UUID().uuidString)",
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceTapAutoStartKey: true,
                kAudioAggregateDeviceTapListKey: [
                    [
                        kAudioSubTapUIDKey: tapUID,
                        kAudioSubTapDriftCompensationKey: true
                    ]
                ]
            ]
            var aggID = AudioObjectID(kAudioObjectUnknown)
            let status = AudioHardwareCreateAggregateDevice(tapOnlyDesc as CFDictionary, &aggID)
            if status == noErr, aggID != AudioObjectID(kAudioObjectUnknown) {
                return (aggID, noErr)
            }
            return (nil, status)
        }

        func tryWithClockSubDevice() -> (AudioObjectID?, OSStatus) {
            guard let outUID = readDefaultOutputDeviceUID() else {
                return (nil, -1)
            }
            let withClockDesc: [String: Any] = [
                kAudioAggregateDeviceNameKey: "IsoZoom Tap Device",
                kAudioAggregateDeviceUIDKey: "com.isozoom.agg.\(UUID().uuidString)",
                kAudioAggregateDeviceMainSubDeviceKey: outUID,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceTapAutoStartKey: false,
                kAudioAggregateDeviceSubDeviceListKey: [
                    [kAudioSubDeviceUIDKey: outUID]
                ],
                kAudioAggregateDeviceTapListKey: [
                    [
                        kAudioSubTapUIDKey: tapUID,
                        kAudioSubTapDriftCompensationKey: true
                    ]
                ]
            ]
            var fallbackAggID = AudioObjectID(kAudioObjectUnknown)
            let fallbackStatus = AudioHardwareCreateAggregateDevice(withClockDesc as CFDictionary, &fallbackAggID)
            if fallbackStatus == noErr, fallbackAggID != AudioObjectID(kAudioObjectUnknown) {
                return (fallbackAggID, noErr)
            }
            return (nil, fallbackStatus)
        }

        if preferClockSubDevice {
            let (clockID, clockStatus) = tryWithClockSubDevice()
            if let clockID { return clockID }
            let (tapID, tapStatus) = tryTapOnly()
            if let tapID { return tapID }
            setError("创建虚拟聚合采集设备失败 (OSStatus \(clockStatus) / \(tapStatus))")
            return nil
        } else {
            let (tapID, tapStatus) = tryTapOnly()
            if let tapID { return tapID }
            let (clockID, clockStatus) = tryWithClockSubDevice()
            if let clockID { return clockID }
            setError("创建虚拟聚合采集设备失败 (OSStatus \(tapStatus) / \(clockStatus))")
            return nil
        }
    }

    private func applyTapMuteBehaviorLocked() {
        guard tapID != AudioObjectID(kAudioObjectUnknown), let desc = tapDescription else { return }
        desc.muteBehavior = isListeningIn ? .unmuted : .muted
        let status = pushTapDescriptionUpdate(desc)
        log("Mute toggled -> isListeningIn=\(isListeningIn), updateStatus=\(status)")
        if status != noErr {
            let ids = tappedProcessObjectIDs
            setupTapAndAggregate(processObjectIDs: ids)
        }
    }

    private func pushTapDescriptionUpdate(_ desc: CATapDescription) -> OSStatus {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyDescription,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rawPtr = Unmanaged.passUnretained(desc).toOpaque()
        return AudioObjectSetPropertyData(
            tapID,
            &addr,
            0,
            nil,
            UInt32(MemoryLayout<UnsafeMutableRawPointer>.size),
            &rawPtr
        )
    }

    private func teardownTapAndAggregate(preserveWatchdogCounter: Bool = false) {
        if aggregateDeviceID != AudioObjectID(kAudioObjectUnknown) {
            if let procID = ioProcID {
                AudioDeviceStop(aggregateDeviceID, procID)
                AudioDeviceDestroyIOProcID(aggregateDeviceID, procID)
                ioProcID = nil
            }
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        tapDescription = nil
        tappedProcessObjectIDs = []
        tapPolicy.didTeardownTap()
        stateLock.lock()
        _currentLevel = 0
        _targetActiveSince = nil
        _possiblePermissionIssue = false
        if !preserveWatchdogCounter {
            _consecutiveWatchdogRebuilds = 0
        }
        stateLock.unlock()
    }

    // MARK: - Audio IO & Encoding (ioQueue -> writerQueue)

    private func handleIOBuffer(_ inInputData: UnsafePointer<AudioBufferList>, format: AVAudioFormat) {
        let inputBuffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
        guard !inputBuffers.isEmpty, let firstBuf = inputBuffers.first, firstBuf.mDataByteSize > 0 else {
            return
        }

        let bytesPerFrame = format.streamDescription.pointee.mBytesPerFrame
        guard bytesPerFrame > 0 else { return }
        let frameCount = firstBuf.mDataByteSize / bytesPerFrame
        guard frameCount > 0 else { return }

        guard let pcmBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            return
        }
        pcmBuffer.frameLength = frameCount

        let dstBuffers = UnsafeMutableAudioBufferListPointer(pcmBuffer.mutableAudioBufferList)
        let copyCount = min(inputBuffers.count, dstBuffers.count)
        var peak: Float = 0

        for i in 0..<copyCount {
            guard let src = inputBuffers[i].mData, let dst = dstBuffers[i].mData else { continue }
            let byteCount = Int(min(inputBuffers[i].mDataByteSize, dstBuffers[i].mDataByteSize))
            memcpy(dst, src, byteCount)
            dstBuffers[i].mDataByteSize = UInt32(byteCount)

            // Peak meter calculation (Float32 samples)
            if format.commonFormat == .pcmFormatFloat32 {
                let sampleCount = byteCount / MemoryLayout<Float>.size
                let floats = src.assumingMemoryBound(to: Float.self)
                var idx = 0
                while idx < sampleCount {
                    let v = abs(floats[idx])
                    if v > peak { peak = v }
                    idx += 4 // downsample stride for minimal CPU
                }
            }
        }

        var shouldAutoStartRecording = false
        let now = Date()
        stateLock.lock()
        _lastIOCallbackTime = now
        _consecutiveWatchdogRebuilds = 0
        // Smooth decay for level meter
        _currentLevel = max(peak, _currentLevel * 0.72)
        if peak > 0.00001 {
            _lastNonZeroAudioTime = now
            _possiblePermissionIssue = false
        }
        if peak >= Self.audioActivityThreshold {
            if _isRecording {
                _lastActivityWhileRecording = now
            } else if autoRecordOnAudio && !_isStartingRecording && !_userManuallyStoppedRecording {
                shouldAutoStartRecording = true
            }
        }
        let currentlyRecording = _isRecording
        stateLock.unlock()

        if shouldAutoStartRecording {
            startRecording()
            return
        }

        guard currentlyRecording else { return }

        writerQueue.async { [weak self] in
            self?.writeBufferToFile(pcmBuffer)
        }
    }

    private func writeBufferToFile(_ inputBuffer: AVAudioPCMBuffer) {
        guard let file = audioFile else { return }
        let targetFormat = file.processingFormat

        if inputBuffer.format == targetFormat {
            mixUserVoiceIfAvailable(into: inputBuffer)
            do {
                try file.write(from: inputBuffer)
                let mono16k = liveDownsampler.convert(inputBuffer)
                if !mono16k.isEmpty {
                    transcriptionEngine.ingestLivePCM16kMono(mono16k)
                }
            } catch {
                setError("写入录音失败：\(error.localizedDescription)")
            }
            return
        }

        // Convert format (e.g., interleaved -> non-interleaved or sample-rate conversion)
        if audioConverter == nil || converterInputFormat != inputBuffer.format {
            audioConverter = AVAudioConverter(from: inputBuffer.format, to: targetFormat)
            converterInputFormat = inputBuffer.format
        }
        guard let converter = audioConverter else { return }

        let ratio = targetFormat.sampleRate / inputBuffer.format.sampleRate
        let outCapacity = AVAudioFrameCount(ceil(Double(inputBuffer.frameLength) * ratio)) + 64
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else {
            return
        }

        var consumed = false
        var convError: NSError?
        let status = converter.convert(to: outBuffer, error: &convError) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return inputBuffer
        }

        if status == .error {
            if let convError {
                setError("音频转码失败：\(convError.localizedDescription)")
            }
            return
        }

        if outBuffer.frameLength > 0 {
            mixUserVoiceIfAvailable(into: outBuffer)
            do {
                try file.write(from: outBuffer)
                let mono16k = liveDownsampler.convert(outBuffer)
                if !mono16k.isEmpty {
                    transcriptionEngine.ingestLivePCM16kMono(mono16k)
                }
            } catch {
                setError("写入录音失败：\(error.localizedDescription)")
            }
        }
    }

    /// Mixes user's own spoken voice (from MicBridgeEngine) into the 48kHz stereo non-interleaved buffer before AAC encoding.
    private func mixUserVoiceIfAvailable(into buffer: AVAudioPCMBuffer) {
        guard mixOwnVoiceIntoRecording, micMixRing.countFrames > 0 else { return }
        guard let channels = buffer.floatChannelData, buffer.format.channelCount >= 2 else { return }
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return }

        let needed = frames * 2
        if micMixScratch.count < needed {
            micMixScratch = [Float](repeating: 0, count: needed)
        }
        let read = micMixScratch.withUnsafeMutableBufferPointer { ptr in
            micMixRing.readInterleaved(into: ptr.baseAddress!, frameCount: frames)
        }
        guard read > 0 else { return }

        let dstL = channels[0]
        let dstR = channels[1]
        for f in 0..<read {
            let l = dstL[f] + micMixScratch[f * 2]
            let r = dstR[f] + micMixScratch[f * 2 + 1]
            dstL[f] = max(-0.98, min(0.98, l))
            dstR[f] = max(-0.98, min(0.98, r))
        }
    }

    // MARK: - Helpers

    private func makeRecordingURL(label: String?) -> URL {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let stamp = df.string(from: Date())
        let prefix: String
        if let label, !label.isEmpty {
            let safe = label.replacingOccurrences(of: #"[^a-zA-Z0-9_\-\u4e00-\u9fa5]+"#, with: "_", options: .regularExpression)
            prefix = "zoom_\(safe)_\(stamp)"
        } else {
            prefix = "zoom_\(stamp)"
        }
        return recordings.directory.appendingPathComponent("\(prefix).m4a")
    }

    private func setError(_ message: String?) {
        stateLock.lock()
        _lastError = message
        stateLock.unlock()
    }

    private func emitStatus() {
        var snap = snapshotStatus()
        // Quantize continuous values so identical idle snapshots never wake the main thread / SwiftUI
        snap.recordingDuration = floor(snap.recordingDuration)
        snap.silentDurationWhileRecording = floor(snap.silentDurationWhileRecording)
        snap.currentLevel = (snap.currentLevel * 50).rounded() / 50
        snap.micLevel = (snap.micLevel * 50).rounded() / 50
        if lastEmittedStatus == snap {
            return
        }
        lastEmittedStatus = snap
        DispatchQueue.main.async { [weak self] in
            self?.onStatusChanged?(snap)
        }
    }

    private func readProcessPID(_ obj: AudioObjectID) -> pid_t? {
        var pid: pid_t = 0
        var size = UInt32(MemoryLayout<pid_t>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &pid) == noErr, pid > 0 else {
            return nil
        }
        return pid
    }

    private func readProcessBundleID(_ obj: AudioObjectID) -> String {
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyBundleID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &cfStr) == noErr,
              let str = cfStr?.takeRetainedValue() as String? else {
            return ""
        }
        return str
    }

    private func readProcessIsRunningOutput(_ obj: AudioObjectID) -> Bool {
        var val: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningOutput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &val) == noErr else {
            return false
        }
        return val != 0
    }

    private func readProcessActiveInputDeviceName(_ obj: AudioObjectID) -> String? {
        var isIn: UInt32 = 0
        var inSize = UInt32(MemoryLayout<UInt32>.size)
        var inAddr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningInput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(obj, &inAddr, 0, nil, &inSize, &isIn) == noErr, isIn != 0 else {
            return nil
        }

        var devAddr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyDevices,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var devSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(obj, &devAddr, 0, nil, &devSize) == noErr, devSize > 0 else {
            return nil
        }
        let count = Int(devSize) / MemoryLayout<AudioObjectID>.size
        var devs = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(obj, &devAddr, 0, nil, &devSize, &devs) == noErr else {
            return nil
        }
        for dev in devs {
            if let name = AudioDeviceDiscovery.deviceName(for: dev) {
                return name
            }
        }
        return nil
    }

    private func readDefaultOutputDeviceUID() -> String? {
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &deviceID) == noErr,
              deviceID != AudioObjectID(kAudioObjectUnknown) else {
            return nil
        }

        var uid: Unmanaged<CFString>?
        var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var uidAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(deviceID, &uidAddr, 0, nil, &uidSize, &uid) == noErr else {
            return nil
        }
        return uid?.takeRetainedValue() as String?
    }
}
