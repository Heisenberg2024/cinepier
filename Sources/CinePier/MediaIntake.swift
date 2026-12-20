import AppKit
import UniformTypeIdentifiers
import CinePierCore

/// Main-queue intake shared by Open With, Finder drops and the file panel.
/// Only an explicit newer action supersedes the batch. A later privacy
/// decision can revoke history consent, but never grant it retroactively.
final class FileIntake {
    static let movieTypes: [UTType] = [
        .movie, .video, .mpeg4Movie, .quickTimeMovie, .avi, .mpeg2TransportStream
    ] + ["mkv", "webm", "flv", "wmv", "m2ts", "ts", "ogm", "vob", "rm", "rmvb"]
        .compactMap { UTType(filenameExtension: $0) }

    private var token: UUID?
    private var remember = false
    private var loads: [Progress] = []
    private var results: [URL?] = []
    private var remaining = 0
    private var selection: [URL] = []

    /// Capture consent and cancellation at the first Open With callback,
    /// before yielding a main-queue turn to collect the rest of the event.
    func collect(_ urls: [URL], remember: Bool, open: @escaping ([URL], Bool) -> Void) {
        guard selection.isEmpty else { selection.append(contentsOf: urls); return }
        let id = begin(remember: remember)
        selection = urls
        DispatchQueue.main.async { [weak self] in
            guard let self, self.token == id else { return }
            let batch = self.selection
            if let allowed = self.finish(id) { open(batch, allowed) }
        }
    }

    func forget() { remember = false }

    func cancel() {
        token = nil
        loads.forEach { $0.cancel() }
        loads.removeAll()
        results.removeAll()
        selection.removeAll()
        remaining = 0
    }

    func begin(remember: Bool) -> UUID {
        cancel()
        let id = UUID()
        token = id
        self.remember = remember
        return id
    }

    func finish(_ id: UUID) -> Bool? {
        guard token == id else { return nil }
        cancel()
        return remember
    }

    func receiveDrop(_ providers: [NSItemProvider], remember: Bool, open: @escaping ([URL], UUID) -> Void) -> Bool {
        let type = UTType.fileURL.identifier
        let files = providers.filter { $0.hasItemConformingToTypeIdentifier(type) }
        guard !files.isEmpty else { return false }
        let id = begin(remember: remember)
        results = Array(repeating: nil, count: files.count)
        remaining = files.count
        for (index, provider) in files.enumerated() {
            let progress = provider.loadDataRepresentation(forTypeIdentifier: type) { [weak self] data, _ in
                let url = data.flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                DispatchQueue.main.async {
                    guard let self, self.token == id else { return }
                    if let url, url.isFileURL { self.results[index] = url }
                    self.remaining -= 1
                    if self.remaining == 0 { open(self.results.compactMap { $0 }, id) }
                }
            }
            loads.append(progress)
        }
        return true
    }

    static func acceptsMovie(_ url: URL) -> Bool {
        guard url.isFileURL, let type = UTType(filenameExtension: url.pathExtension),
              movieTypes.contains(where: { type.conforms(to: $0) }),
              !url.pathComponents.contains(where: { $0.hasPrefix(".") }) else { return false }
        return (try? MediaSource(file: url)) != nil
    }

    /// Only check metadata off the main queue. Require direct selection for
    /// aliases, links, hidden targets and non-regular files sent via Open With.
    static func checkedMovie(_ url: URL) -> URL? {
        // A queued URL may still cache metadata from intake. Consult the
        // filesystem again just before handing an external item to mpv.
        let url = URL(fileURLWithPath: url.path, isDirectory: false)
        guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isAliasFileKey]),
              info.isRegularFile == true, info.isSymbolicLink != true, info.isAliasFile != true else { return nil }
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        return acceptsMovie(resolved) ? resolved : nil
    }
}

extension PlayerViewModel {
    func presentOpenPanel(appending: Bool = false) {
        guard !isExportingVideo, !showingOpenURL else { return }
        let token = beginFileDrop()
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = FileIntake.movieTypes
        panel.begin(interface: interface, prompt: appending ? "Add" : "Open", title: {
            $0(appending ? "Add to Playlist" : "Choose Videos")
        }) { [weak self] response in
            guard response == .OK else { return }
            self?.finishFileDrop(panel.urls, token: token, appending: appending)
        }
    }

    func beginFileDrop() -> UUID { fileIntake.begin(remember: !privatePlayback) }

    func finishFileDrop(_ url: URL, token: UUID) { finishFileDrop([url], token: token) }

    func finishFileDrop(_ urls: [URL], token: UUID, appending: Bool = false) {
        guard let remember = fileIntake.finish(token) else { return }
        openFiles(urls, appending: appending, remember: remember)
    }

    func receiveDrop(_ providers: [NSItemProvider], appending: Bool = false) -> Bool {
        guard !isExportingVideo, !showingOpenURL else { return false }
        return fileIntake.receiveDrop(providers, remember: !privatePlayback) { [weak self] urls, token in
            self?.finishFileDrop(urls, token: token, appending: appending)
        }
    }

    func openExternal(_ url: URL) { openExternal([url]) }

    func openExternal(_ urls: [URL], remember: Bool = true) {
        // Never replace an in-progress request, in particular its headers or
        // consent to save an address. Browser links only prefill a fresh sheet.
        guard !showingOpenURL, !urls.isEmpty else { return }
        guard !isExportingVideo else {
            externalError = "Finish or cancel the current export before opening a video."
            return
        }
        externalError = nil
        if urls.allSatisfy(\.isFileURL) {
            let warning = "Use Open File to choose these files directly."
            guard urls.allSatisfy(FileIntake.acceptsMovie) else { externalError = warning; return }
            let token = fileIntake.begin(remember: remember && !privatePlayback)
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let files = urls.compactMap(FileIntake.checkedMovie)
                DispatchQueue.main.async {
                    guard let self, let remember = self.fileIntake.finish(token) else { return }
                    guard files.count == urls.count else { self.externalError = warning; return }
                    self.openFiles(files, remember: remember, external: true)
                }
            }
            return
        }
        do {
            guard urls.count == 1 else { throw BrowserLink.Failure.invalid }
            presentAddress(try BrowserLink.source(from: urls[0]), fromBrowser: true)
        } catch {
            externalError = error.localizedDescription
        }
    }
}
