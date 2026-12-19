import AppKit
import SwiftUI
import SuperResCore

struct OpenURLView: View {
    @ObservedObject var model: PlayerViewModel
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var address = ""
    @State private var advanced = false
    @State private var editHeaders = false
    @State private var network = NetworkConfiguration()
    @State private var userAgent = ""
    @State private var referer = ""
    @State private var custom = ""
    @State private var remember = false
    @AppStorage("ytDlpPath") private var customPath = ""
    @State private var executable: URL?
    @State private var version: String?
    @State private var checkTask: Task<Void, Never>?
    @State private var checking = false
    @State private var mode: MediaSource.Mode = .automatic

    private struct Request {
        let source: MediaSource
        let headers: HTTPHeaders
        var eligibleForHistory: Bool { headers.fields.isEmpty && PlaybackHistory.canRemember(source) }
    }

    private var request: Result<Request, Error> {
        Result {
            let source = try MediaSource(network: address, mode: mode)
            let headers = try HTTPHeaders(userAgent: userAgent, referer: referer, custom: custom)
            return Request(source: source, headers: headers)
        }
    }

    var body: some View {
        let validation = request
        let valid = try? validation.get()
        VStack(alignment: .leading, spacing: 16) {
            Label("Open URL", systemImage: "link")
                .font(.title2.weight(.semibold))
            if model.confirmingBrowserLink {
                Label("An external app sent this link. Check the address before playing or adding it.", systemImage: "hand.raised")
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                TextField("https://example.org/video.mp4", text: $address)
                    .textFieldStyle(.roundedBorder)
                    .focused($focused)
                    .accessibilityLabel("Video URL")
                    .autocorrectionDisabled()
                Button("Paste", systemImage: "doc.on.clipboard") {
                    if let text = NSPasteboard.general.string(forType: .string) {
                        address = text
                        focused = true
                    }
                }
                Menu("Recent") {
                    let recent = model.recent.filter { $0.source.isStream }
                    if recent.isEmpty { Text("No recent URLs") }
                    ForEach(recent) { entry in
                        Button(entry.label) {
                            address = entry.source.playbackArgument
                            mode = entry.source.kind == .websiteURL ? .website : .direct
                        }
                    }
                    Divider()
                    Button("Clear All History", role: .destructive) { model.clearHistory() }
                        .disabled(model.recent.isEmpty)
                }
                .fixedSize()
            }
            if case .failure(let error) = validation, !address.isEmpty {
                Label(error.localizedDescription, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).font(.callout)
            }
            Picker("Source", selection: $mode) {
                Text("Auto").tag(MediaSource.Mode.automatic)
                Text("Direct").tag(MediaSource.Mode.direct)
                Text("Live").tag(MediaSource.Mode.live)
                Text("Website").tag(MediaSource.Mode.website)
            }
            .pickerStyle(.segmented)
            if valid?.source.kind == .websiteURL {
                websiteOptions
            }
            DisclosureGroup("Advanced network options", isExpanded: $advanced) {
                VStack(alignment: .leading, spacing: 10) {
                    Picker("Options", selection: $editHeaders) {
                        Text("Cache & Connection").tag(false)
                        Text("HTTP Headers").tag(true)
                    }
                    .labelsHidden().pickerStyle(.segmented)
                    if editHeaders {
                        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                            GridRow {
                                Text("User-Agent")
                                TextField("Player default", text: $userAgent)
                            }
                            GridRow {
                                Text("Referer")
                                TextField("https://example.org/", text: $referer)
                            }
                            GridRow(alignment: .firstTextBaseline) {
                                Text("HTTP headers")
                                TextField("One header per line", text: $custom, axis: .vertical)
                                    .lineLimit(2...4)
                            }
                        }
                        .textFieldStyle(.roundedBorder)
                        Text("Use public headers only. They apply to redirects and media segments. Cookies and authorization headers are disabled.")
                            .foregroundStyle(.secondary).font(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        CacheOptions(config: $network, live: valid?.source.kind == .liveStream)
                    }
                }
                .padding(.top, 10)
            }
            if model.privatePlayback {
                Label("Private playback is on.", systemImage: "eye.slash").foregroundStyle(.secondary)
            } else if valid?.eligibleForHistory == false {
                Label("This stream or request won’t be saved to history.", systemImage: "eye.slash")
                    .foregroundStyle(.secondary)
            } else {
                Toggle("Remember this address and playback position", isOn: $remember)
            }
            Divider()
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if model.mediaSource != nil {
                    Button(valid?.source.kind == .websiteURL ? "Queue with yt-dlp" : "Add to Playlist") {
                        if let valid { submit(valid, appending: true) }
                    }
                    .disabled(!canSubmit(valid))
                    .help("Keep playing the current video. Websites are resolved when their turn comes.")
                }
                Button(valid?.source.kind == .websiteURL ? "Resolve & Play with yt-dlp" : "Play") {
                    if let valid { submit(valid, appending: false) }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(!canSubmit(valid))
            }
        }
        .padding(24)
        .frame(width: 560)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear {
            if let page = model.pendingAddress {
                address = page.playbackArgument
                mode = page.kind == .websiteURL ? .website : .direct
            }
            focused = true
        }
        .onChange(of: address) { old, new in
            guard old != new else { return }
            let source = try? MediaSource(network: new, mode: mode)
            remember = !model.confirmingBrowserLink && model.recent.contains {
                $0.source.originalURL == source?.originalURL
            }
            // Never transfer custom headers between origins, including
            // changes passing through an empty or temporarily invalid field.
            let url = (try? MediaSource(network: old, mode: mode))?.originalURL
            if url == nil || url?.host != source?.originalURL.host || url?.port != source?.originalURL.port ||
                url?.scheme != source?.originalURL.scheme {
                userAgent = ""
                referer = ""
                custom = ""
            }
        }
        .task(id: customPath) {
            let path = customPath
            let url = await Task.detached { YTDLPService.locate(customPath: path) }.value
            guard !Task.isCancelled else { return }
            executable = url
        }
        .onDisappear { checkTask?.cancel() }
    }

    private func canSubmit(_ request: Request?) -> Bool {
        guard let request, !model.isExportingVideo else { return false }
        return request.source.kind != .websiteURL || executable != nil
    }

    private func submit(_ request: Request, appending: Bool) {
        guard canSubmit(request) else { return }
        let tool = request.source.kind == .websiteURL ? executable : nil
        let save = remember && request.eligibleForHistory && !model.privatePlayback
        dismiss()
        if appending {
            model.enqueue(request.source, headers: request.headers, remember: save, extractor: tool, network: network)
        } else {
            model.load(request.source, headers: request.headers, remember: save, extractor: tool, network: network)
        }
    }

    private var websiteOptions: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("yt-dlp").fontWeight(.semibold)
                Text(executable?.path ?? "Not found")
                    .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                Spacer()
                Button("Choose…") {
                    let panel = NSOpenPanel()
                    panel.title = "Choose a trusted yt-dlp executable"
                    panel.canChooseDirectories = false
                    panel.allowsMultipleSelection = false
                    panel.begin { result in
                        if result == .OK, let url = panel.url { setPath(url.path) }
                    }
                }
                if !customPath.isEmpty { Button("Auto Detect") { setPath("") } }
            }
            HStack {
                Button(checking ? "Checking…" : "Check Version") {
                    guard let executable else { return }
                    checking = true
                    checkTask = Task { @MainActor in
                        do {
                            let value = try await YTDLPService(executable: executable).version()
                            if !Task.isCancelled { version = value }
                        } catch {
                            if !Task.isCancelled { version = "Check failed" }
                        }
                        if !Task.isCancelled { checking = false }
                    }
                }
                .disabled(executable == nil || checking)
                if let version { Text(version).monospacedDigit() }
                Spacer()
                Link("Install or Update…", destination: URL(string: "https://github.com/yt-dlp/yt-dlp/wiki/Installation")!)
            }
            Text("Homebrew users can run brew install yt-dlp or brew upgrade yt-dlp. Website playback runs the selected tool and its local helpers without browser cookies.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func setPath(_ path: String) {
        guard path != customPath else { return }
        checkTask?.cancel()
        version = nil
        checking = false
        executable = nil
        customPath = path
    }
}
