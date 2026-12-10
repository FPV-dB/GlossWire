import Foundation
#if canImport(Darwin)
import Darwin
#endif

public enum PFLogMonitorError: LocalizedError {
    case notRunning(String)

    public var errorDescription: String? {
        switch self {
        case let .notRunning(detail): "The PF log reader did not start. \(detail)"
        }
    }
}

/// Reads PF's log interface (pflog0) live.
///
/// tcpdump needs root to open pflog0, so it is started once through the macOS
/// administrator prompt with `-Z <user>`: it drops to the signed-in user right after
/// opening the interface. It appends text lines to a file in Application Support that
/// GlossWire tails without further privileges, and a small watcher stops it when
/// GlossWire quits.
public actor PFLogMonitorService {
    public let directory: URL
    public var logURL: URL { directory.appendingPathComponent("pflog.txt") }
    public var pidURL: URL { directory.appendingPathComponent("pflog.pid") }

    private let runner: CommandRunner
    private let parser = PFLogParser()
    private let portsParser = ListeningPortsParser()
    private var readOffset: UInt64 = 0
    private var partialLine = ""
    /// The log file is truncated after it grows past this size, so it never fills the disk.
    private let maxLogBytes: UInt64 = 8 * 1024 * 1024

    public init(runner: CommandRunner = CommandRunner(), directory: URL? = nil) {
        self.runner = runner
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        self.directory = directory ?? support.appendingPathComponent("GlossWire/AttackDetection", isDirectory: true)
    }

    // MARK: Lifecycle

    /// The tcpdump process id from the pid file, if that process is still a running tcpdump.
    public func runningPID() async -> Int32? {
        guard let text = try? String(contentsOf: pidURL, encoding: .utf8),
              let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1 else { return nil }
        // Check the name too, so a stale pid file can never point us at an unrelated process.
        guard let result = try? await runner.run("/bin/ps", arguments: ["-p", String(pid), "-o", "comm="]),
              result.exitCode == 0,
              result.output.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("tcpdump") else { return nil }
        return pid
    }

    /// Starts tcpdump on pflog0 through the administrator prompt. Returns its process id.
    @discardableResult
    public func start() async throws -> Int32 {
        if let pid = await runningPID() { return pid }
        try prepareFiles()
        let script = Self.startScript(
            logPath: logURL.path,
            pidPath: pidURL.path,
            user: NSUserName(),
            appPID: ProcessInfo.processInfo.processIdentifier
        )
        _ = try await runner.runAppleScriptWithAdministratorPrivileges(shellScript: script)
        try? await Task.sleep(nanoseconds: 700_000_000)
        guard let pid = await runningPID() else {
            let tail = (try? String(contentsOf: logURL, encoding: .utf8))?.suffix(400) ?? ""
            throw PFLogMonitorError.notRunning(String(tail).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return pid
    }

    public func stop() async {
        guard let pid = await runningPID() else { return }
        if kill(pid, SIGTERM) != 0 && errno == EPERM {
            // tcpdump did not drop privileges; it needs an administrator to stop.
            _ = try? await runner.runAppleScriptWithAdministratorPrivileges(shellScript: "/bin/kill \(pid) 2>/dev/null || true")
        }
        try? FileManager.default.removeItem(at: pidURL)
    }

    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func startScript(logPath: String, pidPath: String, user: String, appPID: Int32) -> String {
        let log = shellQuote(logPath)
        let pidFile = shellQuote(pidPath)
        let account = shellQuote(user)
        return """
        /sbin/ifconfig pflog0 create >/dev/null 2>&1 || true
        /sbin/ifconfig pflog0 up >/dev/null 2>&1 || true
        /usr/bin/nohup /usr/sbin/tcpdump -n -e -q -l -tt -Z \(account) -i pflog0 >> \(log) 2>&1 < /dev/null &
        tp=$!
        echo $tp > \(pidFile)
        ( while /bin/kill -0 \(appPID) 2>/dev/null && /bin/kill -0 $tp 2>/dev/null; do /bin/sleep 5; done; /bin/kill $tp 2>/dev/null ) >/dev/null 2>&1 < /dev/null &
        echo $tp
        """
    }

    /// Creates the log and pid files as the signed-in user before the root shell appends to them,
    /// so they stay owned by, and private to, this user.
    private func prepareFiles() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for url in [logURL, pidURL] {
            if (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil {
                try FileManager.default.removeItem(at: url)
            }
            FileManager.default.createFile(atPath: url.path, contents: Data(), attributes: [.posixPermissions: 0o600])
        }
        readOffset = 0
        partialLine = ""
    }

    // MARK: Reading

    /// Reads lines appended since the last call and returns the inbound attempts in them.
    public func readNewAttempts() -> [InboundAttempt] {
        guard let handle = try? FileHandle(forReadingFrom: logURL) else { return [] }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        if size < readOffset {
            readOffset = 0
            partialLine = ""
        }
        guard size > readOffset else { return [] }
        try? handle.seek(toOffset: readOffset)
        let data = (try? handle.read(upToCount: Int(min(size - readOffset, 4 * 1024 * 1024)))) ?? Data()
        readOffset += UInt64(data.count)

        var text = partialLine + String(decoding: data, as: UTF8.self)
        if let lastNewline = text.lastIndex(of: "\n") {
            partialLine = String(text[text.index(after: lastNewline)...])
            text = String(text[...lastNewline])
        } else {
            partialLine = text
            text = ""
        }
        if readOffset >= maxLogBytes, readOffset >= size {
            // tcpdump writes with O_APPEND, so truncating is safe; it continues at the new end.
            if let writer = try? FileHandle(forWritingTo: logURL) {
                try? writer.truncate(atOffset: 0)
                try? writer.close()
            }
            readOffset = 0
        }
        return parser.parse(lines: text)
    }

    /// Lines in the log that are not packet lines, such as tcpdump errors. Used for status display.
    public func recentNonPacketLines(limit: Int = 5) -> [String] {
        guard let text = try? String(contentsOf: logURL, encoding: .utf8) else { return [] }
        return text.split(whereSeparator: \.isNewline)
            .suffix(200)
            .map(String.init)
            .filter { !$0.contains(" rule ") }
            .suffix(limit)
    }

    /// Ports with something listening right now, from netstat (no administrator rights needed).
    public func localPortState() async -> LocalPortState {
        async let tcp = try? runner.run("/usr/sbin/netstat", arguments: ["-an", "-p", "tcp"])
        async let udp = try? runner.run("/usr/sbin/netstat", arguments: ["-an", "-p", "udp"])
        let (tcpResult, udpResult) = await (tcp, udp)
        guard let tcpResult, tcpResult.exitCode == 0 else { return LocalPortState() }
        return LocalPortState(
            tcpListening: portsParser.tcpListeningPorts(netstatOutput: tcpResult.output),
            udpBound: udpResult.map { portsParser.udpBoundPorts(netstatOutput: $0.output) } ?? [],
            isKnown: true
        )
    }
}
