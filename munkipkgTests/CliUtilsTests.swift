//
//  CliUtilsTests.swift
//  munkipkgTests
//

import Foundation
import Testing
@testable import munkipkg

// Serialized so the 100-at-once tests don't compete with the others for
// file descriptors.
@Suite(.serialized)
struct CliUtilsTests {

    /// 100 concurrent children need more descriptors than the default 256.
    private func raiseOpenFileLimit() {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0, limit.rlim_cur < 4096 else { return }
        limit.rlim_cur = min(4096, limit.rlim_max)
        setrlimit(RLIMIT_NOFILE, &limit)
    }

    // MARK: - large output (deadlock / ordering regression guard)

    // ~1.1 MB of stdout, far past the ~64 KB pipe buffer. The concurrent drain
    // must capture every line in order without deadlocking; a wait-then-read
    // runner would hang here.
    @Test func runCLICapturesLargeStdoutInOrder() {
        let result = runCLI("/usr/bin/seq", arguments: ["1", "200000"])
        #expect(result.exitCode == 0)
        let lines = result.stdout.split(separator: "\n", omittingEmptySubsequences: false)
        #expect(lines.count == 200_000)
        #expect(lines.first == "1")
        #expect(lines.last == "200000")
    }

    @Test func runCliAsyncCapturesLargeStdoutInOrder() async {
        let result = await runCliAsync("/usr/bin/seq", arguments: ["1", "200000"])
        #expect(result.exitCode == 0)
        let lines = result.stdout.split(separator: "\n", omittingEmptySubsequences: false)
        #expect(lines.count == 200_000)
        #expect(lines.last == "200000")
    }

    // MARK: - concurrency (pool starvation regression guard)

    // Far more calls at once than libdispatch has threads. A runner that
    // blocks pool threads while its readers wait for one never returns.
    @Test(.timeLimit(.minutes(1))) func manyConcurrentAsyncCallsAllFinish() async {
        raiseOpenFileLimit()
        let codes = await withTaskGroup(of: Int.self) { group in
            for _ in 0 ..< 100 {
                group.addTask { await runCliAsync("/bin/echo", arguments: ["x"]).exitCode }
            }
            return await group.reduce(into: [Int]()) { $0.append($1) }
        }
        #expect(codes.count == 100)
        #expect(codes.filter { $0 != 0 } == [])
    }

    @Test(.timeLimit(.minutes(1))) func manyConcurrentSyncCallsOnDispatchThreadsAllFinish() async {
        raiseOpenFileLimit()
        let failures = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                let lock = NSLock()
                nonisolated(unsafe) var failures = 0
                DispatchQueue.concurrentPerform(iterations: 100) { _ in
                    if runCLI("/bin/echo", arguments: ["x"]).stdout != "x" {
                        lock.withLock { failures += 1 }
                    }
                }
                let group = DispatchGroup()
                for _ in 0 ..< 100 {
                    DispatchQueue.global().async(group: group) {
                        if runCLI("/bin/echo", arguments: ["x"]).stdout != "x" {
                            lock.withLock { failures += 1 }
                        }
                    }
                }
                group.wait()
                continuation.resume(returning: failures)
            }
        }
        #expect(failures == 0)
    }

    @Test func childThatIgnoresLargeStdinDoesNotKillUs() {
        let result = runCLI("/usr/bin/true", stdIn: String(repeating: "x", count: 1_000_000))
        #expect(result.exitCode == 0)
    }

    // MARK: - stream separation

    @Test func runCLISeparatesStderrAndExitCode() {
        // ls of a missing path writes to stderr and exits non-zero.
        let result = runCLI("/bin/ls", arguments: ["/no/such/path/munkipkg-test-xyz"])
        #expect(result.exitCode != 0)
        #expect(result.stdout.isEmpty)
        #expect(!result.stderr.isEmpty)
    }

    // MARK: - stdin round-trip (large input must not deadlock)

    @Test func runCLIRoundTripsLargeStdin() {
        // ~600 KB written to stdin while stdout is drained concurrently.
        let input = (0 ..< 60000).map { "line \($0)" }.joined(separator: "\n")
        let result = runCLI("/bin/cat", stdIn: input)
        #expect(result.exitCode == 0)
        #expect(result.stdout == input)
    }

    // MARK: - launch failure surfaces a reason

    @Test func runCLIReportsLaunchFailure() {
        let result = runCLI("/nonexistent/tool/munkipkg-should-not-exist")
        #expect(result.exitCode == -1)
        #expect(!result.failureDetail.isEmpty)
    }
}
