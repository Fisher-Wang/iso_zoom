import AppKit
import Darwin
import Foundation

enum MicIsolationMode: String {
    case blackHoleSpeakable = "blackhole_speakable"
    case fakeSilenceOnly = "fake_silence_only"

    var displayName: String {
        switch self {
        case .blackHoleSpeakable: return "可随时开麦模式（BlackHole 2ch）"
        case .fakeSilenceOnly: return "纯挂机硬隔离模式（静音假设备）"
        }
    }
}

/// Manages a dedicated, isolated Google Chrome instance for Zoom Web Client:
/// - Own `--user-data-dir` (completely separate process tree, cookies, and login state from daily Chrome)
/// - Supports both:
///   1) Speakable mode with BlackHole 2ch virtual silent mic (allows 1-click mid-meeting speaking!)
///   2) Hard-locked fake silent microphone (`silence.wav`) + black camera (`black.y4m`)
/// - Re-discovers an already-running isolated Chrome root PID across IsoZoom restarts
final class ChromeManager {
    let baseDirectory: URL
    let profileDirectory: URL
    let silenceWavURL: URL
    let blackY4mURL: URL

    private static let prefMicModeKey = "IsoZoom.micIsolationMode"

    var preferredMicMode: MicIsolationMode {
        didSet {
            UserDefaults.standard.set(preferredMicMode.rawValue, forKey: Self.prefMicModeKey)
        }
    }

    private(set) var chromeProcess: Process?
    private(set) var rootPID: pid_t?
    private var cachedFakeDevicePID: pid_t?
    private var cachedFakeDeviceResult: Bool = false

    var onStateChanged: (() -> Void)?

    private static let chromeCandidates = [
        "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
        "/Applications/Chromium.app/Contents/MacOS/Chromium",
        "/Applications/Brave Browser.app/Contents/MacOS/Brave Browser",
        "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge"
    ]

    init(baseDirectory: URL) {
        self.baseDirectory = baseDirectory
        self.profileDirectory = baseDirectory.appendingPathComponent("profile", isDirectory: true)
        self.silenceWavURL = baseDirectory.appendingPathComponent("assets/silence.wav")
        self.blackY4mURL = baseDirectory.appendingPathComponent("assets/black.y4m")

        if let saved = UserDefaults.standard.string(forKey: Self.prefMicModeKey),
           let mode = MicIsolationMode(rawValue: saved) {
            self.preferredMicMode = mode
        } else {
            self.preferredMicMode = AudioDeviceDiscovery.isBlackHoleAvailable ? .blackHoleSpeakable : .fakeSilenceOnly
        }

        try? FileManager.default.createDirectory(at: profileDirectory, withIntermediateDirectories: true)
        self.rootPID = discoverExistingIsolatedChromePID()
    }

    /// Effective launch mode: uses `.blackHoleSpeakable` when preferred AND BlackHole 2ch is active,
    /// otherwise safely falls back to `.fakeSilenceOnly` so real mic / AirPods are never hijacked.
    var effectiveMicModeForLaunch: MicIsolationMode {
        if preferredMicMode == .blackHoleSpeakable && AudioDeviceDiscovery.isBlackHoleAvailable {
            return .blackHoleSpeakable
        }
        return .fakeSilenceOnly
    }

    /// Returns true if the currently running isolated Chrome was launched with `--use-fake-device-for-media-stream`.
    /// Cached per rootPID because launch flags never change during a Chrome process lifetime.
    func isRunningChromeUsingFakeDevices() -> Bool {
        guard let pid = currentAliveRootPID() else {
            cachedFakeDevicePID = nil
            cachedFakeDeviceResult = false
            return false
        }
        if cachedFakeDevicePID == pid {
            return cachedFakeDeviceResult
        }
        let result = Self.processArguments(for: pid)?.contains("--use-fake-device-for-media-stream") ?? false
        cachedFakeDevicePID = pid
        cachedFakeDeviceResult = result
        return result
    }

    /// Locates a locally cached official BlackHole 2ch .pkg installer if Homebrew already fetched it.
    static func cachedBlackHoleInstallerURL() -> URL? {
        let downloadsDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/Homebrew/downloads", isDirectory: true)
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: downloadsDir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        return files
            .filter { $0.lastPathComponent.contains("BlackHole2ch") && $0.pathExtension.lowercased() == "pkg" }
            .sorted { a, b in
                let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return da > db
            }
            .first
    }

    var chromeExecutablePath: String? {
        Self.chromeCandidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    var chromeAppBundleURL: URL? {
        guard let exe = chromeExecutablePath else { return nil }
        // /Applications/Google Chrome.app/Contents/MacOS/Google Chrome -> /Applications/Google Chrome.app
        return URL(fileURLWithPath: exe)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    var isRunning: Bool {
        currentAliveRootPID() != nil
    }

    /// Chrome can restart the isolated profile after an update with only
    /// --no-startup-window. Forwarding a URL to it cannot enable CDP. Retire
    /// only an idle background owner, never a browser with tabs or visible UI.
    @discardableResult
    func releaseIdleBackgroundChrome() -> pid_t? {
        guard let pid = discoverPIDFromSingletonLock(),
              let app = NSRunningApplication(processIdentifier: pid), !app.isActive,
              let path = app.executableURL?.path, Self.chromeCandidates.contains(path),
              let args = Self.processArguments(for: pid),
              args.contains("--user-data-dir=\(profileDirectory.path)"),
              args.contains("--no-startup-window"),
              !args.contains(where: { $0.hasPrefix("--remote-debugging-") }) else { return nil }

        // Hidden/minimized tabs still have renderers. Fail closed if any child
        // cannot be identified or the process list might be truncated.
        var children = [pid_t](repeating: 0, count: 32)
        let bytes = Int32(children.count * MemoryLayout<pid_t>.stride)
        let count = Int(proc_listchildpids(pid, &children, bytes))
        guard count > 0, count < children.count else { return nil }
        for child in children.prefix(count) {
            guard let flags = Self.processArguments(for: child),
                  flags.contains("--type=gpu-process") || flags.contains("--type=utility") else { return nil }
        }
        guard let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]],
              !windows.contains(where: { $0[kCGWindowOwnerPID as String] as? pid_t == pid }),
              discoverPIDFromSingletonLock() == pid else { return nil }
        return app.terminate() ? pid : nil
    }

    // A URL-forwarding process can win Chrome's profile lock during a slow launch.
    // Give every contender the same isolation flags and let the winner bind its own CDP port.
    func launchArguments(for urlString: String) -> [String] {
        var args: [String] = [
            "--user-data-dir=\(profileDirectory.path)",
            "--remote-debugging-port=0",
            "--remote-debugging-address=127.0.0.1",
            "--no-first-run",
            "--no-default-browser-check",
            "--disable-background-timer-throttling",
            "--disable-renderer-backgrounding",
            "--disable-backgrounding-occluded-windows",
            "--autoplay-policy=no-user-gesture-required",
            "--window-size=1100,760"
        ]

        // Only lock Chrome to fake media devices in `.fakeSilenceOnly` mode (or if BlackHole 2ch isn't installed yet).
        // In `.blackHoleSpeakable` mode, Chrome sees BlackHole 2ch (and real devices if needed) so you can speak mid-meeting!
        if effectiveMicModeForLaunch == .fakeSilenceOnly {
            args.append("--use-fake-device-for-media-stream")
            if FileManager.default.fileExists(atPath: silenceWavURL.path) {
                args.append("--use-file-for-fake-audio-capture=\(silenceWavURL.path)")
            }
            if FileManager.default.fileExists(atPath: blackY4mURL.path) {
                args.append("--use-file-for-fake-video-capture=\(blackY4mURL.path)")
            }
        }

        args.append(urlString)
        return args
    }

    /// Launches the isolated Chrome instance (or opens a new tab in it if already running).
    @discardableResult
    func launchOrOpen(urlString: String = ZoomURLConverter.homeURL) -> Result<pid_t, Error> {
        guard let executable = chromeExecutablePath else {
            return .failure(NSError(
                domain: "IsoZoom",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "未找到 Google Chrome / Chromium，请先安装 Google Chrome。"]
            ))
        }

        // Prepare profile preferences on first run to prevent zoommtg:// protocol dialogs
        ensureSafeChromePreferences()

        if let pid = releaseIdleBackgroundChrome() {
            let deadline = Date().addingTimeInterval(2)
            while Self.isProcessAlive(pid) && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
            if Self.isProcessAlive(pid) {
                return .failure(NSError(domain: "IsoZoom", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "隔离 Chrome 正在退出，请稍后重新打开会议。"
                ]))
            }
        }

        let args = launchArguments(for: urlString)
        if let existingPID = currentAliveRootPID() {
            // Launching Chrome binary with the same --user-data-dir forwards the URL to the existing isolated instance!
            let opener = Process()
            opener.executableURL = URL(fileURLWithPath: executable)
            opener.arguments = args
            opener.standardOutput = FileHandle.nullDevice
            opener.standardError = FileHandle.nullDevice
            do {
                try opener.run()
                focusWindow()
                return .success(existingPID)
            } catch {
                return .failure(error)
            }
        }

        // Clean up any stale Chromium Singleton files left behind by a prior crash
        for stale in ["SingletonLock", "SingletonSocket", "SingletonCookie", "DevToolsActivePort"] {
            try? FileManager.default.removeItem(at: profileDirectory.appendingPathComponent(stale))
        }

        // Launch via LaunchServices (`NSWorkspace.openApplication`) so Chrome keeps its own TCC identity
        // instead of inheriting IsoZoom as its responsible parent process.
        if let appBundleURL = chromeAppBundleURL {
            let config = NSWorkspace.OpenConfiguration()
            config.createsNewApplicationInstance = true
            config.activates = true
            config.arguments = args

            let sem = DispatchSemaphore(value: 0)
            var launchedPID: pid_t?

            NSWorkspace.shared.openApplication(at: appBundleURL, configuration: config) { runningApp, _ in
                if let runningApp {
                    launchedPID = runningApp.processIdentifier
                }
                sem.signal()
            }

            // Only read the callback's result after the semaphore fires. On timeout
            // LaunchServices may still be starting Chrome in the background.
            var completed: Bool
            if Thread.isMainThread {
                let deadline = Date().addingTimeInterval(4.0)
                completed = sem.wait(timeout: .now()) == .success
                while !completed && Date() < deadline {
                    _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
                    completed = sem.wait(timeout: .now()) == .success
                }
            } else {
                completed = sem.wait(timeout: .now() + 4.0) == .success
            }

            let pid = completed ? launchedPID : discoverExistingIsolatedChromePID()
            if let pid, pid > 0 {
                self.chromeProcess = nil
                self.rootPID = pid
                DispatchQueue.main.async {
                    self.onStateChanged?()
                }
                return .success(pid)
            }
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = args
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        proc.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.rootPID = self.discoverExistingIsolatedChromePID()
                if self.rootPID == nil {
                    self.chromeProcess = nil
                }
                self.onStateChanged?()
            }
        }

        do {
            try proc.run()
            self.chromeProcess = proc
            self.rootPID = proc.processIdentifier
            DispatchQueue.main.async {
                self.onStateChanged?()
            }
            return .success(proc.processIdentifier)
        } catch {
            return .failure(error)
        }
    }

    func focusWindow() {
        guard let pid = currentAliveRootPID(),
              let app = NSRunningApplication(processIdentifier: pid) else { return }
        app.unhide()
        app.activate(options: [.activateAllWindows])
    }

    func hideWindow() {
        guard let pid = currentAliveRootPID(),
              let app = NSRunningApplication(processIdentifier: pid) else { return }
        app.hide()
    }

    func terminateIsolatedChrome() {
        guard let pid = currentAliveRootPID() else {
            rootPID = nil
            chromeProcess = nil
            onStateChanged?()
            return
        }
        if let app = NSRunningApplication(processIdentifier: pid) {
            app.terminate()
        } else {
            kill(pid, SIGTERM)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self else { return }
            self.rootPID = self.discoverExistingIsolatedChromePID()
            if self.rootPID == nil {
                self.chromeProcess = nil
            }
            self.onStateChanged?()
        }
    }

    func activeDebugPort() -> Int? {
        // A launch request's PID may just forward its URL and exit. Only trust the
        // current isolated process, never a port remembered from an earlier launch.
        let prefix = "--remote-debugging-port="
        guard let pid = currentAliveRootPID(),
              let args = Self.processArguments(for: pid),
              args.contains("--user-data-dir=\(profileDirectory.path)"),
              let flag = args.first(where: { $0.hasPrefix(prefix) }),
              let requested = UInt16(flag.dropFirst(prefix.count)) else { return nil }

        // Reattach to older IsoZoom instances launched with a fixed port.
        if requested != 0 { return Int(requested) }

        // With port 0 Chrome writes the selected port once the listener is ready.
        let fileURL = profileDirectory.appendingPathComponent("DevToolsActivePort")
        guard let content = try? String(contentsOf: fileURL, encoding: .utf8),
              let firstLine = content.split(whereSeparator: \.isNewline).first,
              let port = UInt16(firstLine), port > 0 else { return nil }
        return Int(port)
    }

    func currentAliveRootPID() -> pid_t? {
        if let pid = rootPID, Self.isProcessAlive(pid) {
            return pid
        }
        // Fast O(1) check via Chrome's SingletonLock symlink (1 syscall, zero full-system process scans!).
        if let pid = discoverPIDFromSingletonLock() {
            rootPID = pid
            return pid
        }
        rootPID = nil
        chromeProcess = nil
        return nil
    }

    /// Reads Chrome's `SingletonLock` symlink (`<hostname>-<pid>`) — O(1), single syscall.
    private func discoverPIDFromSingletonLock() -> pid_t? {
        let lockPath = profileDirectory.appendingPathComponent("SingletonLock").path
        guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: lockPath),
              let dashIdx = target.lastIndex(of: "-") else {
            return nil
        }
        let pidPart = String(target[target.index(after: dashIdx)...])
        guard let pid = pid_t(pidPart), pid > 1, Self.isProcessAlive(pid) else {
            return nil
        }
        return pid
    }

    /// Checks whether `pid` is the isolated Chrome root PID or one of its descendant helper processes.
    func ownsProcess(_ pid: pid_t) -> Bool {
        guard let root = currentAliveRootPID() else { return false }
        return Self.isDescendant(pid: pid, of: root)
    }

    static func isDescendant(pid: pid_t, of ancestor: pid_t, maxDepth: Int = 6) -> Bool {
        if pid == ancestor { return true }
        var cur = pid
        for _ in 0..<maxDepth {
            guard cur > 1 else { break }
            var info = proc_bsdinfo()
            let ret = proc_pidinfo(cur, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size))
            guard ret > 0 else { break }
            let ppid = pid_t(info.pbi_ppid)
            if ppid == ancestor { return true }
            if ppid == cur { break }
            cur = ppid
        }
        return false
    }

    static func isProcessAlive(_ pid: pid_t) -> Bool {
        guard pid > 1 else { return false }
        return kill(pid, 0) == 0 || errno == EPERM
    }

    /// Finds an existing Chrome root process for our exact `--user-data-dir`:
    /// 1) Fast path: parse Chrome's own `SingletonLock` symlink (`<hostname>-<pid>`)
    /// 2) One-time fallback (startup/explicit discovery only): scan running processes via `KERN_PROCARGS2`
    func discoverExistingIsolatedChromePID() -> pid_t? {
        if let pid = discoverPIDFromSingletonLock() {
            return pid
        }

        // Fallback: scan all PIDs for exact --user-data-dir argument (used only at app startup / exit recovery)
        let marker = "--user-data-dir=\(profileDirectory.path)"
        let byteCount = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard byteCount > 0 else { return nil }
        let count = Int(byteCount) / MemoryLayout<pid_t>.size + 64
        var pids = [pid_t](repeating: 0, count: count)
        let actualBytes = proc_listpids(UInt32(PROC_ALL_PIDS), 0, &pids, Int32(count * MemoryLayout<pid_t>.size))
        guard actualBytes > 0 else { return nil }
        let actualCount = Int(actualBytes) / MemoryLayout<pid_t>.size

        for i in 0..<actualCount {
            let pid = pids[i]
            guard pid > 1 else { continue }
            guard let args = Self.processArguments(for: pid), let exe = args.first else { continue }
            // Match main Chrome browser process (not helper processes)
            if exe.hasSuffix("/Google Chrome") || exe.hasSuffix("/Chromium") ||
               exe.hasSuffix("/Brave Browser") || exe.hasSuffix("/Microsoft Edge") {
                if args.contains(marker) {
                    return pid
                }
            }
        }
        return nil
    }

    private static func processArguments(for pid: pid_t) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size: Int = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else {
            return nil
        }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else {
            return nil
        }
        guard size >= MemoryLayout<Int32>.size else { return nil }
        let argc: Int32 = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
        guard argc > 0, argc < 256 else { return nil }

        var offset = MemoryLayout<Int32>.size
        // Skip executable path
        while offset < size && buffer[offset] != 0 { offset += 1 }
        // Skip null padding after executable path
        while offset < size && buffer[offset] == 0 { offset += 1 }

        var result: [String] = []
        result.reserveCapacity(Int(argc))
        for _ in 0..<argc {
            guard offset < size else { break }
            let start = offset
            while offset < size && buffer[offset] != 0 { offset += 1 }
            if let str = String(bytes: buffer[start..<offset], encoding: .utf8) {
                result.append(str)
            }
            offset += 1
        }
        return result
    }

    private func ensureSafeChromePreferences() {
        let defaultDir = profileDirectory.appendingPathComponent("Default", isDirectory: true)
        let prefsURL = defaultDir.appendingPathComponent("Preferences")
        guard !FileManager.default.fileExists(atPath: prefsURL.path) else { return }

        try? FileManager.default.createDirectory(at: defaultDir, withIntermediateDirectories: true)
        // Pre-seed Preferences so zoommtg:// external protocol prompts are blocked/ignored
        // and background tabs stay awake.
        let prefs: [String: Any] = [
            "protocol_handler": [
                "excluded_schemes": [
                    "zoommtg": true,
                    "zoomus": true
                ]
            ],
            "browser": [
                "check_default_browser": false
            ]
        ]
        if let data = try? JSONSerialization.data(withJSONObject: prefs, options: [.prettyPrinted]) {
            try? data.write(to: prefsURL)
        }
    }
}
