import AppKit
import Foundation

final class MenuBarController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let chromeManager: ChromeManager
    private let audioEngine: AudioTapEngine
    let panelController: ControlPanelWindowController

    private var status = AudioEngineStatus()
    private var transcription = TranscriptionSnapshot()
    private var uiRefreshTimer: Timer?
    private var uiRefreshInterval: TimeInterval = 0
    private var isMenuOpen = false
    private var lastStatusBarRenderKey: String = ""

    // Persistent dynamic menu items updated in place while menu is open
    private let menu = NSMenu()
    private let showPanelItem = NSMenuItem(title: "🎛 打开控制面板", action: #selector(showControlPanel), keyEquivalent: "")
    private let statusLineItem = NSMenuItem(title: "状态：初始化中...", action: nil, keyEquivalent: "")
    private let meetingLineItem = NSMenuItem(title: "会议：未进入 Zoom 会议", action: nil, keyEquivalent: "")
    private let levelLineItem = NSMenuItem(title: "电平：无信号", action: nil, keyEquivalent: "")
    private let warningItem = NSMenuItem(title: "", action: #selector(openAudioPermissionSettings), keyEquivalent: "")
    private let errorItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")

    private let openLinkItem = NSMenuItem(title: "🔗 打开 Zoom 链接 / 会议号...", action: #selector(promptOpenZoomLink), keyEquivalent: "")
    private let launchFocusItem = NSMenuItem(title: "🌐 启动隔离 Zoom 窗口", action: #selector(launchOrFocusChrome), keyEquivalent: "")
    private let hideWindowItem = NSMenuItem(title: "👻 隐藏隔离窗口", action: #selector(hideChromeWindow), keyEquivalent: "")
    private let closeChromeItem = NSMenuItem(title: "✖ 关闭隔离 Chrome", action: #selector(closeChromeWindow), keyEquivalent: "")

    private let toggleListenItem = NSMenuItem(title: "🎧 临时偷听（当前：已静音）", action: #selector(toggleListenIn), keyEquivalent: "")
    private let toggleSpeakItem = NSMenuItem(title: "🎤 临时发言（未开麦）", action: #selector(toggleSpeaking), keyEquivalent: "")
    private let toggleRecordItem = NSMenuItem(title: "🔴 开始录音", action: #selector(toggleRecording), keyEquivalent: "")
    private let autoRecordItem = NSMenuItem(title: "检测到会议声音时自动录音", action: #selector(toggleAutoRecord), keyEquivalent: "")
    private let autoStopMeetingEndItem = NSMenuItem(title: "智能检测会议结束时自动停录", action: #selector(toggleAutoStopMeetingEnd), keyEquivalent: "")

    private let transcriptLineItem = NSMenuItem(title: "转写：本地 Qwen3-ASR + 声纹就绪", action: #selector(openTranscriptionSettingsInPanel), keyEquivalent: "")
    private let copyTranscriptItem = NSMenuItem(title: "📋 一键复制当前全部转写", action: #selector(copyCurrentTranscript), keyEquivalent: "")
    private let toggleLiveTranscribeItem = NSMenuItem(title: "开启实时转写 & 实名声纹（保存 .md / .srt）", action: #selector(toggleLiveTranscription), keyEquivalent: "")
    private let transcribeFileItem = NSMenuItem(title: "📝 选择录音文件转写...", action: #selector(pickAudioFileToTranscribe), keyEquivalent: "")
    private let openLatestTranscriptItem = NSMenuItem(title: "📄 打开最近转写文稿 (.md)", action: #selector(openLatestTranscriptMarkdown), keyEquivalent: "")

    private let targetChromeItem = NSMenuItem(title: TargetMode.isolatedChrome.displayName, action: #selector(selectIsolatedChrome), keyEquivalent: "")
    private let targetNativeZoomItem = NSMenuItem(title: TargetMode.nativeZoom.displayName, action: #selector(selectNativeZoom), keyEquivalent: "")

    private let recentRecordingsSubmenu = NSMenu()
    private let recentRecordingsItem = NSMenuItem(title: "📼 最近录音", action: nil, keyEquivalent: "")

    init(chromeManager: ChromeManager, audioEngine: AudioTapEngine) {
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.chromeManager = chromeManager
        self.audioEngine = audioEngine
        self.panelController = ControlPanelWindowController(chromeManager: chromeManager, audioEngine: audioEngine)
        self.transcription = audioEngine.transcriptionEngine.currentSnapshot()
        super.init()

        setupMenu()
        setupBindings()
        syncUITimer()
        updateUI()
    }

    @objc func showControlPanel() {
        panelController.showAndFocus()
        syncUITimer()
    }

    func openZoomURLFromExternal(_ rawInput: String) {
        let converted = ZoomURLConverter.toWebClientURL(rawInput) ?? rawInput
        if status.targetMode != .isolatedChrome {
            audioEngine.setTargetMode(.isolatedChrome)
        }
        audioEngine.resetManualStopFlag()
        audioEngine.setListeningIn(false)
        let res = chromeManager.launchOrOpen(urlString: converted)
        if case .failure(let err) = res {
            showAlert(title: "无法启动隔离 Chrome", message: err.localizedDescription)
            return
        }
        audioEngine.notifyChromeActivity()
    }

    private func setupBindings() {
        panelController.onVisibilityChanged = { [weak self] _ in
            self?.syncUITimer()
        }

        audioEngine.onStatusChanged = { [weak self] newStatus in
            guard let self else { return }
            self.status = newStatus
            self.syncUITimer()
            self.updateUI()
        }

        audioEngine.transcriptionEngine.onSnapshotChanged = { [weak self] newSnap in
            guard let self else { return }
            self.transcription = newSnap
            self.panelController.viewModel.updateTranscription(newSnap)
            if self.isMenuOpen {
                self.updateMenuItems()
            }
        }

        chromeManager.onStateChanged = { [weak self] in
            self?.audioEngine.notifyChromeActivity()
        }

        audioEngine.startMonitoringProcesses()
    }

    private func setupMenu() {
        menu.delegate = self
        menu.autoenablesItems = false

        showPanelItem.target = self
        statusLineItem.isEnabled = false
        meetingLineItem.isEnabled = false
        levelLineItem.isEnabled = false

        warningItem.target = self
        warningItem.isHidden = true
        errorItem.isEnabled = false
        errorItem.isHidden = true

        openLinkItem.target = self
        launchFocusItem.target = self
        hideWindowItem.target = self
        closeChromeItem.target = self

        toggleListenItem.target = self
        toggleSpeakItem.target = self
        toggleRecordItem.target = self

        autoRecordItem.target = self
        autoRecordItem.state = audioEngine.autoRecordOnAudio ? .on : .off
        autoStopMeetingEndItem.target = self
        autoStopMeetingEndItem.state = audioEngine.autoStopOnMeetingEnd ? .on : .off

        transcriptLineItem.target = self
        copyTranscriptItem.target = self
        toggleLiveTranscribeItem.target = self
        toggleLiveTranscribeItem.state = transcription.config.liveEnabled ? .on : .off
        transcribeFileItem.target = self
        openLatestTranscriptItem.target = self

        // Target submenu
        let targetSubmenu = NSMenu()
        targetChromeItem.target = self
        targetNativeZoomItem.target = self
        targetSubmenu.addItem(targetChromeItem)
        targetSubmenu.addItem(targetNativeZoomItem)
        let targetMenuItem = NSMenuItem(title: "🎯 隔离目标", action: nil, keyEquivalent: "")
        targetMenuItem.submenu = targetSubmenu

        recentRecordingsItem.submenu = recentRecordingsSubmenu

        let openFolderItem = NSMenuItem(title: "📂 打开录音文件夹", action: #selector(openRecordingsFolder), keyEquivalent: "")
        openFolderItem.target = self

        let quitOnlyItem = NSMenuItem(title: "退出 IsoZoom", action: #selector(quitAppOnly), keyEquivalent: "q")
        quitOnlyItem.target = self

        let quitAllItem = NSMenuItem(title: "关闭隔离 Chrome 并退出", action: #selector(quitAppAndChrome), keyEquivalent: "")
        quitAllItem.target = self

        menu.addItem(showPanelItem)
        menu.addItem(.separator())
        menu.addItem(statusLineItem)
        menu.addItem(meetingLineItem)
        menu.addItem(levelLineItem)
        menu.addItem(warningItem)
        menu.addItem(errorItem)
        menu.addItem(.separator())

        menu.addItem(openLinkItem)
        menu.addItem(launchFocusItem)
        menu.addItem(hideWindowItem)
        menu.addItem(closeChromeItem)
        menu.addItem(.separator())

        menu.addItem(toggleListenItem)
        menu.addItem(toggleSpeakItem)
        menu.addItem(toggleRecordItem)
        menu.addItem(autoRecordItem)
        menu.addItem(autoStopMeetingEndItem)
        menu.addItem(.separator())

        menu.addItem(transcriptLineItem)
        menu.addItem(copyTranscriptItem)
        menu.addItem(toggleLiveTranscribeItem)
        menu.addItem(transcribeFileItem)
        menu.addItem(openLatestTranscriptItem)
        menu.addItem(.separator())

        menu.addItem(targetMenuItem)
        menu.addItem(openFolderItem)
        menu.addItem(recentRecordingsItem)
        menu.addItem(.separator())

        menu.addItem(quitAllItem)
        menu.addItem(quitOnlyItem)

        statusItem.menu = menu
    }

    /// Adaptive UI timer:
    /// - Control Panel visible or Menu open: 0.5s (live audio level meters)
    /// - Hidden & actively recording: 1.0s (menu bar elapsed clock only, zero SwiftUI updates)
    /// - Hidden & idle: NO timer at all (0 wakeups/sec -> macOS App Nap enabled!)
    private func syncUITimer() {
        let desiredInterval: TimeInterval
        if panelController.isPanelVisible || isMenuOpen {
            desiredInterval = 0.5
        } else if status.isRecording {
            desiredInterval = 1.0
        } else {
            desiredInterval = 0
        }

        if desiredInterval == 0 {
            uiRefreshTimer?.invalidate()
            uiRefreshTimer = nil
            uiRefreshInterval = 0
            return
        }

        if uiRefreshTimer != nil && abs(uiRefreshInterval - desiredInterval) < 0.01 {
            return
        }

        uiRefreshTimer?.invalidate()
        let timer = Timer(timeInterval: desiredInterval, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.status = self.audioEngine.snapshotStatus()
            self.updateUI()
        }
        timer.tolerance = desiredInterval * 0.25
        RunLoop.main.add(timer, forMode: .common)
        uiRefreshTimer = timer
        uiRefreshInterval = desiredInterval
    }

    func menuWillOpen(_ menu: NSMenu) {
        isMenuOpen = true
        rebuildRecentRecordingsMenu()
        status = audioEngine.snapshotStatus()
        updateUI()
        syncUITimer()
    }

    func menuDidClose(_ menu: NSMenu) {
        isMenuOpen = false
        syncUITimer()
    }

    private func updateUI() {
        updateStatusBarButton()
        if isMenuOpen {
            updateMenuItems()
        }
        if panelController.isPanelVisible {
            panelController.viewModel.update(status: status)
        }
    }

    private func updateStatusBarButton() {
        guard let button = statusItem.button else { return }
        let symbolName: String
        var titleText = ""

        if status.isRecording {
            symbolName = "record.circle.fill"
            let modeBadge = status.isSpeaking ? "🎤" : (status.isListeningIn ? "🎧" : "🔇")
            titleText = " \(modeBadge) \(Self.formatDuration(status.recordingDuration))"
        } else if status.isSpeaking {
            symbolName = "mic.fill"
            titleText = " 发言中"
        } else if status.tapActive || status.targetRunning {
            if status.isListeningIn {
                symbolName = "headphones"
                titleText = " ISO"
            } else {
                symbolName = "speaker.slash.fill"
                titleText = " ISO"
            }
        } else {
            symbolName = "waveform.circle"
            titleText = " IsoZoom"
        }

        let renderKey = "\(symbolName)|\(status.isRecording)|\(titleText)"
        if renderKey == lastStatusBarRenderKey {
            return
        }
        lastStatusBarRenderKey = renderKey

        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: "IsoZoom") {
            let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
            let configured = img.withSymbolConfiguration(config) ?? img
            configured.isTemplate = !status.isRecording
            if status.isRecording {
                // Tint red while recording for instant visibility
                let redConfig = NSImage.SymbolConfiguration(paletteColors: [.systemRed])
                button.image = configured.withSymbolConfiguration(redConfig) ?? configured
            } else {
                button.image = configured
            }
        }
        button.title = titleText
        button.toolTip = status.isRecording
            ? "IsoZoom 正在录音 (\(status.isSpeaking ? "发言中" : (status.isListeningIn ? "偷听中" : "静音挂机")))"
            : "IsoZoom 隔离 Zoom 挂机录音"
    }

    private func updateMenuItems() {
        // 1. Target status line
        let targetLabel = status.targetMode == .isolatedChrome ? "隔离 Chrome" : "原生 Zoom"
        if status.targetRunning {
            let pidStr = status.targetPID.map { "PID \($0)" } ?? ""
            let tapStr: String
            if status.tapActive {
                tapStr = status.isListeningIn ? "已拦截 · 偷听中" : "已拦截 · 静音中"
            } else {
                tapStr = "等待会议出声..."
            }
            statusLineItem.title = "状态：\(targetLabel) (\(pidStr)) · \(tapStr)"
        } else {
            statusLineItem.title = "状态：\(targetLabel) 未运行"
        }

        // 1b. Meeting smart monitor line
        if status.targetMode == .isolatedChrome {
            meetingLineItem.isHidden = false
            meetingLineItem.title = "会议：\(status.meetingState.displayText)"
        } else {
            meetingLineItem.isHidden = true
        }

        // 2. Audio level line
        if status.tapActive {
            let bar = Self.levelBar(level: status.currentLevel)
            let stateText = status.currentLevel > 0.002 ? "有声音" : (status.targetProducingAudio ? "静默" : "无输出")
            levelLineItem.title = "音频电平：\(bar) \(stateText)"
        } else {
            levelLineItem.title = "音频电平：未挂载音频流"
        }

        // 3. Permission warning & error items
        if status.possiblePermissionIssue {
            warningItem.isHidden = false
            warningItem.title = "⚠️ 目标在发声但录到全静音 — 点此检查「仅系统音频录制」权限"
        } else {
            warningItem.isHidden = true
        }

        if let err = status.lastError, !err.isEmpty {
            errorItem.isHidden = false
            errorItem.title = "⚠️ \(err)"
        } else {
            errorItem.isHidden = true
        }

        // 4. Chrome controls
        let chromeUp = chromeManager.isRunning
        launchFocusItem.title = chromeUp ? "🌐 聚焦隔离 Zoom 窗口" : "🌐 启动隔离 Zoom 窗口"
        hideWindowItem.isEnabled = chromeUp
        closeChromeItem.isEnabled = chromeUp

        // 5. Listen-in / Speak / Mute toggles
        if status.isListeningIn {
            toggleListenItem.title = "🔇 继续静音（当前：临时偷听中）"
        } else {
            toggleListenItem.title = "🎧 临时偷听（当前：已静音挂机）"
        }

        if status.isSpeaking {
            let micLabel = status.activeSpeakMicName ?? "真实麦克风"
            toggleSpeakItem.title = "🔇 结束发言回到挂机（正在用：\(micLabel)）"
            toggleSpeakItem.isEnabled = true
        } else if status.blackHoleAvailable {
            toggleSpeakItem.title = "🎤 临时发言（打开真实麦 → BlackHole 2ch）"
            toggleSpeakItem.isEnabled = true
        } else {
            toggleSpeakItem.title = "🎤 临时发言（需先安装 BlackHole 2ch）"
            toggleSpeakItem.isEnabled = false
        }

        // 6. Recording toggle
        if status.isRecording {
            toggleRecordItem.title = "⏹ 停止录音（已录 \(Self.formatDuration(status.recordingDuration))）"
        } else {
            toggleRecordItem.title = "🔴 开始录音"
        }

        autoRecordItem.state = audioEngine.autoRecordOnAudio ? .on : .off
        autoStopMeetingEndItem.state = audioEngine.autoStopOnMeetingEnd ? .on : .off
        toggleLiveTranscribeItem.state = transcription.config.liveEnabled ? .on : .off

        if let boot = transcription.bootstrapStatusText {
            transcriptLineItem.title = "📝 \(boot)"
        } else if let progress = transcription.fileProgressText {
            transcriptLineItem.title = "📝 \(progress)"
        } else if let latestSeg = transcription.segments.last {
            let spkPrefix = latestSeg.speaker.map { "\($0): " } ?? ""
            let combined = "\(spkPrefix)\(latestSeg.text)"
            let snippet = combined.count > 36 ? String(combined.prefix(36)) + "…" : combined
            transcriptLineItem.title = "📝 [\(latestSeg.formattedTimestamp)] \(snippet)"
        } else if !transcription.config.isConfigured {
            transcriptLineItem.title = "📝 实时转写：点此配置引擎..."
        } else {
            let vpCount = transcription.enrolledSpeakers.count
            let vpTag = transcription.config.preset.isLocal ? " · 声纹库 \(vpCount) 人" : ""
            transcriptLineItem.title = "📝 实时转写：\(transcription.isLiveActive ? "监听发言中" : "就绪")\(vpTag)"
        }

        copyTranscriptItem.isEnabled = panelController.viewModel.canCopyTranscript
        openLatestTranscriptItem.isEnabled = panelController.viewModel.resolvedLatestMarkdownURL() != nil
        transcribeFileItem.isEnabled = !transcription.isTranscribingFile
        targetChromeItem.state = status.targetMode == .isolatedChrome ? .on : .off
        targetNativeZoomItem.state = status.targetMode == .nativeZoom ? .on : .off
    }

    private func rebuildRecentRecordingsMenu() {
        recentRecordingsSubmenu.removeAllItems()
        let fm = FileManager.default
        let dir = audioEngine.recordingsDirectory
        guard let urls = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            let empty = NSMenuItem(title: "暂无录音文件", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            recentRecordingsSubmenu.addItem(empty)
            return
        }

        let m4aFiles = urls
            .filter { $0.pathExtension.lowercased() == "m4a" }
            .sorted { a, b in
                let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return da > db
            }
            .prefix(8)

        if m4aFiles.isEmpty {
            let empty = NSMenuItem(title: "暂无录音文件", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            recentRecordingsSubmenu.addItem(empty)
            return
        }

        for url in m4aFiles {
            let sizeBytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            let sizeStr = ByteCountFormatter.string(fromByteCount: Int64(sizeBytes), countStyle: .file)
            let item = NSMenuItem(title: "\(url.lastPathComponent) (\(sizeStr))", action: #selector(openRecordingFile(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = url
            recentRecordingsSubmenu.addItem(item)
        }
    }

    // MARK: - Actions

    @objc private func promptOpenZoomLink() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "在隔离窗口打开 Zoom 会议"
        alert.informativeText = "粘贴 Zoom 邀请链接、完整邀请文案或会议号。\nIsoZoom 会自动转成网页版链接并在隔离 Chrome 中打开（默认静音、不占真实麦克风和蓝牙，不影响你同时用原生 Zoom 参加另一个会议）。"
        alert.addButton(withTitle: "打开并静音挂机")
        alert.addButton(withTitle: "取消")

        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 420, height: 24))
        input.placeholderString = "https://us06web.zoom.us/j/123456789?pwd=... 或 会议号"
        if let clip = NSPasteboard.general.string(forType: .string),
           ZoomURLConverter.looksLikeZoomInvite(clip) {
            input.stringValue = ZoomURLConverter.toWebClientURL(clip) ?? clip.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        alert.accessoryView = input
        alert.window.initialFirstResponder = input

        let response = alert.runModal()
        guard response == .alertFirstButtonReturn else { return }

        let raw = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetURL = raw.isEmpty ? ZoomURLConverter.homeURL : (ZoomURLConverter.toWebClientURL(raw) ?? raw)
        openZoomURLFromExternal(targetURL)
    }

    @objc private func launchOrFocusChrome() {
        if chromeManager.isRunning {
            chromeManager.focusWindow()
        } else {
            audioEngine.resetManualStopFlag()
            if audioEngine.autoMuteOnStart {
                audioEngine.setListeningIn(false)
            }
            let res = chromeManager.launchOrOpen(urlString: ZoomURLConverter.homeURL)
            if case .failure(let err) = res {
                showAlert(title: "无法启动隔离 Chrome", message: err.localizedDescription)
            }
        }
        audioEngine.notifyChromeActivity()
    }

    @objc private func hideChromeWindow() {
        chromeManager.hideWindow()
    }

    @objc private func closeChromeWindow() {
        audioEngine.stopRecording(manual: false)
        chromeManager.terminateIsolatedChrome()
    }

    @objc private func toggleListenIn() {
        audioEngine.toggleListeningIn()
    }

    @objc private func toggleSpeaking() {
        audioEngine.toggleSpeaking()
    }

    @objc private func toggleRecording() {
        audioEngine.toggleRecording()
    }

    @objc private func toggleAutoRecord() {
        audioEngine.autoRecordOnAudio.toggle()
        autoRecordItem.state = audioEngine.autoRecordOnAudio ? .on : .off
    }

    @objc private func toggleAutoStopMeetingEnd() {
        audioEngine.autoStopOnMeetingEnd.toggle()
        autoStopMeetingEndItem.state = audioEngine.autoStopOnMeetingEnd ? .on : .off
    }

    @objc private func openTranscriptionSettingsInPanel() {
        if !transcription.config.isConfigured {
            panelController.viewModel.showAPISettings = true
        }
        showControlPanel()
    }

    @objc private func copyCurrentTranscript() {
        panelController.viewModel.copyFullTranscript()
    }

    @objc private func toggleLiveTranscription() {
        let next = !transcription.config.liveEnabled
        panelController.viewModel.setLiveTranscriptionEnabled(next)
        if next && !transcription.config.isConfigured {
            showControlPanel()
        }
    }

    @objc private func pickAudioFileToTranscribe() {
        showControlPanel()
        panelController.viewModel.pickAndTranscribeAudioFile()
    }

    @objc private func openLatestTranscriptMarkdown() {
        if let mdURL = panelController.viewModel.resolvedLatestMarkdownURL() {
            NSWorkspace.shared.open(mdURL)
        }
    }

    @objc private func selectIsolatedChrome() {
        audioEngine.setTargetMode(.isolatedChrome)
    }

    @objc private func selectNativeZoom() {
        audioEngine.setTargetMode(.nativeZoom)
    }

    @objc private func openRecordingsFolder() {
        NSWorkspace.shared.open(audioEngine.recordingsDirectory)
    }

    @objc private func openRecordingFile(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func openAudioPermissionSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture") {
            NSWorkspace.shared.open(url)
        } else if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func quitAppOnly() {
        audioEngine.shutdown()
        NSApp.terminate(nil)
    }

    @objc private func quitAppAndChrome() {
        audioEngine.shutdown()
        chromeManager.terminateIsolatedChrome()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            NSApp.terminate(nil)
        }
    }

    private func showAlert(title: String, message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }

    // MARK: - Formatting

    private static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    private static func levelBar(level: Float) -> String {
        let clamped = min(1.0, max(0.0, sqrt(level) * 1.4))
        let filled = Int((clamped * 10.0).rounded())
        return String(repeating: "▓", count: filled) + String(repeating: "░", count: max(0, 10 - filled))
    }
}
