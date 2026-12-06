import Foundation

struct WebCitation: Codable, Equatable {
    let url: URL
    let title: String
    // Provider offsets count Unicode scalars. A citation without a range is inserted at its offset.
    let start: Int
    let end: Int

    init?(source: [String: Any], start: Int, end: Int) {
        guard let address = source["url"] as? String, let url = URL(string: address),
              ["http", "https"].contains(url.scheme?.lowercased()), let host = url.host, !host.isEmpty else { return nil }
        self.url = url
        self.title = (source["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? host
        self.start = start
        self.end = end
    }

    static func attributedText(_ text: String, citations: [Self]) -> AttributedString {
        let scalars = text.unicodeScalars
        var position = 0
        var result = AttributedString()
        func slice(_ start: Int, _ end: Int) -> String {
            let lower = scalars.index(scalars.startIndex, offsetBy: start)
            let upper = scalars.index(lower, offsetBy: end - start)
            return String(scalars[lower..<upper])
        }
        for citation in citations.sorted(by: { $0.start < $1.start }) {
            let start = min(max(position, citation.start), scalars.count)
            let end = min(max(start, citation.end), scalars.count)
            result += AttributedString(slice(position, start))
            let label = slice(start, end)
            var link = AttributedString(label.isEmpty ? " [\(citation.title)]" : label)
            link.link = citation.url
            result += link
            position = end
        }
        result += AttributedString(slice(position, scalars.count))
        return result
    }
}

struct ResearchResult {
    var citations: [WebCitation] = []
    var claudeContent: Data?

    mutating func cite(_ source: [String: Any], start: Int, end: Int) {
        if let citation = WebCitation(source: source, start: start, end: end), !citations.contains(citation) {
            citations.append(citation)
        }
    }

    mutating func readOpenAIMessage(_ message: [String: Any], offset: inout Int) {
        for part in message["content"] as? [[String: Any]] ?? [] {
            let text = (part["text"] ?? part["refusal"]) as? String ?? ""
            let length = text.unicodeScalars.count
            for source in part["annotations"] as? [[String: Any]] ?? [] where source["type"] as? String == "url_citation" {
                let start = source["start_index"] as? Int ?? length
                let end = source["end_index"] as? Int ?? length
                if 0 <= start, start <= end, end <= length {
                    cite(source, start: offset + start, end: offset + end)
                } else {
                    cite(source, start: offset + length, end: offset + length)
                }
            }
            offset += length
        }
    }
}

// Preserve Anthropic's server tool blocks (including encrypted results) for paused turns and follow-ups.
struct ClaudeMessage {
    var blocks: [[String: Any]] = []
    var reason: String?
    var containerID: String?
    private var inputs: [Int: String] = [:]

    mutating func consume(_ type: String, event: [String: Any]) throws {
        let delta = event["delta"] as? [String: Any] ?? [:]
        if type == "message_delta" || type == "message_start" {
            reason = delta["stop_reason"] as? String ?? reason
            let message = event["message"] as? [String: Any]
            let container = (delta["container"] ?? message?["container"]) as? [String: Any]
            containerID = container?["id"] as? String ?? containerID
        }
        guard let index = event["index"] as? Int else { return }
        if type == "content_block_start", let block = event["content_block"] as? [String: Any], index == blocks.count {
            blocks.append(block)
        }
        guard blocks.indices.contains(index) else { return }
        switch type {
        case "content_block_delta":
            switch delta["type"] as? String {
            case "input_json_delta": inputs[index, default: ""] += delta["partial_json"] as? String ?? ""
            case "citations_delta":
                if let citation = delta["citation"] as? [String: Any] {
                    var citations = blocks[index]["citations"] as? [[String: Any]] ?? []
                    citations.append(citation)
                    blocks[index]["citations"] = citations
                }
            case "text_delta", "thinking_delta", "signature_delta":
                for key in ["text", "thinking", "signature"] {
                    if let value = delta[key] as? String {
                        blocks[index][key] = (blocks[index][key] as? String ?? "") + value
                    }
                }
            default: break
            }
        case "content_block_stop":
            if let input = inputs.removeValue(forKey: index), !input.isEmpty {
                blocks[index]["input"] = try JSONSerialization.jsonObject(with: Data(input.utf8))
            }
        default: break
        }
    }

    static func fetchedDocuments(in blocks: [[String: Any]]) -> [[String: Any]] {
        blocks.compactMap { block in
            guard block["type"] as? String == "web_fetch_tool_result",
                  let fetch = block["content"] as? [String: Any], fetch["type"] as? String == "web_fetch_result",
                  let document = fetch["content"] as? [String: Any], let url = fetch["url"] as? String else { return nil }
            return ["url": url, "title": document["title"] as? String ?? ""]
        }
    }

    static func result(blocks: [[String: Any]], earlierDocuments: [[String: Any]]) throws -> ResearchResult {
        var result = ResearchResult()
        let documents = earlierDocuments + fetchedDocuments(in: blocks)
        var offset = 0
        for block in blocks where block["type"] as? String == "text" {
            offset += (block["text"] as? String ?? "").unicodeScalars.count
            for citation in block["citations"] as? [[String: Any]] ?? [] {
                if let index = citation["document_index"] as? Int, documents.indices.contains(index) {
                    result.cite(documents[index], start: offset, end: offset)
                } else {
                    result.cite(citation, start: offset, end: offset)
                }
            }
        }
        if blocks.contains(where: { $0["type"] as? String == "server_tool_use" }) {
            result.claudeContent = try JSONSerialization.data(withJSONObject: blocks)
        }
        return result
    }
}
