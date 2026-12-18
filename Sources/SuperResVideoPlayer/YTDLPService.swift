import Darwin
import Foundation
import SuperResCore

/// Only called by an explicit website playback or version-check action.
/// Detection never launches a tool, imports browser data or invokes a shell.
struct YTDLPService: Sendable {
    enum Failure: LocalizedError {
        case missing, timeout, failed, oversized, invalid
        var errorDescription: String? {
            switch self {
            case .missing: return "Install yt-dlp or select its executable in Open URL."
            case .timeout: return "Website resolution timed out. Check your connection and retry."
            case .failed: return "yt-dlp could not resolve this public video. Check the site, link and yt-dlp version."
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
        var args = baseArguments + ["--no-playlist", "--simulate", "--skip-download", "--dump-single-json",
                                    "--socket-timeout", "10", "--retries", "1", "--extractor-retries", "1"]
        for (name, value) in headers.fields { args += ["--add-headers", "\(name):\(value)"] }
        // Batch stdin keeps even a signed original address out of argv.
        args += ["--batch-file", "-"]
        let data = try await ExtractorJob().run(executable, args, input: Data((source.playbackArgument + "\n").utf8),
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
        lock.unlock()
        defer {
            lock.lock()
            if child > 0 {
                kill(-child, SIGKILL)
                while waitpid(child, nil, 0) < 0 && errno == EINTR {}
                child = 0
            }
            lock.unlock()
        }
        try output.fileHandleForWriting.close()
        try stdinPipe.fileHandleForReading.close()
        if !input.isEmpty { try writer.write(contentsOf: input) }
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
                lock.lock()
                var status: Int32 = 0
                let result = waitpid(pid, &status, WNOHANG)
                if result == pid || (result < 0 && errno == ECHILD) { child = 0 }
                let wasCancelled = cancelled
                lock.unlock()
                if wasCancelled { throw CancellationError() }
                if result == pid {
                    guard status == 0 else { throw Failure.failed }
                    return data
                }
                if result < 0 && errno != EINTR { throw Failure.failed }
                usleep(10_000)
            } else if errno == EAGAIN || errno == EINTR {
                var descriptor = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
                _ = poll(&descriptor, 1, 50)
            } else { throw Failure.failed }
        }
    }
}
