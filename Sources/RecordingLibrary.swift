import Foundation

/// New recordings live outside the app, its support data and the source checkout.
/// The previous location remains readable without migrating or rewriting files.
struct RecordingLibrary {
    let directory: URL
    private let previousDirectory: URL

    init(baseDirectory: URL, homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) {
        directory = homeDirectory.appendingPathComponent("IsoZoom/recordings", isDirectory: true)
        previousDirectory = baseDirectory.appendingPathComponent("recordings", isDirectory: true)
    }

    func prepareDirectory() throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }

    func recent(limit: Int) -> [URL] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]
        var entries: [(url: URL, date: Date)] = []
        var seen = Set<URL>()
        for folder in [directory, previousDirectory] {
            guard seen.insert(folder.resolvingSymlinksInPath()).inserted,
                  let urls = try? FileManager.default.contentsOfDirectory(
                    at: folder, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]
                  ) else { continue }
            for url in urls where url.pathExtension.lowercased() == "m4a" {
                guard let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true else { continue }
                entries.append((url, values.contentModificationDate ?? .distantPast))
            }
        }
        return entries.sorted { $0.date > $1.date }.prefix(limit).map(\.url)
    }
}
