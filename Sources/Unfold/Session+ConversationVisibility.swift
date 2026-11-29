import Foundation

extension Session {
    /// Draft composers and connection diagnostics are not conversations yet.
    /// Remote history and forks can exist before their local transcript loads.
    var hasStartedConversation: Bool {
        // Sidebar refreshes ask this for every chat; avoid re-decorating history.
        thread != nil || forkSource != nil || needsHistory || turn != nil || lastConversationActivity != nil
    }

    /// True for macOS per-user temporary directories (`/var/folders/.../T/...`
    /// and `FileManager.default.temporaryDirectory`), which belong to tests and
    /// ephemeral scratch runs rather than user projects.
    nonisolated static func isSystemTemporaryDirectory(_ url: URL) -> Bool {
        let tempRoots = Set([
            FileManager.default.temporaryDirectory.standardizedFileURL.path,
            FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        ]).map { $0.hasSuffix("/") ? String($0.dropLast()) : $0 }
        let candidates = [url.standardizedFileURL.path, url.resolvingSymlinksInPath().path]
        for path in candidates {
            if tempRoots.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) {
                return true
            }
            let normalized = path.hasPrefix("/private/") ? String(path.dropFirst("/private".count)) : path
            let components = normalized.split(separator: "/")
            if components.count >= 5 && components[0] == "var" && components[1] == "folders" && components[4] == "T" {
                return true
            }
        }
        return false
    }

    /// True for shared POSIX temporary directories (`/tmp`, `/var/tmp`).
    nonisolated static func isSharedTemporaryDirectory(_ url: URL) -> Bool {
        let candidates = [url.standardizedFileURL.path, url.resolvingSymlinksInPath().path]
        for path in candidates {
            let normalized = path.hasPrefix("/private/") ? String(path.dropFirst("/private".count)) : path
            if normalized == "/tmp" || normalized.hasPrefix("/tmp/")
                || normalized == "/var/tmp" || normalized.hasPrefix("/var/tmp/") {
                return true
            }
        }
        return false
    }

    /// Skip restored sessions created in ephemeral system scratch directories
    /// (or deleted / unstarted `/tmp` scratch directories) so leaked test and
    /// preview runs never clutter the sidebar.
    nonisolated static func shouldHideRestoredSession(project: URL, hasStartedConversation: Bool,
                                                      fileManager: FileManager = .default) -> Bool {
        if isSystemTemporaryDirectory(project) { return true }
        if isSharedTemporaryDirectory(project) {
            return !hasStartedConversation || !fileManager.fileExists(atPath: project.path)
        }
        return false
    }
}
