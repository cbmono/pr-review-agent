import Foundation

public struct CommandResult: Equatable, Sendable {
    public var exitCode: Int32
    public var stdout: Data
    public var stderr: String

    public init(exitCode: Int32, stdout: Data, stderr: String) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }

    public var stdoutString: String { String(decoding: stdout, as: UTF8.self) }
}

public enum CommandError: Error, Equatable, Sendable {
    case launchFailed(String)
    case timedOut(String)
}

public protocol CommandRunning: Sendable {
    func run(_ executable: String, _ arguments: [String], cwd: URL?, environment: [String: String], stdin: Data?, timeout: Duration) async throws -> CommandResult
}

private let ignoreSigpipe: Void = { signal(SIGPIPE, SIG_IGN) }()

/// Spawns the child in its own process group (so a timeout can kill grandchildren too) and does all
/// blocking IO on dedicated threads, never on Swift's cooperative pool.
public struct ProcessRunner: CommandRunning {
    private let registry: ProcessRegistry

    public init(registry: ProcessRegistry = .shared) { self.registry = registry }

    public func run(_ executable: String, _ arguments: [String], cwd: URL?, environment: [String: String], stdin: Data?, timeout: Duration) async throws -> CommandResult {
        _ = ignoreSigpipe
        // Quitting: a command started now (a post after a cancelled check) must not run.
        if registry.isStopping { throw CancellationError() }
        let job = try Job.spawn(executable, arguments, cwd: cwd, environment: environment, stdin: stdin, registry: registry)
        job.armTimeout(timeout)
        let (status, out, err, readError) = await withTaskCancellationHandler {
            await job.finish()
        } onCancel: {
            job.kill(.cancelled)
        }
        switch job.reason {
        case .timedOut: throw CommandError.timedOut(executable)
        case .cancelled: throw CancellationError()
        case nil: break
        }
        if let readError { throw CommandError.launchFailed("\(executable): \(readError)") }
        return CommandResult(exitCode: status, stdout: out, stderr: String(decoding: err, as: UTF8.self))
    }
}

private final class Job: @unchecked Sendable {
    enum Reason { case timedOut, cancelled }

    private let pid: pid_t
    private let lock = NSLock()
    private var _reason: Reason?
    private var abandoned = false
    private var exited = false
    private var timer: DispatchSourceTimer?
    private let group = DispatchGroup()
    private var status: Int32 = 0
    private var out = Data()
    private var err = Data()
    private var readError: String?

    var reason: Reason? { lock.withLock { _reason } }

    private init(pid: pid_t) { self.pid = pid }

    static func spawn(
        _ executable: String, _ arguments: [String], cwd: URL?, environment: [String: String], stdin: Data?,
        registry: ProcessRegistry
    ) throws -> Job {
        var inFds: [Int32] = [-1, -1], outFds: [Int32] = [-1, -1], errFds: [Int32] = [-1, -1]
        guard pipe(&outFds) == 0, pipe(&errFds) == 0, stdin == nil || pipe(&inFds) == 0 else {
            ([inFds, outFds, errFds].joined()).filter { $0 >= 0 }.forEach { close($0) }
            throw CommandError.launchFailed("\(executable): pipe failed (errno \(errno))")
        }
        for fd in inFds + outFds + errFds where fd >= 0 { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }

        var actions: posix_spawn_file_actions_t?
        var attr: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attr)
        defer { posix_spawn_file_actions_destroy(&actions); posix_spawnattr_destroy(&attr) }
        if stdin == nil {
            posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        } else {
            posix_spawn_file_actions_adddup2(&actions, inFds[0], 0)
        }
        posix_spawn_file_actions_adddup2(&actions, outFds[1], 1)
        posix_spawn_file_actions_adddup2(&actions, errFds[1], 2)
        if let cwd { posix_spawn_file_actions_addchdir(&actions, cwd.path) }
        // Reset the child's signal state (the host thread blocks signals and ignores SIGPIPE) and close
        // every fd not named in the file actions, so concurrent spawns cannot inherit each other's pipes.
        var noMask = sigset_t(), allSignals = sigset_t()
        sigemptyset(&noMask)
        sigfillset(&allSignals)
        sigdelset(&allSignals, SIGKILL)
        sigdelset(&allSignals, SIGSTOP)
        let spawnCloexecDefault: Int32 = 0x4000
        let flags = POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF | spawnCloexecDefault
        guard posix_spawnattr_setflags(&attr, Int16(flags)) == 0,
              posix_spawnattr_setpgroup(&attr, 0) == 0,
              posix_spawnattr_setsigmask(&attr, &noMask) == 0,
              posix_spawnattr_setsigdefault(&attr, &allSignals) == 0
        else {
            ([inFds, outFds, errFds].joined()).filter { $0 >= 0 }.forEach { close($0) }
            throw CommandError.launchFailed("\(executable): spawn attributes failed")
        }

        let argv = ([executable] + arguments).map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }

        var pid: pid_t = 0
        let rc = posix_spawn(&pid, executable, &actions, &attr, argv, envp)
        close(outFds[1]); close(errFds[1])
        if inFds[0] >= 0 { close(inFds[0]) }
        guard rc == 0 else {
            close(outFds[0]); close(errFds[0])
            if inFds[1] >= 0 { close(inFds[1]) }
            throw CommandError.launchFailed("\(executable): \(String(cString: strerror(rc)))")
        }

        let job = Job(pid: pid)
        // Registered before the waiter starts, so a child that exits at once is still unregistered.
        let id = registry.register(.init(terminate: { job.kill(.cancelled) }, kill: { job.forceKill() }))
        job.startReader(outFds[0], isStdout: true)
        job.startReader(errFds[0], isStdout: false)
        if let stdin { job.startWriter(inFds[1], stdin) }
        job.startWaiter { registry.unregister(id) }
        return job
    }

    func armTimeout(_ timeout: Duration) {
        let t = DispatchSource.makeTimerSource(queue: .global())
        let c = timeout.components
        t.schedule(deadline: .now() + .seconds(Int(c.seconds)) + .nanoseconds(Int(c.attoseconds / 1_000_000_000)))
        t.setEventHandler { [weak self] in self?.kill(.timedOut) }
        lock.withLock { timer = t }
        t.resume()
    }

    /// Kills the whole process group and stops waiting on the pipes; escalates to SIGKILL after 2 s.
    func kill(_ why: Reason) {
        let alreadyExited: Bool = lock.withLock {
            if _reason == nil { _reason = why }
            abandoned = true
            return exited
        }
        guard !alreadyExited else { return }
        killpg(pid, SIGTERM)
        Darwin.kill(pid, SIGTERM)
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [pid] in killpg(pid, SIGKILL); Darwin.kill(pid, SIGKILL) }
    }

    /// SIGKILL to the process group at once, for a caller that cannot wait for the escalation (app quit).
    func forceKill() {
        guard !lock.withLock({ exited }) else { return }
        killpg(pid, SIGKILL)
        Darwin.kill(pid, SIGKILL)
    }

    func finish() async -> (Int32, Data, Data, String?) {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            group.notify(queue: .global()) { c.resume() }
        }
        lock.withLock { timer?.cancel(); timer = nil }
        return lock.withLock { (status, out, err, readError) }
    }

    private var isAbandoned: Bool { lock.withLock { abandoned } }

    private func startWaiter(onExit: @escaping @Sendable () -> Void) {
        group.enter()
        Thread.detachNewThread { [self] in
            var st: Int32 = 0
            var rc: pid_t
            repeat { rc = waitpid(pid, &st, 0) } while rc < 0 && errno == EINTR
            let code: Int32 = (st & 0x7f) == 0 ? (st >> 8) & 0xff : 128 + (st & 0x7f)
            lock.withLock {
                status = code
                exited = true
                if rc < 0 { readError = "waitpid failed (errno \(errno))" }
            }
            onExit()
            // Let readers drain what is buffered, but never wait on a grandchild that kept the pipe open.
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { [self] in lock.withLock { abandoned = true } }
            group.leave()
        }
    }

    private func startReader(_ fd: Int32, isStdout: Bool) {
        group.enter()
        Thread.detachNewThread { [self] in
            var data = Data()
            var buf = [UInt8](repeating: 0, count: 65536)
            var failure: String?
            loop: while !isAbandoned {
                var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let pr = poll(&p, 1, 100)
                if pr < 0 { if errno == EINTR { continue }; failure = "poll failed (errno \(errno))"; break }
                if pr == 0 { continue }
                let n = read(fd, &buf, buf.count)
                if n > 0 { data.append(buf, count: n) }
                else if n == 0 { break loop }
                else if errno != EINTR && errno != EAGAIN { failure = "read failed (errno \(errno))"; break }
            }
            close(fd)
            lock.withLock {
                if isStdout { out = data } else { err = data }
                if readError == nil { readError = failure }
            }
            group.leave()
        }
    }

    private func startWriter(_ fd: Int32, _ data: Data) {
        group.enter()
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        Thread.detachNewThread { [self] in
            var offset = 0
            loop: while offset < data.count && !isAbandoned {
                let n = data.withUnsafeBytes { write(fd, $0.baseAddress! + offset, data.count - offset) }
                if n > 0 { offset += n; continue }
                if n < 0 && errno == EINTR { continue }
                if n < 0 && errno == EAGAIN {
                    var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    _ = poll(&p, 1, 100)
                    continue
                }
                break loop // EPIPE: child closed stdin early
            }
            close(fd)
            group.leave()
        }
    }
}

public func toolEnvironment(home: String, tools: ToolPaths, ghToken: String?) -> [String: String] {
    var dirs: [String] = []
    let candidates = [tools.gh, tools.git, tools.claude].map { URL(fileURLWithPath: $0).deletingLastPathComponent().path }
        + ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
    for dir in candidates where !dirs.contains(dir) { dirs.append(dir) }
    // Claude Code's keychain auth needs USER and TMPDIR as well as HOME.
    var env = ["HOME": home, "PATH": dirs.joined(separator: ":"), "LANG": "en_US.UTF-8", "USER": NSUserName(), "LOGNAME": NSUserName(), "TMPDIR": NSTemporaryDirectory()]
    if let ghToken { env["GH_TOKEN"] = ghToken }
    // Claude Code reads its login, plugins and connectors from here instead of ~/.claude.
    if let dir = tools.claudeConfigDir, !dir.isEmpty { env["CLAUDE_CONFIG_DIR"] = dir }
    return env
}
