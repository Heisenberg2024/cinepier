import Darwin
import Foundation
import CinePierCore

/// Only called by an explicit website playback or version-check action.
/// Detection never launches a tool, imports browser data or invokes a shell.
struct YTDLPService: Sendable {
    enum Failure: LocalizedError {
        case missing, timeout, failed, oversized, invalid
        var errorDescription: String? {
            switch self {
            case .missing: return "Install yt-dlp or select its executable in Open URL."
            case .timeout: return "Website resolution timed out. Check your connection and retry."
            case .failed: return "yt-dlp could not resolve this video. Check the link and yt-dlp version. Sites requiring a login are unsupported."
            case .oversized: return "The website returned too much metadata."
            case .invalid: return "Invalid website or yt-dlp version response."
            }
        }
    }

    let executable: URL

    static func locate(customPath: String) -> URL? {
        let candidates = customPath.isEmpty ? ["/opt/homebrew/bin/yt-dlp", "/usr/local/bin/yt-dlp",
                                               "/opt/local/bin/yt-dlp"] : [customPath]
        for path in candidates where path.hasPrefix("/") {
            let url = URL(fileURLWithPath: path)
            var directory: ObjCBool = false
            if ["yt-dlp", "yt-dlp_macos"].contains(url.lastPathComponent),
               FileManager.default.fileExists(atPath: path, isDirectory: &directory), !directory.boolValue,
               FileManager.default.isExecutableFile(atPath: path) {
                return url
            }
        }
        return nil
    }

    private let baseArguments = ["--ignore-config", "--no-plugin-dirs", "--no-remote-components",
                                 "--no-cookies", "--no-cookies-from-browser", "--no-cache-dir"]

    func version(timeout: TimeInterval = 8) async throws -> String {
        let response = try await ExtractorJob().run(executable, baseArguments + ["--version"],
                                                    timeout: timeout, limit: 1024)
        let version = String(decoding: response, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard version.range(of: #"^\d{4}\.\d{1,2}\.\d{1,2}[\w.-]*$"#, options: .regularExpression) != nil
        else { throw Failure.invalid }
        return version
    }

    func resolve(_ source: MediaSource, headers: HTTPHeaders = HTTPHeaders(),
                 timeout: TimeInterval = 30) async throws -> WebsiteMedia {
        guard source.kind == .websiteURL else { throw Failure.invalid }
        // Resolve metadata and manifests only. Let mpv attempt the chosen
        // stream instead of probing downloads of candidate media formats.
        var args = baseArguments + ["--no-playlist", "--playlist-end", "1", "--simulate", "--skip-download",
                                    "--dump-single-json", "--no-check-formats",
                                    "--socket-timeout", "10", "--retries", "1", "--extractor-retries", "1"]
        let input: String
        if headers.fields.isEmpty {
            args += ["--batch-file", "-"]
            input = source.playbackArgument + "\n"
        } else {
            // yt-dlp parses a config file as shlex tokens. Pass only our own
            // option names, quote each value as a single token, and use an
            // anonymous pipe. Neither URL nor headers enter argv or a file.
            func quote(_ value: String) -> String {
                "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
            }
            args += ["--config-locations", "-"]
            let fields = headers.fields.sorted { $0.key < $1.key }.map {
                "--add-headers " + quote($0.key + ":" + $0.value)
            }
            input = (fields + [quote(source.playbackArgument)]).joined(separator: "\n") + "\n"
        }
        let data = try await ExtractorJob().run(executable, args, input: Data(input.utf8),
                                                timeout: timeout, limit: 8 * 1024 * 1024)
        try Task.checkCancellation()
        return try WebsiteMedia(data: data)
    }
}

/// Own the child until waitpid reaps it. A separate process group lets
/// cancellation also stop any child helpers still holding the pipes open.
private final class ExtractorJob: @unchecked Sendable {
    typealias Failure = YTDLPService.Failure
    private let lock = NSLock()
    private var cancelled = false
    private var child: pid_t = 0

    private func cancel() {
        lock.lock(); defer { lock.unlock() }
        cancelled = true
        if child > 0 { kill(-child, SIGKILL) }
    }

    func run(_ executable: URL, _ arguments: [String], input: Data = Data(),
             timeout: TimeInterval, limit: Int) async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result {
                        try self.execute(executable, arguments, input, timeout, limit)
                    })
                }
            }
        } onCancel: { self.cancel() }
    }

    private func execute(_ executable: URL, _ arguments: [String], _ input: Data,
                         _ timeout: TimeInterval, _ limit: Int) throws -> Data {
        guard YTDLPService.locate(customPath: executable.path) != nil else { throw Failure.missing }
        let output = Pipe(), stdinPipe = Pipe()
        let reader = output.fileHandleForReading
        let writer = stdinPipe.fileHandleForWriting
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw Failure.failed }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { throw Failure.failed }
        defer { posix_spawnattr_destroy(&attributes) }
        guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0,
              posix_spawnattr_setpgroup(&attributes, 0) == 0,
              posix_spawn_file_actions_adddup2(&actions, stdinPipe.fileHandleForReading.fileDescriptor, STDIN_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, output.fileHandleForWriting.fileDescriptor, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0,
              fcntl(reader.fileDescriptor, F_SETFL, O_NONBLOCK) == 0,
              fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0,
              fcntl(writer.fileDescriptor, F_SETFL, O_NONBLOCK) == 0 else { throw Failure.failed }

        let environment = ["PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
                           "LANG=en_US.UTF-8", "PYTHONNOUSERSITE=1", "PYTHONDONTWRITEBYTECODE=1"]
        var argv = ([executable.path] + arguments).map { strdup($0) }
        var env = environment.map { strdup($0) }
        defer { argv.forEach { free($0) }; env.forEach { free($0) } }
        guard !argv.contains(nil), !env.contains(nil) else { throw Failure.failed }
        argv.append(nil)
        env.append(nil)
        var pid: pid_t = 0
        lock.lock()
        let stopped = cancelled
        lock.unlock()
        if stopped { throw CancellationError() }
        guard posix_spawn(&pid, executable.path, &actions, &attributes, &argv, &env) == 0 else { throw Failure.failed }
        lock.lock()
        child = pid
        let cancelledDuringSpawn = cancelled
        lock.unlock()
        defer {
            // Do not hold the cancellation lock across a blocking wait.
            // The group leader stays waitable until its helpers have been
            // signalled, so even early stdout closure cannot leak helpers.
            lock.lock()
            let owned = child
            child = 0
            lock.unlock()
            if owned > 0 {
                kill(-owned, SIGKILL)
                while waitpid(owned, nil, 0) < 0 && errno == EINTR {}
            }
        }
        if cancelledDuringSpawn { throw CancellationError() }
        try output.fileHandleForWriting.close()
        try stdinPipe.fileHandleForReading.close()
        try input.withUnsafeBytes { buffer in
            guard let start = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                lock.lock()
                let stopped = cancelled
                lock.unlock()
                if stopped { throw CancellationError() }
                guard ProcessInfo.processInfo.systemUptime < deadline else { throw Failure.timeout }
                let count = Darwin.write(writer.fileDescriptor, start.advanced(by: offset), buffer.count - offset)
                if count > 0 {
                    offset += count
                } else if errno == EAGAIN || errno == EINTR {
                    var descriptor = pollfd(fd: writer.fileDescriptor, events: Int16(POLLOUT), revents: 0)
                    _ = poll(&descriptor, 1, 50)
                } else { throw Failure.failed }
            }
        }
        try writer.close()

        var data = Data()
        var bytes = [UInt8](repeating: 0, count: 32_768)
        while true {
            lock.lock()
            let stopped = cancelled
            lock.unlock()
            if stopped { throw CancellationError() }
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw Failure.timeout }
            let count = read(reader.fileDescriptor, &bytes, bytes.count)
            if count > 0 {
                guard data.count + count <= limit else { throw Failure.oversized }
                data.append(contentsOf: bytes.prefix(count))
            } else if count == 0 {
                var info = siginfo_t()
                let result = waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT)
                let error = errno
                lock.lock()
                if result < 0 && error == ECHILD { child = 0 }
                let wasCancelled = cancelled
                lock.unlock()
                if wasCancelled { throw CancellationError() }
                if result == 0, info.si_pid == pid {
                    guard info.si_code == CLD_EXITED && info.si_status == 0 else { throw Failure.failed }
                    return data
                }
                if result < 0 && error != EINTR { throw Failure.failed }
                usleep(10_000)
            } else if errno == EAGAIN || errno == EINTR {
                var descriptor = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
                _ = poll(&descriptor, 1, 50)
            } else { throw Failure.failed }
        }
    }
}
