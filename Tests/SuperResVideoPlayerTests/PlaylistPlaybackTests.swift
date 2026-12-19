import AppKit
import XCTest
import SuperResCore
@testable import SuperResVideoPlayer

extension NetworkPlaybackTests {
    private func localClip() throws -> URL {
        URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["SRV_TEST_PLAYBACK_FILE"]))
    }

    func testQueueRemovingHistoryRevokesConsentForEquivalentFinderPaths() async throws {
        _ = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        let name = "srv-\(UUID()).mp4"
        let file = URL(fileURLWithPath: "/tmp/" + name)
        try FileManager.default.copyItem(at: localClip(), to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let first = try MediaSource(file: file)
        let alias = try MediaSource(file: URL(fileURLWithPath: "/private/tmp/" + name))
        model.load(first)
        model.enqueue(alias, remember: true)
        try await waitFor("playing first path") { model.isPlaying && model.recent.count == 1 }
        model.removeRecent(alias)
        XCTAssertTrue(model.recent.isEmpty)
        XCTAssertEqual(model.playlist.items.count, 2)
        XCTAssertTrue(model.playlist.items.allSatisfy { !$0.remember })
        model.nextItem()
        try await waitFor("playing second path") { model.mediaSource?.originalURL == alias.originalURL && model.isPlaying }
        XCTAssertTrue(model.recent.isEmpty)
    }

    func testQueueOpenHistoryReflectsSavedPositionAndResetAtEnd() async throws {
        _ = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        model.openFiles([try localClip()])
        try await waitFor("local playback") { model.isPlaying && model.canSeek }
        model.showingQueue = true
        model.seek(toSeconds: 5.5)
        try await waitFor("save interval") { model.isPlaying && model.mpv.playbackTime >= 5.7 }
        model.togglePlayPause()
        try await waitFor("paused") { model.playbackState == .paused }
        let position = try XCTUnwrap(model.recent.first?.position)
        XCTAssertTrue((5...7).contains(position))
        model.togglePlayPause()
        model.seek(toSeconds: model.duration - 0.6)
        try await waitFor("finish") { model.playbackState == .finished }
        XCTAssertEqual(model.recent.first?.position, 0)
    }

    func testQueueNaturalEndAdvancesFromLocalToHTTPAndStopsAfterLastItem() async throws {
        let base = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        let local = try localClip()
        model.openFiles([local])
        try await waitFor("local playback") { model.canSeek && model.isPlaying && model.mpv.latestFrame != nil }
        let generation = model.mpv.latestFrame?.generation
        let next = try MediaSource(network: base + "/clip.mp4")
        model.enqueue(next)
        XCTAssertEqual(model.playlist.items.count, 2)
        XCTAssertEqual(model.mpv.latestFrame?.generation, generation)
        model.seek(toSeconds: model.duration - 0.55)
        try await waitFor("queue advance") {
            model.mediaSource == next && model.canSeek && model.isPlaying && model.mpv.latestFrame != nil
        }
        XCTAssertNotEqual(model.mpv.latestFrame?.generation, generation)
        XCTAssertFalse(model.canProcessLocalFile)
        XCTAssertEqual(model.recent.map(\.source.originalURL), [local])
        model.seek(toSeconds: model.duration - 0.45)
        try await waitFor("queue finished") { model.playbackState == .finished }
        XCTAssertEqual(model.playlist.current?.source, next)
        model.previousItem()
        try await waitFor("manual previous") { model.canProcessLocalFile && model.isPlaying }
        XCTAssertLessThan(model.currentTime, 2)
        model.nextItem()
        try await waitFor("manual next") { model.mediaSource == next && model.isPlaying }
        model.closeMedia()
        XCTAssertTrue(model.playlist.items.isEmpty)
    }

    func testQueueRepeatsAtEOFAndRejectsStaleDropsWhilePreservingDuplicateOccurrences() async throws {
        let base = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        let local = try localClip()
        let old = model.beginFileDrop()
        let token = model.beginFileDrop()
        model.finishFileDrop([local, local], token: token)
        model.finishFileDrop([local], token: old)
        let rows = model.playlist.items
        XCTAssertEqual(rows.count, 2)
        let second = try XCTUnwrap(rows.last?.id)
        model.setRepeat(.one)
        try await waitFor("first file") { model.canSeek && model.mpv.latestFrame != nil }
        let generation = model.mpv.latestFrame?.generation
        model.seek(toSeconds: model.duration - 0.5)
        try await waitFor("repeat one") {
            model.isPlaying && model.currentTime < 1.5 && model.mpv.latestFrame != nil &&
                model.mpv.latestFrame?.generation != generation
        }
        XCTAssertEqual(model.playlist.currentID, rows.first?.id)
        model.nextItem()
        try await waitFor("second occurrence") { model.canSeek && model.playlist.currentID == second }
        model.setRepeat(.all)
        model.seek(toSeconds: model.duration - 0.5)
        try await waitFor("repeat all") { model.playlist.currentID == rows.first?.id && model.isPlaying }
        model.moveItem(second, by: -1)
        XCTAssertEqual(model.playlist.items.first?.id, second)
        model.removeItem(second)
        XCTAssertEqual(model.playlist.items.count, 1)
        model.enqueue(try MediaSource(network: base + "/clip.webm"))
        model.removeItem(try XCTUnwrap(model.playlist.currentID))
        try await waitFor("removing active item") { model.isPlaying && model.mediaSource?.kind == .remoteURL }
        model.removeItem(try XCTUnwrap(model.playlist.currentID))
        XCTAssertEqual(model.playbackState, .idle)
        XCTAssertTrue(model.playlist.items.isEmpty)
    }

    func testQueueKeepsRequestOptionsOnRetryButNeverLeaksThemToAnotherItemOrHistory() async throws {
        let base = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        let protected = try MediaSource(network: base + "/protected")
        let clean = try MediaSource(network: base + "/private")
        let headers = try HTTPHeaders(userAgent: "Player/1", custom: "X-Test: a,b")
        var network = NetworkConfiguration()
        network.memoryMiB = 54
        model.enqueue(protected, headers: headers, remember: true, network: network)
        model.enqueue(clean, remember: true)
        let ids = model.playlist.items.map(\.id)
        try await waitFor("first item with its own headers") { model.isPlaying && model.mpv.latestFrame != nil }
        XCTAssertTrue(model.recent.isEmpty)
        model.retryPlayback()
        try await waitFor("retry") { model.isPlaying && model.mpv.latestFrame != nil }
        XCTAssertEqual(model.playlist.items.map(\.id), ids)
        XCTAssertEqual(model.activeCache.memoryMiB, 54)
        model.nextItem()
        try await waitFor("next without headers") { model.isPlaying && model.mpv.latestFrame != nil }
        XCTAssertEqual(model.recent.map(\.source), [clean])
        XCTAssertNotEqual(model.activeCache.memoryMiB, 54)
        model.previousItem()
        try await waitFor("previous with its own headers") { model.isPlaying && model.mpv.latestFrame != nil }
        XCTAssertEqual(model.activeCache.memoryMiB, 54)
        XCTAssertEqual(model.recent.map(\.source), [clean])
    }

    func testQueueClearForgetAndPrivateModeAlsoApplyToRetriesAndPendingItems() async throws {
        let base = try server()
        let key = "srv-test-queue-\(UUID())"
        let store = try XCTUnwrap(UserDefaults(suiteName: key))
        defer { store.removePersistentDomain(forName: key) }
        let model = PlayerViewModel(store: store)
        defer { model.closeMedia(); model.mpv.shutdown() }
        let source = try MediaSource(network: base + "/clip.mp4")
        model.load(source)
        model.openFiles([try localClip()], appending: true)
        try await waitFor("history") { !model.recent.isEmpty }
        model.removeRecent(source)
        model.retryPlayback()
        try await waitFor("retry forgotten source") { model.isPlaying }
        XCTAssertTrue(model.recent.isEmpty)
        model.nextItem()
        try await waitFor("second item logged") { model.isPlaying && model.recent.count == 1 }
        model.privatePlayback = true
        XCTAssertTrue(model.recent.isEmpty)
        model.enqueue(source, remember: true)
        model.privatePlayback = false
        XCTAssertEqual(model.recent.count, 1)
        model.nextItem()
        try await waitFor("private item") { model.isPlaying && model.mediaSource == source }
        XCTAssertEqual(model.recent.count, 1)
        model.clearHistory()
        model.previousItem()
        try await waitFor("private previous") { model.isPlaying && model.canProcessLocalFile }
        XCTAssertTrue(PlaybackHistory(store: store).entries.isEmpty)
        XCTAssertTrue(model.playlist.items.allSatisfy { !$0.remember })
        model.privatePlayback = true
        model.closeMedia()
        let nextLaunch = PlayerViewModel(store: store)
        defer { nextLaunch.mpv.shutdown() }
        XCTAssertTrue(nextLaunch.privatePlayback)
        XCTAssertTrue(nextLaunch.playlist.items.isEmpty)
        XCTAssertTrue(nextLaunch.recent.isEmpty)
    }

    func testQueueFileDropKeepsProviderOrderAndCannotReplaceANewerLoad() async throws {
        let base = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        let local = try localClip()
        let second = local.deletingLastPathComponent().appendingPathComponent("second.mov")
        func provider(_ url: URL, delay: TimeInterval) -> NSItemProvider {
            let provider = NSItemProvider()
            provider.registerDataRepresentation(forTypeIdentifier: "public.file-url", visibility: .all) { done in
                DispatchQueue.global().asyncAfter(deadline: .now() + delay) { done(url.dataRepresentation, nil) }
                return nil
            }
            return provider
        }
        XCTAssertTrue(model.receiveDrop([provider(local, delay: 0.15), provider(second, delay: 0.01)]))
        try await waitFor("ordered drop") { model.playlist.items.count == 2 && model.isPlaying }
        XCTAssertEqual(model.playlist.items.map(\.source.originalURL), [local, second])
        XCTAssertTrue(model.receiveDrop([provider(local, delay: 0.18)]))
        let replacement = try MediaSource(network: base + "/clip.webm")
        model.load(replacement)
        try await waitFor("superseding load") { model.isPlaying && model.currentTime > 0.4 }
        XCTAssertEqual(model.mediaSource, replacement)
        XCTAssertEqual(model.playlist.items.count, 1)
    }

    func testBrowserLinkOnlyOpensAConfirmationAndCannotOverwriteAnEditedRequest() async throws {
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        let web = try XCTUnwrap(URL(string: "superresplayer://open?url=https%3A%2F%2Fyoutu.be%2Fabcdefghijk"))
        let direct = try XCTUnwrap(URL(string: "superresplayer://open?url=https%3A%2F%2Fmedia.example%2Ffilm.mp4"))
        model.openExternal(web)
        XCTAssertTrue(model.showingOpenURL)
        XCTAssertEqual(model.pendingAddress?.kind, .websiteURL)
        XCTAssertFalse(model.isResolving)
        XCTAssertNil(model.mediaSource)
        XCTAssertTrue(model.playlist.items.isEmpty)
        model.openExternal(direct)
        XCTAssertEqual(model.pendingAddress?.kind, .websiteURL)
        model.showingOpenURL = false
        XCTAssertNil(model.pendingAddress)
        model.openExternal(direct)
        XCTAssertEqual(model.pendingAddress?.kind, .remoteURL)
        XCTAssertNil(model.mediaSource)
        model.showingOpenURL = false
        model.openExternal(try XCTUnwrap(URL(string: "superresplayer://open?url=file%3A%2F%2F%2Fetc%2Fsecret")))
        XCTAssertFalse(model.showingOpenURL)
        XCTAssertNil(model.mediaSource)
        XCTAssertNotNil(model.externalError)
        XCTAssertFalse(model.externalError?.contains("secret") == true)
        model.externalError = nil
        model.openExternal(URL(fileURLWithPath: "/etc/hosts"))
        XCTAssertNotNil(model.externalError)
        XCTAssertNil(model.mediaSource)
        XCTAssertFalse(model.showingOpenURL)
        XCTAssertTrue(model.recent.isEmpty)
    }
}


extension NetworkPlaybackTests {
    func testQueueDropKeepsInitiatingPrivacyThroughAChangeOrHistoryClear() async throws {
        _ = try server()
        let local = try localClip()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        for action in 0..<3 {
            model.privatePlayback = action == 0
            let token = model.beginFileDrop()
            if action == 1 { model.clearHistory() }
            if action == 2 { model.privatePlayback = true }
            model.privatePlayback = false
            model.finishFileDrop([local], token: token)
            try await waitFor("late provider") { model.isPlaying }
            XCTAssertTrue(model.recent.isEmpty)
            XCTAssertEqual(model.playlist.current?.remember, false)
            model.closeMedia()
        }
    }

    func testQueueAutomaticAdvanceDoesNotSupersedeANewerUserDrop() async throws {
        let base = try server()
        let local = try localClip()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        model.load(try MediaSource(network: base + "/clip.mp4"))
        model.enqueue(try MediaSource(network: base + "/clip.webm"))
        try await waitFor("ready for drop") { model.canSeek }
        let token = model.beginFileDrop()
        model.seek(toSeconds: model.duration - 0.55)
        try await waitFor("automatic playback") { model.isPlaying && model.mediaSource?.originalURL.path == "/clip.webm" }
        model.finishFileDrop([local], token: token)
        XCTAssertEqual(model.playlist.current?.source.originalURL, local)
        try await waitFor("drop wins over automatic change") { model.isPlaying && model.canProcessLocalFile }
    }

    func testQueueSeekingToTheEndWhilePausedDoesNotStartTheNextMovie() async throws {
        let base = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        let first = try MediaSource(network: base + "/clip.mp4")
        model.load(first, startPaused: true)
        model.enqueue(try MediaSource(network: base + "/clip.webm"))
        try await waitFor("paused") { model.canSeek && model.playbackState == .paused }
        model.seek(toSeconds: model.duration)
        try await waitFor("final seek") { model.playbackState == .finished || model.mediaSource != first }
        XCTAssertEqual(model.mediaSource, first)
        XCTAssertFalse(model.wantsPlayback)
        model.togglePlayPause()
        try await waitFor("explicit replay") { model.isPlaying && model.currentTime < 1.5 }
        XCTAssertEqual(model.mediaSource, first)
    }

    func testQueueDoesNotDiscardScrubOrActiveSubtitleWorkOnEnd() async throws {
        _ = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        let local = try localClip()
        for action in 0..<3 {
            model.openFiles([local, local])
            try await waitFor("playing original") { model.isPlaying && model.canSeek }
            let old = model.playlist.currentID
            model.isScrubbing = action == 0
            model.isGeneratingSubtitles = action == 1
            model.isTranslatingSubtitles = action == 2
            model.mpv.onPlaybackEnded?()
            XCTAssertEqual(model.playlist.currentID, old)
            XCTAssertEqual(model.isScrubbing, action == 0)
            XCTAssertEqual(model.isGeneratingSubtitles, action == 1)
            XCTAssertEqual(model.isTranslatingSubtitles, action == 2)
            model.closeMedia()
        }
    }

    func testQueueExternalFileCannotFollowDisguisedLinks() async throws {
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent(".not-a-movie")
        try Data("local fixture".utf8).write(to: target)
        let link = directory.appendingPathComponent("trailer.mp4")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        model.openExternal(link)
        try await waitFor("external file validation") { model.externalError != nil || model.mediaSource != nil }
        XCTAssertNotNil(model.externalError)
        XCTAssertNil(model.mediaSource)
        XCTAssertTrue(model.playlist.items.isEmpty)
    }
}

extension NetworkPlaybackTests {
    func testQueueExternalSelectionRetainsEveryMovieAndRejectsMixedLinksAtomically() async throws {
        _ = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        let clip = try localClip()
        let webm = clip.deletingLastPathComponent().appendingPathComponent("clip.webm")
        let browser = try XCTUnwrap(URL(string: "superresplayer://open?url=https%3A%2F%2Fmedia.example%2Ftest"))
        model.openExternal([clip, browser])
        XCTAssertNotNil(model.externalError)
        XCTAssertFalse(model.showingOpenURL)
        XCTAssertTrue(model.playlist.items.isEmpty)
        model.privatePlayback = true
        model.openExternal([webm, clip, webm])
        model.privatePlayback = false
        try await waitFor("Finder selection") { model.isPlaying && model.mpv.latestFrame != nil }
        XCTAssertEqual(model.playlist.items.map(\.source.displayName), ["clip.webm", "clip.mp4", "clip.webm"])
        XCTAssertEqual(model.videoTitle, "clip.webm")
        XCTAssertTrue(model.recent.isEmpty)
        model.openExternal([clip, webm])
        model.closeMedia()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(model.playbackState, .idle)
        XCTAssertTrue(model.playlist.items.isEmpty)
    }

    func testQueueWebsiteOnlyResolvesAfterApprovalAndWhenSelected() async throws {
        let base = try server()
        guard let path = YTDLPService.locate(customPath: "") else { throw XCTSkip("Requires optional yt-dlp") }
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        let movie = try MediaSource(network: base + "/clip.mp4")
        let page = try MediaSource(network: base + "/page.html", mode: .website)
        model.load(movie, remember: false, startPaused: true)
        try await waitFor("current paused frame") { model.mpv.latestFrame != nil && model.playbackState == .paused }
        let generation = model.mpv.latestFrame?.generation
        model.enqueue(page)
        XCTAssertTrue(model.showingOpenURL)
        XCTAssertEqual(model.playlist.items.count, 1)
        model.showingOpenURL = false
        model.enqueue(page, remember: true, extractor: path)
        XCTAssertEqual(model.playlist.items.count, 2)
        XCTAssertFalse(model.isResolving)
        XCTAssertEqual(generation, model.mpv.latestFrame?.generation)
        model.nextItem()
        XCTAssertTrue(model.isResolving)
        try await waitFor("queued website audio and video", timeout: 15) {
            model.isPlaying && model.audioCodec != nil && model.mpv.latestFrame != nil
        }
        XCTAssertEqual(model.playlist.current?.source, page)
        XCTAssertEqual(model.recent.map(\.source), [page])
        XCTAssertTrue(model.videoTitle.contains("Loopback"))
        XCTAssertEqual(model.playlist.items.count, 2)
        model.previousItem()
        try await waitFor("previous movie") { model.mediaSource == movie && model.isPlaying }
        XCTAssertEqual(model.recent.map(\.source), [page])
    }

    func testQueueScrubFinishesOnSameItemOnlyAndResumesAfterNaturalEnd() async throws {
        let base = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        model.load(try MediaSource(network: base + "/clip.mp4"))
        model.enqueue(try MediaSource(network: base + "/clip.webm"))
        try await waitFor("ready to scrub") { model.canSeek && model.isPlaying }
        let first = try XCTUnwrap(model.playlist.currentID)
        model.seek(toSeconds: model.duration - 0.6)
        try await waitFor("nearing end") { model.isPlaying && model.mpv.playbackTime >= model.duration - 0.65 }
        model.editTimeline(true, for: first)
        model.currentTime = 3
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(model.playlist.currentID, first)
        XCTAssertTrue(model.isScrubbing)
        model.editTimeline(false, for: first)
        try await waitFor("scrub resumes") { model.isPlaying && (3...4).contains(model.mpv.playbackTime) }
        model.nextItem()
        try await waitFor("new item") { model.isPlaying && model.canSeek }
        model.editTimeline(true, for: first)
        XCTAssertFalse(model.isScrubbing)
    }
}

extension NetworkPlaybackTests {
    func testQueueDeferredOpenCannotOverrideNewerActionOrRecoverConsent() async throws {
        let base = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        let intake = MediaOpenDelegate(player: model)
        let clip = try localClip()
        let another = clip.deletingLastPathComponent().appendingPathComponent("clip.webm")
        intake.receive([clip])
        model.closeMedia()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(model.mediaSource)

        let direct = try MediaSource(network: base + "/clip.mp4")
        intake.receive([clip])
        model.load(direct, remember: false)
        try await waitFor("new playback") { model.isPlaying }
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(model.mediaSource, direct)

        for action in 0..<3 {
            model.closeMedia()
            model.clearHistory()
            model.privatePlayback = action == 0
            intake.receive([clip])
            intake.receive([another, clip])
            if action == 1 { model.clearHistory() }
            if action == 2 { model.privatePlayback = true }
            model.privatePlayback = false
            try await waitFor("ordered selection") { model.isPlaying && model.playlist.items.count == 3 }
            XCTAssertEqual(model.playlist.items.map(\.source.displayName), ["clip.mp4", "clip.webm", "clip.mp4"])
            XCTAssertTrue(model.playlist.items.allSatisfy { !$0.remember })
            XCTAssertTrue(model.recent.isEmpty)
        }

        let link = try XCTUnwrap(URL(string: "superresplayer://open?url=https%3A%2F%2Fmedia.example%2Fclip"))
        intake.receive([link])
        model.closeMedia()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(model.showingOpenURL)
        model.showingOpenURL = false
        model.presentAddress(direct)
        intake.receive([link])
        model.showingOpenURL = false
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(model.showingOpenURL)
    }

    func testQueueExternalItemIsCheckedAgainAfterWaitingForItsTurn() async throws {
        _ = try server()
        let model = try makeModel()
        defer { model.closeMedia(); model.mpv.shutdown() }
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        let clip = try localClip()
        let next = folder.appendingPathComponent("next.mp4")
        let hidden = folder.appendingPathComponent(".hidden.mp4")
        try fm.copyItem(at: clip, to: next)
        try fm.copyItem(at: clip, to: hidden)
        model.openExternal([clip, next])
        try await waitFor("first movie") { model.isPlaying && model.playlist.items.count == 2 }
        model.togglePlayPause()
        try fm.removeItem(at: next)
        try fm.createSymbolicLink(at: next, withDestinationURL: hidden)
        model.nextItem()
        try await waitFor("second item rechecked") { model.isPlaying || model.playbackState == .failed }
        XCTAssertEqual(model.playbackState, .failed)
        XCTAssertNil(model.mpv.latestFrame)
        XCTAssertFalse(model.recent.contains { $0.source.displayName == "next.mp4" })
    }
}
