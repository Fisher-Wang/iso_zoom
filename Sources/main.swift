import AppKit
import Foundation

private let openURLNotificationName = Notification.Name("com.isozoom.app.openURL")
private let showWindowNotificationName = Notification.Name("com.isozoom.app.showWindow")
private let appBuildStamp: String = {
    let shortVer = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
    let buildVer = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "13"
    return "\(shortVer)-\(buildVer)"
}()

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var chromeManager: ChromeManager!
    private var audioEngine: AudioTapEngine!
    private var menuBarController: MenuBarController!
    private var pendingURL: String?

    init(initialURL: String?) {
        self.pendingURL = initialURL
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMainMenu()

        let baseDir = Self.resolveWorkspaceDirectory()
        let recordingsDir = baseDir.appendingPathComponent("recordings", isDirectory: true)
        Self.writeBuildStamp(in: baseDir)

        chromeManager = ChromeManager(baseDirectory: baseDir)
        audioEngine = AudioTapEngine(chromeManager: chromeManager, recordingsDirectory: recordingsDir)
        menuBarController = MenuBarController(
            chromeManager: chromeManager,
            audioEngine: audioEngine
        )

        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleDistributedOpenURL(_:)),
            name: openURLNotificationName,
            object: nil
        )
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleDistributedShowWindow(_:)),
            name: showWindowNotificationName,
            object: nil
        )

        // Always show the control panel window on launch so double-clicking IsoZoom.app gives immediate feedback
        menuBarController.showControlPanel()

        if let url = pendingURL {
            pendingURL = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                self?.menuBarController.openZoomURLFromExternal(url)
            }
        }
    }

    /// Installs standard AppKit App + Edit menus so Cmd+V / Cmd+C / Cmd+X / Cmd+A / Cmd+Z
    /// work natively in all SwiftUI TextFields and NSAlert input boxes.
    private func setupMainMenu() {
        let mainMenu = NSMenu()

        // App menu
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: "IsoZoom")
        appMenu.addItem(withTitle: "隐藏 IsoZoom", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 IsoZoom", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // Edit menu (standard first-responder selectors for clipboard & undo)
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "重做", action: Selector(("redo:")), keyEquivalent: "z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        // Window menu (Cmd+W hides the Control Panel to the menu bar)
        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "窗口")
        windowMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        menuBarController?.showControlPanel()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        DistributedNotificationCenter.default().removeObserver(self)
        audioEngine?.shutdown()
    }

    @objc private func handleDistributedOpenURL(_ notification: Notification) {
        guard let url = notification.userInfo?["url"] as? String, !url.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in
            self?.menuBarController.openZoomURLFromExternal(url)
            self?.menuBarController.showControlPanel()
        }
    }

    @objc private func handleDistributedShowWindow(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            self?.menuBarController.showControlPanel()
        }
    }

    static func resolveWorkspaceDirectory() -> URL {
        let bundleURL = Bundle.main.bundleURL
        let parentDir = bundleURL.deletingLastPathComponent()
        let assetsInParent = parentDir.appendingPathComponent("assets/silence.wav")
        if FileManager.default.fileExists(atPath: assetsInParent.path) {
            return parentDir
        }

        if let resURL = Bundle.main.resourceURL {
            let assetsInResources = resURL.appendingPathComponent("assets/silence.wav")
            if FileManager.default.fileExists(atPath: assetsInResources.path) {
                let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
                    .appendingPathComponent("IsoZoom", isDirectory: true)
                let dstAssets = appSupport.appendingPathComponent("assets", isDirectory: true)
                try? FileManager.default.createDirectory(at: dstAssets, withIntermediateDirectories: true)
                for file in ["silence.wav", "black.y4m"] {
                    let src = resURL.appendingPathComponent("assets/\(file)")
                    let dst = dstAssets.appendingPathComponent(file)
                    if !FileManager.default.fileExists(atPath: dst.path) {
                        try? FileManager.default.copyItem(at: src, to: dst)
                    }
                }
                return appSupport
            }
        }

        return parentDir
    }

    static func buildStampURL(in baseDir: URL) -> URL {
        baseDir.appendingPathComponent("profile/.isozoom_build")
    }

    static func readBuildStamp(in baseDir: URL) -> String? {
        try? String(contentsOf: buildStampURL(in: baseDir), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func writeBuildStamp(in baseDir: URL) {
        let profileDir = baseDir.appendingPathComponent("profile", isDirectory: true)
        try? FileManager.default.createDirectory(at: profileDir, withIntermediateDirectories: true)
        try? appBuildStamp.write(to: buildStampURL(in: baseDir), atomically: true, encoding: .utf8)
    }
}

// MARK: - Parse CLI args & single-instance forwarding

func parseInitialURL(from args: [String]) -> String? {
    var i = 1
    while i < args.count {
        let arg = args[i]
        if arg == "--url", i + 1 < args.count {
            return args[i + 1]
        }
        if arg.hasPrefix("--url=") {
            return String(arg.dropFirst("--url=".count))
        }
        i += 1
    }
    return nil
}

func parseTranscribeFilePath(from args: [String]) -> String? {
    var i = 1
    while i < args.count {
        let arg = args[i]
        if arg == "--transcribe" || arg == "-t", i + 1 < args.count {
            return args[i + 1]
        }
        if arg.hasPrefix("--transcribe=") {
            return String(arg.dropFirst("--transcribe=".count))
        }
        i += 1
    }
    return nil
}

func resolveCLIFileURL(_ rawPath: String) -> URL {
    let expanded = (rawPath as NSString).expandingTildeInPath
    if expanded.hasPrefix("/") {
        return URL(fileURLWithPath: expanded)
    }
    let cwd = FileManager.default.currentDirectoryPath
    return URL(fileURLWithPath: cwd).appendingPathComponent(expanded)
}

if CommandLine.arguments.contains("--speakers") {
    let engine = TranscriptionEngine(baseDirectory: AppDelegate.resolveWorkspaceDirectory())
    let list = engine.currentSnapshot().enrolledSpeakers
    if list.isEmpty {
        print("No enrolled speaker voiceprints yet. Enroll with: isozoom --enroll \"Name\" sample.m4a")
    } else {
        print("Enrolled speaker voiceprints (\(list.count)):")
        for s in list {
            print("  • \(s.name) (samples: \(s.samples))")
        }
    }
    exit(0)
}

if CommandLine.arguments.contains("--setup-local") {
    let engine = TranscriptionEngine(baseDirectory: AppDelegate.resolveWorkspaceDirectory())
    print("==> Setting up IsoZoom local Qwen3-ASR + 3D-Speaker voiceprint engine...")
    fflush(stdout)
    engine.onSnapshotChanged = { snap in
        if let msg = snap.bootstrapStatusText {
            print("   \(msg)")
            fflush(stdout)
        }
    }
    var done = false
    var code: Int32 = 0
    engine.setupLocalEngine { res in
        switch res {
        case .success(let msg):
            print("✅ \(msg)")
        case .failure(let err):
            fputs("❌ \(err.localizedDescription)\n", stderr)
            code = 1
        }
        done = true
    }
    while !done {
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
    }
    exit(code)
}

if let enrollIdx = CommandLine.arguments.firstIndex(of: "--enroll") {
    guard enrollIdx + 2 < CommandLine.arguments.count else {
        fputs("Usage: isozoom --enroll <SPEAKER_NAME> <AUDIO_FILE>\n", stderr)
        exit(1)
    }
    let name = CommandLine.arguments[enrollIdx + 1]
    let fileURL = resolveCLIFileURL(CommandLine.arguments[enrollIdx + 2])
    guard FileManager.default.fileExists(atPath: fileURL.path) else {
        fputs("Error: Audio file not found: \(fileURL.path)\n", stderr)
        exit(1)
    }
    let engine = TranscriptionEngine(baseDirectory: AppDelegate.resolveWorkspaceDirectory())
    print("==> Enrolling voiceprint for '\(name)' from \(fileURL.lastPathComponent)...")
    fflush(stdout)
    var done = false
    var code: Int32 = 0
    engine.enrollSpeaker(name: name, audioURL: fileURL) { res in
        switch res {
        case .success(let list):
            print("✅ Enrolled '\(name)'! Voiceprint bank now has \(list.count) speaker(s).")
        case .failure(let err):
            fputs("❌ Enrollment failed: \(err.localizedDescription)\n", stderr)
            code = 1
        }
        done = true
    }
    while !done {
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
    }
    exit(code)
}

if let transcribePath = parseTranscribeFilePath(from: CommandLine.arguments) {
    let fileURL = resolveCLIFileURL(transcribePath)
    guard FileManager.default.fileExists(atPath: fileURL.path) else {
        fputs("Error: Audio file not found: \(fileURL.path)\n", stderr)
        exit(1)
    }

    let baseDir = AppDelegate.resolveWorkspaceDirectory()
    let engine = TranscriptionEngine(baseDirectory: baseDir)
    let snap = engine.currentSnapshot()
    let modeDesc = snap.config.preset.isLocal
        ? "local MLX (\(snap.config.model) + 3D-Speaker voiceprints: \(snap.enrolledSpeakers.count) enrolled)"
        : "\(snap.config.model) (\(snap.config.baseURL))"
    print("==> Transcribing \(fileURL.lastPathComponent) via \(modeDesc)...")
    fflush(stdout)

    var lastLoggedStatus = ""
    engine.onSnapshotChanged = { s in
        if let boot = s.bootstrapStatusText, boot != lastLoggedStatus {
            lastLoggedStatus = boot
            print("   \(boot)")
            fflush(stdout)
        }
    }

    var finished = false
    var exitCode: Int32 = 0

    engine.transcribeFile(
        at: fileURL,
        progressHandler: { _, _, seg in
            if let seg {
                if let spk = seg.speaker, !spk.isEmpty {
                    print("[\(seg.formattedTimestamp)] \(spk): \(seg.text)")
                } else {
                    print("[\(seg.formattedTimestamp)] \(seg.text)")
                }
                fflush(stdout)
            }
        },
        completion: { result in
            switch result {
            case .success(let out):
                print("\n✅ Transcript saved:")
                print("   Markdown: \(out.mdURL.path)")
                print("   SRT:      \(out.srtURL.path)")
                exitCode = 0
            case .failure(let err):
                fputs("\n❌ Transcription failed: \(err.localizedDescription)\n", stderr)
                exitCode = 1
            }
            finished = true
        }
    )

    while !finished {
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
    }
    engine.shutdown()
    exit(exitCode)
}

let initialURL = parseInitialURL(from: CommandLine.arguments)
let currentPID = ProcessInfo.processInfo.processIdentifier
let baseDirForCheck = AppDelegate.resolveWorkspaceDirectory()

if let bundleID = Bundle.main.bundleIdentifier {
    let existing = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        .filter { $0.processIdentifier != currentPID }
    if !existing.isEmpty {
        let runningStamp = AppDelegate.readBuildStamp(in: baseDirForCheck)
        if runningStamp != appBuildStamp {
            // Upgrade handoff: replace any older background instance cleanly
            for oldApp in existing {
                oldApp.terminate()
            }
            Thread.sleep(forTimeInterval: 0.35)
        } else {
            if let url = initialURL {
                DistributedNotificationCenter.default().postNotificationName(
                    openURLNotificationName,
                    object: nil,
                    userInfo: ["url": url],
                    deliverImmediately: true
                )
            } else {
                DistributedNotificationCenter.default().postNotificationName(
                    showWindowNotificationName,
                    object: nil,
                    userInfo: nil,
                    deliverImmediately: true
                )
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.08))
            exit(0)
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate(initialURL: initialURL)
app.delegate = delegate
app.run()
