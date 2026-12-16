import AVFoundation
import Darwin
import Foundation

enum TranscriptionProviderPreset: String, CaseIterable, Codable, Identifiable {
    case openai = "openai"
    case groq = "groq"
    case siliconflow = "siliconflow"
    case custom = "custom"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .openai: return "OpenAI"
        case .groq: return "Groq（极速 Whisper）"
        case .siliconflow: return "硅基流动 SiliconFlow"
        case .custom: return "自定义兼容接口"
        }
    }

    var defaultBaseURL: String {
        switch self {
        case .openai: return "https://api.openai.com/v1"
        case .groq: return "https://api.groq.com/openai/v1"
        case .siliconflow: return "https://api.siliconflow.cn/v1"
        case .custom: return "https://api.openai.com/v1"
        }
    }

    var defaultModel: String {
        switch self {
        case .openai: return "gpt-4o-mini-transcribe"
        case .groq: return "whisper-large-v3-turbo"
        case .siliconflow: return "FunAudioLLM/SenseVoiceSmall"
        case .custom: return "whisper-1"
        }
    }

    var suggestedModels: [String] {
        switch self {
        case .openai:
            return ["gpt-4o-mini-transcribe", "gpt-4o-transcribe", "whisper-1"]
        case .groq:
            return ["whisper-large-v3-turbo", "whisper-large-v3"]
        case .siliconflow:
            return ["FunAudioLLM/SenseVoiceSmall", "TeleAI/TeleSpeechASR"]
        case .custom:
            return ["whisper-1", "whisper-large-v3-turbo", "gpt-4o-mini-transcribe"]
        }
    }
}

struct TranscriptionConfig: Codable, Equatable {
    var liveEnabled: Bool = true
    var autoSaveFiles: Bool = true
    var preset: TranscriptionProviderPreset = .openai
    var baseURL: String = TranscriptionProviderPreset.openai.defaultBaseURL
    var model: String = TranscriptionProviderPreset.openai.defaultModel
    var apiKey: String = ""
    /// "" = auto-detect, otherwise ISO-639-1 code such as "zh", "en", "ja"
    var language: String = ""
    var prompt: String = ""

    /// Resolves effective API key: explicit saved key first, then standard environment variables.
    var effectiveAPIKey: String {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let env = ProcessInfo.processInfo.environment
        if let k = env["ISOZOOM_API_KEY"], !k.isEmpty { return k }
        switch preset {
        case .groq:
            if let k = env["GROQ_API_KEY"], !k.isEmpty { return k }
        case .siliconflow:
            if let k = env["SILICONFLOW_API_KEY"], !k.isEmpty { return k }
        case .openai, .custom:
            break
        }
        if let k = env["OPENAI_API_KEY"], !k.isEmpty { return k }
        if let k = env["GROQ_API_KEY"], !k.isEmpty { return k }
        return ""
    }

    var usingEnvironmentKey: Bool {
        apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !effectiveAPIKey.isEmpty
    }

    var isConfigured: Bool {
        !effectiveAPIKey.isEmpty &&
        !baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var endpointURL: URL? {
        var raw = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        while raw.hasSuffix("/") {
            raw.removeLast()
        }
        if raw.hasSuffix("/audio/transcriptions") {
            return URL(string: raw)
        }
        if raw.hasSuffix("/v1") || raw.hasSuffix("/openai") {
            return URL(string: "\(raw)/audio/transcriptions")
        }
        return URL(string: "\(raw)/v1/audio/transcriptions")
    }
}

struct TranscriptSegment: Identifiable, Equatable, Codable {
    let id: UUID
    let startTime: TimeInterval
    let endTime: TimeInterval
    let text: String

    init(id: UUID = UUID(), startTime: TimeInterval, endTime: TimeInterval, text: String) {
        self.id = id
        self.startTime = max(0, startTime)
        self.endTime = max(self.startTime + 0.2, endTime)
        self.text = text
    }

    var formattedTimestamp: String {
        Self.formatClock(startTime)
    }

    static func formatClock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%02d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    static func formatSRTTime(_ seconds: TimeInterval) -> String {
        let clamped = max(0, seconds)
        let whole = Int(clamped)
        let ms = Int(((clamped - Double(whole)) * 1000.0).rounded()) % 1000
        let h = whole / 3600
        let m = (whole % 3600) / 60
        let s = whole % 60
        return String(format: "%02d:%02d:%02d,%03d", h, m, s, ms)
    }
}

struct TranscriptionSnapshot: Equatable {
    var config: TranscriptionConfig = TranscriptionConfig()
    var isLiveActive: Bool = false
    var isTranscribingFile: Bool = false
    var pendingChunkCount: Int = 0
    var fileProgressText: String? = nil
    var segments: [TranscriptSegment] = []
    var latestMarkdownURL: URL? = nil
    var latestSRTURL: URL? = nil
    var sourceAudioURL: URL? = nil
    var lastError: String? = nil
}

/// Event-driven cloud speech-to-text engine (0% idle CPU when inactive):
/// - Real-time VAD utterance segmentation on 16 kHz mono PCM during meeting recording
/// - Multi-hour `.m4a` / `.wav` / `.mp3` chunked batch transcription (auto-avoids 25 MB API upload limits)
/// - Incremental & final `.md` and `.srt` transcript generation alongside recordings
final class TranscriptionEngine: @unchecked Sendable {
    static let sampleRate: Int = 16_000

    private let configFileURL: URL
    private let queue = DispatchQueue(label: "com.isozoom.transcription", qos: .utility)
    private let urlSession: URLSession

    var onSnapshotChanged: ((TranscriptionSnapshot) -> Void)?
    var onLog: ((String) -> Void)?

    // Accessed on `queue`
    private var config: TranscriptionConfig
    private var segments: [TranscriptSegment] = []
    private var activeRecordingURL: URL? = nil
    private var latestMarkdownURL: URL? = nil
    private var latestSRTURL: URL? = nil
    private var pendingLiveRequests: Int = 0
    private var isTranscribingFile: Bool = false
    private var fileProgressText: String? = nil
    private var lastError: String? = nil
    private var sessionGeneration: UInt64 = 0

    // Live 16kHz mono VAD accumulator state (accessed on `queue`)
    private var totalIngestedSamples: Int64 = 0
    private var preRollSamples: [Int16] = []
    private var utteranceSamples: [Int16] = []
    private var utteranceStartSample: Int64 = 0
    private var activeSpeechFramesInUtterance: Int = 0
    private var trailingSilentFrames: Int = 0
    private var isInsideSpeech: Bool = false
    private var frameAccumulator: [Int16] = []

    /// 100ms VAD analysis frame = 1,600 samples @ 16kHz
    private static let vadFrameSamples = 1_600
    /// Keep 400ms pre-roll (6,400 samples) so initial consonants are never clipped
    private static let maxPreRollSamples = 6_400
    /// Linear RMS speech threshold (~ -49 dBFS)
    private static let speechRMSThreshold: Float = 0.0035
    /// Minimum speech duration (400ms = 4 frames) required to send a chunk to cloud ASR
    private static let minActiveSpeechFrames = 4
    /// Cut utterance when >= 2.6s total and >= 0.8s trailing pause
    private static let minSamplesBeforePauseCut = 16_000 * 26 / 10
    private static let pauseFramesToCut = 8
    /// Force cut continuous monologue around 12s so live text streams smoothly
    private static let maxLiveChunkSamples = 16_000 * 12

    // Sequential ordering queue for live chunks so segments append in chronological order
    private struct LiveChunkJob {
        let generation: UInt64
        let recordingURL: URL
        let startSec: TimeInterval
        let endSec: TimeInterval
        let samples: [Int16]
    }
    private var liveJobQueue: [LiveChunkJob] = []
    private var isProcessingLiveJob: Bool = false
    private var finalizeAfterDrainURL: URL? = nil

    init(baseDirectory: URL) {
        self.configFileURL = baseDirectory.appendingPathComponent("transcription_config.json")
        self.config = Self.loadConfig(from: self.configFileURL)

        let sessionCfg = URLSessionConfiguration.ephemeral
        sessionCfg.timeoutIntervalForRequest = 60
        sessionCfg.timeoutIntervalForResource = 120
        self.urlSession = URLSession(configuration: sessionCfg)
    }

    // MARK: - Configuration Persistence (0600 owner-only permissions)

    private static func loadConfig(from url: URL) -> TranscriptionConfig {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(TranscriptionConfig.self, from: data) else {
            var initial = TranscriptionConfig()
            let env = ProcessInfo.processInfo.environment
            if env["OPENAI_API_KEY"] == nil, env["GROQ_API_KEY"] != nil {
                initial.preset = .groq
                initial.baseURL = TranscriptionProviderPreset.groq.defaultBaseURL
                initial.model = TranscriptionProviderPreset.groq.defaultModel
            }
            return initial
        }
        return decoded
    }

    private func saveConfigLocked() {
        let dir = configFileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(config) else { return }
        try? data.write(to: configFileURL, options: .atomic)
        chmod(configFileURL.path, S_IRUSR | S_IWUSR) // 0600
    }

    func currentSnapshot() -> TranscriptionSnapshot {
        queue.sync {
            makeSnapshotLocked()
        }
    }

    func updateConfig(_ transform: @escaping (inout TranscriptionConfig) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            transform(&self.config)
            self.saveConfigLocked()
            if self.config.isConfigured {
                self.lastError = nil
            }
            self.emitSnapshotLocked()
        }
    }

    func clearTranscript() {
        queue.async { [weak self] in
            guard let self else { return }
            self.segments.removeAll()
            self.lastError = nil
            self.emitSnapshotLocked()
        }
    }

    // MARK: - Real-Time Live Recording Session

    func beginLiveSession(recordingURL: URL) {
        queue.async { [weak self] in
            guard let self else { return }
            self.sessionGeneration &+= 1
            self.activeRecordingURL = recordingURL
            self.finalizeAfterDrainURL = nil
            self.segments.removeAll()
            self.liveJobQueue.removeAll()
            self.totalIngestedSamples = 0
            self.preRollSamples.removeAll(keepingCapacity: true)
            self.utteranceSamples.removeAll(keepingCapacity: true)
            self.frameAccumulator.removeAll(keepingCapacity: true)
            self.utteranceStartSample = 0
            self.activeSpeechFramesInUtterance = 0
            self.trailingSilentFrames = 0
            self.isInsideSpeech = false
            self.lastError = nil
            self.latestMarkdownURL = Self.outputURL(for: recordingURL, ext: "md")
            self.latestSRTURL = Self.outputURL(for: recordingURL, ext: "srt")
            self.emitSnapshotLocked()
        }
    }

    /// Accepts downsampled 16 kHz mono Int16 samples from `AudioTapEngine.writerQueue`.
    func ingestLivePCM16kMono(_ samples: [Int16]) {
        guard !samples.isEmpty else { return }
        queue.async { [weak self] in
            guard let self else { return }
            guard let recURL = self.activeRecordingURL else { return }
            guard self.config.liveEnabled, self.config.isConfigured else {
                // Still advance sample clock so timestamps stay exact if user enables live transcription mid-meeting!
                self.totalIngestedSamples += Int64(samples.count)
                return
            }

            self.frameAccumulator.append(contentsOf: samples)
            while self.frameAccumulator.count >= Self.vadFrameSamples {
                let frame = Array(self.frameAccumulator.prefix(Self.vadFrameSamples))
                self.frameAccumulator.removeFirst(Self.vadFrameSamples)
                self.processVADFrameLocked(frame, recordingURL: recURL)
            }
        }
    }

    func finishLiveSession(recordingURL: URL?) {
        queue.async { [weak self] in
            guard let self else { return }
            let targetURL = recordingURL ?? self.activeRecordingURL

            if let recURL = targetURL, self.config.liveEnabled, self.config.isConfigured {
                if !self.frameAccumulator.isEmpty {
                    let rem = self.frameAccumulator
                    self.frameAccumulator.removeAll()
                    self.utteranceSamples.append(contentsOf: rem)
                    self.totalIngestedSamples += Int64(rem.count)
                }
                self.flushCurrentUtteranceLocked(recordingURL: recURL)
            }

            self.activeRecordingURL = nil
            self.preRollSamples.removeAll()
            self.utteranceSamples.removeAll()
            self.frameAccumulator.removeAll()
            self.isInsideSpeech = false

            if let targetURL {
                if self.isProcessingLiveJob || !self.liveJobQueue.isEmpty {
                    self.finalizeAfterDrainURL = targetURL
                } else if !self.segments.isEmpty && self.config.autoSaveFiles {
                    self.writeTranscriptFilesLocked(for: targetURL)
                }
            }
            self.emitSnapshotLocked()
        }
    }

    private func processVADFrameLocked(_ frame: [Int16], recordingURL: URL) {
        let frameStartSample = totalIngestedSamples
        totalIngestedSamples += Int64(frame.count)

        let rms = Self.computeRMS(frame)
        let isSpeechFrame = rms >= Self.speechRMSThreshold

        if !isInsideSpeech {
            if isSpeechFrame {
                isInsideSpeech = true
                let preRollCount = Int64(preRollSamples.count)
                utteranceStartSample = max(0, frameStartSample - preRollCount)
                utteranceSamples.removeAll(keepingCapacity: true)
                utteranceSamples.append(contentsOf: preRollSamples)
                utteranceSamples.append(contentsOf: frame)
                preRollSamples.removeAll(keepingCapacity: true)
                activeSpeechFramesInUtterance = 1
                trailingSilentFrames = 0
            } else {
                preRollSamples.append(contentsOf: frame)
                if preRollSamples.count > Self.maxPreRollSamples {
                    preRollSamples.removeFirst(preRollSamples.count - Self.maxPreRollSamples)
                }
            }
            return
        }

        // Currently inside a speech utterance
        utteranceSamples.append(contentsOf: frame)
        if isSpeechFrame {
            activeSpeechFramesInUtterance += 1
            trailingSilentFrames = 0
        } else {
            trailingSilentFrames += 1
        }

        let shouldCutOnPause = utteranceSamples.count >= Self.minSamplesBeforePauseCut &&
            trailingSilentFrames >= Self.pauseFramesToCut
        let shouldForceCut = utteranceSamples.count >= Self.maxLiveChunkSamples

        if shouldCutOnPause || shouldForceCut {
            flushCurrentUtteranceLocked(recordingURL: recordingURL)
        }
    }

    private func flushCurrentUtteranceLocked(recordingURL: URL) {
        defer {
            utteranceSamples.removeAll(keepingCapacity: true)
            activeSpeechFramesInUtterance = 0
            trailingSilentFrames = 0
            isInsideSpeech = false
        }

        guard activeSpeechFramesInUtterance >= Self.minActiveSpeechFrames,
              utteranceSamples.count >= Self.vadFrameSamples * 3 else {
            return
        }

        let startSec = Double(utteranceStartSample) / Double(Self.sampleRate)
        let endSec = startSec + Double(utteranceSamples.count) / Double(Self.sampleRate)
        let job = LiveChunkJob(
            generation: sessionGeneration,
            recordingURL: recordingURL,
            startSec: startSec,
            endSec: endSec,
            samples: utteranceSamples
        )
        liveJobQueue.append(job)
        pendingLiveRequests = liveJobQueue.count + (isProcessingLiveJob ? 1 : 0)
        emitSnapshotLocked()
        pumpLiveJobQueueLocked()
    }

    private func pumpLiveJobQueueLocked() {
        guard !isProcessingLiveJob, !liveJobQueue.isEmpty else {
            if !isProcessingLiveJob, liveJobQueue.isEmpty, let finalURL = finalizeAfterDrainURL {
                finalizeAfterDrainURL = nil
                if !segments.isEmpty && config.autoSaveFiles {
                    writeTranscriptFilesLocked(for: finalURL)
                }
                emitSnapshotLocked()
            }
            return
        }

        isProcessingLiveJob = true
        let job = liveJobQueue.removeFirst()
        pendingLiveRequests = liveJobQueue.count + 1
        let cfg = config
        let contextTail = recentContextPromptLocked()
        emitSnapshotLocked()

        Task { [weak self] in
            guard let self else { return }
            let result = await self.requestCloudTranscription(
                samples16kMono: job.samples,
                chunkStartOffset: job.startSec,
                chunkEndOffset: job.endSec,
                config: cfg,
                contextTail: contextTail
            )
            self.queue.async { [weak self] in
                guard let self else { return }
                self.isProcessingLiveJob = false
                self.pendingLiveRequests = self.liveJobQueue.count

                if job.generation == self.sessionGeneration {
                    switch result {
                    case .success(let newSegs):
                        if !newSegs.isEmpty {
                            self.segments.append(contentsOf: newSegs)
                            self.lastError = nil
                            if self.config.autoSaveFiles {
                                self.writeTranscriptFilesLocked(for: job.recordingURL)
                            }
                        }
                    case .failure(let err):
                        self.lastError = err.localizedDescription
                        self.onLog?("Live transcription error: \(err.localizedDescription)")
                    }
                }

                self.emitSnapshotLocked()
                self.pumpLiveJobQueueLocked()
            }
        }
    }

    // MARK: - Batch File Transcription (GUI & Headless CLI)

    func transcribeFile(
        at audioURL: URL,
        progressHandler: ((Int, Int, TranscriptSegment?) -> Void)? = nil,
        completion: ((Result<(mdURL: URL, srtURL: URL, segments: [TranscriptSegment]), Error>) -> Void)? = nil
    ) {
        let cfg = queue.sync { () -> Result<TranscriptionConfig, Error> in
            if isTranscribingFile {
                return .failure(Self.makeError("已有正在进行的音频文件转写任务，请稍候。"))
            }
            guard config.isConfigured else {
                return .failure(Self.makeError("请先在「实时转写 → API 设置」中填写云端 API Key（或设置环境变量 OPENAI_API_KEY / GROQ_API_KEY）。"))
            }
            isTranscribingFile = true
            fileProgressText = "正在解析音频..."
            lastError = nil
            segments.removeAll()
            activeRecordingURL = nil
            latestMarkdownURL = Self.outputURL(for: audioURL, ext: "md")
            latestSRTURL = Self.outputURL(for: audioURL, ext: "srt")
            emitSnapshotLocked()
            return .success(config)
        }

        switch cfg {
        case .failure(let err):
            completion?(.failure(err))
            return
        case .success(let activeConfig):
            Task { [weak self] in
                guard let self else { return }
                do {
                    let chunks = try Self.extractSpeechChunksFromFile(url: audioURL)
                    if chunks.isEmpty {
                        throw Self.makeError("未在音频文件中检测到有效人声片段。")
                    }

                    var allSegments: [TranscriptSegment] = []
                    for (idx, chunk) in chunks.enumerated() {
                        self.queue.async { [weak self] in
                            guard let self else { return }
                            self.fileProgressText = "正在转写 \(idx + 1)/\(chunks.count)（\(TranscriptSegment.formatClock(chunk.startSec))）..."
                            self.emitSnapshotLocked()
                        }
                        progressHandler?(idx + 1, chunks.count, nil)

                        let tail = Self.buildContextTail(from: allSegments, customPrompt: activeConfig.prompt)
                        let segs = try await self.requestCloudTranscription(
                            samples16kMono: chunk.samples,
                            chunkStartOffset: chunk.startSec,
                            chunkEndOffset: chunk.endSec,
                            config: activeConfig,
                            contextTail: tail
                        ).get()

                        allSegments.append(contentsOf: segs)
                        for s in segs {
                            progressHandler?(idx + 1, chunks.count, s)
                        }

                        let snapshotSegments = allSegments
                        self.queue.async { [weak self] in
                            guard let self else { return }
                            self.segments = snapshotSegments
                            self.writeTranscriptFilesLocked(for: audioURL)
                            self.emitSnapshotLocked()
                        }
                    }

                    let mdURL = Self.outputURL(for: audioURL, ext: "md")
                    let srtURL = Self.outputURL(for: audioURL, ext: "srt")
                    let finalSegments = allSegments
                    self.queue.async { [weak self] in
                        guard let self else { return }
                        self.segments = finalSegments
                        self.writeTranscriptFilesLocked(for: audioURL)
                        self.isTranscribingFile = false
                        self.fileProgressText = nil
                        self.lastError = nil
                        self.latestMarkdownURL = mdURL
                        self.latestSRTURL = srtURL
                        self.emitSnapshotLocked()
                    }
                    completion?(.success((mdURL: mdURL, srtURL: srtURL, segments: allSegments)))
                } catch {
                    self.queue.async { [weak self] in
                        guard let self else { return }
                        self.isTranscribingFile = false
                        self.fileProgressText = nil
                        self.lastError = error.localizedDescription
                        self.emitSnapshotLocked()
                    }
                    completion?(.failure(error))
                }
            }
        }
    }

    // MARK: - API Connection Test

    func testConnection(completion: @escaping (Result<String, Error>) -> Void) {
        let cfg = queue.sync { config }
        guard cfg.isConfigured else {
            completion(.failure(Self.makeError("请先填写 API Key、Base URL 和模型名称。")))
            return
        }
        // Send a tiny 0.5s 440Hz soft tone + silence WAV so every ASR API accepts and validates auth + model
        var testSamples = [Int16](repeating: 0, count: Self.sampleRate / 2)
        for i in 0..<testSamples.count {
            let env = sin(Double(i) / Double(testSamples.count) * .pi)
            let sample = sin(2.0 * .pi * 440.0 * Double(i) / Double(Self.sampleRate)) * 0.05 * env
            testSamples[i] = Int16(sample * Double(Int16.max))
        }
        Task {
            let res = await requestCloudTranscription(
                samples16kMono: testSamples,
                chunkStartOffset: 0,
                chunkEndOffset: 0.5,
                config: cfg,
                contextTail: "",
                allowEmptyResult: true
            )
            DispatchQueue.main.async {
                switch res {
                case .success:
                    completion(.success("连接成功！接口与模型（\(cfg.model)）工作正常"))
                case .failure(let err):
                    completion(.failure(err))
                }
            }
        }
    }

    // MARK: - OpenAI-Compatible Multipart HTTP Client

    private struct VerboseWhisperResponse: Decodable {
        struct Segment: Decodable {
            let start: Double?
            let end: Double?
            let text: String?
        }
        let text: String?
        let segments: [Segment]?
    }

    private struct APIErrorEnvelope: Decodable {
        struct Detail: Decodable {
            let message: String?
        }
        let error: Detail?
        let message: String?
    }

    private func requestCloudTranscription(
        samples16kMono: [Int16],
        chunkStartOffset: TimeInterval,
        chunkEndOffset: TimeInterval,
        config: TranscriptionConfig,
        contextTail: String,
        allowEmptyResult: Bool = false
    ) async -> Result<[TranscriptSegment], Error> {
        guard let endpoint = config.endpointURL else {
            return .failure(Self.makeError("无效的 API Base URL：\(config.baseURL)"))
        }
        let key = config.effectiveAPIKey
        guard !key.isEmpty else {
            return .failure(Self.makeError("未配置转写 API Key"))
        }

        let wavData = Self.encodeWAV16kMono(samples: samples16kMono)
        let modelLower = config.model.lowercased()
        let prefersVerboseJSON = modelLower.contains("whisper")

        let firstAttempt = await performMultipartRequest(
            endpoint: endpoint,
            apiKey: key,
            wavData: wavData,
            model: config.model,
            language: config.language,
            prompt: contextTail,
            responseFormat: prefersVerboseJSON ? "verbose_json" : "json"
        )

        let responseData: Data
        switch firstAttempt {
        case .success(let data):
            responseData = data
        case .failure(let err as NSError) where err.code == 400 && (prefersVerboseJSON || !contextTail.isEmpty):
            // Automatic fallback for strict OpenAI-compatible servers that reject `verbose_json` or `prompt`
            let retry = await performMultipartRequest(
                endpoint: endpoint,
                apiKey: key,
                wavData: wavData,
                model: config.model,
                language: config.language,
                prompt: "",
                responseFormat: "json"
            )
            switch retry {
            case .success(let data):
                responseData = data
            case .failure(let retryErr):
                return .failure(retryErr)
            }
        case .failure(let err):
            return .failure(err)
        }

        if let decoded = try? JSONDecoder().decode(VerboseWhisperResponse.self, from: responseData) {
            if let rawSegs = decoded.segments, !rawSegs.isEmpty {
                var out: [TranscriptSegment] = []
                for seg in rawSegs {
                    guard let txt = Self.cleanTranscriptText(seg.text ?? "") else { continue }
                    let s = chunkStartOffset + (seg.start ?? 0)
                    let e = chunkStartOffset + (seg.end ?? (chunkEndOffset - chunkStartOffset))
                    out.append(TranscriptSegment(startTime: s, endTime: max(s + 0.3, e), text: txt))
                }
                return .success(out)
            }
            if let text = decoded.text {
                if let cleaned = Self.cleanTranscriptText(text) {
                    return .success([TranscriptSegment(startTime: chunkStartOffset, endTime: chunkEndOffset, text: cleaned)])
                }
                return .success([])
            }
            if allowEmptyResult {
                return .success([])
            }
        }

        // Plain-text fallback if a custom endpoint ignores `response_format=json`
        if let plain = String(data: responseData, encoding: .utf8) {
            if let cleaned = Self.cleanTranscriptText(plain) {
                return .success([TranscriptSegment(startTime: chunkStartOffset, endTime: chunkEndOffset, text: cleaned)])
            }
            return .success([])
        }

        return .success([])
    }

    private func performMultipartRequest(
        endpoint: URL,
        apiKey: String,
        wavData: Data,
        model: String,
        language: String,
        prompt: String,
        responseFormat: String
    ) async -> Result<Data, Error> {
        let boundary = "IsoZoomBoundary-\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var body = Data()
        func appendField(_ name: String, _ value: String) {
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
            body.append("\(value)\r\n".data(using: .utf8)!)
        }

        appendField("model", model.trimmingCharacters(in: .whitespacesAndNewlines))
        appendField("response_format", responseFormat)
        if responseFormat == "verbose_json" {
            appendField("timestamp_granularities[]", "segment")
        }
        let lang = language.trimmingCharacters(in: .whitespacesAndNewlines)
        if !lang.isEmpty && lang.lowercased() != "auto" {
            appendField("language", lang)
        }
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedPrompt.isEmpty {
            appendField("prompt", trimmedPrompt)
        }

        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: audio/wav\r\n\r\n".data(using: .utf8)!)
        body.append(wavData)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        req.httpBody = body

        do {
            let (data, resp) = try await urlSession.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 200
            if (200..<300).contains(code) {
                return .success(data)
            }
            var errMsg = "HTTP \(code)"
            if let apiErr = try? JSONDecoder().decode(APIErrorEnvelope.self, from: data),
               let detail = apiErr.error?.message ?? apiErr.message, !detail.isEmpty {
                errMsg = "API 错误 (\(code))：\(detail)"
            } else if let raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !raw.isEmpty {
                errMsg = "API 错误 (\(code))：\(String(raw.prefix(200)))"
            }
            return .failure(NSError(domain: "IsoZoom.Transcription", code: code, userInfo: [NSLocalizedDescriptionKey: errMsg]))
        } catch {
            return .failure(Self.makeError("网络请求失败：\(error.localizedDescription)"))
        }
    }

    // MARK: - Audio Chunk Extraction & WAV Encoding

    private struct FileSpeechChunk {
        let startSec: TimeInterval
        let endSec: TimeInterval
        let samples: [Int16]
    }

    /// Streams any `.m4a` / `.wav` / `.mp3` into 16kHz mono Int16 speech chunks (~60s max each, cut on natural pauses,
    /// skipping dead silence) so multi-hour meetings never exceed cloud API 25 MB upload limits.
    private static func extractSpeechChunksFromFile(url: URL) throws -> [FileSpeechChunk] {
        let file = try AVAudioFile(forReading: url)
        let srcFormat = file.processingFormat
        guard let dstFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(sampleRate),
            channels: 1,
            interleaved: false
        ) else {
            throw makeError("无法初始化 16kHz 音频转换格式")
        }
        guard let converter = AVAudioConverter(from: srcFormat, to: dstFormat) else {
            throw makeError("无法为 \(url.lastPathComponent) 创建音频解码转换器")
        }

        let targetChunkSamples = sampleRate * 55   // ~55s ideal cut point
        let hardMaxChunkSamples = sampleRate * 85  // ~85s hard cap (~2.7 MB WAV << 25 MB limit)
        var results: [FileSpeechChunk] = []

        var curSamples: [Int16] = []
        var curStartSample: Int64 = 0
        var curSpeechFrames = 0
        var curTrailingSilence = 0
        var inChunk = false
        var preRoll: [Int16] = []
        var frameBuf: [Int16] = []
        var totalSamples: Int64 = 0

        func flushChunk() {
            defer {
                curSamples.removeAll(keepingCapacity: true)
                curSpeechFrames = 0
                curTrailingSilence = 0
                inChunk = false
            }
            guard curSpeechFrames >= minActiveSpeechFrames, !curSamples.isEmpty else { return }
            let s = Double(curStartSample) / Double(sampleRate)
            let e = s + Double(curSamples.count) / Double(sampleRate)
            results.append(FileSpeechChunk(startSec: s, endSec: e, samples: curSamples))
        }

        func handleFrame(_ frame: [Int16]) {
            let start = totalSamples
            totalSamples += Int64(frame.count)
            let isSpeech = computeRMS(frame) >= speechRMSThreshold

            if !inChunk {
                if isSpeech {
                    inChunk = true
                    curStartSample = max(0, start - Int64(preRoll.count))
                    curSamples.append(contentsOf: preRoll)
                    curSamples.append(contentsOf: frame)
                    preRoll.removeAll(keepingCapacity: true)
                    curSpeechFrames = 1
                    curTrailingSilence = 0
                } else {
                    preRoll.append(contentsOf: frame)
                    if preRoll.count > maxPreRollSamples {
                        preRoll.removeFirst(preRoll.count - maxPreRollSamples)
                    }
                }
                return
            }

            curSamples.append(contentsOf: frame)
            if isSpeech {
                curSpeechFrames += 1
                curTrailingSilence = 0
            } else {
                curTrailingSilence += 1
            }

            // Skip long dead-air breaks (> 8s continuous silence) or cut around ~55s on a >=0.4s pause
            let longDeadAir = curTrailingSilence >= 80
            let naturalCut = curSamples.count >= targetChunkSamples && curTrailingSilence >= 4
            let hardCut = curSamples.count >= hardMaxChunkSamples
            if longDeadAir || naturalCut || hardCut {
                if longDeadAir && curSamples.count > sampleRate * 7 {
                    // Trim excess trailing dead air before sending
                    curSamples.removeLast(min(curSamples.count / 2, sampleRate * 6))
                }
                flushChunk()
            }
        }

        let readCapacity: AVAudioFrameCount = 32_768
        guard let inBuf = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: readCapacity),
              let outBuf = AVAudioPCMBuffer(pcmFormat: dstFormat, frameCapacity: 16_384) else {
            throw makeError("无法分配音频缓冲内存")
        }

        var reachedEOF = false
        while true {
            var convErr: NSError?
            let status = converter.convert(to: outBuf, error: &convErr) { _, outStatus in
                if reachedEOF {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                do {
                    inBuf.frameLength = 0
                    try file.read(into: inBuf)
                    if inBuf.frameLength == 0 {
                        reachedEOF = true
                        outStatus.pointee = .endOfStream
                        return nil
                    }
                    outStatus.pointee = .haveData
                    return inBuf
                } catch {
                    reachedEOF = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
            }

            if outBuf.frameLength > 0, let ch = outBuf.floatChannelData?[0] {
                let count = Int(outBuf.frameLength)
                frameBuf.reserveCapacity(frameBuf.count + count)
                for i in 0..<count {
                    let clamped = max(-1.0, min(1.0, ch[i]))
                    frameBuf.append(Int16(clamped * Float(Int16.max)))
                }
                while frameBuf.count >= vadFrameSamples {
                    let frame = Array(frameBuf.prefix(vadFrameSamples))
                    frameBuf.removeFirst(vadFrameSamples)
                    handleFrame(frame)
                }
            }

            if status == .endOfStream || status == .error || (reachedEOF && outBuf.frameLength == 0) {
                break
            }
        }

        if !frameBuf.isEmpty && inChunk {
            curSamples.append(contentsOf: frameBuf)
        }
        flushChunk()
        return results
    }

    /// Downsamples a 48 kHz non-interleaved Float32 buffer to 16 kHz mono Int16 in O(N/3) with zero allocations beyond output.
    static func downsampleTo16kMono(buffer: AVAudioPCMBuffer) -> [Int16] {
        let frames = Int(buffer.frameLength)
        guard frames > 0, let channels = buffer.floatChannelData else { return [] }
        let chCount = Int(buffer.format.channelCount)
        guard chCount >= 1 else { return [] }

        let srcRate = buffer.format.sampleRate
        guard srcRate > 0 else { return [] }
        let step = srcRate / Double(sampleRate)
        let outCount = Int(Double(frames) / step)
        guard outCount > 0 else { return [] }

        var out = [Int16]()
        out.reserveCapacity(outCount)
        let c0 = channels[0]
        let c1 = chCount >= 2 ? channels[1] : nil

        // Fast integer-stride path for standard 48 kHz -> 16 kHz (exact factor 3)
        if abs(srcRate - 48_000.0) < 1.0 {
            var idx = 0
            while idx + 2 < frames {
                var sum: Float = 0
                if let c1 {
                    sum = (c0[idx] + c1[idx] + c0[idx + 1] + c1[idx + 1] + c0[idx + 2] + c1[idx + 2]) * (1.0 / 6.0)
                } else {
                    sum = (c0[idx] + c0[idx + 1] + c0[idx + 2]) * (1.0 / 3.0)
                }
                let clamped = max(-1.0, min(1.0, sum))
                out.append(Int16(clamped * Float(Int16.max)))
                idx += 3
            }
            return out
        }

        var pos = 0.0
        for _ in 0..<outCount {
            let i = min(frames - 1, Int(pos))
            let mono = c1 != nil ? 0.5 * (c0[i] + c1![i]) : c0[i]
            let clamped = max(-1.0, min(1.0, mono))
            out.append(Int16(clamped * Float(Int16.max)))
            pos += step
        }
        return out
    }

    static func encodeWAV16kMono(samples: [Int16]) -> Data {
        let dataByteCount = samples.count * MemoryLayout<Int16>.size
        var wav = Data(capacity: 44 + dataByteCount)

        func appendASCII(_ s: String) {
            wav.append(contentsOf: s.utf8)
        }
        func appendU32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { wav.append(contentsOf: $0) }
        }
        func appendU16(_ v: UInt16) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { wav.append(contentsOf: $0) }
        }

        appendASCII("RIFF")
        appendU32(UInt32(36 + dataByteCount))
        appendASCII("WAVE")
        appendASCII("fmt ")
        appendU32(16)
        appendU16(1) // PCM
        appendU16(1) // Mono
        appendU32(UInt32(sampleRate))
        appendU32(UInt32(sampleRate * 2))
        appendU16(2)
        appendU16(16)
        appendASCII("data")
        appendU32(UInt32(dataByteCount))

        samples.withUnsafeBufferPointer { buf in
            wav.append(UnsafeBufferPointer(
                start: UnsafeRawPointer(buf.baseAddress)?.assumingMemoryBound(to: UInt8.self),
                count: dataByteCount
            ))
        }
        return wav
    }

    private static func computeRMS(_ samples: [Int16]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sumSq: Float = 0
        let scale: Float = 1.0 / Float(Int16.max)
        for s in samples {
            let v = Float(s) * scale
            sumSq += v * v
        }
        return sqrt(sumSq / Float(samples.count))
    }

    // MARK: - Hallucination Filtering & File Output (.md & .srt)

    private static let knownSilenceHallucinations: Set<String> = [
        "字幕由amara.org社区提供",
        "请不吝点赞订阅转发打赏支持明镜与点点栏目",
        "谢谢观看",
        "感谢观看",
        "thank you for watching.",
        "thank you for watching",
        "thanks for watching.",
        "subtitles by the amara.org community",
        "you"
    ]

    private static func cleanTranscriptText(_ raw: String) -> String? {
        let trimmed = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized = trimmed.lowercased()
        if knownSilenceHallucinations.contains(normalized) {
            return nil
        }
        return trimmed
    }

    private func recentContextPromptLocked() -> String {
        Self.buildContextTail(from: segments, customPrompt: config.prompt)
    }

    private static func buildContextTail(from segments: [TranscriptSegment], customPrompt: String) -> String {
        let tailText = segments.suffix(3).map(\.text).joined(separator: " ")
        let tailSlice = String(tailText.suffix(140))
        let base = customPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !base.isEmpty && !tailSlice.isEmpty {
            return "\(base) \(tailSlice)"
        }
        return base.isEmpty ? tailSlice : base
    }

    static func outputURL(for audioURL: URL, ext: String) -> URL {
        audioURL.deletingPathExtension().appendingPathExtension(ext)
    }

    private func writeTranscriptFilesLocked(for audioURL: URL) {
        guard !segments.isEmpty else { return }
        let mdURL = Self.outputURL(for: audioURL, ext: "md")
        let srtURL = Self.outputURL(for: audioURL, ext: "srt")

        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        var md = "# Zoom 会议转写记录\n\n"
        md += "- **录音文件**：`\(audioURL.lastPathComponent)`\n"
        md += "- **生成时间**：\(df.string(from: Date()))\n"
        md += "- **转写模型**：`\(config.model)`\n\n---\n\n"
        for seg in segments {
            md += "**[\(seg.formattedTimestamp)]** \(seg.text)\n\n"
        }

        var srt = ""
        for (idx, seg) in segments.enumerated() {
            srt += "\(idx + 1)\n"
            srt += "\(TranscriptSegment.formatSRTTime(seg.startTime)) --> \(TranscriptSegment.formatSRTTime(seg.endTime))\n"
            srt += "\(seg.text)\n\n"
        }

        try? md.write(to: mdURL, atomically: true, encoding: .utf8)
        try? srt.write(to: srtURL, atomically: true, encoding: .utf8)
        latestMarkdownURL = mdURL
        latestSRTURL = srtURL
    }

    private func makeSnapshotLocked() -> TranscriptionSnapshot {
        TranscriptionSnapshot(
            config: config,
            isLiveActive: activeRecordingURL != nil && config.liveEnabled && config.isConfigured,
            isTranscribingFile: isTranscribingFile,
            pendingChunkCount: pendingLiveRequests,
            fileProgressText: fileProgressText,
            segments: segments,
            latestMarkdownURL: latestMarkdownURL,
            latestSRTURL: latestSRTURL,
            sourceAudioURL: activeRecordingURL,
            lastError: lastError
        )
    }

    private func emitSnapshotLocked() {
        let snap = makeSnapshotLocked()
        DispatchQueue.main.async { [weak self] in
            self?.onSnapshotChanged?(snap)
        }
    }

    private static func makeError(_ msg: String) -> NSError {
        NSError(domain: "IsoZoom.Transcription", code: -1, userInfo: [NSLocalizedDescriptionKey: msg])
    }
}
