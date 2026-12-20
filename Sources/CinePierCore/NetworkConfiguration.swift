import Foundation

public struct NetworkConfiguration: Equatable, Sendable {
    public enum Mode: String, CaseIterable, Sendable {
        case automatic = "Auto"
        case lowLatency = "Low Latency"
        case balanced = "Balanced"
        case large = "Large"
    }

    public var mode: Mode = .automatic
    public var memoryMiB: Int?
    public var forwardSeconds: Int?
    public var backwardSeconds: Int?
    public var timeoutSeconds: Int?
    public var retryCount: Int?
    public var useDisk = false
    public init() {}

    public struct Effective: Equatable, Sendable {
        public let memoryMiB: Int
        public let forwardSeconds: Int
        public let backwardSeconds: Int
        public let timeoutSeconds: Int
        public let retryCount: Int
        public let disk: Bool
        let lowLatency: Bool

        public func retryDelay(after attempt: Int) -> TimeInterval? {
            guard attempt >= 0, attempt < retryCount else { return nil }
            return Double(1 << attempt)
        }

        public var mpvOptions: [String: String] {
            let bytes = memoryMiB * 1024 * 1024
            // mpv exposes only a byte limit for the back buffer. Split
            // the total budget by estimated duration at constant bitrate.
            let back = min(bytes / 2, bytes * backwardSeconds / (forwardSeconds + backwardSeconds))
            return [
                "cache": "yes", "cache-on-disk": disk ? "yes" : "no",
                "cache-secs": String(forwardSeconds),
                "demuxer-readahead-secs": String(forwardSeconds),
                "demuxer-max-bytes": String(bytes - back), "demuxer-max-back-bytes": String(back),
                "demuxer-donate-buffer": "no", "cache-pause": "yes",
                "cache-pause-wait": lowLatency ? "0.25" : "1",
                "network-timeout": String(timeoutSeconds)
            ]
        }
    }

    public func effective(live: Bool) -> Effective {
        let preset = mode == .automatic ? (live ? Mode.lowLatency : .balanced) : mode
        let defaults: (memory: Int, forward: Int, back: Int, timeout: Int, retries: Int)
        switch preset {
        case .lowLatency: defaults = (24, 2, 0, 6, 1)
        case .automatic, .balanced: defaults = (96, 20, 6, 12, 2)
        case .large: defaults = (256, 60, 15, 20, 2)
        }
        return Effective(memoryMiB: min(512, max(8, memoryMiB ?? defaults.memory)),
                         forwardSeconds: min(120, max(1, forwardSeconds ?? defaults.forward)),
                         backwardSeconds: min(60, max(0, backwardSeconds ?? defaults.back)),
                         timeoutSeconds: min(60, max(3, timeoutSeconds ?? defaults.timeout)),
                         retryCount: min(3, max(0, retryCount ?? defaults.retries)),
                         disk: useDisk && !live, lowLatency: preset == .lowLatency)
    }
}
