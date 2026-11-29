import Foundation

/// Result of running a child process.
typealias RunResult = (stdout: String, stderr: String, exitCode: Int32)

// MARK: — One-shot process session
//
//   • stdout and stderr are drained *concurrently*, each on its own thread, so a child that
//     writes a lot to stderr can no longer deadlock us (the old code read the two pipes one after
//     the other). The threads are plain GCD threads — never Swift-concurrency pool threads — so
//     blocking reads cannot starve unrelated async work.
//   • the timeout and cancellation both terminate the child; if a grandchild keeps the pipes open
//     we stop waiting after a short grace period instead of hanging the caller forever.
//   • stdin is /dev/null so tools can never sit waiting on a terminal.

private final class RunSession: @unchecked Sendable {
    private let task = Process()
    private let outPipe = Pipe()
    private let errPipe = Pipe()
    private let lock = NSLock()

    private var outData = Data()
    private var errData = Data()
    private var pending = 3            // stdout EOF, stderr EOF, process exit
    private var started = false
    private var cancelled = false
    private var finished = false
    private var completion: ((RunResult) -> Void)?
    private let onOutput: ((String) -> Void)?

    init(path: String, args: [String], options: ProcessRunner.RunOptions, onOutput: ((String) -> Void)? = nil) {
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = args
        if let wd = options.workingDirectory { task.currentDirectoryURL = wd }
        if let env = options.environment { task.environment = env }
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = outPipe
        task.standardError = errPipe
        self.onOutput = onOutput
    }

    func start(timeout: TimeInterval, completion: @escaping (RunResult) -> Void) {
        lock.lock()
        self.completion = completion
        let wasCancelled = cancelled
        lock.unlock()

        if wasCancelled {
            complete(stdout: "", stderr: "cancelled", code: -1)
            return
        }

        task.terminationHandler = { [self] _ in
            eventDone()
        }

        do {
            try task.run()
        } catch {
            task.terminationHandler = nil
            complete(stdout: "", stderr: error.localizedDescription, code: -1)
            return
        }

        lock.lock()
        started = true
        let cancelNow = cancelled
        lock.unlock()
        if cancelNow { terminateEscalating() }

        let outHandle = outPipe.fileHandleForReading
        let errHandle = errPipe.fileHandleForReading
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            drain(outHandle, isOut: true)
        }
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            drain(errHandle, isOut: false)
        }

        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(0.1, timeout)) { [self] in
            timedOut()
        }
    }

    /// Terminates the child (if it has been launched) and makes sure a later launch is skipped.
    func cancel() {
        lock.lock()
        cancelled = true
        let shouldTerminate = started && !finished
        lock.unlock()
        if shouldTerminate { terminateEscalating() }
    }

    // MARK: private

    /// SIGTERM first; if the child ignores it (or inherited a blocked-signal mask from the
    /// thread that spawned it) follow up with SIGKILL, which cannot be ignored.
    private func terminateEscalating() {
        guard task.isRunning else { return }
        task.terminate()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.0) { [self] in
            if task.isRunning { kill(task.processIdentifier, SIGKILL) }
        }
    }

    /// Blocking read loop for one pipe; ends at EOF (child and any grandchildren closed it).
    private func drain(_ handle: FileHandle, isOut: Bool) {
        while true {
            let chunk: Data? = (try? handle.read(upToCount: 64 * 1024)) ?? nil
            guard let data = chunk, !data.isEmpty else { break }
            lock.lock()
            if isOut { outData.append(data) } else { errData.append(data) }
            lock.unlock()
            if isOut, let onOutput = onOutput {
                onOutput(String(decoding: data, as: UTF8.self))
            }
        }
        eventDone()
    }

    private func eventDone() {
        lock.lock()
        pending -= 1
        let allDone = pending == 0
        lock.unlock()
        if allDone { complete() }
    }

    private func timedOut() {
        lock.lock()
        let alreadyFinished = finished
        cancelled = true
        lock.unlock()
        guard !alreadyFinished else { return }
        terminateEscalating()
        // Give the pipes a moment to drain; a stubborn grandchild must not hang the caller.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3.0) { [self] in
            complete()
        }
    }

    private func complete() {
        lock.lock()
        let out = outData, err = errData
        lock.unlock()
        // terminationStatus may only be read once the process has exited.
        let code: Int32 = task.isRunning ? -1 : task.terminationStatus
        complete(stdout: String(decoding: out, as: UTF8.self),
                 stderr: String(decoding: err, as: UTF8.self),
                 code: code)
    }

    private func complete(stdout: String, stderr: String, code: Int32) {
        lock.lock()
        if finished { lock.unlock(); return }
        finished = true
        let done = completion
        completion = nil
        lock.unlock()

        task.terminationHandler = nil
        done?((stdout, stderr, code))
    }
}

// MARK: — ProcessRunner

class ProcessRunner {
    static let shared = ProcessRunner()
    private let logger = AppLog("ProcessRunner")

    private let limiter = ConcurrentLimiter(limit: min(8, ProcessInfo.processInfo.activeProcessorCount * 2))

    struct RunOptions: Sendable {
        var timeout: TimeInterval = 15.0
        var workingDirectory: URL? = nil
        var environment: [String: String]? = nil
    }

    /// Single helper to unify command execution, timeouts, and cancellation inheritance.
    @discardableResult
    func run(_ path: String, _ args: [String], options: RunOptions = RunOptions()) async -> (stdout: String, stderr: String, exitCode: Int32) {
        await limiter.execute { () async -> RunResult in
            let session = RunSession(path: path, args: args, options: options)
            return await withTaskCancellationHandler {
                await withCheckedContinuation { (cont: CheckedContinuation<RunResult, Never>) in
                    session.start(timeout: options.timeout) { result in
                        cont.resume(returning: result)
                    }
                }
            } onCancel: {
                session.cancel()
            }
        }
    }

    @discardableResult
    func run(_ path: String, _ args: [String], timeout: TimeInterval) async -> (stdout: String, stderr: String, exitCode: Int32) {
        await run(path, args, options: RunOptions(timeout: timeout))
    }

    /// Streams stdout chunks to `onOutput` while the process runs. Returns the exit code.
    func runStreaming(_ path: String, _ args: [String], onOutput: @escaping (String) -> Void) async -> Int32 {
        await limiter.execute { () async -> Int32 in
            let session = RunSession(path: path, args: args,
                                     options: RunOptions(timeout: 3600), onOutput: onOutput)
            let result: RunResult = await withTaskCancellationHandler {
                await withCheckedContinuation { (cont: CheckedContinuation<RunResult, Never>) in
                    session.start(timeout: 3600) { result in
                        cont.resume(returning: result)
                    }
                }
            } onCancel: {
                session.cancel()
            }
            return result.exitCode
        }
    }

    // MARK: — Administrator scripts

    /// Writes `lines` to a private (0700) temporary script and returns its path.
    ///
    /// NOTE: the template must use `mkstemps` with a suffix length. The previous code used
    /// plain `mkstemp` on "macguard.XXXXXX.sh", which fails with EINVAL because mkstemp requires
    /// the template to *end* in XXXXXX — so every administrator action silently failed.
    static func makeSecureTempScript(lines: [String]) -> String? {
        let template = (NSTemporaryDirectory() as NSString).appendingPathComponent("macguard.XXXXXX.sh")
        var buffer = Array(template.utf8CString)           // NUL-terminated, mutable
        let suffixLength: Int32 = 3                         // ".sh"
        let fd = mkstemps(&buffer, suffixLength)
        guard fd != -1 else { return nil }
        _ = fchmod(fd, S_IRWXU)

        let path = String(cString: buffer)
        let data = Data((lines.joined(separator: "\n") + "\n").utf8)
        var ok = true
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let n = write(fd, base + offset, raw.count - offset)
                if n <= 0 { ok = false; break }
                offset += n
            }
        }
        close(fd)
        if !ok { unlink(path); return nil }
        return path
    }

    /// Escapes text for use inside a double-quoted AppleScript string literal (also newlines/tabs, so
    /// a multi-line script never puts raw line breaks into the `osascript -e` argument).
    static func appleScriptLiteral(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\t", with: "\\t")
    }

    /// The script as a single `bash -c '…'` command — no file on disk at all.
    ///
    /// A script *file* is owned by the user, so any process running as that user could rewrite it in
    /// the window between "password accepted" and "root executes it". Passing the text inline closes
    /// that window.
    static func adminInlineCommand(forScript lines: [String]) -> String {
        let script = lines.joined(separator: "\n") + "\n"
        return "/bin/bash -c " + LaunchctlScripts.q(script)
    }

    /// Longest inline command we will hand to `do shell script` (the kernel's argument limit is
    /// ~1 MB; stay well below it). Bigger scripts fall back to a private temp file.
    static let maxInlineAdminCommandBytes = 200_000

    /// AppleScript that runs `command` as root.
    static func adminAppleScript(forInlineCommand command: String) -> String {
        "do shell script \"\(appleScriptLiteral(command))\" with administrator privileges"
    }

    /// Builds the AppleScript source that runs a script file as root and preserves its exit status.
    static func adminAppleScript(forScriptAt path: String) -> String {
        let quoted = path.replacingOccurrences(of: "'", with: "'\\''")
        // `bash script; rc=$?; rm -f script; exit $rc` — the old command ended with `rm`, so the
        // script's own failures were reported as success.
        let shell = "/bin/bash '\(quoted)'; rc=$?; /bin/rm -f '\(quoted)'; exit $rc"
        return "do shell script \"\(appleScriptLiteral(shell))\" with administrator privileges"
    }

    /// Runs the given shell lines as root behind the standard macOS password prompt.
    ///
    /// Uses `/usr/bin/osascript` in a child process instead of NSAppleScript: NSAppleScript is not
    /// thread-safe and blocks whichever thread it runs on, whereas a child process can be awaited,
    /// timed out and cancelled like any other command.
    @discardableResult
    func runAdminScript(_ lines: [String]) async -> (success: Bool, output: String) {
        #if os(macOS)
        let inline = ProcessRunner.adminInlineCommand(forScript: lines)
        let source: String
        var tempPath: String?
        if inline.utf8.count <= ProcessRunner.maxInlineAdminCommandBytes {
            source = ProcessRunner.adminAppleScript(forInlineCommand: inline)
        } else {
            guard let path = ProcessRunner.makeSecureTempScript(lines: lines) else {
                logger.error("Could not create temporary admin script.")
                return (false, "Security error: could not create a temporary script file.")
            }
            tempPath = path
            source = ProcessRunner.adminAppleScript(forScriptAt: path)
        }
        // Generous timeout: the user may take a while to type their password.
        let res = await run("/usr/bin/osascript", ["-e", source], options: RunOptions(timeout: 900))
        if let path = tempPath { unlink(path) }   // normally already removed by the script itself

        if res.exitCode == 0 {
            return (true, res.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let message = (res.stderr.isEmpty ? res.stdout : res.stderr)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        logger.error("Admin script failed or was cancelled: \(message)")
        return (false, message)
        #else
        return (false, "Administrator scripts are only supported on macOS.")
        #endif
    }
}
