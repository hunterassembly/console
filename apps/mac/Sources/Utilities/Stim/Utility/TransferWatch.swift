import Foundation

/// Sample only metadata under the selected destinations. Directory events alone miss writes to open files
/// and some network volumes. A quiet interval covers temporary names, atomic replacements and gaps between files.
struct TransferWatch: Sendable {
    static let idleSeconds = 60
    var interval: Duration = .seconds(5)
    var idle: Duration = .seconds(idleSeconds)

    private struct File: Equatable {
        let size: Int?
        let modified: Date?
        let identity: UInt64?
    }

    @concurrent
    func waitForIdle(_ urls: [URL]) async throws {
        try Task.checkCancellation()
        let clock = ContinuousClock()
        // Only explicit picks count. A forgotten partial file in Downloads mustn't keep a folder watch alive.
        let partials = urls.filter { ["crdownload", "download", "part"].contains($0.pathExtension.lowercased()) }
        // A file reference follows a partial download through a rename. Also keep the original path
        // for transfers which replace the destination with a new file at the same name.
        let references = urls.compactMap { ($0 as NSURL).fileReferenceURL() as NSURL? }
        func destinations() -> Set<URL> {
            Set(urls + references.compactMap { $0.filePathURL })
        }
        var previous = try snapshot(destinations())
        var changed = clock.now
        while true {
            try await Task.sleep(for: interval)
            let current = try snapshot(destinations())
            if current != previous {
                previous = current
                changed = clock.now
            } else if clock.now - changed >= idle {
                // A browser may pause without writing for minutes. Its temporary name survives until it finishes.
                if !partials.contains(where: { FileManager.default.fileExists(atPath: $0.path) }) { return }
            }
        }
    }

    private func snapshot(_ urls: Set<URL>) throws -> [String: File] {
        let keys: Set<URLResourceKey> = [
            .fileSizeKey, .contentModificationDateKey, .isDirectoryKey,
            .isRegularFileKey, .isSymbolicLinkKey, .fileIdentifierKey,
        ]
        var files = [String: File]()
        func record(_ url: URL) throws -> Bool {
            try Task.checkCancellation()
            let values = try url.resourceValues(forKeys: keys)
            guard values.isSymbolicLink != true else { return false }
            if values.isRegularFile == true {
                files[url.path] = File(
                    size: values.fileSize, modified: values.contentModificationDate,
                    identity: values.fileIdentifier)
            }
            return values.isDirectory == true
        }
        for selected in urls {
            // A fresh URL prevents cached size and modification dates from outliving a write.
            let root = URL(fileURLWithPath: selected.path)
            do {
                guard try record(root) else { continue }
            } catch CocoaError.fileReadNoSuchFile { continue }
            var failure: Error?
            guard
                let entries = FileManager.default.enumerator(
                    at: root, includingPropertiesForKeys: Array(keys),
                    errorHandler: { _, error in
                        if (error as? CocoaError)?.code == .fileReadNoSuchFile { return true }
                        failure = error
                        return false
                    })
            else { throw CocoaError(.fileReadNoPermission) }
            for case let entry as URL in entries {
                do { _ = try record(entry) } catch CocoaError.fileReadNoSuchFile { continue }
            }
            if let failure { throw failure }
        }
        return files
    }
}
