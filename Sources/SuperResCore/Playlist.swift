import Foundation

/// Ordered, session-only requests. Each occurrence has an identity, even when
/// two entries share a URL. Signed variants returned by yt-dlp never go here.
public struct Playlist: Sendable {
    public enum RepeatMode: String, CaseIterable, Sendable {
        case off = "Off", one = "One", all = "All"
    }

    public struct Item: Identifiable, Sendable {
        public fileprivate(set) var id = UUID()
        public let source: MediaSource
        public let externalFile: Bool
        public let headers: HTTPHeaders
        public let extractor: URL?
        public let network: NetworkConfiguration
        public fileprivate(set) var quality: WebsiteMedia.Quality
        public fileprivate(set) var remember: Bool

        public init(_ source: MediaSource, headers: HTTPHeaders = HTTPHeaders(), remember: Bool? = nil,
                    extractor: URL? = nil, quality: WebsiteMedia.Quality = .auto,
                    network: NetworkConfiguration = NetworkConfiguration(), externalFile: Bool = false) {
            self.source = source
            self.externalFile = externalFile && source.originalURL.isFileURL
            self.headers = headers
            self.remember = (remember ?? !source.isStream) && headers.fields.isEmpty && PlaybackHistory.canRemember(source)
            self.extractor = extractor
            self.quality = quality
            self.network = network
        }

        public var label: String {
            guard source.isStream, remember else { return source.displayName }
            let name = source.originalURL.lastPathComponent
            return name.isEmpty || name == "/" ? source.displayName : "\(name) · \(source.displayName)"
        }
    }

    public private(set) var items: [Item] = []
    public private(set) var currentID: UUID?
    public var repeatMode: RepeatMode = .off

    public init() {}

    private var index: Int? { items.firstIndex { $0.id == currentID } }
    public var current: Item? { index.map { items[$0] } }
    public var previous: UUID? { neighbor(-1) }
    public var next: UUID? { neighbor(1) }

    /// Explicit transport skips ignore Repeat One. A single looping movie
    /// has no other row to skip to, but can still restart at a natural EOF.
    public var afterEnd: UUID? {
        if repeatMode == .one || (repeatMode == .all && items.count == 1) { return currentID }
        return next
    }

    private func neighbor(_ direction: Int) -> UUID? {
        guard items.count > 1, let index else { return nil }
        let target = index + direction
        if items.indices.contains(target) { return items[target].id }
        guard repeatMode == .all else { return nil }
        return direction > 0 ? items.first?.id : items.last?.id
    }

    public mutating func append(_ additions: [Item]) {
        var identifiers = Set(items.map(\.id))
        for var item in additions {
            while !identifiers.insert(item.id).inserted { item.id = UUID() }
            items.append(item)
        }
        if currentID == nil { currentID = items.first?.id }
    }

    @discardableResult
    public mutating func select(_ id: UUID) -> Bool {
        guard items.contains(where: { $0.id == id }) else { return false }
        currentID = id
        return true
    }

    public mutating func remove(_ id: UUID) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        items.remove(at: i)
        if id == currentID {
            currentID = items.indices.contains(i) ? items[i].id : items.last?.id
        }
    }

    public mutating func move(_ id: UUID, by step: Int) {
        guard step == -1 || step == 1, let i = items.firstIndex(where: { $0.id == id }),
              items.indices.contains(i + step) else { return }
        items.swapAt(i, i + step)
    }

    public mutating func setQuality(_ value: WebsiteMedia.Quality) {
        if let index { items[index].quality = value }
    }

    /// Retries, repeat and explicit item changes must all respect a later
    /// decision to clear history or to enter private playback.
    public mutating func forget(_ source: MediaSource? = nil) {
        let id = source?.historyID
        for i in items.indices where id == nil || items[i].source.historyID == id {
            items[i].remember = false
        }
    }
}
