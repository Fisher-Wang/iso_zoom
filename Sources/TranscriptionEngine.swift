import AVFoundation
import Darwin
import Foundation

enum TranscriptionProviderPreset: String, CaseIterable, Codable, Identifiable {
    case localMLX = "local_mlx"
    case openai = "openai"
    case groq = "groq"
    case siliconflow = "siliconflow"
    case custom = "custom"

    var id: String { rawValue }

    var isLocal: Bool {
        self == .localMLX
    }

    var displayName: String {
        switch self {
        case .localMLX: return "本地 Qwen3-ASR + 实名声纹（推荐 · 免费离线）"
        case .openai: return "OpenAI（云端 API）"
        case .groq: return "Groq（云端极速 Whisper）"
        case .siliconflow: return "硅基流动 SiliconFlow（云端 API）"
        case .custom: return "自定义 OpenAI 兼容接口"
        }
    }

    var defaultBaseURL: String {
        switch self {
        case .localMLX: return "local://mlx-qwen3-asr"
        case .openai: return "https://api.openai.com/v1"
        case .groq: return "https://api.groq.com/openai/v1"
        case .siliconflow: return "https://api.siliconflow.cn/v1"
        case .custom: return "https://api.openai.com/v1"
        }
    }

    var defaultModel: String {
        switch self {
        case .localMLX: return "mlx-community/Qwen3-ASR-1.7B-8bit"
        case .openai: return "gpt-4o-mini-transcribe"
        case .groq: return "whisper-large-v3-turbo"
        case .siliconflow: return "FunAudioLLM/SenseVoiceSmall"
        case .custom: return "whisper-1"
        }
    }

    var suggestedModels: [String] {
        switch self {
        case .localMLX:
            return [
                "mlx-community/Qwen3-ASR-1.7B-8bit",
                "mlx-community/Qwen3-ASR-1.7B-bf16",
                "mlx-community/Qwen3-ASR-0.6B-8bit"
            ]
        case .openai:
            return ["gpt-4o-mini-transcribe", "gpt-4o-transcribe", "whisper-1"]
        case .groq:
            return ["whisper-large-v3-turbo", "whisper-large-v3"]
        case .siliconflow:
            return ["FunAudioLLM/SenseVoiceSmall", "TeleAI/TeleSpeechASR"]
        case .custom:
            return ["whisper-1", "mlx-community/Qwen3-ASR-1.7B-8bit", "gpt-4o-mini-transcribe"]
        }
    }
}

struct TranscriptionConfig: Codable, Equatable {
    var liveEnabled: Bool = true
    var autoSaveFiles: Bool = true
    var preset: TranscriptionProviderPreset = .localMLX
    var baseURL: String = TranscriptionProviderPreset.localMLX.defaultBaseURL
    var model: String = TranscriptionProviderPreset.localMLX.defaultModel
    var apiKey: String = ""
    /// "" = native auto language + Qwen3-ASR `language None` no-speech detection (recommended default)
    var language: String = ""
    /// Comma-separated hotwords / domain terms & colleague names
    var hotwords: String = ""
    var prompt: String = ""

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        liveEnabled = try c.decodeIfPresent(Bool.self, forKey: .liveEnabled) ?? true
        autoSaveFiles = try c.decodeIfPresent(Bool.self, forKey: .autoSaveFiles) ?? true
        preset = try c.decodeIfPresent(TranscriptionProviderPreset.self, forKey: .preset) ?? .localMLX
        baseURL = try c.decodeIfPresent(String.self, forKey: .baseURL) ?? preset.defaultBaseURL
        model = try c.decodeIfPresent(String.self, forKey: .model) ?? preset.defaultModel
        apiKey = try c.decodeIfPresent(String.self, forKey: .apiKey) ?? ""
        language = try c.decodeIfPresent(String.self, forKey: .language) ?? ""
        hotwords = try c.decodeIfPresent(String.self, forKey: .hotwords) ?? ""
        prompt = try c.decodeIfPresent(String.self, forKey: .prompt) ?? ""
    }

    var effectiveAPIKey: String {
        if preset.isLocal { return "local" }
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let env = ProcessInfo.processInfo.environment
        if let k = env["ISOZOOM_API_KEY"], !k.isEmpty { return k }
        switch preset {
        case .groq:
            if let k = env["GROQ_API_KEY"], !k.isEmpty { return k }
        case .siliconflow:
            if let k = env["SILICONFLOW_API_KEY"], !k.isEmpty { return k }
        case .localMLX, .openai, .custom:
            break
        }
        if let k = env["OPENAI_API_KEY"], !k.isEmpty { return k }
        if let k = env["GROQ_API_KEY"], !k.isEmpty { return k }
        return ""
    }

    var usingEnvironmentKey: Bool {
        !preset.isLocal && apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !effectiveAPIKey.isEmpty
    }

    var isConfigured: Bool {
        if preset.isLocal {
            return !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return !effectiveAPIKey.isEmpty &&
            !baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var endpointURL: URL? {
        guard !preset.isLocal else { return nil }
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

struct EnrolledSpeakerInfo: Identifiable, Equatable, Codable {
    var id: String { name }
    let name: String
    let samples: Int
}

struct TranscriptSegment: Identifiable, Equatable, Codable {
    static let unconfirmed = "待确认"

    func excluding(_ absent: Set<String>) -> Self {
        guard isEnrolledSpeaker, let speaker, absent.contains(speaker) else { return self }
        var copy = self
        copy.speaker = Self.unconfirmed
        copy.isEnrolledSpeaker = false
        return copy
    }

    let id: UUID
    let startTime: TimeInterval
    let endTime: TimeInterval
    var speaker: String?
    var isEnrolledSpeaker: Bool
    let text: String

    init(
        id: UUID = UUID(),
        startTime: TimeInterval,
        endTime: TimeInterval,
        speaker: String? = nil,
        isEnrolledSpeaker: Bool = false,
        text: String
    ) {
        self.id = id
        self.startTime = max(0, startTime)
        self.endTime = max(self.startTime + 0.2, endTime)
        self.speaker = speaker
        self.isEnrolledSpeaker = isEnrolledSpeaker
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
    var isBootstrappingLocal: Bool = false
    var localEngineReady: Bool = false
    var bootstrapStatusText: String? = nil
    var pendingChunkCount: Int = 0
    var fileProgressText: String? = nil
    var segments: [TranscriptSegment] = []
    var enrolledSpeakers: [EnrolledSpeakerInfo] = []
    var absentSpeakers: Set<String> = []
    var latestMarkdownURL: URL? = nil
    var latestSRTURL: URL? = nil
    var sourceAudioURL: URL? = nil
    var lastError: String? = nil
}

// MARK: - On-Demand Local Python MLX + Sherpa-ONNX Bridge

private final class LocalPythonBridge: @unchecked Sendable {
    let engineDirectory: URL
    let modelsDirectory: URL
    let voiceprintsURL: URL
    let sessionVoiceprintsURL: URL
    let bootstrapScriptURL: URL
    let workerScriptURL: URL

    private let ioLock = NSLock()
    private var process: Process?
    private var stdinHandle: FileHandle?
    private var nextReqID: Int = 1
    private var pendingCallbacks: [String: (Result<[String: Any], Error>) -> Void] = [:]
    private var progressCallbacks: [String: (String, Int?, Int?) -> Void] = [:]
    private var segmentCallbacks: [String: (TranscriptSegment) -> Void] = [:]
    private var idleShutdownTimer: DispatchSourceTimer?
    private let timerQueue = DispatchQueue(label: "com.isozoom.localworker.timer", qos: .utility)

    init(baseDirectory: URL) {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("IsoZoom", isDirectory: true)
        try? FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)

        self.engineDirectory = appSupport.appendingPathComponent("local_engine", isDirectory: true)
        self.modelsDirectory = engineDirectory.appendingPathComponent("models", isDirectory: true)
        self.voiceprintsURL = appSupport.appendingPathComponent("voiceprints.json")
        self.sessionVoiceprintsURL = appSupport.appendingPathComponent("session_voiceprints.json")

        if let resURL = Bundle.main.resourceURL,
           FileManager.default.fileExists(atPath: resURL.appendingPathComponent("engine/local_asr_worker.py").path) {
            self.bootstrapScriptURL = resURL.appendingPathComponent("engine/bootstrap_local_engine.sh")
            self.workerScriptURL = resURL.appendingPathComponent("engine/local_asr_worker.py")
        } else {
            self.bootstrapScriptURL = baseDirectory.appendingPathComponent("engine/bootstrap_local_engine.sh")
            self.workerScriptURL = baseDirectory.appendingPathComponent("engine/local_asr_worker.py")
        }
    }

    var isBootstrappedOnDisk: Bool {
        let py = engineDirectory.appendingPathComponent(".venv/bin/python").path
        let stamp = engineDirectory.appendingPathComponent(".ready_v2").path
        let seg = modelsDirectory.appendingPathComponent("sherpa-onnx-pyannote-segmentation-3-0/model.onnx").path
        let emb = modelsDirectory.appendingPathComponent("3dspeaker_speech_eres2net_base_sv_zh-cn_3dspeaker_16k.onnx").path
        let fm = FileManager.default
        return fm.fileExists(atPath: stamp) &&
            fm.isExecutableFile(atPath: py) &&
            fm.fileExists(atPath: seg) &&
            fm.fileExists(atPath: emb)
    }

    /// Reads enrolled speakers directly from `voiceprints.json` in < 1 ms without spawning Python!
    func readEnrolledSpeakersFromDisk() -> [EnrolledSpeakerInfo] {
        guard let data = try? Data(contentsOf: voiceprintsURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        var list: [EnrolledSpeakerInfo] = []
        for (name, val) in obj {
            if let dict = val as? [String: Any], let samples = dict["samples"] as? Int {
                list.append(EnrolledSpeakerInfo(name: name, samples: max(1, samples)))
            } else if val is [Any] {
                list.append(EnrolledSpeakerInfo(name: name, samples: 1))
            }
        }
        return list.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Promotes a session speaker ("说话人 A") to a permanent voiceprint in `voiceprints.json` directly on disk (< 1 ms).
    func promoteSessionSpeakerOnDisk(sessionLabel: String, realName: String) throws -> [EnrolledSpeakerInfo] {
        let clean = realName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else {
            throw Self.err("说话人姓名不能为空")
        }
        guard let sessData = try? Data(contentsOf: sessionVoiceprintsURL),
              var sessMap = try? JSONSerialization.jsonObject(with: sessData) as? [String: [Double]],
              let vec = sessMap[sessionLabel], !vec.isEmpty else {
            throw Self.err("未找到 \(sessionLabel) 的声纹缓存（仅支持对本场本地识别出的未知说话人保存声纹）")
        }

        var bank: [String: Any] = [:]
        if let existingData = try? Data(contentsOf: voiceprintsURL),
           let parsed = try? JSONSerialization.jsonObject(with: existingData) as? [String: Any] {
            bank = parsed
        }

        if let existing = bank[clean] {
            let prevDict = existing as? [String: Any]
            guard let prevVec = (prevDict?["embedding"] ?? existing) as? [Double],
                  prevVec.count == vec.count else {
                throw Self.err("已存声纹格式不匹配，未合并")
            }
            let dot = zip(prevVec, vec).reduce(0.0) { $0 + $1.0 * $1.1 }
            let normProduct = sqrt(prevVec.reduce(0.0) { $0 + $1 * $1 } * vec.reduce(0.0) { $0 + $1 * $1 })
            guard normProduct > 0, dot / normProduct >= 0.45 else {
                throw Self.err("样本与「\(clean)」已存声纹不符，未合并。请检查姓名与录音。")
            }
            let sampleCount = max(1, (prevDict?["samples"] as? Int) ?? 1)
            let n = min(5, sampleCount)
            var merged = [Double](repeating: 0, count: vec.count)
            var normSq = 0.0
            for i in 0..<vec.count {
                merged[i] = (prevVec[i] * Double(n) + vec[i]) / Double(n + 1)
                normSq += merged[i] * merged[i]
            }
            let norm = max(1e-8, sqrt(normSq))
            for i in 0..<merged.count { merged[i] = (merged[i] / norm * 1_000_000).rounded() / 1_000_000 }
            bank[clean] = ["embedding": merged, "samples": sampleCount + 1]
        } else {
            bank[clean] = ["embedding": vec, "samples": 1]
        }

        try writeJSON0600(bank, to: voiceprintsURL)
        sessMap.removeValue(forKey: sessionLabel)
        try? writeJSON0600(sessMap, to: sessionVoiceprintsURL)

        // Notify live worker if currently running so subsequent live chunks use the new name immediately
        ioLock.lock()
        let running = process?.isRunning ?? false
        ioLock.unlock()
        if running {
            _ = try? sendCommandSync(["cmd": "list_speakers"], keepAliveForLive: true)
        }
        return readEnrolledSpeakersFromDisk()
    }

    func deleteEnrolledSpeakerOnDisk(name: String) throws -> [EnrolledSpeakerInfo] {
        if let existingData = try? Data(contentsOf: voiceprintsURL),
           var bank = try? JSONSerialization.jsonObject(with: existingData) as? [String: Any] {
            bank.removeValue(forKey: name)
            try writeJSON0600(bank, to: voiceprintsURL)
        }
        ioLock.lock()
        let running = process?.isRunning ?? false
        ioLock.unlock()
        if running {
            _ = try? sendCommandSync(["cmd": "list_speakers"], keepAliveForLive: true)
        }
        return readEnrolledSpeakersFromDisk()
    }

    private func writeJSON0600(_ obj: Any, to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url, options: .atomic)
        chmod(url.path, S_IRUSR | S_IWUSR)
    }

    /// Ensures `.venv`, ONNX speaker models, and Qwen3-ASR weights are downloaded via `bootstrap_local_engine.sh`.
    func ensureBootstrapped(modelRepo: String, onProgress: @escaping (String) -> Void) throws -> URL {
        let pyURL = engineDirectory.appendingPathComponent(".venv/bin/python")
        if isBootstrappedOnDisk {
            return pyURL
        }
        guard FileManager.default.fileExists(atPath: bootstrapScriptURL.path) else {
            throw Self.err("未找到本地引擎初始化脚本：\(bootstrapScriptURL.path)")
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/bash")
        proc.arguments = [bootstrapScriptURL.path, engineDirectory.path]
        var env = ProcessInfo.processInfo.environment
        env["ISOZOOM_QWEN_MODEL"] = modelRepo
        proc.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        var stderrTail = ""
        errPipe.fileHandleForReading.readabilityHandler = { fh in
            let d = fh.availableData
            if !d.isEmpty, let s = String(data: d, encoding: .utf8) {
                stderrTail = String((stderrTail + s).suffix(500))
            }
        }

        try proc.run()

        let outFH = outPipe.fileHandleForReading
        var lineBuf = ""
        while proc.isRunning {
            let chunk = outFH.availableData
            if chunk.isEmpty {
                Thread.sleep(forTimeInterval: 0.05)
                continue
            }
            if let str = String(data: chunk, encoding: .utf8) {
                lineBuf += str
                while let nl = lineBuf.firstIndex(of: "\n") {
                    let line = String(lineBuf[..<nl]).trimmingCharacters(in: .whitespacesAndNewlines)
                    lineBuf.removeSubrange(...nl)
                    if line.hasPrefix("PROGRESS:") {
                        onProgress(String(line.dropFirst("PROGRESS:".count)))
                    }
                }
            }
        }
        proc.waitUntilExit()
        errPipe.fileHandleForReading.readabilityHandler = nil

        if proc.terminationStatus != 0 || !FileManager.default.isExecutableFile(atPath: pyURL.path) {
            let detail = stderrTail.trimmingCharacters(in: .whitespacesAndNewlines)
            throw Self.err("初始化本地引擎失败（退出码 \(proc.terminationStatus)）：\(detail.isEmpty ? "请检查网络或 uv 安装" : detail)")
        }
        return pyURL
    }

    func ensureWorkerRunning(modelRepo: String, onProgress: @escaping (String) -> Void) throws {
        ioLock.lock()
        if let p = process, p.isRunning, stdinHandle != nil {
            cancelIdleTimerLocked()
            ioLock.unlock()
            return
        }
        ioLock.unlock()

        let pyURL = try ensureBootstrapped(modelRepo: modelRepo, onProgress: onProgress)

        ioLock.lock()
        if let p = process, p.isRunning, stdinHandle != nil {
            cancelIdleTimerLocked()
            ioLock.unlock()
            return
        }

        let proc = Process()
        proc.executableURL = pyURL
        proc.arguments = [workerScriptURL.path, modelsDirectory.path, voiceprintsURL.path, modelRepo]
        var env = ProcessInfo.processInfo.environment
        env["PYTHONUNBUFFERED"] = "1"
        proc.environment = env

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let readySem = DispatchSemaphore(value: 0)
        var readyOK = false
        var stderrText = ""

        errPipe.fileHandleForReading.readabilityHandler = { fh in
            let d = fh.availableData
            if !d.isEmpty, let s = String(data: d, encoding: .utf8) {
                stderrText = String((stderrText + s).suffix(600))
            }
        }

        proc.terminationHandler = { [weak self] _ in
            guard let self else { return }
            self.ioLock.lock()
            let callbacks = self.pendingCallbacks
            self.pendingCallbacks.removeAll()
            self.progressCallbacks.removeAll()
            self.segmentCallbacks.removeAll()
            self.process = nil
            self.stdinHandle = nil
            self.ioLock.unlock()
            if !readyOK {
                readySem.signal()
            }
            for (_, cb) in callbacks {
                cb(.failure(Self.err("本地语音推理进程意外退出")))
            }
        }

        try proc.run()
        self.process = proc
        self.stdinHandle = inPipe.fileHandleForWriting
        ioLock.unlock()

        // Background stdout JSON-line reader thread
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let fh = outPipe.fileHandleForReading
            var buffer = Data()
            let newline = UInt8(ascii: "\n")
            while true {
                let chunk = fh.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let idx = buffer.firstIndex(of: newline) {
                    let lineData = buffer.subdata(in: 0..<idx)
                    buffer.removeSubrange(0...idx)
                    guard !lineData.isEmpty,
                          let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                        continue
                    }
                    if (json["event"] as? String) == "ready" {
                        readyOK = true
                        readySem.signal()
                        continue
                    }
                    self?.dispatchWorkerJSON(json)
                }
            }
            errPipe.fileHandleForReading.readabilityHandler = nil
        }

        let waitRes = readySem.wait(timeout: .now() + 25.0)
        if waitRes == .timedOut || !readyOK {
            shutdownNow()
            throw Self.err("启动本地声纹与语音引擎超时：\(stderrText)")
        }
    }

    private func dispatchWorkerJSON(_ json: [String: Any]) {
        guard let reqID = json["id"] as? String, !reqID.isEmpty else { return }
        if let event = json["event"] as? String {
            ioLock.lock()
            let pCB = progressCallbacks[reqID]
            let sCB = segmentCallbacks[reqID]
            ioLock.unlock()

            if event == "progress", let txt = json["text"] as? String {
                pCB?(txt, json["index"] as? Int, json["total"] as? Int)
            } else if event == "segment",
                      let segDict = json["segment"] as? [String: Any],
                      let seg = Self.parseSegment(segDict) {
                sCB?(seg)
            }
            return
        }

        ioLock.lock()
        let cb = pendingCallbacks.removeValue(forKey: reqID)
        progressCallbacks.removeValue(forKey: reqID)
        segmentCallbacks.removeValue(forKey: reqID)
        ioLock.unlock()

        if (json["ok"] as? Bool) == true {
            cb?(.success(json))
        } else {
            let msg = (json["error"] as? String) ?? "本地转写未知错误"
            cb?(.failure(Self.err(msg)))
        }
    }

    func sendCommandSync(
        _ payload: [String: Any],
        keepAliveForLive: Bool,
        timeoutSeconds: TimeInterval = 3600,
        onProgress: ((String, Int?, Int?) -> Void)? = nil,
        onSegment: ((TranscriptSegment) -> Void)? = nil
    ) throws -> [String: Any] {
        let sem = DispatchSemaphore(value: 0)
        var outcome: Result<[String: Any], Error> = .failure(Self.err("请求未完成"))

        ioLock.lock()
        guard let fh = stdinHandle, let proc = process, proc.isRunning else {
            ioLock.unlock()
            throw Self.err("本地引擎未运行")
        }
        cancelIdleTimerLocked()
        let reqID = "r\(nextReqID)"
        nextReqID += 1
        var msg = payload
        msg["id"] = reqID
        pendingCallbacks[reqID] = { res in
            outcome = res
            sem.signal()
        }
        if let onProgress {
            progressCallbacks[reqID] = onProgress
        }
        if let onSegment {
            segmentCallbacks[reqID] = onSegment
        }
        let lineData = try JSONSerialization.data(withJSONObject: msg)
        fh.write(lineData)
        fh.write(Data([UInt8(ascii: "\n")]))
        ioLock.unlock()

        if sem.wait(timeout: .now() + timeoutSeconds) == .timedOut {
            ioLock.lock()
            pendingCallbacks.removeValue(forKey: reqID)
            progressCallbacks.removeValue(forKey: reqID)
            segmentCallbacks.removeValue(forKey: reqID)
            ioLock.unlock()
            throw Self.err("本地语音识别响应超时")
        }

        if !keepAliveForLive {
            scheduleIdleShutdown(after: 90.0)
        }
        return try outcome.get()
    }

    func scheduleIdleShutdown(after seconds: TimeInterval) {
        ioLock.lock()
        cancelIdleTimerLocked()
        let timer = DispatchSource.makeTimerSource(queue: timerQueue)
        timer.schedule(deadline: .now() + seconds)
        timer.setEventHandler { [weak self] in
            self?.shutdownNow()
        }
        idleShutdownTimer = timer
        timer.resume()
        ioLock.unlock()
    }

    private func cancelIdleTimerLocked() {
        idleShutdownTimer?.cancel()
        idleShutdownTimer = nil
    }

    func shutdownNow() {
        ioLock.lock()
        cancelIdleTimerLocked()
        let proc = process
        let fh = stdinHandle
        process = nil
        stdinHandle = nil
        ioLock.unlock()

        if let fh {
            if let bye = try? JSONSerialization.data(withJSONObject: ["id": "bye", "cmd": "shutdown"]) {
                try? fh.write(contentsOf: bye)
                try? fh.write(contentsOf: Data([UInt8(ascii: "\n")]))
            }
            try? fh.close()
        }
        if let proc, proc.isRunning {
            proc.terminate()
        }
    }

    static func parseSegment(_ dict: [String: Any]) -> TranscriptSegment? {
        guard let txt = dict["text"] as? String, !txt.isEmpty else { return nil }
        let start = (dict["start"] as? Double) ?? 0
        let end = (dict["end"] as? Double) ?? (start + 1.0)
        let spk = dict["speaker"] as? String
        let enrolled = (dict["is_enrolled"] as? Bool) ?? false
        return TranscriptSegment(
            startTime: start,
            endTime: end,
            speaker: spk,
            isEnrolledSpeaker: enrolled,
            text: txt
        )
    }

    private static func err(_ msg: String) -> NSError {
        NSError(domain: "IsoZoom.LocalASR", code: -1, userInfo: [NSLocalizedDescriptionKey: msg])
    }
}

/// The recorder writes 48 kHz PCM. Keep partial triples across callbacks so the
/// live transcript stays on the recording clock even for 256/512-frame buffers.
struct LiveMonoDownsampler {
    private var partialSum: Float = 0
    private var partialCount = 0

    mutating func convert(_ buffer: AVAudioPCMBuffer) -> [Int16] {
        guard buffer.format.sampleRate == 48_000, !buffer.format.isInterleaved,
              let channels = buffer.floatChannelData else { return [] }
        let left = channels[0]
        let right = buffer.format.channelCount > 1 ? channels[1] : left
        let frames = Int(buffer.frameLength)
        var result: [Int16] = []
        result.reserveCapacity((frames + partialCount) / 3)
        for index in 0..<frames {
            partialSum += left[index] + right[index]
            partialCount += 1
            if partialCount == 3 {
                let sample = max(-1, min(1, partialSum / 6))
                result.append(Int16(sample * Float(Int16.max)))
                partialSum = 0
                partialCount = 0
            }
        }
        return result
    }
}

// MARK: - Main Transcription Engine

final class TranscriptionEngine: @unchecked Sendable {
    static let sampleRate: Int = 16_000

    private let configFileURL: URL
    private let localBridge: LocalPythonBridge
    private let queue = DispatchQueue(label: "com.isozoom.transcription", qos: .utility)
    private let urlSession: URLSession

    var onSnapshotChanged: ((TranscriptionSnapshot) -> Void)?
    var onLog: ((String) -> Void)?

    // Accessed on `queue`
    private var config: TranscriptionConfig
    private var segments: [TranscriptSegment] = []
    private var absentSpeakers: Set<String> = []
    private var transcriptAudioURL: URL?
    private var transcriptSaved = false
    private var displayedSegments: [TranscriptSegment] {
        absentSpeakers.isEmpty ? segments : segments.map { $0.excluding(absentSpeakers) }
    }
    private var enrolledSpeakers: [EnrolledSpeakerInfo] = []
    private var activeRecordingURL: URL? = nil
    private var latestMarkdownURL: URL? = nil
    private var latestSRTURL: URL? = nil
    private var pendingLiveRequests: Int = 0
    private var isTranscribingFile: Bool = false
    private var isBootstrappingLocal: Bool = false
    private var bootstrapStatusText: String? = nil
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

    private static let vadFrameSamples = 1_600
    private static let maxPreRollSamples = 6_400
    private static let speechRMSThreshold: Float = 0.0035
    private static let minActiveSpeechFrames = 4
    private static let minSamplesBeforePauseCut = 16_000 * 26 / 10
    private static let pauseFramesToCut = 8
    private static let maxLiveChunkSamples = 16_000 * 12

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
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("IsoZoom", isDirectory: true)
        try? FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)

        // Prefer shared Application Support config if present so CLI & App share settings
        let localCfg = baseDirectory.appendingPathComponent("transcription_config.json")
        let sharedCfg = appSupport.appendingPathComponent("transcription_config.json")
        if FileManager.default.fileExists(atPath: localCfg.path) {
            self.configFileURL = localCfg
        } else {
            self.configFileURL = sharedCfg
        }

        self.localBridge = LocalPythonBridge(baseDirectory: baseDirectory)
        self.config = Self.loadConfig(from: self.configFileURL)
        self.enrolledSpeakers = self.localBridge.readEnrolledSpeakersFromDisk()

        let sessionCfg = URLSessionConfiguration.ephemeral
        sessionCfg.timeoutIntervalForRequest = 60
        sessionCfg.timeoutIntervalForResource = 120
        self.urlSession = URLSession(configuration: sessionCfg)
    }

    deinit {
        localBridge.shutdownNow()
    }

    func shutdown() {
        localBridge.shutdownNow()
    }

    // MARK: - Configuration & Voiceprint Management

    private static func loadConfig(from url: URL) -> TranscriptionConfig {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(TranscriptionConfig.self, from: data) else {
            return TranscriptionConfig()
        }
        return decoded
    }

    private func saveConfigLocked() {
        let dir = configFileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(config) else { return }
        try? data.write(to: configFileURL, options: .atomic)
        chmod(configFileURL.path, S_IRUSR | S_IWUSR)
    }

    func currentSnapshot() -> TranscriptionSnapshot {
        queue.sync {
            enrolledSpeakers = localBridge.readEnrolledSpeakersFromDisk()
            return makeSnapshotLocked()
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

    /// Manually triggers or verifies local MLX + 3D-Speaker environment setup with live UI progress.
    func setupLocalEngine(completion: ((Result<String, Error>) -> Void)? = nil) {
        let modelRepo = queue.sync { () -> String in
            isBootstrappingLocal = true
            bootstrapStatusText = "正在检查本地语音与声纹环境..."
            lastError = nil
            emitSnapshotLocked()
            return config.preset.isLocal ? config.model : TranscriptionProviderPreset.localMLX.defaultModel
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            do {
                _ = try self.localBridge.ensureBootstrapped(modelRepo: modelRepo) { [weak self] msg in
                    self?.queue.async {
                        self?.bootstrapStatusText = msg
                        self?.emitSnapshotLocked()
                    }
                }
                self.queue.async {
                    self.isBootstrappingLocal = false
                    self.bootstrapStatusText = nil
                    self.enrolledSpeakers = self.localBridge.readEnrolledSpeakersFromDisk()
                    self.emitSnapshotLocked()
                }
                DispatchQueue.main.async {
                    completion?(.success("本地 Qwen3-ASR + 3D-Speaker 声纹引擎已就绪"))
                }
            } catch {
                self.queue.async {
                    self.isBootstrappingLocal = false
                    self.bootstrapStatusText = nil
                    self.lastError = error.localizedDescription
                    self.emitSnapshotLocked()
                }
                DispatchQueue.main.async {
                    completion?(.failure(error))
                }
            }
        }
    }

    /// Renames an unknown session speaker (e.g. "说话人 A") to a real name, permanently saving their voiceprint
    /// and updating all matching lines in the current transcript & `.md`/`.srt` files immediately.
    func promoteSessionSpeaker(sessionLabel: String, realName: String, completion: ((Result<Void, Error>) -> Void)? = nil) {
        let cleanName = realName.trimmingCharacters(in: .whitespacesAndNewlines)
        queue.async { [weak self] in
            guard let self else { return }
            do {
                guard !self.absentSpeakers.contains(cleanName) else {
                    throw Self.makeError("「\(cleanName)」已标记为本场缺席，请先在声纹库中恢复。")
                }
                let updatedList = try self.localBridge.promoteSessionSpeakerOnDisk(
                    sessionLabel: sessionLabel,
                    realName: cleanName
                )
                self.enrolledSpeakers = updatedList
                for i in self.segments.indices where self.segments[i].speaker == sessionLabel {
                    self.segments[i].speaker = cleanName
                    self.segments[i].isEnrolledSpeaker = true
                }
                if let url = self.transcriptAudioURL {
                    self.writeTranscriptFilesLocked(for: url)
                }
                self.emitSnapshotLocked()
                DispatchQueue.main.async { completion?(.success(())) }
            } catch {
                self.lastError = error.localizedDescription
                self.emitSnapshotLocked()
                DispatchQueue.main.async { completion?(.failure(error)) }
            }
        }
    }

    /// Extracts and saves a reusable speaker voiceprint from any `.wav` / `.m4a` / `.mp3` sample file.
    func enrollSpeaker(name: String, audioURL: URL, completion: @escaping (Result<[EnrolledSpeakerInfo], Error>) -> Void) {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else {
            completion(.failure(Self.makeError("请输入说话人姓名")))
            return
        }
        let modelRepo = queue.sync { () -> String in
            isBootstrappingLocal = !localBridge.isBootstrappedOnDisk
            if isBootstrappingLocal {
                bootstrapStatusText = "首次使用正在初始化本地声纹引擎..."
            }
            lastError = nil
            emitSnapshotLocked()
            return config.preset.isLocal ? config.model : TranscriptionProviderPreset.localMLX.defaultModel
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let tmpWAV = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("isozoom_enroll_\(UUID().uuidString).wav")
            defer { try? FileManager.default.removeItem(at: tmpWAV) }

            do {
                try Self.decodeAudioFileTo16kMonoWAV(sourceURL: audioURL, destinationWAV: tmpWAV)
                try self.localBridge.ensureWorkerRunning(modelRepo: modelRepo) { [weak self] msg in
                    self?.queue.async {
                        self?.bootstrapStatusText = msg
                        self?.emitSnapshotLocked()
                    }
                }
                _ = try self.localBridge.sendCommandSync(
                    ["cmd": "enroll_speaker", "name": cleanName, "wav_path": tmpWAV.path],
                    keepAliveForLive: self.queue.sync { self.activeRecordingURL != nil },
                    timeoutSeconds: 60
                )
                let list = self.localBridge.readEnrolledSpeakersFromDisk()
                self.queue.async {
                    self.isBootstrappingLocal = false
                    self.bootstrapStatusText = nil
                    self.enrolledSpeakers = list
                    self.emitSnapshotLocked()
                }
                DispatchQueue.main.async { completion(.success(list)) }
            } catch {
                self.queue.async {
                    self.isBootstrappingLocal = false
                    self.bootstrapStatusText = nil
                    self.lastError = error.localizedDescription
                    self.emitSnapshotLocked()
                }
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }

    func deleteEnrolledSpeaker(name: String) {
        queue.async { [weak self] in
            guard let self else { return }
            if let list = try? self.localBridge.deleteEnrolledSpeakerOnDisk(name: name) {
                self.enrolledSpeakers = list
                self.emitSnapshotLocked()
            }
        }
    }

    /// Apply a reversible correction to this transcript only, including queued
    /// live chunks. Never reassign these turns to the runner-up in the bank.
    func setSpeakerAbsent(_ name: String, absent: Bool) {
        queue.async { [weak self] in
            guard let self, let url = self.transcriptAudioURL, !self.isTranscribingFile else { return }
            if absent {
                self.absentSpeakers.insert(name)
            } else {
                self.absentSpeakers.remove(name)
            }
            if self.transcriptSaved {
                self.writeTranscriptFilesLocked(for: url)
            }
            self.emitSnapshotLocked()
        }
    }

    // MARK: - Real-Time Live Recording Session

    func beginLiveSession(recordingURL: URL) {
        queue.async { [weak self] in
            guard let self else { return }
            self.sessionGeneration &+= 1
            let gen = self.sessionGeneration
            self.activeRecordingURL = recordingURL
            self.transcriptAudioURL = recordingURL
            self.transcriptSaved = false
            self.absentSpeakers.removeAll()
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
            self.enrolledSpeakers = self.localBridge.readEnrolledSpeakersFromDisk()
            let cfg = self.config
            self.emitSnapshotLocked()

            // Pre-warm local worker in background when live transcription is enabled so first sentence has zero cold-start lag
            if cfg.liveEnabled && cfg.preset.isLocal {
                DispatchQueue.global(qos: .utility).async { [weak self] in
                    guard let self else { return }
                    do {
                        try self.localBridge.ensureWorkerRunning(modelRepo: cfg.model) { [weak self] msg in
                            self?.queue.async {
                                self?.isBootstrappingLocal = true
                                self?.bootstrapStatusText = msg
                                self?.emitSnapshotLocked()
                            }
                        }
                        _ = try? self.localBridge.sendCommandSync(
                            ["cmd": "reset_session", "preload_model": cfg.model],
                            keepAliveForLive: true,
                            timeoutSeconds: 120
                        )
                        self.queue.async {
                            if self.sessionGeneration == gen {
                                self.isBootstrappingLocal = false
                                self.bootstrapStatusText = nil
                                self.emitSnapshotLocked()
                            }
                        }
                    } catch {
                        self.queue.async {
                            self.isBootstrappingLocal = false
                            self.bootstrapStatusText = nil
                            self.lastError = error.localizedDescription
                            self.emitSnapshotLocked()
                        }
                    }
                }
            }
        }
    }

    func ingestLivePCM16kMono(_ samples: [Int16]) {
        guard !samples.isEmpty else { return }
        queue.async { [weak self] in
            guard let self else { return }
            guard let recURL = self.activeRecordingURL else { return }
            guard self.config.liveEnabled, self.config.isConfigured else {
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
                } else {
                    if !self.segments.isEmpty && self.config.autoSaveFiles {
                        self.writeTranscriptFilesLocked(for: targetURL)
                    }
                    self.localBridge.scheduleIdleShutdown(after: 90.0)
                }
            } else {
                self.localBridge.scheduleIdleShutdown(after: 90.0)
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
                localBridge.scheduleIdleShutdown(after: 90.0)
                emitSnapshotLocked()
            }
            return
        }

        isProcessingLiveJob = true
        let job = liveJobQueue.removeFirst()
        pendingLiveRequests = liveJobQueue.count + 1
        let cfg = config
        let contextTail = recentContextPromptLocked()
        let keepAlive = activeRecordingURL != nil || !liveJobQueue.isEmpty
        emitSnapshotLocked()

        Task { [weak self] in
            guard let self else { return }
            let result: Result<[TranscriptSegment], Error>
            if cfg.preset.isLocal {
                result = self.runLocalLiveChunk(job: job, config: cfg, keepAlive: keepAlive)
            } else {
                result = await self.requestCloudTranscription(
                    samples16kMono: job.samples,
                    chunkStartOffset: job.startSec,
                    chunkEndOffset: job.endSec,
                    config: cfg,
                    contextTail: contextTail
                )
            }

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

    private func runLocalLiveChunk(
        job: LiveChunkJob,
        config: TranscriptionConfig,
        keepAlive: Bool
    ) -> Result<[TranscriptSegment], Error> {
        let tmpWAV = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("isozoom_live_\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tmpWAV) }

        do {
            let wavData = Self.encodeWAV16kMono(samples: job.samples)
            try wavData.write(to: tmpWAV)
            try localBridge.ensureWorkerRunning(modelRepo: config.model) { [weak self] msg in
                self?.queue.async {
                    self?.isBootstrappingLocal = true
                    self?.bootstrapStatusText = msg
                    self?.emitSnapshotLocked()
                }
            }
            queue.async { [weak self] in
                if self?.isBootstrappingLocal == true {
                    self?.isBootstrappingLocal = false
                    self?.bootstrapStatusText = nil
                    self?.emitSnapshotLocked()
                }
            }
            let resp = try localBridge.sendCommandSync(
                [
                    "cmd": "transcribe_live_chunk",
                    "wav_path": tmpWAV.path,
                    "chunk_start": job.startSec,
                    "chunk_end": job.endSec,
                    "language": config.language,
                    "hotwords": config.hotwords,
                    "model": config.model
                ],
                keepAliveForLive: keepAlive,
                timeoutSeconds: 60
            )
            let rawList = (resp["segments"] as? [[String: Any]]) ?? []
            return .success(rawList.compactMap(LocalPythonBridge.parseSegment))
        } catch {
            return .failure(error)
        }
    }

    // MARK: - Batch File Transcription (Local Diarization+Voiceprint OR Cloud Chunked)

    func transcribeFile(
        at audioURL: URL,
        progressHandler: ((Int, Int, TranscriptSegment?) -> Void)? = nil,
        completion: ((Result<(mdURL: URL, srtURL: URL, segments: [TranscriptSegment]), Error>) -> Void)? = nil
    ) {
        let cfgResult = queue.sync { () -> Result<TranscriptionConfig, Error> in
            if isTranscribingFile {
                return .failure(Self.makeError("已有正在进行的音频文件转写任务，请稍候。"))
            }
            guard config.isConfigured else {
                return .failure(Self.makeError("请先在「引擎设置」中填写云端 API Key，或切换为免费的「本地 Qwen3-ASR + 实名声纹」模式。"))
            }
            isTranscribingFile = true
            fileProgressText = "正在解析音频..."
            lastError = nil
            segments.removeAll()
            activeRecordingURL = nil
            transcriptAudioURL = audioURL
            transcriptSaved = false
            absentSpeakers.removeAll()
            latestMarkdownURL = Self.outputURL(for: audioURL, ext: "md")
            latestSRTURL = Self.outputURL(for: audioURL, ext: "srt")
            emitSnapshotLocked()
            return .success(config)
        }

        switch cfgResult {
        case .failure(let err):
            completion?(.failure(err))
        case .success(let activeConfig):
            if activeConfig.preset.isLocal {
                runLocalBatchFileTranscription(
                    audioURL: audioURL,
                    config: activeConfig,
                    progressHandler: progressHandler,
                    completion: completion
                )
            } else {
                runCloudBatchFileTranscription(
                    audioURL: audioURL,
                    config: activeConfig,
                    progressHandler: progressHandler,
                    completion: completion
                )
            }
        }
    }

    private func runLocalBatchFileTranscription(
        audioURL: URL,
        config: TranscriptionConfig,
        progressHandler: ((Int, Int, TranscriptSegment?) -> Void)?,
        completion: ((Result<(mdURL: URL, srtURL: URL, segments: [TranscriptSegment]), Error>) -> Void)?
    ) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let tmpWAV = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("isozoom_batch_\(UUID().uuidString).wav")
            defer { try? FileManager.default.removeItem(at: tmpWAV) }

            do {
                self.queue.async {
                    self.fileProgressText = "正在解码音频为 16kHz 波形..."
                    self.emitSnapshotLocked()
                }
                try Self.decodeAudioFileTo16kMonoWAV(sourceURL: audioURL, destinationWAV: tmpWAV)

                try self.localBridge.ensureWorkerRunning(modelRepo: config.model) { [weak self] msg in
                    self?.queue.async {
                        self?.isBootstrappingLocal = true
                        self?.bootstrapStatusText = msg
                        self?.fileProgressText = msg
                        self?.emitSnapshotLocked()
                    }
                }
                self.queue.async {
                    self.isBootstrappingLocal = false
                    self.bootstrapStatusText = nil
                    self.emitSnapshotLocked()
                }

                var streamedSegments: [TranscriptSegment] = []
                var lastIdx = 0
                var lastTotal = 1

                let resp = try self.localBridge.sendCommandSync(
                    [
                        "cmd": "transcribe_file",
                        "wav_path": tmpWAV.path,
                        "language": config.language,
                        "hotwords": config.hotwords,
                        "model": config.model
                    ],
                    keepAliveForLive: false,
                    timeoutSeconds: 7200,
                    onProgress: { [weak self] text, idx, total in
                        if let idx, let total {
                            lastIdx = idx
                            lastTotal = total
                            progressHandler?(idx, total, nil)
                        }
                        self?.queue.async {
                            self?.fileProgressText = text
                            self?.emitSnapshotLocked()
                        }
                    },
                    onSegment: { [weak self] seg in
                        streamedSegments.append(seg)
                        progressHandler?(lastIdx, lastTotal, seg)
                        let snapSegs = streamedSegments
                        self?.queue.async {
                            guard let self else { return }
                            self.segments = snapSegs
                            self.writeTranscriptFilesLocked(for: audioURL)
                            self.emitSnapshotLocked()
                        }
                    }
                )

                let finalSegs: [TranscriptSegment]
                if !streamedSegments.isEmpty {
                    finalSegs = streamedSegments
                } else {
                    let rawList = (resp["segments"] as? [[String: Any]]) ?? []
                    finalSegs = rawList.compactMap(LocalPythonBridge.parseSegment)
                }

                if finalSegs.isEmpty {
                    throw Self.makeError("未在音频文件中检测到有效人声片段。")
                }

                let mdURL = Self.outputURL(for: audioURL, ext: "md")
                let srtURL = Self.outputURL(for: audioURL, ext: "srt")
                self.queue.async {
                    self.segments = finalSegs
                    self.writeTranscriptFilesLocked(for: audioURL)
                    self.isTranscribingFile = false
                    self.fileProgressText = nil
                    self.lastError = nil
                    self.latestMarkdownURL = mdURL
                    self.latestSRTURL = srtURL
                    self.enrolledSpeakers = self.localBridge.readEnrolledSpeakersFromDisk()
                    self.emitSnapshotLocked()
                }
                completion?(.success((mdURL: mdURL, srtURL: srtURL, segments: finalSegs)))
            } catch {
                self.queue.async {
                    self.isBootstrappingLocal = false
                    self.bootstrapStatusText = nil
                    self.isTranscribingFile = false
                    self.fileProgressText = nil
                    self.lastError = error.localizedDescription
                    self.emitSnapshotLocked()
                }
                completion?(.failure(error))
            }
        }
    }

    private func runCloudBatchFileTranscription(
        audioURL: URL,
        config activeConfig: TranscriptionConfig,
        progressHandler: ((Int, Int, TranscriptSegment?) -> Void)?,
        completion: ((Result<(mdURL: URL, srtURL: URL, segments: [TranscriptSegment]), Error>) -> Void)?
    ) {
        Task { [weak self] in
            guard let self else { return }
            do {
                let chunks = try Self.extractSpeechChunksFromFile(url: audioURL)
                if chunks.isEmpty {
                    throw Self.makeError("未在音频文件中检测到有效人声片段。")
                }

                var allSegments: [TranscriptSegment] = []
                let basePrompt = [activeConfig.hotwords, activeConfig.prompt]
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .joined(separator: "；")

                for (idx, chunk) in chunks.enumerated() {
                    self.queue.async { [weak self] in
                        guard let self else { return }
                        self.fileProgressText = "正在转写 \(idx + 1)/\(chunks.count)（\(TranscriptSegment.formatClock(chunk.startSec))）..."
                        self.emitSnapshotLocked()
                    }
                    progressHandler?(idx + 1, chunks.count, nil)

                    let tail = Self.buildContextTail(from: allSegments, customPrompt: basePrompt)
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
                completion?(.success((mdURL: mdURL, srtURL: srtURL, segments: finalSegments)))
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

    // MARK: - Connection / Local Readiness Test

    func testConnection(completion: @escaping (Result<String, Error>) -> Void) {
        let cfg = queue.sync { config }
        if cfg.preset.isLocal {
            setupLocalEngine(completion: completion)
            return
        }

        guard cfg.isConfigured else {
            completion(.failure(Self.makeError("请先填写 API Key、Base URL 和模型名称。")))
            return
        }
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
                    completion(.success("连接成功！云端接口与模型（\(cfg.model)）工作正常"))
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

    // MARK: - Audio Decoding, Chunking & WAV Encoding

    /// Streaming CoreAudio decoder: converts any `.m4a` / `.mp3` / `.wav` / `.aac` directly into a 16 kHz mono Int16 WAV
    /// file on disk without requiring external `ffmpeg`.
    static func decodeAudioFileTo16kMonoWAV(sourceURL: URL, destinationWAV: URL) throws {
        let srcFile = try AVAudioFile(forReading: sourceURL)
        let srcFormat = srcFile.processingFormat
        guard let dstFloatFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(sampleRate),
            channels: 1,
            interleaved: false
        ), let converter = AVAudioConverter(from: srcFormat, to: dstFloatFormat) else {
            throw makeError("无法创建 16kHz 音频解码器：\(sourceURL.lastPathComponent)")
        }

        var pcmSamples: [Int16] = []
        let estFrames = Int(Double(srcFile.length) * Double(sampleRate) / max(1.0, srcFormat.sampleRate)) + 1024
        pcmSamples.reserveCapacity(max(16_000, estFrames))

        guard let inBuf = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: 32_768),
              let outBuf = AVAudioPCMBuffer(pcmFormat: dstFloatFormat, frameCapacity: 16_384) else {
            throw makeError("无法分配音频解码缓冲区")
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
                    try srcFile.read(into: inBuf)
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
                let n = Int(outBuf.frameLength)
                for i in 0..<n {
                    let clamped = max(-1.0, min(1.0, ch[i]))
                    pcmSamples.append(Int16(clamped * Float(Int16.max)))
                }
            }

            if status == .endOfStream || status == .error || (reachedEOF && outBuf.frameLength == 0) {
                break
            }
        }

        let wavData = encodeWAV16kMono(samples: pcmSamples)
        try wavData.write(to: destinationWAV, options: .atomic)
    }

    private struct FileSpeechChunk {
        let startSec: TimeInterval
        let endSec: TimeInterval
        let samples: [Int16]
    }

    private static func extractSpeechChunksFromFile(url: URL) throws -> [FileSpeechChunk] {
        let file = try AVAudioFile(forReading: url)
        let srcFormat = file.processingFormat
        guard let dstFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(sampleRate),
            channels: 1,
            interleaved: false
        ), let converter = AVAudioConverter(from: srcFormat, to: dstFormat) else {
            throw makeError("无法为 \(url.lastPathComponent) 创建音频解码转换器")
        }

        let targetChunkSamples = sampleRate * 55
        let hardMaxChunkSamples = sampleRate * 85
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

            let longDeadAir = curTrailingSilence >= 80
            let naturalCut = curSamples.count >= targetChunkSamples && curTrailingSilence >= 4
            let hardCut = curSamples.count >= hardMaxChunkSamples
            if longDeadAir || naturalCut || hardCut {
                if longDeadAir && curSamples.count > sampleRate * 7 {
                    curSamples.removeLast(min(curSamples.count / 2, sampleRate * 6))
                }
                flushChunk()
            }
        }

        guard let inBuf = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: 32_768),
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
        appendU16(1)
        appendU16(1)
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

    // MARK: - Hallucination Filtering & Speaker-Attributed File Output (.md & .srt)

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
        let base = [config.hotwords, config.prompt]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "；")
        return Self.buildContextTail(from: segments, customPrompt: base)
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
        let segments = displayedSegments
        guard !segments.isEmpty else { return }
        let mdURL = Self.outputURL(for: audioURL, ext: "md")
        let srtURL = Self.outputURL(for: audioURL, ext: "srt")

        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let uniqueSpeakers = Set(segments.compactMap(\.speaker)).subtracting([TranscriptSegment.unconfirmed]).sorted()

        var md = "# Zoom 会议转写记录\n\n"
        md += "- **录音文件**：`\(audioURL.lastPathComponent)`\n"
        md += "- **生成时间**：\(df.string(from: Date()))\n"
        md += "- **转写引擎**：`\(config.model)`\n"
        if !uniqueSpeakers.isEmpty {
            md += "- **说话人标签（\(uniqueSpeakers.count) 个）**：\(uniqueSpeakers.joined(separator: "、"))\n"
        }
        md += "\n---\n\n"

        for seg in segments {
            if let spk = seg.speaker, !spk.isEmpty {
                md += "**[\(seg.formattedTimestamp)] \(spk)：** \(seg.text)\n\n"
            } else {
                md += "**[\(seg.formattedTimestamp)]** \(seg.text)\n\n"
            }
        }

        var srt = ""
        for (idx, seg) in segments.enumerated() {
            srt += "\(idx + 1)\n"
            srt += "\(TranscriptSegment.formatSRTTime(seg.startTime)) --> \(TranscriptSegment.formatSRTTime(seg.endTime))\n"
            if let spk = seg.speaker, !spk.isEmpty {
                srt += "[\(spk)] \(seg.text)\n\n"
            } else {
                srt += "\(seg.text)\n\n"
            }
        }

        do {
            try md.write(to: mdURL, atomically: true, encoding: .utf8)
            try srt.write(to: srtURL, atomically: true, encoding: .utf8)
            transcriptSaved = true
        } catch {
            lastError = "无法保存转写文件：\(error.localizedDescription)"
            return
        }
        latestMarkdownURL = mdURL
        latestSRTURL = srtURL
    }

    private func makeSnapshotLocked() -> TranscriptionSnapshot {
        TranscriptionSnapshot(
            config: config,
            isLiveActive: activeRecordingURL != nil && config.liveEnabled && config.isConfigured,
            isTranscribingFile: isTranscribingFile,
            isBootstrappingLocal: isBootstrappingLocal,
            localEngineReady: localBridge.isBootstrappedOnDisk,
            bootstrapStatusText: bootstrapStatusText,
            pendingChunkCount: pendingLiveRequests,
            fileProgressText: fileProgressText,
            segments: displayedSegments,
            enrolledSpeakers: enrolledSpeakers,
            absentSpeakers: absentSpeakers,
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
