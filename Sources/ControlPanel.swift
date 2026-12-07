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
        refreshAll()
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
        let fm = FileManager.default
        let dir = audioEngine.recordingsDirectory
        guard let urls = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            recentRecordings = []
            return
        }
        recentRecordings = urls
            .filter { $0.pathExtension.lowercased() == "m4a" }
            .sorted { a, b in
                let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return da > db
            }
            .prefix(5)
            .map { $0 }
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
        NSWorkspace.shared.open(audioEngine.recordingsDirectory)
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
}

struct ControlPanelView: View {
    @ObservedObject var vm: ControlPanelViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerSection
            joinCard
            speakCard
            audioControlCard
            targetAndFilesSection
            footerHint
        }
        .padding(16)
        .frame(width: 472)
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
        window.title = "IsoZoom — 隔离 Zoom 挂机录音"
        window.styleMask = [.titled, .closable, .miniaturizable]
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
