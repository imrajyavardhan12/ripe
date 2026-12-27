import Foundation
import Testing

@testable import RipeCore

struct ProcessRunnerTests {
    let shell = URL(filePath: "/bin/sh")

    func interactive(_ script: String, _ arguments: String...) async throws -> Int32 {
        try await LiveProcessRunner().run(shell, ["-c", script, "sh"] + arguments, interactive: true).status
    }

    @Test func anInteractiveProgramRunsInRipesProcessGroup() async throws {
        // In a group of its own, brew's "[y/n]" prompt or sudo's password prompt is stopped by
        // SIGTTIN when it reads the terminal, and `ripe pick` waits forever (AeroSpace, Homebrew 7).
        let status = try await interactive(#"test "$(ps -o pgid= -p $$ | tr -d ' ')" = "$1""#, String(getpgrp()))
        #expect(status == 0)
    }

    @Test func anInteractiveProgramGetsOnlyTheStandardStreams() async throws {
        let pipe = Pipe()
        defer { try? pipe.fileHandleForWriting.close() }
        let descriptor = String(pipe.fileHandleForWriting.fileDescriptor)
        #expect(try await interactive(#"test ! -e "/dev/fd/$1""#, descriptor) == 0)
    }

    @Test(arguments: [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO])
    func aStreamRipeWasStartedWithoutBecomesDevNull(_ missing: Int32) async throws {
        // A script that runs `ripe pick --yes <&-` must still work: inheriting a closed
        // descriptor makes posix_spawn fail with EBADF before the program starts.
        let status = try await LiveProcessRunner.runInForeground(
            shell, ["-c", #"test "/dev/fd/$1" -ef /dev/null"#, "sh", String(missing)],
            isOpen: { $0 != missing })
        #expect(status == 0)
    }

    @Test func anInteractiveProgramsExitStatusIsReturned() async throws {
        #expect(try await interactive("exit 0") == 0)
        #expect(try await interactive("exit 3") == 3)
        // Ripe's threads block signals; the program must not inherit that, or Ctrl-C can't stop it.
        #expect(try await interactive("kill -INT $$") == 128 + SIGINT, "ended by a signal")
    }

    @Test func anInteractiveProgramThatCantStartThrows() async {
        await #expect(throws: (any Error).self) {
            try await LiveProcessRunner().run(URL(filePath: "/nonexistent/brew"), [], interactive: true)
        }
    }
}
