import Foundation

/// In-memory request data. Never encoded alongside Recent items or logged.
public struct HTTPHeaders: Equatable, Sendable {
    public private(set) var fields: [String: String] = [:]
    public init() {}

    public enum Invalid: LocalizedError {
        case header, referer, duplicate
        public var errorDescription: String? {
            switch self {
            case .header: return "Use one public header per line, such as X-Player: Example. Credentials and transport headers are not supported."
            case .referer: return "Use a public HTTP(S) Referer without private parameters and an Origin without a path."
            case .duplicate: return "Remove the duplicate request header."
            }
        }
    }

    public init(userAgent: String = "", referer: String = "", custom: String = "") throws {
        guard custom.utf8.count <= 8192 else { throw Invalid.header }
        if !userAgent.isEmpty { try add("User-Agent", userAgent) }
        if !referer.isEmpty { try add("Referer", referer) }
        for line in custom.split(separator: "\n") {
            guard let separator = line.firstIndex(of: ":") else { throw Invalid.header }
            try add(String(line[..<separator]), String(line[line.index(after: separator)...]))
        }
    }

    public mutating func add(_ name: String, _ value: String) throws {
        let key = name.lowercased()
        guard fields.count < 24, name.range(of: #"^[A-Za-z][A-Za-z0-9-]{0,63}\z"#, options: .regularExpression) != nil,
              Self.isPublicField(key), value.rangeOfCharacter(from: .controlCharacters) == nil,
              !value.trimmingCharacters(in: .whitespaces).isEmpty, value.utf8.count <= 4096 else {
            throw Invalid.header
        }
        guard !fields.keys.contains(where: { $0.lowercased() == key }) else { throw Invalid.duplicate }
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        if ["referer", "origin"].contains(key) {
            guard trimmed.lowercased().hasPrefix("https://") || trimmed.lowercased().hasPrefix("http://"),
                  let address = try? MediaSource(network: trimmed),
                  PlaybackHistory.canRemember(address) else { throw Invalid.referer }
            let url = address.originalURL
            if key == "origin" {
                guard url.query == nil, url.path.isEmpty || url.path == "/" else { throw Invalid.referer }
                fields[name] = url.path == "/" ? String(address.playbackArgument.dropLast()) : address.playbackArgument
            } else {
                fields[name] = address.playbackArgument
            }
        } else {
            fields[name] = trimmed
        }
    }

    private static func isPublicField(_ key: String) -> Bool {
        if ["user-agent", "referer", "origin", "accept", "accept-language", "dnt",
            "sec-fetch-mode", "sec-fetch-site", "sec-fetch-dest"].contains(key) { return true }
        // mpv may send these on redirects and media segments too.
        return key.hasPrefix("x-") && !["cookie", "token", "auth", "key", "secret", "session",
            "forwarded", "proxy", "password", "signature"].contains(where: key.contains)
    }

    public func combined(with other: HTTPHeaders, overriding: Bool = false) throws -> HTTPHeaders {
        var result = self
        for (name, value) in other.fields {
            if let match = result.fields.keys.first(where: { $0.lowercased() == name.lowercased() }) {
                if result.fields[match] == value { continue }
                guard overriding else { throw Invalid.duplicate }
                result.fields.removeValue(forKey: match)
            }
            try result.add(name, value)
        }
        return result
    }

    public var playbackOptions: [String: String] {
        var options = [String: String]()
        var others = [String]()
        for (name, value) in fields.sorted(by: { $0.key < $1.key }) {
            switch name.lowercased() {
            case "user-agent": options["user-agent"] = value
            case "referer": options["referrer"] = value
            default:
                let escaped = value.replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: ",", with: "\\,")
                others.append("\(name): \(escaped)")
            }
        }
        if !others.isEmpty { options["http-header-fields"] = others.joined(separator: ",") }
        return options
    }
}
