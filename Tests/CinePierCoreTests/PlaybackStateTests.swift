import XCTest
@testable import CinePierCore

final class PlaybackStateTests: XCTestCase {
    func testPauseBufferSeekAndTerminalEventsAreDistinct() {
        var player = PlaybackStateMachine()
        XCTAssertEqual(player.state, .idle)
        player.transition(.preparing)
        player.transition(.resolving)
        player.transition(.connecting)
        player.setPaused(false)
        XCTAssertEqual(player.state, .connecting)
        player.loaded()
        player.setBuffering(true)
        XCTAssertEqual(player.state, .buffering)
        XCTAssertTrue(player.wantsPlayback)
        player.setPaused(true)
        XCTAssertEqual(player.state, .paused)
        player.setSeeking(true)
        XCTAssertEqual(player.state, .seeking)
        player.setSeeking(false)
        XCTAssertEqual(player.state, .paused)
        player.setPaused(false)
        XCTAssertEqual(player.state, .buffering)
        player.setBuffering(false)
        XCTAssertEqual(player.state, .playing)
        player.transition(.finished)
        player.setPaused(false)
        XCTAssertEqual(player.state, .finished)
        player.setSeeking(true)
        player.setPaused(false)
        player.setSeeking(false)
        XCTAssertEqual(player.state, .playing)
        player.transition(.reconnecting)
        player.setBuffering(false)
        XCTAssertEqual(player.state, .reconnecting)
        player.transition(.failed)
        player.setSeeking(true)
        player.setPaused(false)
        XCTAssertEqual(player.state, .failed)
    }

    func testBoundedCacheAndReconnections() throws {
        var config = NetworkConfiguration()
        let live = config.effective(live: true)
        let vod = config.effective(live: false)
        XCTAssertLessThan(live.forwardSeconds, vod.forwardSeconds)
        XCTAssertLessThan(live.memoryMiB, vod.memoryMiB)
        XCTAssertFalse(vod.disk)
        config.mode = .large
        config.memoryMiB = Int.max
        config.forwardSeconds = 0
        config.backwardSeconds = Int.max
        config.timeoutSeconds = Int.min
        config.retryCount = Int.max
        config.useDisk = true
        let limit = config.effective(live: false)
        XCTAssertLessThanOrEqual(limit.memoryMiB, 512)
        XCTAssertGreaterThan(limit.timeoutSeconds, 0)
        XCTAssertTrue(limit.disk)
        XCTAssertFalse(config.effective(live: true).disk)
        XCTAssertNil(limit.retryDelay(after: 3))
        XCTAssertNotNil(limit.retryDelay(after: 0))
        let options = limit.mpvOptions
        let forward = try XCTUnwrap(Int(options["demuxer-max-bytes"] ?? ""))
        let backward = try XCTUnwrap(Int(options["demuxer-max-back-bytes"] ?? ""))
        XCTAssertGreaterThan(forward, 0)
        XCTAssertGreaterThan(backward, 0)
        XCTAssertLessThanOrEqual(forward + backward, 512 * 1024 * 1024)
        config.backwardSeconds = 0
        XCTAssertEqual(config.effective(live: false).mpvOptions["demuxer-max-back-bytes"], "0")
    }

    func testUnexpectedEOFDoesNotMisreportLiveOrTruncatedVODAsFinished() {
        XCTAssertTrue(PlaybackStateMachine.interrupted(position: 4, duration: 60, live: false))
        XCTAssertTrue(PlaybackStateMachine.interrupted(position: 80, duration: 0, live: true))
        XCTAssertFalse(PlaybackStateMachine.interrupted(position: 0, duration: 0, live: false))
        XCTAssertFalse(PlaybackStateMachine.interrupted(position: 59.7, duration: 60, live: false))
    }

    func testRejectsMalformedFrameSizesBeforeAllocatingOrNarrowing() {
        XCTAssertFalse(VideoMath.canAllocatePlaybackFrame(width: Int.max, height: 2))
        XCTAssertFalse(VideoMath.canAllocatePlaybackFrame(width: 1, height: -1))
        XCTAssertFalse(VideoMath.canAllocatePlaybackFrame(width: 16384, height: 16384))
        XCTAssertTrue(VideoMath.canAllocatePlaybackFrame(width: 8192, height: 4320))
        XCTAssertTrue(VideoMath.canAllocatePlaybackFrame(width: 2160, height: 3840))
    }
}
