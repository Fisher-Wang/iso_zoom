import AppKit
import Foundation

private let openURLNotificationName = Notification.Name("com.isozoom.app.openURL")
private let showWindowNotificationName = Notification.Name("com.isozoom.app.showWindow")
private let appBuildStamp = "11"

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
