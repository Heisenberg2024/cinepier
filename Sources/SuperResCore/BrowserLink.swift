import Foundation

/// Only one opaque, percent-encoded HTTP(S) address may cross the browser
/// boundary. Never accept options, credentials, local paths or tool names.
public enum BrowserLink {
    public enum Failure: LocalizedError {
        case invalid
        public var errorDescription: String? {
            "This link must contain one HTTP or HTTPS video address. Use Open File for local movies."
        }
    }

    public static func source(from link: URL) throws -> MediaSource {
        let raw = link.absoluteString
        guard raw.utf8.count <= 3 * 32_768 + 32, !raw.contains("#"),
              let separator = raw.firstIndex(of: "?"),
              ["superresplayer://open", "superresplayer://open/"].contains(raw[..<separator].lowercased())
        else { throw Failure.invalid }
        let query = raw[raw.index(after: separator)...]
        guard query.hasPrefix("url="), !query.contains("&"), !query.contains(";"),
              let address = query.dropFirst(4).removingPercentEncoding,
              address.rangeOfCharacter(from: .controlCharacters) == nil,
              address == address.trimmingCharacters(in: .whitespacesAndNewlines),
              address.lowercased().hasPrefix("https://") || address.lowercased().hasPrefix("http://")
        else { throw Failure.invalid }
        return try MediaSource(network: address)
    }
}
