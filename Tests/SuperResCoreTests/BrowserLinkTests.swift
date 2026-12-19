import XCTest
import SuperResCore

final class BrowserLinkTests: XCTestCase {
    func testDecodesTheEnvelopeOnceAndPreservesEveryInnerEscapeAndPlus() throws {
        let inner = "https://media.example/caf%C3%A9%2Ffilm%20A.mp4?a=b%26c&x=%2B+z%3D#t=2"
        let url = try XCTUnwrap(URL(string: "superresplayer://open?url=https%3A%2F%2Fmedia.example%2Fcaf%25C3%25A9%252Ffilm%2520A.mp4%3Fa%3Db%2526c%26x%3D%252B%2Bz%253D%23t%3D2"))
        let source = try BrowserLink.source(from: url)
        XCTAssertEqual(source.playbackArgument, inner)
        XCTAssertEqual(source.kind, .remoteURL)
        XCTAssertFalse(PlaybackHistory.canRemember(source))
        let web = try XCTUnwrap(URL(string: "SuperResPlayer://OPEN/?url=https%3A%2F%2Fyoutu.be%2Fabcdefghijkl"))
        XCTAssertEqual(try BrowserLink.source(from: web).kind, .websiteURL)
    }

    func testOnlyAcceptsAnExplicitNetworkTargetAndNeverURLSuppliedOptions() throws {
        for raw in [
            "other://open?url=https://a.test", "superresplayer://play?url=https://a.test",
            "superresplayer://open/path?url=https://a.test", "superresplayer://open:22?url=https://a.test",
            "superresplayer://user@open?url=https://a.test", "superresplayer://open?url=",
            "superresplayer://open?url=//a.test", "superresplayer://open?url=example.org",
            "superresplayer://open?url=https://a.test#other",
            "superresplayer://open?url=https://a.test&url=https://b.test",
            "superresplayer://open?url=https://a.test&script=test", "superresplayer://open?url=https://a.test&",
            "superresplayer://open?url=file%3A%2F%2F%2Fetc%2Fhosts",
            "superresplayer://open?url=%2Ftmp%2Fclip.mp4",
            "superresplayer://open?url=https%253A%252F%252Fa.test",
            "superresplayer://open?url=javascript%3Avoid(0)", "superresplayer://open?url=data%3Atext%2Fplain,hello",
            "superresplayer://open?url=https%3A%2F%2Fa.test%2F%0D%0Aheader",
            "superresplayer://open?url=https%3A%2F%2Fa.test%2F%2500",
            "superresplayer://open?url=https%3A%2F%2Fa%3Ab%40a.test",
            "superresplayer://open?url=https://a.test/" + String(repeating: "z", count: 33_000)
        ] {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertThrowsError(try BrowserLink.source(from: url), String(raw.prefix(78)))
        }
    }
}
