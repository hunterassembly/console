import AppKit

/// An application is still running until its last instance has quit, even if one was launched mid-session.
@MainActor
enum ApplicationWatch {
    static var choices: [(id: String, name: String)] {
        var seen = Set<String>()
        return NSWorkspace.shared.runningApplications.compactMap { app -> (id: String, name: String)? in
            guard app.activationPolicy == .regular, !app.isTerminated, let id = app.bundleIdentifier,
                id != Bundle.main.bundleIdentifier, let name = app.localizedName, seen.insert(id).inserted
            else { return nil }
            return (id, name)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func runningIDs() -> [String] {
        NSWorkspace.shared.runningApplications.compactMap { $0.isTerminated ? nil : $0.bundleIdentifier }
    }

    static func observe(_ changed: @escaping @MainActor @Sendable () -> Void) -> NSKeyValueObservation {
        NSWorkspace.shared.observe(\.runningApplications) { _, _ in
            Task { @MainActor in changed() }
        }
    }
}
