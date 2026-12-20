import Foundation
import XCTest
@testable import CinePierCore

final class MediaSourceTests: XCTestCase {
    func testLocalAndMountedFilesUseLiteralPaths() throws {
        let path = "/Volumes/Sample/电影 #1?100%+a%20.mkv"
        for mounted in [false, true] {
            let source = try MediaSource(file: URL(fileURLWithPath: path), mounted: mounted)
            XCTAssertEqual(source.kind, mounted ? .networkFile : .localFile)
            XCTAssertEqual(source.playbackArgument, path)
            XCTAssertEqual(source.displayName, "电影 #1?100%+a%20.mkv")
            XCTAssertEqual(source.localFile != nil, !mounted)
        }
        XCTAssertThrowsError(try MediaSource(file: XCTUnwrap(URL(string: "https://example.org/v"))))
        XCTAssertThrowsError(try MediaSource(file: XCTUnwrap(URL(string: "file://evil.example/tmp/path"))))
        for path in ["file:///movie?token=key", "file:///movie#secret", "file://user@localhost/movie"] {
            XCTAssertThrowsError(try MediaSource(file: XCTUnwrap(URL(string: path))))
        }
    }

    func testSignedHTTPPreservesExactEscapesOrderAndDuplicates() throws {
        let raw = "https://example.org/a%2fb%20c?q=one+two&q=%25%26%2F&x=aa==#t=1"
        let source = try MediaSource(network: "  \(raw)\n")
        XCTAssertEqual(source.playbackArgument, raw)
        XCTAssertNil(source.localFile)
        XCTAssertEqual(source.kind, .remoteURL)
        XCTAssertFalse(source.displayName.contains("one"))
        let mixed = try MediaSource(network: "https://example.org/中文 x%2Fy?z=a%20b")
        XCTAssertEqual(mixed.playbackArgument, "https://example.org/%E4%B8%AD%E6%96%87%20x%2Fy?z=a%20b")
        XCTAssertEqual(try MediaSource(network: "example.org/a.mp4").playbackArgument, "https://example.org/a.mp4")
        XCTAssertEqual(try MediaSource(network: "HTTP://[::1]:1234/f.mkv").playbackArgument, "http://[::1]:1234/f.mkv")
    }

    func testClassifiesByTransportAndUserChoiceNotExtension() throws {
        for path in ["v.m3u8", "v.mp4", "v.mpd", "v.mkv", "v.webm", "stream"] {
            XCTAssertEqual(try MediaSource(network: "http://127.0.0.1:5555/\(path)").kind, .remoteURL)
        }
        XCTAssertEqual(try MediaSource(network: "rtsp://localhost/cam").kind, .liveStream)
        XCTAssertEqual(try MediaSource(network: "rtmp://localhost/stream").kind, .liveStream)
        XCTAssertEqual(try MediaSource(network: "https://example.org/index.m3u8", mode: .live).kind, .liveStream)
        XCTAssertEqual(try MediaSource(network: "https://www.youtube.com/watch?v=demo").kind, .websiteURL)
        XCTAssertEqual(try MediaSource(network: "https://youtu.be/id", mode: .direct).kind, .remoteURL)
        XCTAssertEqual(try MediaSource(network: "https://badbilibili.com/page").kind, .remoteURL)
        XCTAssertEqual(try MediaSource(network: "https://example.org/page", mode: .website).kind, .websiteURL)
        XCTAssertThrowsError(try MediaSource(network: "rtsp://localhost/live", mode: .website))
    }

    func testRejectsInvalidAuthorityControlCharactersAndUnsafeSchemes() {
        for input in ["", "/Users/name/v.mp4", "file:///etc/hosts", "edl://v.mp4", "data:,x", "javascript:alert(1)",
                      "ytdl://site", "ftp://example.org/", "https://", "http:///foo", "http://wrong host/video",
                      "https://a:b@example.org", "https://host:65536/v", "https://host:0/v", "https://host:port/v",
                      "http://host:123456789123456789123456789/video", "http://host:+42/a", "https://.example.org",
                      "https://foo..bar/x", "https://host/abc%ZZ", "http://host/a\r\nHeader: value", "http://host/a%0Db", "http://host/\u{0}a",
                      "https://host\\@evil.example/x", "not a url", "--foo"] {
            XCTAssertThrowsError(try MediaSource(network: input), "Accepted \(input)")
        }
    }
}
