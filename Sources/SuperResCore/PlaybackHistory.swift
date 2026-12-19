import Foundation

extension MediaSource {
    /// Finder and Open File can report different spellings of macOS system
    /// links. Compare them without resolving arbitrary user or network paths
    /// on the main thread. Always play and persist the original URL.
    public var historyID: String {
        guard originalURL.isFileURL else { return originalURL.absoluteString }
        var path = originalURL.path
        #if os(macOS)
        if path.hasPrefix("/private/tmp/") || path.hasPrefix("/private/var/") || path.hasPrefix("/private/etc/") {
            path.removeFirst("/private".count)
        }
        #endif
        return URL(fileURLWithPath: path, isDirectory: false).absoluteString
    }
}

/// Bounded original sources only. In particular, no resolver results, live
/// keys, URL credentials, fragments, arbitrary queries or request headers.
public struct PlaybackHistory {
    public struct Entry: Identifiable {
        public let source: MediaSource
        public var id: String { source.historyID }
        public var label: String {
            source.isStream ? source.originalURL.absoluteString : source.displayName
        }
        public fileprivate(set) var position: Double = 0
    }

    private struct Record: Codable {
        let url: URL
        let kind: MediaSource.Kind
        let position: Double
    }
    private static let key = "recentPlayback.v1"
    private let store: UserDefaults
    public private(set) var entries: [Entry] = []

    public init(store: UserDefaults) {
        self.store = store
        guard let data = store.data(forKey: Self.key),
              let records = try? JSONDecoder().decode([Record].self, from: data) else { return }
        var seen = Set<String>()
        for record in records.prefix(20) {
            let source = record.url.isFileURL
                ? try? MediaSource(file: record.url, mounted: record.kind == .networkFile)
                : try? MediaSource(network: record.url.absoluteString, mode: record.kind == .websiteURL ? .website : .direct)
            guard let source, source.kind == record.kind, Self.canRemember(source),
                  seen.insert(source.historyID).inserted else { continue }
            entries.append(Entry(source: source, position: record.position))
        }
    }

    public static func canRemember(_ source: MediaSource) -> Bool {
        if source.originalURL.isFileURL { return true }
        let url = source.originalURL
        guard source.kind != .liveStream, url.fragment == nil, url.absoluteString.utf8.count <= 2048 else { return false }
        if let query = url.query {
            let host = url.host?.lowercased() ?? ""
            guard source.kind == .websiteURL, host == "youtube.com" || host.hasSuffix(".youtube.com"),
                  url.path == "/watch", query.range(of: #"^v=[A-Za-z0-9_-]{11}$"#, options: .regularExpression) != nil
            else { return false }
        }
        let path = url.path(percentEncoded: false).lowercased()
        return path.range(of: #"(auth|token|sig(nature)?[=/]|secret|password|session|expires|credential|key[=/]|[=;%]|[a-z0-9_-]{20,}|[0-9]{10,})"#,
                          options: .regularExpression) == nil
    }

    public mutating func opened(_ source: MediaSource, headers: HTTPHeaders = HTTPHeaders()) {
        guard headers.fields.isEmpty, Self.canRemember(source) else { return }
        let id = source.historyID
        let previous = entries.first { $0.id == id }
        entries.removeAll { $0.id == id }
        entries.insert(Entry(source: source, position: previous?.position ?? 0), at: 0)
        entries = Array(entries.prefix(20))
        persist()
    }

    public func resume(_ source: MediaSource, duration: Double) -> Double? {
        let id = source.historyID
        guard let position = entries.first(where: { $0.id == id })?.position,
              duration.isFinite, position >= 5, position < duration - 5 else { return nil }
        return position
    }

    public mutating func save(_ source: MediaSource, position: Double, duration: Double) {
        let id = source.historyID
        guard position.isFinite, duration.isFinite, duration > 0,
              let i = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[i].position = position >= 5 && position < duration - 5 ? position : 0
        persist()
    }

    public mutating func remove(_ source: MediaSource) {
        let id = source.historyID
        entries.removeAll { $0.id == id }
        persist()
    }

    public mutating func clear() {
        entries.removeAll()
        store.removeObject(forKey: Self.key)
    }

    private func persist() {
        let records = entries.map { Record(url: $0.source.originalURL, kind: $0.source.kind, position: $0.position) }
        if let data = try? JSONEncoder().encode(records) { store.set(data, forKey: Self.key) }
    }
}
