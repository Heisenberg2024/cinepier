import XCTest
import CinePierCore

final class BrowserLinkTests: XCTestCase {
    func testDecodesTheEnvelopeOnceAndPreservesEveryInnerEscapeAndPlus() throws {
        let inner = "https://media.example/caf%C3%A9%2Ffilm%20A.mp4?a=b%26c&x=%2B+z%3D#t=2"
        let url = try XCTUnwrap(URL(string: "cinepier://open?url=https%3A%2F%2Fmedia.example%2Fcaf%25C3%25A9%252Ffilm%2520A.mp4%3Fa%3Db%2526c%26x%3D%252B%2Bz%253D%23t%3D2"))
        let source = try BrowserLink.source(from: url)
        XCTAssertEqual(source.playbackArgument, inner)
        XCTAssertEqual(source.kind, .remoteURL)
        XCTAssertFalse(PlaybackHistory.canRemember(source))
        let web = try XCTUnwrap(URL(string: "CinePier://OPEN/?url=https%3A%2F%2Fyoutu.be%2Fabcdefghijkl"))
        XCTAssertEqual(try BrowserLink.source(from: web).kind, .websiteURL)
    }

    func testOnlyAcceptsAnExplicitNetworkTargetAndNeverURLSuppliedOptions() throws {
        for raw in [
            "superresplayer://open?url=https://a.test",
            "other://open?url=https://a.test", "cinepier://play?url=https://a.test",
            "cinepier://open/path?url=https://a.test", "cinepier://open:22?url=https://a.test",
            "cinepier://user@open?url=https://a.test", "cinepier://open?url=",
            "cinepier://open?url=//a.test", "cinepier://open?url=example.org",
            "cinepier://open?url=https://a.test#other",
            "cinepier://open?url=https://a.test&url=https://b.test",
            "cinepier://open?url=https://a.test&script=test", "cinepier://open?url=https://a.test&",
            "cinepier://open?url=file%3A%2F%2F%2Fetc%2Fhosts",
            "cinepier://open?url=%2Ftmp%2Fclip.mp4",
            "cinepier://open?url=https%253A%252F%252Fa.test",
            "cinepier://open?url=javascript%3Avoid(0)", "cinepier://open?url=data%3Atext%2Fplain,hello",
            "cinepier://open?url=https%3A%2F%2Fa.test%2F%0D%0Aheader",
            "cinepier://open?url=https%3A%2F%2Fa.test%2F%2500",
            "cinepier://open?url=https%3A%2F%2Fa%3Ab%40a.test",
            "cinepier://open?url=https://a.test/" + String(repeating: "z", count: 33_000)
        ] {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertThrowsError(try BrowserLink.source(from: url), String(raw.prefix(78)))
        }
    }
}
