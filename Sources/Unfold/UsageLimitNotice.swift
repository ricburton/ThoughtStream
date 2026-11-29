import AppKit

/// An account that has used up its allowance: a plan's usage window, a quota
/// or prepaid credit. No reply is coming until it resets or is topped up, so
/// the conversation says so itself instead of leaving it to the logs.
enum UsageLimitNotice {
    static let title = "Usage limit"

    static func matches(_ message: String) -> Bool {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: "’", with: "'")
        // A raw protocol payload stays in the logs. The failed turn says it in words.
        guard !text.isEmpty, !text.hasPrefix("{") else { return false }
        if ["usage limit", "limit reached", "quota", "billing", "credit balance", "usage credits", "more credits",
            "out of credits", "spending limit", "spend limit"].contains(where: { text.contains($0) }) { return true }
        // "You've hit your limit", "…your 5-hour limit", "…your weekly limit".
        guard let hit = text.range(of: "hit your ") else { return false }
        return text[hit.upperBound...].prefix(32).contains("limit")
    }

    static func isShown(_ record: StreamRecord) -> Bool {
        (record.kind == StreamKind.error.rawValue && matches(record.text)) ||
        (record.kind == StreamKind.system.rawValue && record.text.hasPrefix(CodexUsageReset.noticePrefix))
    }

    /// Names the notice in words, so it does not rely on its colour alone.
    @MainActor
    static func heading() -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.paragraphSpacing = 4
        return NSAttributedString(string: title + "\n", attributes: [
            .font: InterfaceTypography.font(Typography.section), .foregroundColor: FeedPalette.red, .paragraphStyle: style
        ])
    }

    private static let links = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    /// Providers name the page that tops up or shows the allowance as plain text.
    static func linkAddresses(in text: NSMutableAttributedString) {
        let all = NSRange(location: 0, length: text.length)
        for match in links?.matches(in: text.string, range: all) ?? [] {
            guard let url = match.url, ["https", "http"].contains(url.scheme ?? ""),
                  text.attribute(.link, at: match.range.location, effectiveRange: nil) == nil else { continue }
            text.addAttributes([.link: url, .underlineStyle: NSUnderlineStyle.single.rawValue], range: match.range)
        }
    }
}
