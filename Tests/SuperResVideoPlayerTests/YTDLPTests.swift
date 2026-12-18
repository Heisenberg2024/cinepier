import XCTest
import SuperResCore
@testable import SuperResVideoPlayer

final class YTDLPTests: XCTestCase {
    func testMissingExplicitPathNeverFallsBackToAnotherExecutable() {
        XCTAssertNil(YTDLPService.locate(customPath: "/does-not-exist/yt-dlp"))
        XCTAssertNil(YTDLPService.locate(customPath: "/bin/sh"))
    }

    func testTimeoutCancellationAndOutputLimit() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("yt-dlp")
        let marker = directory.appendingPathComponent("child")
        let script = """
        #!/bin/sh
        /bin/sleep 60 &
        echo "$!" > "\(marker.path)"
        wait
        """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let service = YTDLPService(executable: executable)
        let start = Date()
        do {
            _ = try await service.version(timeout: 0.4)
            XCTFail("Expected a timeout")
        } catch YTDLPService.Failure.timeout {}
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
        try await checkChildExited(marker)
        try FileManager.default.removeItem(at: marker)
        let task = Task { try await service.version(timeout: 30) }
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: marker.path) {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        task.cancel()
        do { _ = try await task.value; XCTFail("Must cancel") } catch is CancellationError {}
        try await checkChildExited(marker)
        try "#!/bin/sh\n/usr/bin/yes x\n".write(to: executable, atomically: false, encoding: .utf8)
        do { _ = try await service.version(timeout: 3); XCTFail("Unbounded stdout") }
        catch YTDLPService.Failure.oversized {}
    }

    private func checkChildExited(_ marker: URL) async throws {
        let raw = try String(contentsOf: marker, encoding: .utf8)
        let child = try XCTUnwrap(Int32(raw.trimmingCharacters(in: .whitespacesAndNewlines)))
        for _ in 0..<50 where kill(child, 0) == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertNotEqual(kill(child, 0), 0)
    }

    func testInstalledExtractorWithSyntheticWebsite() async throws {
        guard let base = ProcessInfo.processInfo.environment["SRV_TEST_HTTP"], base.hasPrefix("http://127.0.0.1:"),
              let path = YTDLPService.locate(customPath: "") else { throw XCTSkip("Requires local fixture and optional yt-dlp") }
        let service = YTDLPService(executable: path)
        let version = try await service.version()
        XCTAssertFalse(version.isEmpty)
        let page = try MediaSource(network: base + "/page.html", mode: .website)
        let result = try await service.resolve(page)
        XCTAssertTrue(result.title?.contains("Loopback") == true)
        XCTAssertEqual(try result.select(.auto).video.playbackArgument, base + "/clip.mp4")
        let headers = try HTTPHeaders(custom: "X-Test: O'Leary --version, 20%")
        let quoted = try MediaSource(network: base + "/quoted.mp4?name=O'Leary", mode: .website)
        let protected = try await service.resolve(quoted, headers: headers)
        XCTAssertEqual(try protected.select(.auto).video.playbackArgument, quoted.playbackArgument)
    }

    func testSuccessfulExtractorCannotLeaveDetachedOutputHelperRunning() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let tool = directory.appendingPathComponent("yt-dlp")
        let script = #"""
        #!/bin/sh
        /bin/sleep 4 </dev/null >/dev/null 2>&1 &
        echo "$!" > "$0.child"
        echo '2026.01.01'
        """#
        try script.write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        let value = try await YTDLPService(executable: tool).version(timeout: 2)
        XCTAssertEqual(value, "2026.01.01")
        try await checkChildExited(tool.appendingPathExtension("child"))
    }
}
