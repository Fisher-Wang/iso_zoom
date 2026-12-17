// Run from the repo root on macOS:
// swiftc Sources/{ZoomURLConverter,MicBridgeEngine,ChromeManager}.swift Tests/ChromeManagerTests.swift -o /tmp/isozoom-chrome-tests && /tmp/isozoom-chrome-tests
import Foundation

@main
struct ChromeManagerTests {
    static func main() throws {
        let files = FileManager.default
        let base = files.temporaryDirectory.appendingPathComponent("IsoZoom Test \(UUID())")
        defer { try? files.removeItem(at: base) }
        let manager = ChromeManager(baseDirectory: base)
        let profile = manager.profileDirectory
        let portFile = profile.appendingPathComponent("DevToolsActivePort")
        let lock = profile.appendingPathComponent("SingletonLock")
        let marker = "--user-data-dir=\(profile.path)"
        let url = "about:blank"
        let args = manager.launchArguments(for: url)
        precondition(args.contains(marker) && args.last == url)
        precondition(args.contains("--remote-debugging-port=0"))
        precondition(args.contains("--remote-debugging-address=127.0.0.1"))

        // Stand in for the owner of Chrome's profile lock. Exercise real PID and
        // argument discovery without touching a browser, microphone or network.
        func withOwner(_ arguments: [String], check: () throws -> Void) throws {
            let process = Process()
            let input = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", "read line", "test-browser"] + arguments
            process.standardInput = input
            try process.run()
            defer {
                input.fileHandleForWriting.closeFile()
                process.waitUntilExit()
                try? files.removeItem(at: lock)
            }
            try files.createSymbolicLink(atPath: lock.path, withDestinationPath: "host-\(process.processIdentifier)")
            precondition(manager.currentAliveRootPID() == process.processIdentifier)
            try check()
        }

        try withOwner(args) {
            precondition(manager.activeDebugPort() == nil)
            for value in ["0", "65536", "invalid"] {
                try value.write(to: portFile, atomically: true, encoding: .utf8)
                precondition(manager.activeDebugPort() == nil)
            }
            try "34217\n/devtools/browser/test".write(to: portFile, atomically: true, encoding: .utf8)
            precondition(manager.activeDebugPort() == 34217)
            precondition(ChromeManager(baseDirectory: base).activeDebugPort() == 34217)
        }

        // A previous owner's file and port must not override the new process.
        try withOwner([marker, "--remote-debugging-port=19222"]) {
            precondition(manager.activeDebugPort() == 19222)
        }
        try withOwner([marker, url]) {
            precondition(manager.activeDebugPort() == nil)
        }
        try withOwner(["--user-data-dir=/other", "--remote-debugging-port=0"]) {
            precondition(manager.activeDebugPort() == nil)
        }
        precondition(manager.activeDebugPort() == nil)
        print("ChromeManager tests passed")
    }
}
