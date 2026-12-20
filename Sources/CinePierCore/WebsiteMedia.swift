import Foundation

/// Validated yt-dlp metadata. Never persist this structure or pass any
/// resolver-supplied strings to mpv as option names or command syntax.
public struct WebsiteMedia: Sendable {
    public enum Quality: Hashable, Sendable {
        case auto, height(Int), best
        public var label: String {
            switch self {
            case .auto: return "Auto"
            case .best: return "Best Available"
            case .height(let lines): return "\(lines)p"
            }
        }
    }

    public enum Failure: LocalizedError {
        case invalid, unsupported, unavailable
        public var errorDescription: String? {
            switch self {
            case .invalid: return "yt-dlp did not return a single playable video."
            case .unsupported: return "No compatible, unprotected stream with audio was found."
            case .unavailable: return "This quality is no longer available. Try Auto."
            }
        }
    }

    public struct Variant: Sendable {
        public let video: MediaSource
        public let audio: MediaSource?
        public let headers: HTTPHeaders
        public let height: Int?
        fileprivate let bitrate: Double
    }

    public let title: String?
    public let thumbnail: URL?
    public let isLive: Bool
    private let variants: [Variant]

    public var qualities: [Quality] {
        let heights = Set(variants.compactMap(\.height))
        return [.auto] + [480, 720, 1080, 1440, 2160].filter(heights.contains).map(Quality.height) + [.best]
    }

    public func select(_ quality: Quality) throws -> Variant {
        // Prefer the best known resolution within a conservative automatic
        // budget. For equal heights favor self-contained streams.
        switch quality {
        case .auto:
            if let item = variants.last(where: { (1...1080).contains($0.height ?? 0) }) { return item }
            return variants.first!
        case .height(let height):
            guard let item = variants.last(where: { $0.height == height }) else { throw Failure.unavailable }
            return item
        case .best: return variants.last!
        }
    }

    private typealias Fields = [String: Any]

    public init(data: Data) throws {
        guard let document = (try? JSONSerialization.jsonObject(with: data)) as? Fields,
              document["entries"] == nil, document["_type"] as? String != "playlist",
              document["has_drm"] as? Bool != true else { throw Failure.invalid }
        let live = document["is_live"] as? Bool == true || document["live_status"] as? String == "is_live"
        isLive = live
        let rawTitle = (document["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let rawTitle, !rawTitle.isEmpty, !rawTitle.contains("://"),
           rawTitle.rangeOfCharacter(from: .controlCharacters) == nil {
            title = String(rawTitle.prefix(240))
        } else {
            title = nil
        }
        let thumbnails = document["thumbnails"] as? [Fields]
        let image = document["thumbnail"] as? String ?? thumbnails?.last?["url"] as? String
        thumbnail = image.flatMap { Self.httpSource($0, live: false)?.originalURL }
        let defaults = document["http_headers"] as? [String: String] ?? [:]
        var formats = document["formats"] as? [Fields] ?? []
        if formats.isEmpty { formats = document["requested_formats"] as? [Fields] ?? [document] }
        // Limit work on malformed extractor output. Headers are combined
        // only when compatible because mpv shares them across both streams.
        let streams = formats.prefix(1024).compactMap { stream -> Stream? in
            guard let url = stream["url"] as? String, let source = Self.httpSource(url, live: live),
                  stream["has_drm"] as? Bool != true,
                  ["https", "http", "m3u8_native", "m3u8"].contains(stream["protocol"] as? String ?? "https"),
                  stream["vcodec"] as? String != "none" || stream["acodec"] as? String != "none" else { return nil }
            let fields = defaults.merging(stream["http_headers"] as? [String: String] ?? [:]) { _, value in value }
            var headers = HTTPHeaders()
            for (name, value) in fields {
                // yt-dlp also emits Accept-Encoding, Cookie, etc. Only
                // pass the small public subset needed for media delivery.
                let lower = name.lowercased()
                guard ["referer", "user-agent", "origin", "accept", "accept-language", "sec-fetch-mode",
                       "sec-fetch-site", "sec-fetch-dest", "dnt"].contains(lower) else { continue }
                do { try headers.add(name, value) } catch { return nil }
            }
            let audioOnly = stream["vcodec"] as? String == "none"
            let height = (stream["height"] as? NSNumber)?.intValue
            return Stream(source: source, headers: headers, audioOnly: audioOnly,
                          videoOnly: stream["acodec"] as? String == "none",
                          height: height.flatMap { (1...16384).contains($0) ? $0 : nil },
                          bitrate: stream[audioOnly ? "abr" : "tbr"] as? Double ?? 0)
        }
        let audio = streams.filter(\.audioOnly).sorted { $0.bitrate > $1.bitrate }
        let playable = streams.filter { !$0.audioOnly }.compactMap { stream -> Variant? in
            if stream.videoOnly {
                for track in audio {
                    guard let headers = try? stream.headers.combined(with: track.headers) else { continue }
                    return Variant(video: stream.source, audio: track.source, headers: headers,
                                   height: stream.height, bitrate: stream.bitrate)
                }
                return nil
            }
            return Variant(video: stream.source, audio: nil, headers: stream.headers,
                           height: stream.height, bitrate: stream.bitrate)
        }
        guard !playable.isEmpty else { throw Failure.unsupported }
        variants = playable.sorted {
            if $0.height != $1.height { return ($0.height ?? 0) < ($1.height ?? 0) }
            if ($0.audio == nil) != ($1.audio == nil) { return $0.audio != nil }
            return $0.bitrate < $1.bitrate
        }
    }

    private struct Stream {
        let source: MediaSource
        let headers: HTTPHeaders
        let audioOnly: Bool
        let videoOnly: Bool
        let height: Int?
        let bitrate: Double
    }

    private static func httpSource(_ raw: String, live: Bool) -> MediaSource? {
        guard raw.lowercased().hasPrefix("https://") || raw.lowercased().hasPrefix("http://") else { return nil }
        return try? MediaSource(network: raw, mode: live ? .live : .direct)
    }
}
