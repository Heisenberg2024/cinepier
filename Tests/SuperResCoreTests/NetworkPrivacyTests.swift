import XCTest
@testable import SuperResCore

final class NetworkPrivacyTests: XCTestCase {
    func testRejectsHeaderInjectionCredentialsAndRequestFraming() throws {
        let safe = try HTTPHeaders(userAgent: "Player/1", referer: "https://example.org/", custom: "X-Test: a,b\nAccept-Language: zh")
        XCTAssertEqual(safe.fields["X-Test"], "a,b")
        XCTAssertEqual(safe.fields["User-Agent"], "Player/1")
        for bad in ["Missing", "Cookie: data", "aUThorization: value", "Host: localhost", "Range: bytes=0-",
                    "X-T: a\rb", "X-A: one\nx-a: two", "Content-Length: 1", "X-B: a\u{0}b", "X-Key: a\n Bad: b"] {
            XCTAssertThrowsError(try HTTPHeaders(custom: bad), bad)
        }
        var headers = HTTPHeaders()
        XCTAssertThrowsError(try headers.add("X-Test\n", "one"))
        XCTAssertThrowsError(try headers.add("X-ApiKey", "two"))
        XCTAssertThrowsError(try headers.add("X-Access-Key", "three"))
        XCTAssertThrowsError(try HTTPHeaders(userAgent: "x\r\nCookie: injected"))
        XCTAssertThrowsError(try HTTPHeaders(referer: "file:///tmp/example"))
        XCTAssertThrowsError(try HTTPHeaders(referer: "https://example.org/path?token=abc"))
        XCTAssertThrowsError(try HTTPHeaders(referer: "https://example.org/path#private"))
        XCTAssertThrowsError(try HTTPHeaders(custom: "Origin: https://example.org/other"))
        XCTAssertThrowsError(try HTTPHeaders(custom: "Origin: https://example.org/?v=secret"))
        XCTAssertNoThrow(try HTTPHeaders(custom: "Origin: https://example.org:443"))
    }

    func testUnsafeURLsAndHeadersCannotEnterPersistentHistory() throws {
        let store = try temporaryStore()
        var history = PlaybackHistory(store: store)
        for url in ["https://example.org/movie?token=secret", "https://example.org/path#secret",
                    "https://example.org/auth/secret/movie.m3u8", "rtmp://localhost/live/secret",
                    "https://example.org/secret=abc/one", "https://example.org/abcdef0123456789abcdef0123456789/file",
                    "https://media.example/hls/fA6vRt1BuIPz2oYU3SA8yg/1893456000/movie.mp4",
                    "https://server.example/x/1893456000/shortKey/clip",
                    "https://youtube.com/watch?v=test&sig=secret"] {
            history.opened(try MediaSource(network: url))
        }
        history.opened(try MediaSource(network: "https://example.org/v"), headers: try HTTPHeaders(custom: "X-Test: secret"))
        XCTAssertTrue(history.entries.isEmpty)
        XCTAssertTrue(PlaybackHistory(store: store).entries.isEmpty)
    }

    func testRecentDeduplicationResumeEndAndClear() throws {
        let store = try temporaryStore()
        var history = PlaybackHistory(store: store)
        let remote = try MediaSource(network: "https://example.org/视频.mp4")
        let local = try MediaSource(file: URL(fileURLWithPath: "/Users/test/100%.mp4"))
        history.opened(remote)
        history.save(remote, position: 40, duration: 90)
        history.opened(local)
        history.opened(try MediaSource(network: remote.playbackArgument))
        XCTAssertEqual(history.entries.count, 2)
        XCTAssertEqual(history.entries.first?.source.playbackArgument, remote.playbackArgument)
        XCTAssertEqual(PlaybackHistory(store: store).resume(remote, duration: 90), 40)
        history.save(remote, position: 89, duration: 90)
        XCTAssertNil(history.resume(remote, duration: 90))
        history.clear()
        history.save(remote, position: 10, duration: 90)
        XCTAssertTrue(PlaybackHistory(store: store).entries.isEmpty)
    }

    func testHistoryRecognizesMacOSFileAliasesWithoutChangingActualPaths() throws {
        let store = try temporaryStore()
        var history = PlaybackHistory(store: store)
        let first = try MediaSource(file: URL(fileURLWithPath: "/private/tmp/space 100%.mp4"))
        let second = try MediaSource(file: URL(fileURLWithPath: "/tmp/space 100%.mp4"))
        history.opened(first)
        history.save(first, position: 17, duration: 30)
        XCTAssertEqual(history.resume(second, duration: 30), 17)
        history.opened(second)
        XCTAssertEqual(history.entries.count, 1)
        XCTAssertEqual(history.entries.first?.source, second)
        XCTAssertEqual(PlaybackHistory(store: store).resume(first, duration: 30), 17)
        XCTAssertEqual(first.playbackArgument, "/private/tmp/space 100%.mp4")
        XCTAssertEqual(second.playbackArgument, "/tmp/space 100%.mp4")
        history.remove(first)
        XCTAssertTrue(history.entries.isEmpty)

        for path in ["/private/tmpother/a.mov", "/tmpother/a.mov", "/private/other/a.mov", "/other/a.mov"] {
            history.opened(try MediaSource(file: URL(fileURLWithPath: path)))
        }
        XCTAssertEqual(history.entries.count, 4)
    }

    func testOldHistoryWithTwoFileAliasesKeepsOnlyTheNewestPosition() throws {
        let store = try temporaryStore()
        let data = Data(#"[{"url":"file:///tmp/example.mp4","kind":"localFile","position":8},{"url":"file:///private/tmp/example.mp4","kind":"localFile","position":15}]"#.utf8)
        store.set(data, forKey: "recentPlayback.v1")
        let history = PlaybackHistory(store: store)
        XCTAssertEqual(history.entries.count, 1)
        XCTAssertEqual(history.entries.first?.position, 8)
    }

    private func temporaryStore() throws -> UserDefaults {
        let suite = "srv-history-\(UUID().uuidString)"
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { store.removePersistentDomain(forName: suite) }
        return store
    }
}
