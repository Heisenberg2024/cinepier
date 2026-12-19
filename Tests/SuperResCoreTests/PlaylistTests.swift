import XCTest
import SuperResCore

final class PlaylistTests: XCTestCase {
    private func list(_ names: [String] = ["a", "b", "c"]) throws -> Playlist {
        var queue = Playlist()
        queue.append(try names.map { try Playlist.Item(MediaSource(network: "https://example.org/\($0).mp4")) })
        return queue
    }

    func testRepeatOneAppliesOnlyToNaturalEndAndAllWraps() throws {
        var queue = try list()
        let ids = queue.items.map(\.id)
        XCTAssertEqual(queue.currentID, ids[0])
        XCTAssertNil(queue.previous)
        XCTAssertEqual(queue.afterEnd, ids[1])
        queue.repeatMode = .one
        XCTAssertEqual(queue.afterEnd, ids[0])
        XCTAssertEqual(queue.next, ids[1])
        XCTAssertTrue(queue.select(ids[2]))
        XCTAssertNil(queue.next)
        queue.repeatMode = .off
        XCTAssertNil(queue.afterEnd)
        queue.repeatMode = .all
        XCTAssertEqual(queue.next, ids[0])
        XCTAssertEqual(queue.afterEnd, ids[0])
        XCTAssertTrue(queue.select(ids[0]))
        XCTAssertEqual(queue.previous, ids[2])
        XCTAssertFalse(queue.select(UUID()))
        XCTAssertEqual(queue.currentID, ids[0])
    }

    func testReorderAndRemovalUseOccurrenceIDsEvenWithDuplicateURLs() throws {
        var queue = try list(["a", "a", "b"])
        let ids = queue.items.map(\.id)
        XCTAssertEqual(Set(ids).count, 3)
        XCTAssertTrue(queue.select(ids[1]))
        queue.move(ids[1], by: 1)
        XCTAssertEqual(queue.currentID, ids[1])
        XCTAssertEqual(queue.items.map(\.id), [ids[0], ids[2], ids[1]])
        queue.remove(ids[0])
        XCTAssertEqual(queue.currentID, ids[1])
        XCTAssertEqual(queue.previous, ids[2])
        queue.remove(ids[1])
        XCTAssertEqual(queue.currentID, ids[2])
        queue.repeatMode = .all
        XCTAssertNil(queue.next)
        XCTAssertEqual(queue.afterEnd, ids[2])
        queue.remove(ids[2])
        XCTAssertNil(queue.currentID)
        XCTAssertNil(queue.next)
        XCTAssertNil(queue.previous)
        XCTAssertNil(queue.afterEnd)
    }

    func testReusingTheSameRequestKeepsDistinctOccurrences() throws {
        var queue = try list(["a"])
        let request = try XCTUnwrap(queue.current)
        queue.append([request, request])
        let ids = queue.items.map(\.id)
        XCTAssertEqual(Set(ids).count, 3)
        XCTAssertEqual(ids[0], request.id)
        XCTAssertTrue(queue.select(ids[1]))
        XCTAssertEqual(queue.previous, ids[0])
        XCTAssertEqual(queue.next, ids[2])
        XCTAssertEqual(queue.items.map(\.source), Array(repeating: request.source, count: 3))
    }

    func testSignedURLsAndHeaderRequestsStayEphemeralAndLabelsHideTheirSecrets() throws {
        let signed = try MediaSource(network: "https://media.test/secret/123456789123/video?auth=do-not-display")
        let headers = try HTTPHeaders(custom: "X-Test: only-for-this-item")
        var q = try list([])
        q.append([.init(signed, remember: true), .init(try MediaSource(network: "https://example.org/a"), headers: headers, remember: true)])
        XCTAssertTrue(q.items.allSatisfy { !$0.remember })
        XCTAssertEqual(q.items[0].label, "media.test")
        XCTAssertTrue(q.items[0].headers.fields.isEmpty)
        XCTAssertEqual(q.items[1].headers.fields["X-Test"], "only-for-this-item")
        let local = try MediaSource(file: URL(fileURLWithPath: "/tmp/b.mp4"))
        q.append([.init(local)])
        XCTAssertTrue(q.items[2].remember)
        q.forget()
        XCTAssertTrue(q.items.allSatisfy { !$0.remember })
    }
}
