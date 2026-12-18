import Foundation

public struct PlaybackStateMachine: Equatable, Sendable {
    public enum Phase: String, Sendable {
        case idle, preparing, resolving, connecting, buffering, playing, paused, seeking, reconnecting, finished, failed
    }

    public private(set) var state: Phase = .idle
    public private(set) var ready = false
    private var paused = false
    private var buffering = false
    private var seeking = false
    public var wantsPlayback: Bool { ready && !paused && state != .finished }
    public init() {}

    public mutating func transition(_ phase: Phase) {
        state = phase
        ready = phase == .finished
        paused = phase == .finished
        buffering = false
        seeking = false
    }

    public mutating func loaded() {
        ready = true
        state = .playing
        refresh()
    }

    public mutating func setPaused(_ value: Bool) {
        guard ready, state != .finished else { return }
        paused = value
        refresh()
    }

    public mutating func setBuffering(_ value: Bool) {
        guard ready, state != .finished else { return }
        buffering = value
        refresh()
    }

    public mutating func setSeeking(_ value: Bool) {
        guard ready, state != .finished || value else { return }
        seeking = value
        refresh()
    }

    private mutating func refresh() {
        if seeking { state = .seeking }
        else if paused { state = .paused }
        else if buffering { state = .buffering }
        else { state = .playing }
    }

    public static func interrupted(position: Double, duration: Double, live: Bool) -> Bool {
        if live && duration <= 0 { return true }
        return duration > 0 && position.isFinite && duration - position > max(1, min(3, duration * 0.02))
    }
}

public struct PlaybackMetrics: Equatable, Sendable {
    public let bytesPerSecond: Int64?
    public let bufferSeconds: Double?
    public let forwardBytes: Int64?
    public let totalBytes: Int64?
    public let videoBitrate: Double?
    public let avSync: Double?
    public let decoderDrops: Int64?
    public let outputDrops: Int64?

    public init(bytesPerSecond: Int64? = nil, bufferSeconds: Double? = nil,
                forwardBytes: Int64? = nil, totalBytes: Int64? = nil,
                videoBitrate: Double? = nil, avSync: Double? = nil,
                decoderDrops: Int64? = nil, outputDrops: Int64? = nil) {
        self.bytesPerSecond = bytesPerSecond.flatMap { $0 >= 0 ? $0 : nil }
        self.bufferSeconds = bufferSeconds.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        self.forwardBytes = forwardBytes.flatMap { $0 >= 0 ? $0 : nil }
        self.totalBytes = totalBytes.flatMap { $0 >= 0 ? $0 : nil }
        self.videoBitrate = videoBitrate.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        self.avSync = avSync.flatMap { $0.isFinite ? $0 : nil }
        self.decoderDrops = decoderDrops
        self.outputDrops = outputDrops
    }
}
