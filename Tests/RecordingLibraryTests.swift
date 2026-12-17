// swiftc Sources/RecordingLibrary.swift Tests/RecordingLibraryTests.swift -o /tmp/isozoom-recording-tests && /tmp/isozoom-recording-tests
import Foundation

@main
struct RecordingLibraryTests {
    static func main() throws {
        let files = FileManager.default
        let home = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("Recording Test \(UUID())")
        defer { try? files.removeItem(at: home) }
        let base = home.appendingPathComponent("Library/Application Support/IsoZoom")
        let previous = base.appendingPathComponent("recordings")
        let library = RecordingLibrary(baseDirectory: base, homeDirectory: home)
        precondition(library.directory.path == home.appendingPathComponent("IsoZoom/recordings").path)
        precondition(library.recent(limit: 8).isEmpty)

        try files.createDirectory(at: previous, withIntermediateDirectories: true)
        let original = previous.appendingPathComponent("sample.m4a")
        let data = Data("original".utf8)
        try data.write(to: original)
        try files.setAttributes([.modificationDate: Date(timeIntervalSince1970: 10)], ofItemAtPath: original.path)
        precondition(library.recent(limit: 1).map { $0.resolvingSymlinksInPath().path } == [original.path])

        try library.prepareDirectory()
        let current = library.directory.appendingPathComponent("sample.m4a")
        try Data("new".utf8).write(to: current)
        try Data().write(to: current.deletingPathExtension().appendingPathExtension("srt"))
        try Data().write(to: library.directory.appendingPathComponent(".hidden.m4a"))
        try files.createDirectory(at: library.directory.appendingPathComponent("folder.m4a"), withIntermediateDirectories: false)
        try library.prepareDirectory()
        precondition(library.recent(limit: 1).map { $0.resolvingSymlinksInPath().path } == [current.path])
        precondition(library.recent(limit: 8).map { $0.resolvingSymlinksInPath().path } == [current.path, original.path])
        let preserved = try Data(contentsOf: original)
        precondition(preserved == data)

        let sameFolder = RecordingLibrary(baseDirectory: home.appendingPathComponent("IsoZoom"), homeDirectory: home)
        precondition(sameFolder.recent(limit: 8).count == 1)
        print("Recording library tests passed")
    }
}
