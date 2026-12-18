import AppKit
import SwiftUI
import SuperResCore

struct OpenURLView: View {
    @ObservedObject var model: PlayerViewModel
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var address = ""
    @State private var advanced = false
    @State private var userAgent = ""
    @State private var referer = ""
    @State private var custom = ""
    @State private var remember = true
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
                Text("Website playback requires yt-dlp. Choose Direct for a media stream.")
                    .foregroundStyle(.secondary).font(.callout)
            }
            DisclosureGroup("Advanced network options", isExpanded: $advanced) {
                VStack(alignment: .leading, spacing: 10) {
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
                Button("Play") {
                    guard let valid else { return }
                    dismiss()
                    model.load(valid.source, headers: valid.headers, remember: remember)
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(valid == nil || valid?.source.kind == .websiteURL || model.isExportingVideo)
            }
        }
        .padding(24)
        .frame(width: 560)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { focused = true }
    }
}
