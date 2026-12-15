import AppKit

/// A Markdown destination is not necessarily a URL. Resolve relative names
/// against the chat's project, never the app's process working directory.
enum FeedLink {
    case file(String)
    case external(URL)

    private static let location = try! NSRegularExpression(pattern: #"(?:#L\d+(?:C\d+)?(?:-L?\d+(?:C\d+)?)?|:\d+(?::\d+)?)$"#)

    private static let invalidPercent = try! NSRegularExpression(pattern: #"%(?![0-9a-fA-F]{2})"#)
    private static let urlCharacters = CharacterSet.urlFragmentAllowed.union(CharacterSet(charactersIn: "%#[]"))
    static let addressDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    init?(_ destination: String) {
        var raw = destination.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, !raw.hasPrefix("#"), !raw.hasPrefix("?"),
              raw.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        if raw.hasPrefix("//") { raw = "https:" + raw }
        else if Self.isWebHost(raw) { raw = "https://" + raw }

        // Foundation can escape a valid %20 again when another character in
        // the same component needs encoding (e.g. "Résumé%20(2).pdf").
        if raw.contains("%") {
            raw = Self.invalidPercent.stringByReplacingMatches(in: raw, range: NSRange(location: 0, length: raw.utf16.count), withTemplate: "%25")
        }
        let url = raw.addingPercentEncoding(withAllowedCharacters: Self.urlCharacters).flatMap { URL(string: $0) }
        guard url != nil || !raw.contains("://") else { return nil }
        switch url?.scheme?.lowercased() {
        case "http", "https":
            guard let url, let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
                  host.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil else { return nil }
            self = .external(url)
            return
        case "mailto":
            guard let url, !url.path.isEmpty else { return nil }
            self = .external(url)
            return
        case "file", "sandbox":
            guard let url, Self.isLocal(url) else { return nil }
            raw = url.path(percentEncoded: true)
        case nil: break
        default:
            // A bare "File.swift:12" looks like a custom URL scheme.
            guard let scheme = url?.scheme, scheme.contains("."), raw.dropFirst(scheme.count + 1).allSatisfy({ $0.isNumber || $0 == ":" }) else { return nil }
        }

        // Strip source coordinates before decoding so a literal %23L5
        // remains part of the filename. Native attachment paths bypass this.
        raw = Self.location.stringByReplacingMatches(in: raw, range: NSRange(location: 0, length: raw.utf16.count), withTemplate: "")
        let path = raw.removingPercentEncoding ?? raw
        guard !path.isEmpty, !path.hasPrefix("//"), path.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        self = .file(path)
    }

    /// Accept [site](example.org/page) without guessing that README.md is a site.
    private static func isWebHost(_ raw: String) -> Bool {
        guard raw.first?.isLetter == true || raw.first?.isNumber == true else { return false }
        let host = String(raw.prefix { !"/?#:".contains($0) })
        guard host.contains("."), !raw.hasPrefix(host + ":") else { return false }
        let range = NSRange(location: 0, length: host.utf16.count)
        // NSDataDetector supplies either HTTP or HTTPS for a bare host across macOS releases.
        guard let match = addressDetector?.firstMatch(in: host, range: range),
              match.range == range, let scheme = match.url?.scheme else { return false }
        return scheme == "http" || scheme == "https"
    }

    private static func isLocal(_ url: URL) -> Bool {
        let host = url.host?.lowercased() ?? ""
        return (host.isEmpty || host == "localhost") && url.user == nil && url.password == nil
            && url.port == nil && url.path.hasPrefix("/") && !url.path.hasPrefix("//")
    }

    func url(in project: URL?) -> URL? {
        switch self {
        case .external(let url): return url
        case .file(let path):
            if path.hasPrefix("/") { return URL(filePath: path, directoryHint: .inferFromPath) }
            if path.hasPrefix("~/") {
                return FileManager.default.homeDirectoryForCurrentUser.appending(path: String(path.dropFirst(2)))
            }
            guard let project, project.isFileURL else { return nil }
            return project.appending(path: path).standardized
        }
    }

    static func clickedURL(_ link: Any, project: URL? = nil) -> URL? {
        guard let raw = (link as? URL)?.absoluteString ?? link as? String else { return nil }
        return FeedLink(raw)?.url(in: project)
    }
}

/// Both native text views consume clicks themselves. Letting AppKit retry an
/// unresolved or unsupported link can produce a second, misleading system alert.
@MainActor
struct FeedLinkOpener {
    var openURL: @MainActor (URL) async throws -> Void = { url in
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.promptsUserIfNeeded = false
        _ = try await NSWorkspace.shared.open(url, configuration: configuration)
    }
    var reveal: (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
    var failure: (URL, NSWindow?) -> Void = { url, window in
        guard let window else { NSSound.beep(); return }
        let alert = NSAlert()
        alert.messageText = url.isFileURL ? "Couldn’t open “\(url.lastPathComponent)”" : "Couldn’t open the link"
        alert.informativeText = url.isFileURL
            ? "Check that the file is still here and ThoughtStream has permission to read it.\n\n" + url.path
            : "Check the address and your default app for this link."
        alert.beginSheetModal(for: window)
    }

    func open(_ url: URL, from view: NSView) {
        Task { [weak view] in
            if url.isFileURL {
                switch await Self.fileAction(url) {
                case .unavailable: failure(url, view?.window); return
                case .reveal: reveal(url); return
                case .open: break
                }
            }
            do { try await openURL(url) }
            catch {
                if url.isFileURL { reveal(url) }
                else { failure(url, view?.window) }
            }
        }
    }

    private enum FileAction { case open, reveal, unavailable }

    // Don't touch the disk while typesetting a reply. A link can show a
    // program in Finder, but shouldn't launch it as if it were a document.
    private nonisolated static func fileAction(_ url: URL) async -> FileAction {
        let target = url.resolvingSymlinksInPath()
        guard let values = try? target.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isExecutableKey, .isAliasFileKey, .isApplicationKey]) else { return .unavailable }
        if values.isApplication == true || values.isAliasFile == true ||
            (values.isRegularFile == true && values.isExecutable == true) ||
            ["app", "command", "terminal", "workflow", "webloc", "url"].contains(target.pathExtension.lowercased()) {
            return .reveal
        }
        return values.isDirectory == true || values.isRegularFile == true ? .open : .unavailable
    }
}
