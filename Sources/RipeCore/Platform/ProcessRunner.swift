import Foundation

public struct ProcessResult: Sendable, Hashable {
    public var status: Int32
    public var output: String
    public var errorOutput: String

    public var succeeded: Bool { status == 0 }
}

/// Runs other programs (`brew`, `mas`, `hdiutil`, `ditto`, `spctl`). Arguments are always an
/// array handed straight to the executable, never a shell string, so nothing from a feed or
/// catalog can be interpreted by a shell.
public protocol ProcessRunner: Sendable {
    /// `interactive` lets the program use the terminal directly (so `brew` shows its progress and
    /// can ask a question) instead of capturing its output.
    func run(_ executable: URL, _ arguments: [String], interactive: Bool) async throws -> ProcessResult
}

extension ProcessRunner {
    func run(_ executable: URL, _ arguments: [String]) async throws -> ProcessResult {
        try await run(executable, arguments, interactive: false)
    }
}

public struct LiveProcessRunner: ProcessRunner {
    public init() {}

    public func run(_ executable: URL, _ arguments: [String], interactive: Bool) async throws -> ProcessResult {
        if interactive {
            let status = try await Self.runInForeground(executable, arguments)
            return ProcessResult(status: status, output: "", errorOutput: "")
        }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let output = Pipe()
        let errorOutput = Pipe()
        process.standardOutput = output
        process.standardError = errorOutput
        process.standardInput = FileHandle.nullDevice
        // Read pipes concurrently with the process so a chatty program can't fill the pipe
        // buffer and deadlock waiting for us.
        async let outputData = Self.readToEnd(output)
        async let errorData = Self.readToEnd(errorOutput)

        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                // Never launched: close our write ends so the readers above see EOF instead of hanging.
                try? output.fileHandleForWriting.close()
                try? errorOutput.fileHandleForWriting.close()
                continuation.resume(throwing: error)
            }
        }
        return ProcessResult(
            status: status,
            output: String(decoding: await outputData, as: UTF8.self),
            errorOutput: String(decoding: await errorData, as: UTF8.self)
        )
    }

    private static func readToEnd(_ pipe: Pipe) async -> Data {
        await Task.detached { (try? pipe.fileHandleForReading.readToEnd()) ?? Data() }.value
    }

    /// Runs a program in Ripe's own process group, which is the terminal's foreground group, the
    /// way a shell would. `Process` puts every child in a new group, so a child that reads the
    /// terminal (brew's "Do you want to proceed? [y/n]", a sudo password prompt) is stopped by
    /// SIGTTIN and never returns. Only the standard streams are passed on; one Ripe was started
    /// without is replaced by /dev/null, as `Process` does. `isOpen` is replaceable for tests.
    static func runInForeground(
        _ executable: URL, _ arguments: [String],
        isOpen: (Int32) -> Bool = { fcntl($0, F_GETFD) != -1 }
    ) async throws -> Int32 {
        func check(_ code: Int32) throws {
            guard code == 0 else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
        }

        var attributes: posix_spawnattr_t?
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        // Ripe's tasks run on threads that block signals, and a child inherits that mask: without
        // a reset, Ctrl-C couldn't stop it. Unblock and restore the default action for every signal.
        var none = sigset_t()
        sigemptyset(&none)
        var all = sigset_t()
        sigfillset(&all)
        try check(posix_spawnattr_setsigmask(&attributes, &none))
        try check(posix_spawnattr_setsigdefault(&attributes, &all))
        try check(
            posix_spawnattr_setflags(
                &attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF)))

        var actions: posix_spawn_file_actions_t?
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        for descriptor: Int32 in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] {
            if isOpen(descriptor) {
                try check(posix_spawn_file_actions_addinherit_np(&actions, descriptor))
            } else {
                let mode = descriptor == STDIN_FILENO ? O_RDONLY : O_WRONLY
                try check(posix_spawn_file_actions_addopen(&actions, descriptor, "/dev/null", mode, 0))
            }
        }

        // An argument that failed to copy would end argv early and drop the arguments after it
        // (`brew upgrade --cask` without the cask), so any failure stops here.
        let argv = ([executable.path] + arguments).map { strdup($0) }
        defer { for argument in argv { free(argument) } }
        guard !argv.contains(nil) else { throw POSIXError(.ENOMEM) }

        var pid: pid_t = 0
        try check(posix_spawn(&pid, executable.path, &actions, &attributes, argv + [nil], environ))
        let child = pid
        return await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                var status: Int32 = 0
                var reaped: pid_t
                repeat { reaped = waitpid(child, &status, 0) } while reaped == -1 && errno == EINTR
                // A failed wait must never read as success.
                continuation.resume(returning: reaped == child ? exitStatus(status) : -1)
            }
        }
    }

    /// The exit code, or 128 plus the signal number for a program a signal ended, as a shell reports it.
    static func exitStatus(_ waitStatus: Int32) -> Int32 {
        let signal = waitStatus & 0x7f
        return signal == 0 ? (waitStatus >> 8) & 0xff : 128 + signal
    }
}

/// Finds a command-line tool the way a shell would, plus Homebrew's standard locations, which
/// may be missing from `PATH` when Ripe runs from a launch agent.
public enum ExecutableLocator {
    public static func find(
        _ name: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL? {
        let path = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let candidates = path + ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/usr/sbin", "/bin"]
        for directory in candidates where !directory.isEmpty {
            let url = URL(filePath: directory).appending(path: name)
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        return nil
    }
}
