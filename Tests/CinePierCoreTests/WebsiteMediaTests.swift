import XCTest
@testable import CinePierCore

final class WebsiteMediaTests: XCTestCase {
    func testOffersOnlyUsableVariantsAndPairsAudioEvenAtHighestResolution() throws {
        let json = #"""
        {"title":"Sample","thumbnail":"https://img.example/preview.jpg","http_headers":{"Cookie":"private","User-Agent":"Test"},
         "formats":[
           {"url":"https://example.org/360","height":360,"vcodec":"h264","acodec":"aac"},
           {"url":"https://example.org/720","height":720,"vcodec":"h264","acodec":"aac"},
           {"url":"https://example.org/1080","height":1080,"vcodec":"h264","acodec":"none","http_headers":{"Referer":"https://example.org/"}},
           {"url":"https://example.org/2160","height":2160,"vcodec":"av1","acodec":"none"},
           {"url":"https://example.org/audio","abr":128,"vcodec":"none","acodec":"aac"},
           {"url":"https://example.org/low","abr":32,"vcodec":"none","acodec":"aac"},
           {"url":"https://example.org/drm","height":1440,"vcodec":"h264","has_drm":true},
           {"url":"file:///tmp/invalid","height":480,"vcodec":"h264"}]}
        """#
        let result = try WebsiteMedia(data: Data(json.utf8))
        XCTAssertEqual(result.title, "Sample")
        XCTAssertEqual(result.thumbnail?.host, "img.example")
        XCTAssertEqual(result.qualities, [.auto, .height(720), .height(1080), .height(2160), .best])
        let best = try result.select(.best)
        XCTAssertEqual(best.video.playbackArgument, "https://example.org/2160")
        XCTAssertEqual(best.audio?.playbackArgument, "https://example.org/audio")
        XCTAssertNil(best.headers.fields["Cookie"])
        XCTAssertEqual(best.headers.fields["User-Agent"], "Test")
        let auto = try result.select(.auto)
        XCTAssertEqual(auto.video.playbackArgument, "https://example.org/1080")
        XCTAssertEqual(auto.headers.fields["Referer"], "https://example.org/")
        XCTAssertNil(try result.select(.height(720)).audio)
        XCTAssertThrowsError(try result.select(.height(480)))
    }

    func testNoSilentVideoWhenAudioIsMissingOrRequiresConflictingHeaders() throws {
        let json = #"""
        {"formats":[{"url":"https://host/720","height":720,"acodec":"aac"},
         {"url":"https://host/2160","height":2160,"acodec":"none","http_headers":{"User-Agent":"Video"}},
         {"url":"https://host/audio","vcodec":"none","acodec":"opus","http_headers":{"User-Agent":"Audio"}}]}
        """#
        let result = try WebsiteMedia(data: Data(json.utf8))
        XCTAssertEqual(try result.select(.best).video.playbackArgument, "https://host/720")
        for invalid in [#"{"url":"https://host/v","acodec":"none"}"#,
                        #"{"url":"https://host/v","has_drm":true}"#, #"{"url":"edl://bad"}"#,
                        #"{"_type":"playlist","entries":[]}"#, #"{"url":"https://host/x","protocol":"http_dash_segments"}"#,
                        #"{"url":"file:///tmp/movie.mkv"}"#, "not JSON"] {
            XCTAssertThrowsError(try WebsiteMedia(data: Data(invalid.utf8)))
        }
    }

    func testLiveManifestCanBeOfferedWithoutAnInventedHeight() throws {
        let media = try WebsiteMedia(data: Data(#"{"is_live":true,"url":"https://host/master.m3u8","protocol":"m3u8_native"}"#.utf8))
        XCTAssertTrue(media.isLive)
        XCTAssertEqual(media.qualities, [.auto, .best])
        XCTAssertEqual(try media.select(.auto).video.kind, .liveStream)
    }
}
