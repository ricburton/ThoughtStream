import Foundation

@MainActor
extension Session {
    /// Open the original Codex conversation in the ChatGPT desktop app. A
    /// local Session UUID or a pending fork's source is not that conversation.
    var chatGPTURL: URL? {
        guard provider == .codex, let thread else { return nil }
        let bytes = Array(thread.utf8)
        guard !bytes.isEmpty, bytes.count <= 128,
              bytes.allSatisfy({ byte in
                  (48...57).contains(byte) || (65...90).contains(byte) ||
                  (97...122).contains(byte) || byte == 45 || byte == 95
              }) else { return nil }
        return URL(string: "codex://threads/" + thread)
    }
}
