import Foundation
import Darwin

/// Only the SSH destination and optional port can be remembered. Keys, identity
/// selection, jump hosts and the known-hosts file stay under OpenSSH's control.
struct RemoteComputer: Equatable {
    let address: String
    let port: UInt16?

    enum InputError: LocalizedError {
        case address, port, directory, emptyCommand, command, tooLong

        var errorDescription: String? {
            switch self {
            case .address: return "Enter an SSH alias, a host, or user@host. Use the Port field for a custom port."
            case .port: return "Enter a port from 1 to 65535 or leave it blank to use your SSH settings."
            case .directory: return "Enter a single remote folder path without control characters."
            case .emptyCommand: return "Type a command first. Try pwd to see the current remote folder."
            case .command: return "Enter a command without null characters."
            case .tooLong: return "Shorten the command or run a script on the remote computer."
            }
        }
    }

    init(address: String, port: String = "") throws {
        let address = address.trimmingCharacters(in: .whitespaces)
        guard address.utf8.count <= 512 else { throw InputError.address }
        let parts = address.split(separator: "@", omittingEmptySubsequences: false).map(String.init)
        // A destination must also be safe when a user's SSH config expands
        // %h or %r inside a ProxyCommand. Never accept SSH options or URLs.
        func simple(_ value: String) -> Bool {
            !value.isEmpty && !value.hasPrefix("-") && value.unicodeScalars.allSatisfy {
                $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0))
            }
        }
        guard parts.count == 1 || (parts.count == 2 && simple(parts[0])),
              var host = parts.last, !host.isEmpty else { throw InputError.address }
        if host.contains(":") {
            if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
            var ip = in6_addr()
            guard !host.utf8.contains(0), inet_pton(AF_INET6, host, &ip) == 1 else { throw InputError.address }
        } else {
            guard simple(host), host != ".", host != ".." else { throw InputError.address }
        }
        self.address = parts.count == 2 ? parts[0] + "@" + host : host
        let port = port.trimmingCharacters(in: .whitespaces)
        if port.isEmpty { self.port = nil }
        else {
            guard port.allSatisfy({ $0.isASCII && $0.isNumber }), let number = UInt16(port), number > 0 else {
                throw InputError.port
            }
            self.port = number
        }
    }

    var portText: String { port.map(String.init) ?? "" }
    var title: String { port == nil ? address : "\(address) · port \(portText)" }

    /// Offer literal Host entries as shortcuts. OpenSSH itself resolves Includes,
    /// patterns and Match blocks when the user actually chooses Connect.
    static func aliases(in config: String) -> [RemoteComputer] {
        var seen = Set<String>()
        var computers: [RemoteComputer] = []
        for line in config.split(whereSeparator: \.isNewline) {
            let words = line.prefix { $0 != "#" }.split { $0.isWhitespace || $0 == "=" }
            guard words.first?.lowercased() == "host" else { continue }
            for word in words.dropFirst() {
                let alias = String(word).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                guard !alias.contains("@"), let computer = try? RemoteComputer(address: alias),
                      seen.insert(computer.address.lowercased()).inserted else { continue }
                computers.append(computer)
            }
        }
        return computers
    }

    static func configured() -> [RemoteComputer] {
        let config = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh/config")
        guard let file = try? FileHandle(forReadingFrom: config) else { return [] }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: 1_048_576) else { return [] }
        return aliases(in: String(decoding: data, as: UTF8.self))
    }
}

struct RecentComputers {
    let defaults: UserDefaults?
    private let key = "thoughtstream.ssh.recentComputers"

    var computers: [RemoteComputer] {
        let rows = defaults?.array(forKey: key) as? [[String: String]] ?? []
        return rows.compactMap { try? RemoteComputer(address: $0["address"] ?? "", port: $0["port"] ?? "") }
    }

    func remember(_ computer: RemoteComputer) {
        let recent = [computer] + computers.filter { $0 != computer }
        defaults?.set(recent.prefix(12).map { ["address": $0.address, "port": $0.portText] }, forKey: key)
    }

    func clear() { defaults?.removeObject(forKey: key) }
}
