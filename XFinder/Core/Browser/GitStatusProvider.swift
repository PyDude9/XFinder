import Foundation
import Darwin
import os

struct GitRepoStatus: Sendable, Equatable {
    let repoRoot: String
    let summary: GitStatusSummary
}

/// XF-T42-W5c — off-main Git status runner for Browser panes.
/// Skips virtual locations and non-local volumes (`MNT_LOCAL == 0`), walks up at most 16 levels for `.git`,
/// and runs `/usr/bin/git status --porcelain=v1 -z -b --no-optional-locks` with a 2 s timeout and task cancellation.
enum GitStatusProvider {

    static let defaultTimeout: TimeInterval = 2.0
    private static let gitExecutablePath = "/usr/bin/git"

    static func status(
        forDirectory path: String,
        timeout: TimeInterval = defaultTimeout
    ) async -> GitRepoStatus? {
        guard path.hasPrefix("/"), VirtualLocation.parse(path) == nil else {
            return nil
        }

        let control = ProcessCancellationBox()
        let worker = Task.detached(priority: .utility) { () -> GitRepoStatus? in
            guard !Task.isCancelled, !control.isCancelled else { return nil }
            guard isLocalVolume(path) else { return nil }
            guard let repoRoot = GitStatusRules.findRepositoryRoot(startingAt: path) else { return nil }
            guard !Task.isCancelled, !control.isCancelled else { return nil }
            guard FileManager.default.isExecutableFile(atPath: gitExecutablePath) else { return nil }
            guard let output = runGitStatus(repoRoot: repoRoot, timeout: timeout, control: control) else {
                return nil
            }
            guard !Task.isCancelled, !control.isCancelled else { return nil }
            let summary = GitStatusRules.parsePorcelainV1Z(output)
            return GitRepoStatus(repoRoot: repoRoot, summary: summary)
        }

        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            control.cancel()
            worker.cancel()
        }
    }

    nonisolated static func isLocalVolume(_ path: String) -> Bool {
        var fs = statfs()
        guard statfs(path, &fs) == 0 else { return false }
        return (fs.f_flags & UInt32(MNT_LOCAL)) != 0
    }

    // MARK: - Subprocess execution

    private nonisolated static func runGitStatus(
        repoRoot: String,
        timeout: TimeInterval,
        control: ProcessCancellationBox
    ) -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: gitExecutablePath)
        process.arguments = [
            "-C", repoRoot,
            "status",
            "--porcelain=v1",
            "-z",
            "-b",
            "--no-optional-locks",
        ]
        var env = ProcessInfo.processInfo.environment
        env["GIT_OPTIONAL_LOCKS"] = "0"
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["LC_ALL"] = "C"
        process.environment = env

        let stdoutPipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice

        guard control.attach(process) else {
            return nil
        }

        let timeoutWork = DispatchWorkItem {
            control.markTimedOutAndTerminate()
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(0.1, timeout), execute: timeoutWork)
        defer {
            timeoutWork.cancel()
            control.detach()
        }

        do {
            try process.run()
        } catch {
            return nil
        }

        // Read stdout before waitUntilExit so a repository with thousands of modified/untracked files
        // never blocks on a full 64 KiB pipe buffer. Terminating the process on timeout/cancel closes
        // the child's stdout descriptor and unblocks this read immediately.
        let data = (try? stdoutPipe.fileHandleForReading.readToEnd()) ?? Data()
        process.waitUntilExit()

        guard !control.didTerminateEarly,
              process.terminationReason == .exit,
              process.terminationStatus == 0 else {
            return nil
        }
        return data
    }
}

private final class ProcessCancellationBox: Sendable {
    private struct State {
        var process: Process?
        var cancelled = false
        var timedOut = false
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    var isCancelled: Bool {
        lock.withLock { $0.cancelled }
    }

    var didTerminateEarly: Bool {
        lock.withLock { $0.cancelled || $0.timedOut }
    }

    func attach(_ process: Process) -> Bool {
        lock.withLock { state in
            guard !state.cancelled else { return false }
            state.process = process
            return true
        }
    }

    func detach() {
        lock.withLock { state in
            state.process = nil
        }
    }

    func cancel() {
        let running = lock.withLock { state -> Process? in
            state.cancelled = true
            return state.process
        }
        if let running, running.isRunning {
            running.terminate()
        }
    }

    func markTimedOutAndTerminate() {
        let running = lock.withLock { state -> Process? in
            state.timedOut = true
            return state.process
        }
        if let running, running.isRunning {
            running.terminate()
        }
    }
}
