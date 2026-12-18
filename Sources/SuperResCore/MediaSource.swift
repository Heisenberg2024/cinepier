import Foundation

/// The user's original media, never the short-lived variants returned by a resolver.
/// Session properties (tracks, duration and seekability) belong to the player.
public struct MediaSource: Identifiable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case localFile, networkFile, remoteURL, liveStream, websiteURL
    }
    public enum Mode: String, CaseIterable, Sendable {
        case automatic, direct, live, website
    }
    public enum InputError: LocalizedError {
        case invalidFile, invalidURL, unsupportedScheme, credentials, websiteRequiresHTTP

        public var errorDescription: String? {
            switch self {
            case .invalidFile: return "Choose a local file or a file on a mounted volume in Finder."
            case .invalidURL: return "Enter a valid URL with a host, valid port and correct percent escapes."
            case .unsupportedScheme: return "Use HTTP, HTTPS, RTSP or RTMP. For network shares, mount the volume in Finder first."
            case .credentials: return "Remove the username and password from the URL."
            case .websiteRequiresHTTP: return "Website resolution requires an HTTP or HTTPS address."
            }
        }
    }

    public let id = UUID()
    public let originalURL: URL
    public let kind: Kind

    public var isStream: Bool { !originalURL.isFileURL }
    public var localFile: URL? { kind == .localFile ? originalURL : nil }
    public var playbackArgument: String {
        originalURL.isFileURL ? originalURL.path : originalURL.absoluteString
    }
    public var displayName: String {
        originalURL.isFileURL ? originalURL.lastPathComponent : (originalURL.host ?? "Network video")
    }

    public init(file: URL, mounted: Bool = false) throws {
        guard file.isFileURL, file.query == nil, file.fragment == nil,
              file.user == nil, file.password == nil, file.port == nil, file.path.hasPrefix("/"), !file.path.utf8.contains(0),
              ["", "localhost"].contains(file.host?.lowercased() ?? "") else { throw InputError.invalidFile }
        originalURL = file
        kind = mounted ? .networkFile : .localFile
    }

    public init(network input: String, mode: Mode = .automatic) throws {
        var raw = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, raw.utf8.count <= 32_768, !raw.contains("\\"),
              raw.rangeOfCharacter(from: .controlCharacters) == nil else { throw InputError.invalidURL }
        if !raw.contains("://") {
            // Only infer HTTPS for an unambiguous domain, never for paths or commands.
            let domain = raw.prefix { !"/?#:".contains($0) }
            guard domain.contains("."), !domain.hasPrefix("."), !domain.hasSuffix("."),
                  !domain.hasPrefix("-") else { throw InputError.unsupportedScheme }
            raw = "https://" + raw
        }
        guard let separator = raw.range(of: "://") else { throw InputError.invalidURL }
        let scheme = raw[..<separator.lowerBound].lowercased()
        let http = scheme == "http" || scheme == "https"
        guard http || scheme == "rtsp" || scheme == "rtmp" else { throw InputError.unsupportedScheme }
        guard http || mode != .website else { throw InputError.websiteRequiresHTTP }
        let rest = raw[separator.upperBound...]
        let authority = rest.prefix { !"/?#".contains($0) }
        guard !authority.contains("@") else { throw InputError.credentials }
        guard !authority.isEmpty, !authority.contains("%"), !authority.hasSuffix(":"),
              let base = URL(string: "\(scheme)://\(authority)"),
              let host = base.host, !host.isEmpty, !host.hasPrefix("."), !host.contains(".."),
              // Foundation can return nil for an explicitly supplied port that overflows Int.
              !authority.contains(":") || authority.hasSuffix("]") || base.port != nil,
              base.port.map({ (1...65535).contains($0) }) ?? true else { throw InputError.invalidURL }

        // URL(string:) re-escapes valid %HH in a component if it also contains
        // spaces or non-ASCII text. Encode the unescaped bytes independently.
        let tail = String(rest[authority.endIndex...])
        guard tail.range(of: "%(?![a-fA-F0-9]{2})|%(?:0[0-9a-fA-F]|1[0-9a-fA-F]|7[fF])",
                         options: .regularExpression) == nil,
              let encoded = tail.addingPercentEncoding(withAllowedCharacters: Self.urlCharacters),
              let url = URL(string: base.absoluteString + encoded, encodingInvalidCharacters: false)
        else { throw InputError.invalidURL }
        originalURL = url
        if !http || mode == .live {
            kind = .liveStream
        } else if mode == .website || (mode == .automatic && Self.isWebsite(host)) {
            kind = .websiteURL
        } else {
            kind = .remoteURL
        }
    }

    private static let urlCharacters = CharacterSet.urlQueryAllowed.union(CharacterSet(charactersIn: "%#"))
    private static func isWebsite(_ host: String) -> Bool {
        let name = host.lowercased()
        return ["youtube.com", "youtu.be", "bilibili.com", "b23.tv", "vimeo.com", "twitch.tv"].contains {
            name == $0 || name.hasSuffix("." + $0)
        }
    }
}
