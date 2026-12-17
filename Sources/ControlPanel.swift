import AppKit
import Combine
import SwiftUI

final class ControlPanelViewModel: ObservableObject {
    @Published var status = AudioEngineStatus()
    @Published var linkInput: String = ""
    @Published var chromeRunning: Bool = false
    @Published var autoRecordOnAudio: Bool = true
    @Published var autoStopOnMeetingEnd: Bool = true
    @Published var autoCloseChromeOnMeetingEnd: Bool = false
    @Published var autoStopSilenceTimeout: TimeInterval = 0
    @Published var mixOwnVoiceIntoRecording: Bool = true
    @Published var syncZoomMuteOnSpeak: Bool = true
    @Published var preferredMicUID: String = "auto"
    @Published var preferredMicMode: MicIsolationMode = .fakeSilenceOnly
    @Published var availableRealMics: [AudioDeviceInfo] = []
    @Published var recentRecordings: [URL] = []
    @Published var noticeMessage: String? = nil

    // Local & Cloud transcription state + voiceprint manager + inline engine settings
    @Published var transcription = TranscriptionSnapshot()
    @Published var showAPISettings: Bool = false
    @Published var showVoiceprintManager: Bool = false
    @Published var apiPreset: TranscriptionProviderPreset = .localMLX
    @Published var apiBaseURL: String = TranscriptionProviderPreset.localMLX.defaultBaseURL
    @Published var apiModel: String = TranscriptionProviderPreset.localMLX.defaultModel
    @Published var apiKey: String = ""
    @Published var apiLanguage: String = ""
    @Published var apiHotwords: String = ""
    @Published var apiPrompt: String = ""
    @Published var showAPIKeyPlaintext: Bool = false
    @Published var isTestingAPI: Bool = false
    @Published var apiTestMessage: String? = nil
    @Published var apiTestSucceeded: Bool = false
    @Published var didJustCopyTranscript: Bool = false

    let chromeManager: ChromeManager
    let audioEngine: AudioTapEngine

    init(chromeManager: ChromeManager, audioEngine: AudioTapEngine) {
        self.chromeManager = chromeManager
        self.audioEngine = audioEngine
        self.autoRecordOnAudio = audioEngine.autoRecordOnAudio
        self.autoStopOnMeetingEnd = audioEngine.autoStopOnMeetingEnd
        self.autoCloseChromeOnMeetingEnd = audioEngine.autoCloseChromeOnMeetingEnd
        self.autoStopSilenceTimeout = audioEngine.autoStopSilenceTimeout
        self.mixOwnVoiceIntoRecording = audioEngine.mixOwnVoiceIntoRecording
        self.syncZoomMuteOnSpeak = audioEngine.syncZoomMuteOnSpeak
        self.preferredMicUID = audioEngine.preferredMicUID
        self.preferredMicMode = chromeManager.preferredMicMode
        let initialSnap = audioEngine.transcriptionEngine.currentSnapshot()
        self.transcription = initialSnap
        syncFormFields(from: initialSnap.config)
        refreshAll()
    }

    private func syncFormFields(from cfg: TranscriptionConfig) {
        apiPreset = cfg.preset
        apiBaseURL = cfg.baseURL
        apiModel = cfg.model
        apiKey = cfg.apiKey
        apiLanguage = cfg.language
        apiHotwords = cfg.hotwords
        apiPrompt = cfg.prompt
    }

    func updateTranscription(_ snap: TranscriptionSnapshot) {
        if transcription != snap {
            let configChangedExternally = transcription.config != snap.config && !showAPISettings
            transcription = snap
            if configChangedExternally {
                syncFormFields(from: snap.config)
            }
        }
    }

    func refreshAll() {
        status = audioEngine.snapshotStatus()
        chromeRunning = chromeManager.isRunning
        autoRecordOnAudio = audioEngine.autoRecordOnAudio
        autoStopOnMeetingEnd = audioEngine.autoStopOnMeetingEnd
        autoCloseChromeOnMeetingEnd = audioEngine.autoCloseChromeOnMeetingEnd
        autoStopSilenceTimeout = audioEngine.autoStopSilenceTimeout
        mixOwnVoiceIntoRecording = audioEngine.mixOwnVoiceIntoRecording
        syncZoomMuteOnSpeak = audioEngine.syncZoomMuteOnSpeak
        preferredMicUID = audioEngine.preferredMicUID
        preferredMicMode = chromeManager.preferredMicMode
        availableRealMics = AudioDeviceDiscovery.realInputMicrophones()
        updateTranscription(audioEngine.transcriptionEngine.currentSnapshot())
        refreshRecentRecordings()
    }

    func update(status newStatus: AudioEngineStatus) {
        let wasRecording = status.isRecording
        let prevBH = status.blackHoleAvailable

        // Strict diff-gating: avoid emitting redundant SwiftUI objectWillChange notifications
        if status != newStatus { status = newStatus }
        let running = chromeManager.isRunning
        if chromeRunning != running { chromeRunning = running }
        if autoRecordOnAudio != audioEngine.autoRecordOnAudio { autoRecordOnAudio = audioEngine.autoRecordOnAudio }
        if autoStopOnMeetingEnd != audioEngine.autoStopOnMeetingEnd { autoStopOnMeetingEnd = audioEngine.autoStopOnMeetingEnd }
        if autoCloseChromeOnMeetingEnd != audioEngine.autoCloseChromeOnMeetingEnd { autoCloseChromeOnMeetingEnd = audioEngine.autoCloseChromeOnMeetingEnd }
        if autoStopSilenceTimeout != audioEngine.autoStopSilenceTimeout { autoStopSilenceTimeout = audioEngine.autoStopSilenceTimeout }
        if mixOwnVoiceIntoRecording != audioEngine.mixOwnVoiceIntoRecording { mixOwnVoiceIntoRecording = audioEngine.mixOwnVoiceIntoRecording }
        if syncZoomMuteOnSpeak != audioEngine.syncZoomMuteOnSpeak { syncZoomMuteOnSpeak = audioEngine.syncZoomMuteOnSpeak }
        if preferredMicUID != audioEngine.preferredMicUID { preferredMicUID = audioEngine.preferredMicUID }
        if preferredMicMode != chromeManager.preferredMicMode { preferredMicMode = chromeManager.preferredMicMode }

        if wasRecording && !newStatus.isRecording {
            refreshRecentRecordings()
        }
        if !prevBH && newStatus.blackHoleAvailable {
            chromeManager.preferredMicMode = .blackHoleSpeakable
            preferredMicMode = .blackHoleSpeakable
            availableRealMics = AudioDeviceDiscovery.realInputMicrophones()
            noticeMessage = "已检测到 BlackHole 2ch！重开一次隔离 Chrome 即可随时开麦发言"
        }
    }

    func refreshRecentRecordings() {
        recentRecordings = audioEngine.recordings.recent(limit: 5)
    }

    func pasteFromClipboard() {
        guard let clip = NSPasteboard.general.string(forType: .string) else { return }
        let trimmed = clip.trimmingCharacters(in: .whitespacesAndNewlines)
        if let converted = ZoomURLConverter.toWebClientURL(trimmed) {
            linkInput = converted
            noticeMessage = "已从剪贴板识别并转换为网页端链接"
        } else {
            linkInput = trimmed
        }
    }

    func joinMeetingInIsolatedChrome() {
        let raw = linkInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetURL = raw.isEmpty ? ZoomURLConverter.homeURL : (ZoomURLConverter.toWebClientURL(raw) ?? raw)
        if status.targetMode != .isolatedChrome {
            audioEngine.setTargetMode(.isolatedChrome)
        }
        audioEngine.resetManualStopFlag()
        audioEngine.setListeningIn(false)
        let result = chromeManager.launchOrOpen(urlString: targetURL)
        switch result {
        case .success:
            noticeMessage = "已在隔离 Chrome 打开，默认静音挂机"
            audioEngine.notifyChromeActivity()
            refreshAll()
        case .failure(let err):
            noticeMessage = "启动失败：\(err.localizedDescription)"
        }
    }

    func launchOrFocusChrome() {
        if chromeManager.isRunning {
            chromeManager.focusWindow()
        } else {
            audioEngine.resetManualStopFlag()
            audioEngine.setListeningIn(false)
            let res = chromeManager.launchOrOpen(urlString: ZoomURLConverter.homeURL)
            if case .failure(let err) = res {
                noticeMessage = "启动失败：\(err.localizedDescription)"
            }
        }
        audioEngine.notifyChromeActivity()
        refreshAll()
    }

    func hideChrome() {
        chromeManager.hideWindow()
    }

    func closeChrome() {
        audioEngine.stopRecording(manual: false)
        chromeManager.terminateIsolatedChrome()
        noticeMessage = "已关闭隔离 Chrome"
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            self?.refreshAll()
        }
    }

    func toggleListenIn() {
        audioEngine.toggleListeningIn()
    }

    func toggleSpeaking() {
        audioEngine.toggleSpeaking { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let nowSpeaking):
                self.noticeMessage = nowSpeaking
                    ? "已开麦发言（真实麦克风 → BlackHole 2ch），说完点「结束发言」即可恢复挂机"
                    : "已结束发言，彻底释放真实麦克风并恢复挂机"
            case .failure(let err):
                self.noticeMessage = "开麦失败：\(err.localizedDescription)"
            }
            self.refreshAll()
        }
    }

    func setMixOwnVoice(_ enabled: Bool) {
        audioEngine.mixOwnVoiceIntoRecording = enabled
        mixOwnVoiceIntoRecording = enabled
    }

    func setSyncZoomMuteOnSpeak(_ enabled: Bool) {
        audioEngine.syncZoomMuteOnSpeak = enabled
        syncZoomMuteOnSpeak = enabled
    }

    func setPreferredMicUID(_ uid: String) {
        audioEngine.preferredMicUID = uid
        preferredMicUID = uid
    }

    func setPreferredMicMode(_ mode: MicIsolationMode) {
        chromeManager.preferredMicMode = mode
        preferredMicMode = mode
        if chromeManager.isRunning {
            noticeMessage = "麦克风隔离模式已切换，点「关闭隔离 Chrome」后重新打开生效"
        }
    }

    func openBlackHoleInstaller() {
        if let pkg = ChromeManager.cachedBlackHoleInstallerURL() {
            NSWorkspace.shared.open(pkg)
            noticeMessage = "已打开 BlackHole 2ch 官方安装向导，装完后点「刷新检测」即可"
        } else if let url = URL(string: "https://existential.audio/blackhole/") {
            NSWorkspace.shared.open(url)
            noticeMessage = "已在浏览器打开 BlackHole 官网，也可在终端运行 brew install --cask blackhole-2ch"
        }
    }

    func refreshAudioDevices() {
        availableRealMics = AudioDeviceDiscovery.realInputMicrophones()
        if AudioDeviceDiscovery.isBlackHoleAvailable {
            chromeManager.preferredMicMode = .blackHoleSpeakable
        }
        audioEngine.refreshAudioDeviceCache()
        refreshAll()
    }

    func toggleRecording() {
        audioEngine.toggleRecording()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.refreshRecentRecordings()
        }
    }

    func setAutoRecord(_ enabled: Bool) {
        audioEngine.autoRecordOnAudio = enabled
        autoRecordOnAudio = enabled
    }

    func setAutoStopOnMeetingEnd(_ enabled: Bool) {
        audioEngine.autoStopOnMeetingEnd = enabled
        autoStopOnMeetingEnd = enabled
    }

    func setAutoCloseChromeOnMeetingEnd(_ enabled: Bool) {
        audioEngine.autoCloseChromeOnMeetingEnd = enabled
        autoCloseChromeOnMeetingEnd = enabled
    }

    func setAutoStopSilenceTimeout(_ seconds: TimeInterval) {
        audioEngine.autoStopSilenceTimeout = seconds
        autoStopSilenceTimeout = seconds
    }

    func setTargetMode(_ mode: TargetMode) {
        audioEngine.setTargetMode(mode)
    }

    func openRecordingsFolder() {
        NSWorkspace.shared.open(audioEngine.recordings.directory)
    }

    func openFile(_ url: URL) {
        NSWorkspace.shared.open(url)
    }

    func openAudioPermissionSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture") {
            NSWorkspace.shared.open(url)
        } else if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Transcription Controls

    func setLiveTranscriptionEnabled(_ enabled: Bool) {
        audioEngine.transcriptionEngine.updateConfig { cfg in
            cfg.liveEnabled = enabled
        }
        if enabled && !transcription.config.isConfigured {
            showAPISettings = true
            apiTestMessage = "填入 API Key 后即可在挂机录音时实时滚动会议文字"
            apiTestSucceeded = false
        }
    }

    func selectAPIPreset(_ preset: TranscriptionProviderPreset) {
        apiPreset = preset
        if preset != .custom {
            apiBaseURL = preset.defaultBaseURL
            apiModel = preset.defaultModel
        } else if apiBaseURL.hasPrefix("local://") {
            apiBaseURL = TranscriptionProviderPreset.custom.defaultBaseURL
            apiModel = TranscriptionProviderPreset.custom.defaultModel
        }
        apiTestMessage = nil
        persistAPIFields()
    }

    func persistAPIFields() {
        let preset = apiPreset
        let baseURL = apiBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = apiModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let language = apiLanguage
        let hotwords = apiHotwords.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt = apiPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        audioEngine.transcriptionEngine.updateConfig { cfg in
            cfg.preset = preset
            cfg.baseURL = preset.isLocal ? preset.defaultBaseURL : (baseURL.isEmpty ? preset.defaultBaseURL : baseURL)
            cfg.model = model.isEmpty ? preset.defaultModel : model
            cfg.apiKey = key
            cfg.language = language
            cfg.hotwords = hotwords
            cfg.prompt = prompt
        }
    }

    func saveAndTestAPIConnection() {
        persistAPIFields()
        isTestingAPI = true
        apiTestMessage = apiPreset.isLocal
            ? "正在检查并初始化本地 Qwen3-ASR 与 3D-Speaker 声纹模型（首次约需 30-60 秒）..."
            : "正在验证云端 API 接口连通性..."
        apiTestSucceeded = false
        audioEngine.transcriptionEngine.testConnection { [weak self] result in
            guard let self else { return }
            self.isTestingAPI = false
            switch result {
            case .success(let msg):
                self.apiTestSucceeded = true
                self.apiTestMessage = msg
            case .failure(let err):
                self.apiTestSucceeded = false
                self.apiTestMessage = err.localizedDescription
            }
        }
    }

    func transcribeAudioURL(_ url: URL) {
        persistAPIFields()
        let snap = audioEngine.transcriptionEngine.currentSnapshot()
        guard snap.config.isConfigured else {
            showAPISettings = true
            apiTestSucceeded = false
            apiTestMessage = "请先填写云端 API Key 后再执行转写"
            return
        }
        audioEngine.transcriptionEngine.transcribeFile(at: url, completion: { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                switch result {
                case .success(let out):
                    self.noticeMessage = "转写完成：已保存 \(out.mdURL.lastPathComponent) 与 .srt"
                case .failure(let err):
                    self.noticeMessage = "转写失败：\(err.localizedDescription)"
                }
                self.refreshRecentRecordings()
            }
        })
    }

    func pickAndTranscribeAudioFile() {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.title = "选择要转写的会议录音文件"
        panel.directoryURL = audioEngine.recordings.directory
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.audiovisualContent, .audio, .mpeg4Audio, .wav, .mp3]
        if panel.runModal() == .OK, let url = panel.url {
            transcribeAudioURL(url)
        }
    }

    var canCopyTranscript: Bool {
        !transcription.segments.isEmpty || resolvedLatestMarkdownURL() != nil
    }

    @discardableResult
    func copyFullTranscript() -> Bool {
        let lines = transcription.segments.map { seg -> String in
            if let spk = seg.speaker, !spk.isEmpty {
                return "[\(seg.formattedTimestamp)] \(spk): \(seg.text)"
            }
            return "[\(seg.formattedTimestamp)] \(seg.text)"
        }
        if !lines.isEmpty {
            let full = lines.joined(separator: "\n")
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(full, forType: .string)
            noticeMessage = "已复制当前全部 \(lines.count) 条转写内容到剪贴板"
            flashCopiedState()
            return true
        }
        if let mdURL = resolvedLatestMarkdownURL(),
           let mdContent = try? String(contentsOf: mdURL, encoding: .utf8),
           !mdContent.isEmpty {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(mdContent, forType: .string)
            noticeMessage = "已复制最近转写文稿（\(mdURL.lastPathComponent)）到剪贴板"
            flashCopiedState()
            return true
        }
        return false
    }

    private func flashCopiedState() {
        didJustCopyTranscript = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.didJustCopyTranscript = false
        }
    }

    func promptRenameSessionSpeaker(_ sessionLabel: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "识别并记住「\(sessionLabel)」的声纹"
        alert.informativeText = "输入该参会人的真实姓名（如：Feishi Wang 或 飞驰）。\n保存后不仅会将当前文稿中的「\(sessionLabel)」全部替换为真名，还会将其声纹特征永久存入本地声纹库，以后开会自动认出！"
        alert.addButton(withTitle: "保存声纹并替换")
        alert.addButton(withTitle: "取消")

        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        input.placeholderString = "输入姓名（例如：Pingyue Zhang）"
        alert.accessoryView = input
        alert.window.initialFirstResponder = input

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let newName = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newName.isEmpty else { return }

        audioEngine.transcriptionEngine.promoteSessionSpeaker(sessionLabel: sessionLabel, realName: newName) { [weak self] res in
            switch res {
            case .success:
                self?.noticeMessage = "已记住「\(newName)」的声纹，后续会议将自动实名识别"
            case .failure(let err):
                self?.noticeMessage = "保存声纹失败：\(err.localizedDescription)"
            }
        }
    }

    func promptEnrollVoiceprintFromFile() {
        NSApp.activate(ignoringOtherApps: true)
        let nameAlert = NSAlert()
        nameAlert.messageText = "从音频样本注册成员声纹"
        nameAlert.informativeText = "先输入成员姓名，下一步选择一段该成员单独说话 5–20 秒的录音（支持 .m4a / .wav / .mp3）。同名样本通过一致性检查后才会合并。"
        nameAlert.addButton(withTitle: "下一步：选择音频...")
        nameAlert.addButton(withTitle: "取消")

        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        input.placeholderString = "成员姓名（例如：Feishi Wang）"
        nameAlert.accessoryView = input
        nameAlert.window.initialFirstResponder = input

        guard nameAlert.runModal() == .alertFirstButtonReturn else { return }
        let name = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }

        let panel = NSOpenPanel()
        panel.title = "选择「\(name)」的声音样本文件"
        panel.directoryURL = audioEngine.recordings.directory
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.audiovisualContent, .audio, .mpeg4Audio, .wav, .mp3]
        guard panel.runModal() == .OK, let url = panel.url else { return }

        noticeMessage = "正在提取「\(name)」的声纹特征..."
        audioEngine.transcriptionEngine.enrollSpeaker(name: name, audioURL: url) { [weak self] res in
            switch res {
            case .success(let list):
                self?.noticeMessage = "已成功录入「\(name)」的声纹（当前声纹库共 \(list.count) 人）"
            case .failure(let err):
                self?.noticeMessage = "录入声纹失败：\(err.localizedDescription)"
            }
        }
    }

    func removeVoiceprint(_ name: String) {
        audioEngine.transcriptionEngine.deleteEnrolledSpeaker(name: name)
        noticeMessage = "已移除「\(name)」的声纹"
    }

    func clearLiveTranscriptView() {
        audioEngine.transcriptionEngine.clearTranscript()
    }

    func resolvedLatestMarkdownURL() -> URL? {
        if let url = transcription.latestMarkdownURL, FileManager.default.fileExists(atPath: url.path) {
            return url
        }
        if let latestAudio = recentRecordings.first {
            let candidate = TranscriptionEngine.outputURL(for: latestAudio, ext: "md")
            if FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }
}

struct ControlPanelView: View {
    @ObservedObject var vm: ControlPanelViewModel

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 12) {
                headerSection
                joinCard
                speakCard
                audioControlCard
                transcriptionCard
                targetAndFilesSection
                footerHint
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minWidth: 488, idealWidth: 488, maxWidth: 560, minHeight: 580, idealHeight: 720, maxHeight: 900)
    }

    private var headerSection: some View {
        HStack(alignment: .center, spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(statusAccentColor.opacity(0.16))
                    .frame(width: 38, height: 38)
                Image(systemName: statusIconName)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(statusAccentColor)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("IsoZoom")
                    .font(.system(size: 16, weight: .bold))
                Text(statusSummaryText)
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                if vm.status.targetMode == .isolatedChrome && vm.status.isRecording &&
                    vm.autoStopOnMeetingEnd && vm.status.meetingState == .cdpUnavailable {
                    Label("会议检测未连接，请在会后手动停止录音", systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.orange)
                }
            }

            Spacer()

            Text(statusBadgeText)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(statusAccentColor.opacity(0.16))
                .foregroundColor(statusAccentColor)
                .clipShape(Capsule())
        }
    }

    private var joinCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("进入隔离 Zoom 会议")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.secondary)
                Spacer()
                Button("读取剪贴板") {
                    vm.pasteFromClipboard()
                }
                .buttonStyle(.link)
                .font(.system(size: 11))
            }

            TextField("粘贴 Zoom 链接、邀请文案或会议号（留空则打开首页）", text: $vm.linkInput)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    vm.joinMeetingInIsolatedChrome()
                }

            HStack(spacing: 8) {
                Button(action: { vm.joinMeetingInIsolatedChrome() }) {
                    Label("打开并静音挂机", systemImage: "play.circle.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)

                Button(vm.chromeRunning ? "聚焦窗口" : "打开首页") {
                    vm.launchOrFocusChrome()
                }
                .buttonStyle(.bordered)

                if vm.chromeRunning {
                    Button("隐藏") {
                        vm.hideChrome()
                    }
                    .buttonStyle(.bordered)
                }
            }

            if let notice = vm.noticeMessage {
                Text(notice)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor))
        .cornerRadius(10)
    }

    private var speakCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("中途插话 / 临时发言")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.secondary)
                Spacer()
            }

            if !vm.status.blackHoleAvailable {
                HStack(spacing: 8) {
                    Image(systemName: "waveform.badge.plus")
                        .foregroundColor(.blue)
                        .font(.system(size: 16))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(vm.status.blackHoleInstalledOnDisk
                             ? "BlackHole 2ch 已安装，等待系统音频服务加载"
                             : "安装 BlackHole 2ch 后可随时一键开麦发言")
                            .font(.system(size: 11.5, weight: .medium))
                        Text("纯 CoreAudio 驱动（0 后台进程/CPU），平时挂机绝不碰真麦和 AirPods")
                            .font(.system(size: 10.5))
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    if !vm.status.blackHoleInstalledOnDisk {
                        Button("安装驱动") {
                            vm.openBlackHoleInstaller()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    Button("刷新") {
                        vm.refreshAudioDevices()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            } else {
                Button(action: { vm.toggleSpeaking() }) {
                    HStack(spacing: 8) {
                        Image(systemName: vm.status.isSpeaking ? "mic.slash.fill" : "mic.fill")
                            .font(.system(size: 15, weight: .semibold))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(vm.status.isSpeaking ? "结束发言 · 回到挂机" : "临时发言（打开真实麦克风）")
                                .font(.system(size: 13, weight: .semibold))
                            Text(vm.status.isSpeaking
                                 ? "正在使用：\(vm.status.activeSpeakMicName ?? "真实麦克风") → BlackHole 2ch（录音同步混录）"
                                 : "自动开启临时偷听 + 桥接真麦 + 取消 Zoom 静音，说完秒释放真麦")
                                .font(.system(size: 10))
                                .opacity(0.88)
                                .lineLimit(1)
                        }
                        Spacer()
                    }
                    .padding(.vertical, 6)
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(vm.status.isSpeaking ? .orange : .green)

                if vm.status.isSpeaking {
                    HStack(spacing: 8) {
                        Text("人声")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                        GeometryReader { geo in
                            let normalized = min(1.0, max(0.0, Double(sqrt(vm.status.micLevel) * 1.6)))
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.secondary.opacity(0.18))
                                Capsule()
                                    .fill(Color.orange)
                                    .frame(width: max(4, geo.size.width * normalized))
                                    .animation(.linear(duration: 0.1), value: normalized)
                            }
                        }
                        .frame(height: 6)
                        Text("发言中")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(.orange)
                            .frame(width: 48, alignment: .trailing)
                    }
                }

                // Live microphone isolation guard banner
                if vm.chromeRunning && vm.status.chromeUsingFakeDevices {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .foregroundColor(.orange)
                        Text("当前隔离 Chrome 启动于旧的硬锁假麦模式，点下方「关闭隔离 Chrome」重开后即可开麦")
                            .font(.system(size: 10.5))
                            .foregroundColor(.secondary)
                    }
                } else if let activeIn = vm.status.chromeActiveInputDeviceName {
                    let isBH = activeIn.lowercased().contains("blackhole")
                    HStack(spacing: 6) {
                        Image(systemName: isBH ? "checkmark.shield.fill" : "exclamationmark.triangle.fill")
                            .foregroundColor(isBH ? .green : .orange)
                        Text(isBH
                             ? "隔离窗口麦克风已锁定 BlackHole 2ch（零蓝牙/语音输入法干扰）"
                             : "隔离窗口当前选了「\(activeIn)」— 请在 Zoom 麦克风菜单改选一次「BlackHole 2ch」")
                            .font(.system(size: 10.5))
                            .foregroundColor(isBH ? .secondary : .orange)
                    }
                } else if vm.chromeRunning {
                    Text("自动锁定：进入 Zoom 会议时会自动将麦克风绑定到 BlackHole 2ch（并隐藏 BlackHole 扬声器防回声）")
                        .font(.system(size: 10.5))
                        .foregroundColor(.secondary)
                }

                HStack(spacing: 8) {
                    Text("发言麦克风：")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                    Picker("", selection: Binding(
                        get: { vm.preferredMicUID },
                        set: { vm.setPreferredMicUID($0) }
                    )) {
                        Text("自动（优先内置麦，保 AirPods 音质）").tag("auto")
                        ForEach(vm.availableRealMics) { mic in
                            Text(mic.name).tag(mic.uid)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    Spacer()
                }

                HStack(spacing: 14) {
                    Toggle("自动同步 Zoom 静音/开麦", isOn: Binding(
                        get: { vm.syncZoomMuteOnSpeak },
                        set: { vm.setSyncZoomMuteOnSpeak($0) }
                    ))
                    .font(.system(size: 11))

                    Toggle("将我的发言混录进 .m4a", isOn: Binding(
                        get: { vm.mixOwnVoiceIntoRecording },
                        set: { vm.setMixOwnVoice($0) }
                    ))
                    .font(.system(size: 11))
                }
            }
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor))
        .cornerRadius(10)
    }

    private var audioControlCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("声音与录音控制")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.secondary)
                Spacer()
            }

            HStack(spacing: 10) {
                Button(action: { vm.toggleListenIn() }) {
                    HStack(spacing: 6) {
                        Image(systemName: vm.status.isListeningIn ? "speaker.slash.fill" : "headphones")
                        VStack(alignment: .leading, spacing: 1) {
                            Text(vm.status.isListeningIn ? "继续静音" : "临时偷听")
                                .font(.system(size: 13, weight: .semibold))
                            Text(vm.status.isListeningIn ? "当前：耳机可听" : "当前：静默挂机")
                                .font(.system(size: 10))
                                .opacity(0.85)
                        }
                        Spacer()
                    }
                    .padding(.vertical, 6)
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(vm.status.isListeningIn ? .blue : .secondary)

                Button(action: { vm.toggleRecording() }) {
                    HStack(spacing: 6) {
                        Image(systemName: vm.status.isRecording ? "stop.circle.fill" : "record.circle")
                        VStack(alignment: .leading, spacing: 1) {
                            Text(vm.status.isRecording ? "停止录音" : "开始录音")
                                .font(.system(size: 13, weight: .semibold))
                            Text(vm.status.isRecording ? recordingSubtitle : "保存为 .m4a")
                                .font(.system(size: 10, design: .monospaced))
                                .opacity(0.85)
                        }
                        Spacer()
                    }
                    .padding(.vertical, 6)
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(vm.status.isRecording ? .red : .accentColor)
            }

            // Live level meter
            HStack(spacing: 8) {
                Text("电平")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                GeometryReader { geo in
                    let normalized = min(1.0, max(0.0, Double(sqrt(vm.status.currentLevel) * 1.4)))
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.secondary.opacity(0.18))
                        Capsule()
                            .fill(vm.status.isRecording ? Color.red : Color.green)
                            .frame(width: max(4, geo.size.width * normalized))
                            .animation(.linear(duration: 0.12), value: normalized)
                    }
                }
                .frame(height: 7)

                Text(levelStatusLabel)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .frame(width: 64, alignment: .trailing)
            }

            if vm.status.targetMode == .isolatedChrome {
                HStack(spacing: 6) {
                    Image(systemName: meetingStateIcon)
                        .font(.system(size: 11))
                        .foregroundColor(meetingStateColor)
                    Text("会议检测：\(vm.status.meetingState.displayText)")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                    Spacer()
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Toggle("检测到会议声音时自动开始录音", isOn: Binding(
                    get: { vm.autoRecordOnAudio },
                    set: { vm.setAutoRecord($0) }
                ))
                .font(.system(size: 12))

                Toggle("智能检测会议结束时自动停止录音（中场闭麦不误停）", isOn: Binding(
                    get: { vm.autoStopOnMeetingEnd },
                    set: { vm.setAutoStopOnMeetingEnd($0) }
                ))
                .font(.system(size: 12))

                if vm.autoStopOnMeetingEnd {
                    Toggle("会议结束后自动关闭隔离 Chrome 释放内存", isOn: Binding(
                        get: { vm.autoCloseChromeOnMeetingEnd },
                        set: { vm.setAutoCloseChromeOnMeetingEnd($0) }
                    ))
                    .font(.system(size: 11.5))
                    .foregroundColor(.secondary)
                    .padding(.leading, 18)
                }

                HStack(spacing: 8) {
                    Text("超长无声兜底停录：")
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)
                    Picker("", selection: Binding(
                        get: { vm.autoStopSilenceTimeout },
                        set: { vm.setAutoStopSilenceTimeout($0) }
                    )) {
                        Text("关闭（仅按会议状态，推荐）").tag(TimeInterval(0))
                        Text("15 分钟").tag(TimeInterval(900))
                        Text("30 分钟").tag(TimeInterval(1800))
                        Text("60 分钟").tag(TimeInterval(3600))
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    Spacer()
                }
            }

            if vm.status.isRecording && vm.autoStopSilenceTimeout > 0 && vm.status.silentDurationWhileRecording > 15 {
                let remaining = max(0, vm.autoStopSilenceTimeout - vm.status.silentDurationWhileRecording)
                Text("⏳ 当前持续无声 \(formatDuration(vm.status.silentDurationWhileRecording))，兜底将在 \(formatDuration(remaining)) 后停录")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }

            if let notice = vm.status.statusNotice, !notice.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                    Text(notice)
                        .font(.system(size: 11))
                }
                .padding(7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.green.opacity(0.12))
                .cornerRadius(8)
            }

            if vm.status.possiblePermissionIssue {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                    Text("检测到会议有声但录到全静音，请允许「仅系统音频录制」权限")
                        .font(.system(size: 11))
                    Spacer()
                    Button("去授权") {
                        vm.openAudioPermissionSettings()
                    }
                    .controlSize(.small)
                }
                .padding(8)
                .background(Color.orange.opacity(0.14))
                .cornerRadius(8)
            }

            if let err = vm.status.lastError, !err.isEmpty {
                Text("⚠️ \(err)")
                    .font(.system(size: 11))
                    .foregroundColor(.red)
            }
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor))
        .cornerRadius(10)
    }

    private var transcriptionCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 7) {
                Text("实时转写 & 实名声纹")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.secondary)

                Text(transcriptionBadgeText)
                    .font(.system(size: 10, weight: .semibold))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(transcriptionBadgeColor.opacity(0.16))
                    .foregroundColor(transcriptionBadgeColor)
                    .clipShape(Capsule())

                Spacer()

                Toggle("实时转写", isOn: Binding(
                    get: { vm.transcription.config.liveEnabled },
                    set: { vm.setLiveTranscriptionEnabled($0) }
                ))
                .font(.system(size: 11.5))
                .toggleStyle(.checkbox)

                Button("声纹库 (\(vm.transcription.enrolledSpeakers.count))") {
                    vm.showVoiceprintManager.toggle()
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)

                Button(vm.showAPISettings ? "收起设置" : "引擎设置") {
                    vm.showAPISettings.toggle()
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }

            if vm.showVoiceprintManager {
                voiceprintManagerPanel
            }

            if vm.showAPISettings {
                apiSettingsPanel
            }

            if let bootMsg = vm.transcription.bootstrapStatusText {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text(bootMsg)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.orange)
                    Spacer()
                }
            } else if let progress = vm.transcription.fileProgressText {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text(progress)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.accentColor)
                    Spacer()
                }
            }

            // Live auto-scrolling speaker-attributed transcript stream
            if !vm.transcription.segments.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(vm.transcription.segments) { seg in
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    Text("[\(seg.formattedTimestamp)]")
                                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                        .foregroundColor(.secondary)

                                    if let spk = seg.speaker, !spk.isEmpty {
                                        if spk == TranscriptSegment.unconfirmed {
                                            Text(spk)
                                                .font(.system(size: 10.5))
                                                .foregroundColor(.secondary)
                                        } else if seg.isEnrolledSpeaker {
                                            Text(spk)
                                                .font(.system(size: 10.5, weight: .semibold))
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 1)
                                                .background(Color.green.opacity(0.16))
                                                .foregroundColor(.green)
                                                .cornerRadius(4)
                                        } else {
                                            Button(action: { vm.promptRenameSessionSpeaker(spk) }) {
                                                Text("\(spk) ✎")
                                                    .font(.system(size: 10.5, weight: .semibold))
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 1)
                                                    .background(Color.orange.opacity(0.18))
                                                    .foregroundColor(.orange)
                                                    .cornerRadius(4)
                                            }
                                            .buttonStyle(.plain)
                                            .help("点击输入真实姓名并永久保存该说话人声纹")
                                        }
                                    }

                                    Text(seg.text)
                                        .font(.system(size: 12))
                                        .foregroundColor(.primary)
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(seg.id)
                            }
                        }
                        .padding(9)
                    }
                    .frame(minHeight: 124, maxHeight: 184)
                    .background(Color(nsColor: .textBackgroundColor).opacity(0.75))
                    .cornerRadius(8)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(Color.secondary.opacity(0.18), lineWidth: 1)
                    )
                    .onChange(of: vm.transcription.segments.last?.id) { _, lastID in
                        if let lastID {
                            withAnimation(.easeOut(duration: 0.18)) {
                                proxy.scrollTo(lastID, anchor: .bottom)
                            }
                        }
                    }
                }
            } else {
                Text(emptyTranscriptHintText)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .padding(.vertical, 6)
                    .padding(.horizontal, 9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.secondary.opacity(0.08))
                    .cornerRadius(7)
            }

            if let tErr = vm.transcription.lastError, !tErr.isEmpty {
                Text("⚠️ 转写异常：\(tErr)")
                    .font(.system(size: 11))
                    .foregroundColor(.red)
            }

            HStack(spacing: 6) {
                Button(action: { vm.copyFullTranscript() }) {
                    Label(
                        vm.didJustCopyTranscript ? "已复制 ✓" : "一键复制转写",
                        systemImage: vm.didJustCopyTranscript ? "checkmark.circle.fill" : "doc.on.doc.fill"
                    )
                }
                .buttonStyle(.borderedProminent)
                .tint(vm.didJustCopyTranscript ? .green : .accentColor)
                .disabled(!vm.canCopyTranscript)

                if let latestAudio = vm.recentRecordings.first {
                    Button(action: { vm.transcribeAudioURL(latestAudio) }) {
                        Label("转写最近录音", systemImage: "waveform.and.magnifyingglass")
                    }
                    .buttonStyle(.bordered)
                    .disabled(vm.transcription.isTranscribingFile || vm.transcription.isBootstrappingLocal)
                }

                Button(action: { vm.pickAndTranscribeAudioFile() }) {
                    Label("选择文件...", systemImage: "doc.badge.plus")
                }
                .buttonStyle(.bordered)
                .disabled(vm.transcription.isTranscribingFile || vm.transcription.isBootstrappingLocal)

                if let mdURL = vm.resolvedLatestMarkdownURL() {
                    Button(action: { vm.openFile(mdURL) }) {
                        Label("打开 .md", systemImage: "doc.text")
                    }
                    .buttonStyle(.bordered)
                }

                Spacer()

                if !vm.transcription.segments.isEmpty {
                    Button("清空") {
                        vm.clearLiveTranscriptView()
                    }
                    .buttonStyle(.bordered)
                }
            }
            .controlSize(.small)
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor))
        .cornerRadius(10)
    }

    private var voiceprintManagerPanel: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Label("本地声纹库（跨会议自动认人，零云端上传）", systemImage: "person.wave.2.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.primary)
                Spacer()
                Button("+ 从录音样本添加声纹...") {
                    vm.promptEnrollVoiceprintFromFile()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
            }

            if vm.transcription.enrolledSpeakers.isEmpty {
                Text("暂无已存声纹。开会时陌生声音会标为「说话人 A / B」，直接点击文字流里的橙色标签即可一键改名并永久记住声纹；也可点右上角从历史录音导入。")
                    .font(.system(size: 10.5))
                    .foregroundColor(.secondary)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 128), spacing: 6)], alignment: .leading, spacing: 6) {
                    ForEach(vm.transcription.enrolledSpeakers) { spk in
                        let absent = vm.transcription.absentSpeakers.contains(spk.name)
                        HStack(spacing: 4) {
                            Button {
                                vm.audioEngine.transcriptionEngine.setSpeakerAbsent(spk.name, absent: !absent)
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: absent ? "minus.circle.fill" : "checkmark.circle.fill")
                                        .font(.system(size: 10))
                                        .foregroundColor(absent ? .orange : .green)
                                    Text(spk.name)
                                        .font(.system(size: 11, weight: .medium))
                                        .strikethrough(absent)
                                        .lineLimit(1)
                                }
                            }
                            .buttonStyle(.plain)
                            .disabled(vm.transcription.isTranscribingFile ||
                                      (!vm.transcription.isLiveActive && vm.transcription.segments.isEmpty))
                            .help(absent ? "恢复本场的姓名标注" : "标为本场缺席，相关发言改为待确认，保留声纹")
                            Spacer(minLength: 2)
                            Button(action: { vm.removeVoiceprint(spk.name) }) {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 10.5))
                                    .foregroundColor(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("删除 \(spk.name) 的声纹")
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(Color(nsColor: .textBackgroundColor).opacity(0.8))
                        .cornerRadius(6)
                    }
                }
                Text("录音中或转写完成后，点姓名可标记本场缺席，相关发言改为「待确认」。再点恢复，下一场自动重置。")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            }
        }
        .padding(10)
        .background(Color.secondary.opacity(0.08))
        .cornerRadius(8)
    }

    private var apiSettingsPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("转写引擎：")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .frame(width: 58, alignment: .leading)
                Picker("", selection: Binding(
                    get: { vm.apiPreset },
                    set: { vm.selectAPIPreset($0) }
                )) {
                    ForEach(TranscriptionProviderPreset.allCases) { preset in
                        Text(preset.displayName).tag(preset)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
            }

            if !vm.apiPreset.isLocal {
                HStack(spacing: 8) {
                    Text("接口地址：")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .frame(width: 58, alignment: .leading)
                    TextField("https://api.openai.com/v1", text: $vm.apiBaseURL)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .onSubmit { vm.persistAPIFields() }
                }
            }

            HStack(spacing: 6) {
                Text("模型名称：")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .frame(width: 58, alignment: .leading)
                TextField("mlx-community/Qwen3-ASR-1.7B-8bit", text: $vm.apiModel)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .onSubmit { vm.persistAPIFields() }
                Menu("常用") {
                    ForEach(vm.apiPreset.suggestedModels, id: \.self) { m in
                        Button(m) {
                            vm.apiModel = m
                            vm.persistAPIFields()
                        }
                    }
                }
                .controlSize(.small)
                .frame(width: 58)
            }

            if !vm.apiPreset.isLocal {
                HStack(spacing: 6) {
                    Text("API Key：")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .frame(width: 58, alignment: .leading)
                    Group {
                        if vm.showAPIKeyPlaintext {
                            TextField(
                                vm.transcription.config.usingEnvironmentKey ? "已检测到环境变量 Key（留空即直接使用）" : "sk-... / gsk_...",
                                text: $vm.apiKey
                            )
                        } else {
                            SecureField(
                                vm.transcription.config.usingEnvironmentKey ? "已检测到环境变量 Key（留空即直接使用）" : "sk-... / gsk_...",
                                text: $vm.apiKey
                            )
                        }
                    }
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .onSubmit { vm.persistAPIFields() }

                    Button(vm.showAPIKeyPlaintext ? "隐藏" : "显示") {
                        vm.showAPIKeyPlaintext.toggle()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            HStack(spacing: 8) {
                Text("识别语言：")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .frame(width: 58, alignment: .leading)
                Picker("", selection: Binding(
                    get: { vm.apiLanguage },
                    set: {
                        vm.apiLanguage = $0
                        vm.persistAPIFields()
                    }
                )) {
                    Text("自动检测（中英混杂推荐）").tag("")
                    Text("强制中文 (zh)").tag("zh")
                    Text("English (en)").tag("en")
                    Text("日本語 (ja)").tag("ja")
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(maxWidth: 200)
                Spacer()
            }

            HStack(spacing: 8) {
                Text("团队热词：")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .frame(width: 58, alignment: .leading)
                TextField("逗号分隔专有名词与人名（如：robo-rsi, Franka, FR3, 腕部相机, Harbor）", text: $vm.apiHotwords)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .onSubmit { vm.persistAPIFields() }
            }

            HStack(spacing: 8) {
                Button(vm.isTestingAPI
                       ? "处理中..."
                       : (vm.apiPreset.isLocal ? "检查 / 一键准备本地模型" : "保存并测试连接")) {
                    vm.saveAndTestAPIConnection()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(vm.isTestingAPI)

                Button("保存配置") {
                    vm.persistAPIFields()
                    vm.apiTestSucceeded = true
                    vm.apiTestMessage = "配置已保存"
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                if let msg = vm.apiTestMessage {
                    Text(msg)
                        .font(.system(size: 10.5))
                        .foregroundColor(vm.apiTestSucceeded ? .green : .secondary)
                        .lineLimit(2)
                }
                Spacer()
            }
        }
        .padding(10)
        .background(Color.secondary.opacity(0.08))
        .cornerRadius(8)
    }

    private var transcriptionBadgeText: String {
        if vm.transcription.isBootstrappingLocal {
            return "准备本地模型..."
        }
        if vm.transcription.isTranscribingFile {
            return "文件转写中"
        }
        if vm.transcription.isLiveActive {
            if vm.transcription.pendingChunkCount > 0 {
                return "实时转写 · 识别 \(vm.transcription.pendingChunkCount)"
            }
            return "实时转写中"
        }
        if vm.transcription.config.preset.isLocal {
            if !vm.transcription.config.liveEnabled {
                return "已暂停"
            }
            return vm.transcription.localEngineReady ? "本地就绪 · 免费离线" : "首次自动初始化"
        }
        if !vm.transcription.config.isConfigured {
            return "需配 API Key"
        }
        return vm.transcription.config.liveEnabled ? "云端就绪" : "已暂停"
    }

    private var transcriptionBadgeColor: Color {
        if vm.transcription.isBootstrappingLocal { return .orange }
        if vm.transcription.isTranscribingFile { return .blue }
        if vm.transcription.isLiveActive { return .green }
        if !vm.transcription.config.isConfigured { return .orange }
        return vm.transcription.config.liveEnabled ? .accentColor : .secondary
    }

    private var emptyTranscriptHintText: String {
        if vm.transcription.config.preset.isLocal {
            if vm.status.isRecording && vm.transcription.config.liveEnabled {
                return "👂 本地 Qwen3-ASR + 3D-Speaker 声纹引擎正在监听会议发言，按语句停顿实时上屏并自动认人..."
            }
            let vpCount = vm.transcription.enrolledSpeakers.count
            let vpNote = vpCount > 0 ? "（已载入 \(vpCount) 人声纹库）" : "（首次遇到陌生说话人点标签即可一键记住声纹）"
            return "默认启用本地 Apple Silicon 离线转写与实名声纹识别\(vpNote)，挂机时免戴耳机实时看谁在说什么，停录自动生成 .md 与 .srt。"
        }
        if !vm.transcription.config.isConfigured {
            return "点右上角「引擎设置」填入云端 API Key（或切回免费的本地 Qwen3-ASR + 实名声纹引擎）。"
        }
        if vm.status.isRecording && vm.transcription.config.liveEnabled {
            return "👂 正在实时监听会议人声，每段话停顿时会自动上屏并增量写入 .md / .srt..."
        }
        return "挂机开始录音后将在此实时显示带时间戳的会议文字流，停录后自动生成同名 .md 与 .srt。"
    }

    private var targetAndFilesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Custom 2-button switcher instead of .pickerStyle(.segmented) to avoid a macOS 26
            // SystemSegmentedControl SwiftUI ObservationCenter layout CPU/memory leak.
            HStack(spacing: 4) {
                targetModeButton(
                    title: "隔离 Chrome（支持双开 Zoom）",
                    mode: .isolatedChrome
                )
                targetModeButton(
                    title: "原生 Zoom（备用）",
                    mode: .nativeZoom
                )
            }
            .padding(3)
            .background(Color.secondary.opacity(0.14))
            .cornerRadius(8)

            HStack(spacing: 8) {
                Button(action: { vm.openRecordingsFolder() }) {
                    Label("打开录音文件夹", systemImage: "folder")
                }
                .buttonStyle(.bordered)

                if let latest = vm.recentRecordings.first {
                    Button(action: { vm.openFile(latest) }) {
                        Label("播放最近录音", systemImage: "play.fill")
                    }
                    .buttonStyle(.bordered)
                }

                Spacer()

                if vm.chromeRunning {
                    Button("关闭隔离 Chrome") {
                        vm.closeChrome()
                    }
                    .buttonStyle(.bordered)
                    .foregroundColor(.red)
                }
            }
            .controlSize(.small)
        }
    }

    private func targetModeButton(title: String, mode: TargetMode) -> some View {
        let selected = vm.status.targetMode == mode
        return Button(action: { vm.setTargetMode(mode) }) {
            Text(title)
                .font(.system(size: 11.5, weight: selected ? .semibold : .regular))
                .foregroundColor(selected ? .primary : .secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 5)
                .background(selected ? Color(nsColor: .controlBackgroundColor) : Color.clear)
                .cornerRadius(6)
        }
        .buttonStyle(.plain)
    }

    private var footerHint: some View {
        Text("提示：关闭本窗口会最小化到顶部菜单栏，录音与静音不会中断；再次双击 IsoZoom 可唤回窗口。")
            .font(.system(size: 10.5))
            .foregroundColor(.secondary)
    }

    private var statusAccentColor: Color {
        if vm.status.isSpeaking { return .orange }
        if vm.status.isRecording { return .red }
        if vm.status.tapActive { return vm.status.isListeningIn ? .blue : .green }
        return .secondary
    }

    private var statusIconName: String {
        if vm.status.isSpeaking { return "mic.fill" }
        if vm.status.isRecording { return "record.circle.fill" }
        if vm.status.tapActive { return vm.status.isListeningIn ? "headphones" : "speaker.slash.fill" }
        return "waveform.circle"
    }

    private var statusBadgeText: String {
        if vm.status.isSpeaking {
            if vm.status.isRecording {
                return "发言 \(formatDuration(vm.status.recordingDuration))"
            }
            return "发言中"
        }
        if vm.status.isRecording {
            return "\(vm.status.isListeningIn ? "偷听" : "静音") \(formatDuration(vm.status.recordingDuration))"
        }
        if vm.status.tapActive {
            return vm.status.isListeningIn ? "偷听中" : "已静音"
        }
        return vm.status.targetRunning ? "等待出声" : "待机"
    }

    private var statusSummaryText: String {
        let targetName = vm.status.targetMode == .isolatedChrome ? "隔离 Chrome" : "原生 Zoom"
        if vm.status.targetRunning {
            let pidPart = vm.status.targetPID.map { "PID \($0)" } ?? ""
            if vm.status.tapActive {
                return "\(targetName) (\(pidPart)) · 音频已隔离拦截"
            }
            return "\(targetName) (\(pidPart)) · 等待会议音频流"
        }
        return "\(targetName) 未运行 · 假麦克风已就绪"
    }

    private var levelStatusLabel: String {
        if !vm.status.tapActive { return "未挂载" }
        if vm.status.currentLevel > 0.002 { return "有声音" }
        return vm.status.targetProducingAudio ? "静默" : "无输出"
    }

    private var meetingStateIcon: String {
        switch vm.status.meetingState {
        case .inMeeting: return "video.fill"
        case .waitingOrLobby: return "clock.fill"
        case .ended: return "checkmark.seal.fill"
        case .cdpUnavailable: return "arrow.clockwise.circle"
        case .idle: return "circle.dashed"
        }
    }

    private var meetingStateColor: Color {
        switch vm.status.meetingState {
        case .inMeeting: return .green
        case .waitingOrLobby: return .blue
        case .ended: return .orange
        case .cdpUnavailable: return .orange
        case .idle: return .secondary
        }
    }

    private var recordingSubtitle: String {
        let dur = formatDuration(vm.status.recordingDuration)
        if vm.status.recordedBytes > 0 {
            let sz = ByteCountFormatter.string(fromByteCount: vm.status.recordedBytes, countStyle: .file)
            return "\(dur) · \(sz)"
        }
        return dur
    }

    private func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%02d:%02d", m, s)
    }
}

final class ControlPanelWindowController: NSWindowController, NSWindowDelegate {
    let viewModel: ControlPanelViewModel
    var onVisibilityChanged: ((Bool) -> Void)?

    var isPanelVisible: Bool {
        window?.isVisible ?? false
    }

    init(chromeManager: ChromeManager, audioEngine: AudioTapEngine) {
        self.viewModel = ControlPanelViewModel(chromeManager: chromeManager, audioEngine: audioEngine)
        let hosting = NSHostingController(rootView: ControlPanelView(vm: viewModel))
        let window = NSWindow(contentViewController: hosting)
        window.title = "IsoZoom — 隔离 Zoom 挂机录音 & 实时转写"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: 488, height: 720))
        window.isReleasedWhenClosed = false
        window.center()

        super.init(window: window)
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func showAndFocus() {
        // Show in Dock while window is visible so Cmd+Tab & Finder double-click feel native
        NSApp.setActivationPolicy(.regular)
        viewModel.refreshAll()
        showWindow(nil)
        window?.center()
        window?.makeKeyAndOrderFront(nil)
        window?.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
        onVisibilityChanged?(true)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // Minimize cleanly to menu bar instead of quitting!
        sender.orderOut(nil)
        NSApp.setActivationPolicy(.accessory)
        onVisibilityChanged?(false)
        return false
    }
}
