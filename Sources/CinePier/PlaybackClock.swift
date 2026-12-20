import Combine
import Foundation

/// The transport reads the latest mpv position, even between UI updates.
/// Rendering and A/V synchronization use mpv's own timestamps.
final class PlaybackClock: ObservableObject {
    let objectWillChange = ObservableObjectPublisher()
    private var position: TimeInterval = 0
    private var lastRefresh = -Double.infinity
    private var lastPublished: TimeInterval = 0

    var currentTime: TimeInterval {
        get { position }
        set { receive(newValue, immediate: true) }
    }

    /// A progress slider does not need to drive SwiftUI at source FPS.
    /// Keep full precision for seeks, scrubbing and generated subtitle cues.
    func receive(_ time: TimeInterval, immediate: Bool,
                 now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard time.isFinite, time != position || (immediate && time != lastPublished) else { return }
        if immediate || time < position || time - position > 0.25 ||
            floor(time) != floor(position) || now - lastRefresh >= 1.0 / 12 {
            lastRefresh = now
            lastPublished = time
            objectWillChange.send()
        }
        position = time
    }
}
