import Foundation
import Testing
@testable import LiveConnectionsMonitorCore

// MARK: - pflog parsing

@Test func parsesBlockedIPv4TCPAttempt() throws {
    let line = "1702238400.123456 rule 0/0(match): block in on en0: 203.0.113.5.51234 > 192.168.1.20.22: tcp 0"
    let attempt = try #require(PFLogParser().parse(line))
    #expect(attempt.action == .block)
    #expect(attempt.interface == "en0")
    #expect(attempt.source == "203.0.113.5")
    #expect(attempt.sourcePort == 51234)
    #expect(attempt.destination == "192.168.1.20")
    #expect(attempt.destinationPort == 22)
    #expect(attempt.proto == .tcp)
    #expect(attempt.timestamp == Date(timeIntervalSince1970: 1702238400.123456))
}

@Test func parsesAnchorRuleNameAndIPv6() throws {
    let line = "1702238400.2 rule 3.com.apple/com.connectionmanager.blocked.0/0(match): pass in on en0: 2001:DB8::5.40000 > 2001:db8::20.443: tcp 0"
    let attempt = try #require(PFLogParser().parse(line))
    #expect(attempt.action == .pass)
    #expect(attempt.source == "2001:db8::5")
    #expect(attempt.destination == "2001:db8::20")
    #expect(attempt.destinationPort == 443)
}

@Test func parsesUDPAndICMP() throws {
    let udp = try #require(PFLogParser().parse("1702238400.3 rule 5/0(match): pass in on en0: 198.51.100.7.5000 > 192.168.1.20.161: UDP, length 40"))
    #expect(udp.proto == .udp)
    #expect(udp.destinationPort == 161)
    let icmp = try #require(PFLogParser().parse("1702238400.4 rule 5/0(match): pass in on en0: 198.51.100.7 > 192.168.1.20: ICMP echo request, id 1, seq 0, length 64"))
    #expect(icmp.proto == .icmp)
    #expect(icmp.destinationPort == nil)
    #expect(icmp.sourcePort == nil)
}

@Test func ignoresOutboundLoopbackMulticastAndNoise() {
    let parser = PFLogParser()
    #expect(parser.parse("1.0 rule 0/0(match): block out on en0: 192.168.1.20.5000 > 203.0.113.5.80: tcp 0") == nil)
    #expect(parser.parse("1.0 rule 0/0(match): pass in on lo0: 127.0.0.1.5000 > 127.0.0.1.80: tcp 0") == nil)
    #expect(parser.parse("1.0 rule 0/0(match): pass in on en0: 192.168.1.5.5353 > 224.0.0.251.5353: UDP, length 40") == nil)
    #expect(parser.parse("1.0 rule 0/0(match): pass in on en0: 192.168.1.5.68 > 255.255.255.255.67: UDP, length 300") == nil)
    #expect(parser.parse("tcpdump: listening on pflog0, link-type PFLOG (OpenBSD pflog file), capture size 262144 bytes") == nil)
    #expect(parser.parse("") == nil)
}

@Test func listeningPortsFromNetstat() {
    let tcp = """
    Active Internet connections (including servers)
    Proto Recv-Q Send-Q  Local Address          Foreign Address        (state)
    tcp4       0      0  192.168.1.20.52344     17.57.146.20.5223      ESTABLISHED
    tcp46      0      0  *.22                   *.*                    LISTEN
    tcp4       0      0  127.0.0.1.631          *.*                    LISTEN
    """
    let udp = """
    Proto Recv-Q Send-Q  Local Address          Foreign Address        (state)
    udp4       0      0  *.5353                 *.*
    udp46      0      0  *.123                  *.*
    """
    let parser = ListeningPortsParser()
    #expect(parser.tcpListeningPorts(netstatOutput: tcp) == [22, 631])
    #expect(parser.udpBoundPorts(netstatOutput: udp) == [5353, 123])
}

// MARK: - Detection

private func attempt(_ source: String, port: Int?, at time: Date, proto: InboundProtocol = .tcp, action: PFLogAction = .pass) -> InboundAttempt {
    InboundAttempt(timestamp: time, action: action, interface: "en0", source: source, sourcePort: 40000, destination: "192.168.1.20", destinationPort: port, proto: proto)
}

private let now = Date(timeIntervalSince1970: 1_800_000_000)
private let ports = LocalPortState(tcpListening: [22, 443], udpBound: [5353], isKnown: true)

@Test func detectsFastPortScan() throws {
    var detector = AttackDetector()
    let attempts = (1...30).map { attempt("203.0.113.9", port: 1000 + $0, at: now.addingTimeInterval(Double($0) * 0.5)) }
    let changed = detector.ingest(attempts, ports: ports, now: now.addingTimeInterval(16))
    let scan = try #require(changed.first { $0.kind == .portScan })
    #expect(scan.source == "203.0.113.9")
    #expect(scan.distinctPorts == 30)
    #expect(scan.severity == .medium)
    #expect(scan.canBlock)
    #expect(!scan.isPrivateSource)
    // A scan is not also reported as a probe.
    #expect(!changed.contains { $0.kind == .probe })
}

@Test func ordinaryTrafficIsNotFlagged() {
    var detector = AttackDetector()
    // Ten connections to one open port, then a few to another open port.
    let attempts = (0..<10).map { attempt("198.51.100.4", port: 443, at: now.addingTimeInterval(Double($0))) }
        + (0..<3).map { attempt("198.51.100.4", port: 22, at: now.addingTimeInterval(20 + Double($0))) }
    let changed = detector.ingest(attempts, ports: ports, now: now.addingTimeInterval(30))
    #expect(changed.isEmpty)
}

@Test func detectsSlowScanSpreadOverMinutes() throws {
    var detector = AttackDetector()
    // 30 ports, one every 15 seconds: never 12 in one minute.
    let attempts = (0..<30).map { attempt("203.0.113.10", port: 2000 + $0, at: now.addingTimeInterval(Double($0) * 15)) }
    let changed = detector.ingest(attempts, ports: ports, now: now.addingTimeInterval(450))
    #expect(changed.contains { $0.kind == .slowPortScan })
    #expect(!changed.contains { $0.kind == .portScan })
    #expect(!changed.contains { $0.kind == .probe })
}

@Test func detectsFloodFromOneSource() throws {
    var detector = AttackDetector()
    let attempts = (0..<200).map { attempt("203.0.113.11", port: 443, at: now.addingTimeInterval(Double($0) * 0.02)) }
    let changed = detector.ingest(attempts, ports: ports, now: now.addingTimeInterval(5))
    let flood = try #require(changed.first { $0.kind == .flood })
    #expect(flood.severity == .high)
    #expect(flood.summary.contains("TCP"))
}

@Test func detectsProbesOnClosedSensitivePorts() throws {
    var detector = AttackDetector()
    let attempts = (0..<8).map { attempt("203.0.113.12", port: [3389, 445][$0 % 2], at: now.addingTimeInterval(Double($0) * 10)) }
    let changed = detector.ingest(attempts, ports: ports, now: now.addingTimeInterval(90))
    let probe = try #require(changed.first { $0.kind == .probe })
    #expect(probe.severity == .medium)
    #expect(probe.summary.contains("445"))
    #expect(probe.summary.contains("3389"))
}

@Test func probesOnBlockedPortsCountEvenWhenPortStateUnknown() throws {
    var detector = AttackDetector()
    let attempts = (0..<6).map { attempt("203.0.113.13", port: 8000, at: now.addingTimeInterval(Double($0)), action: .block) }
    let changed = detector.ingest(attempts, ports: LocalPortState(), now: now.addingTimeInterval(10))
    let probe = try #require(changed.first { $0.kind == .probe })
    #expect(probe.isAlreadyBlocked)
}

@Test func hitsOnOpenPortsAreNotProbes() {
    var detector = AttackDetector()
    let attempts = (0..<20).map { attempt("198.51.100.5", port: 22, at: now.addingTimeInterval(Double($0) * 5)) }
    let changed = detector.ingest(attempts, ports: ports, now: now.addingTimeInterval(100))
    #expect(!changed.contains { $0.kind == .probe })
}

@Test func detectsDistributedFlood() throws {
    var detector = AttackDetector()
    let attempts = (0..<900).map { index in
        attempt("198.51.100.\(index % 60 + 1)", port: 443, at: now.addingTimeInterval(Double(index) * 0.005))
    }
    let changed = detector.ingest(attempts, ports: ports, now: now.addingTimeInterval(5))
    let distributed = try #require(changed.first { $0.kind == .distributedFlood })
    #expect(!distributed.canBlock)
    #expect(distributed.source == "*")
}

@Test func lanSourcesAreMarkedPrivate() throws {
    var detector = AttackDetector()
    let attempts = (1...15).map { attempt("192.168.1.50", port: 3000 + $0, at: now.addingTimeInterval(Double($0))) }
    let changed = detector.ingest(attempts, ports: ports, now: now.addingTimeInterval(20))
    #expect(try #require(changed.first { $0.kind == .portScan }).isPrivateSource)
}

@Test func oldAttemptsAgeOut() {
    var detector = AttackDetector()
    let old = (1...30).map { attempt("203.0.113.14", port: 1000 + $0, at: now.addingTimeInterval(Double($0))) }
    detector.ingest(old, ports: ports, now: now.addingTimeInterval(31))
    // Much later, a single new attempt from the same source must not re-trigger anything.
    let changed = detector.ingest([attempt("203.0.113.14", port: 80, at: now.addingTimeInterval(4000))], ports: ports, now: now.addingTimeInterval(4000))
    #expect(changed.isEmpty)
}

@Test func repeatedIngestOnlyReportsChanges() {
    var detector = AttackDetector()
    let attempts = (1...20).map { attempt("203.0.113.15", port: 1000 + $0, at: now.addingTimeInterval(Double($0) * 0.1)) }
    #expect(!detector.ingest(attempts, ports: ports, now: now.addingTimeInterval(3)).isEmpty)
    #expect(detector.ingest([], ports: ports, now: now.addingTimeInterval(4)).isEmpty)
}

// MARK: - PF rules

@Test func attackRulesAreOffByDefault() {
    let rules = FirewallRuleGenerator().rules(for: [], allowlist: [], settings: FirewallSettings())
    #expect(!rules.contains("pflog") && !rules.contains(" log ") && !rules.contains(FirewallRuleGenerator.attackerTable))
}

@Test func loggingAddsNonQuickPassRulesAndLogsInboundBlocks() {
    var settings = FirewallSettings()
    settings.attackLoggingEnabled = true
    let block = BlockRule(group: .manualBlocks, value: "203.0.113.9", direction: .both, source: .manual, note: "", isEnabled: true)
    let rules = FirewallRuleGenerator().rules(for: [block], allowlist: [], settings: settings)
    #expect(rules.contains("block drop in log quick from 203.0.113.9"))
    #expect(rules.contains("block drop out quick to 203.0.113.9"))
    #expect(rules.contains("pass in log on ! lo0 proto tcp from any to any flags S/SA keep state\n"))
    #expect(rules.contains("pass in log on ! lo0 inet proto udp from any to ! 224.0.0.0/4 keep state"))
    // Logging pass rules must never be quick, so every block still wins.
    for line in rules.split(separator: "\n") where line.hasPrefix("pass in log") {
        #expect(!line.contains("quick"))
    }
    // And they come after all block rules.
    let lastBlock = rules.range(of: "block drop out quick to 203.0.113.9")!.lowerBound
    let firstLogPass = rules.range(of: "pass in log on")!.lowerBound
    #expect(lastBlock < firstLogPass)
}

@Test func rateLimiterAddsOverloadTableAfterAllowlist() throws {
    var settings = FirewallSettings()
    settings.attackRateLimitEnabled = true
    settings.attackRateLimitConnections = 30
    settings.attackRateLimitSeconds = 4
    let allow = AllowlistEntry(id: 1, value: "198.51.100.1", note: "", dateAdded: Date(), isEnabled: true)
    let rules = FirewallRuleGenerator().rules(for: [], allowlist: [allow], settings: settings)
    let table = try #require(rules.range(of: "table <glosswire_attackers> persist"))
    let allowPass = try #require(rules.range(of: "pass in quick from 198.51.100.1"))
    let tableBlock = try #require(rules.range(of: "block drop in quick from <glosswire_attackers>"))
    #expect(table.lowerBound < allowPass.lowerBound)
    #expect(allowPass.lowerBound < tableBlock.lowerBound)
    #expect(rules.contains("pass in on ! lo0 proto tcp from any to any flags S/SA keep state (max-src-conn-rate 30/4, overload <glosswire_attackers> flush global)"))
    #expect(!rules.contains("pass in log"))
}

@Test func pausedBlockingDropsAttackRulesToo() {
    var settings = FirewallSettings()
    settings.attackLoggingEnabled = true
    settings.attackRateLimitEnabled = true
    settings.isBlockingPaused = true
    let rules = FirewallRuleGenerator().rules(for: [], allowlist: [], settings: settings)
    #expect(!rules.contains("glosswire_attackers"))
    #expect(!rules.contains("pass in"))
}

@Test func attackSettingsRoundTripThroughDatabase() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("attack-settings-\(UUID().uuidString).sqlite")
    defer { try? FileManager.default.removeItem(at: url) }
    let database = try FirewallDatabase(url: url)
    var settings = FirewallSettings()
    settings.attackLoggingEnabled = true
    settings.attackRateLimitEnabled = true
    settings.attackRateLimitConnections = 25
    settings.attackRateLimitSeconds = 3
    settings.autoBlockDetectedAttacks = true
    settings.autoBlockMinimumSeverity = .critical
    settings.autoBlockPrivateSources = true
    try database.save(settings: settings)
    let loaded = try database.settings()
    #expect(loaded.attackLoggingEnabled)
    #expect(loaded.attackRateLimitEnabled)
    #expect(loaded.attackRateLimitConnections == 25)
    #expect(loaded.attackRateLimitSeconds == 3)
    #expect(loaded.autoBlockDetectedAttacks)
    #expect(loaded.autoBlockMinimumSeverity == .critical)
    #expect(loaded.autoBlockPrivateSources)
}

@Test func startScriptQuotesPathsAndDropsPrivileges() {
    let script = PFLogMonitorService.startScript(logPath: "/Users/o'neil/Library/Application Support/GlossWire/AttackDetection/pflog.txt", pidPath: "/tmp/p.pid", user: "o'neil", appPID: 4242)
    #expect(script.contains("-Z 'o'\\''neil'"))
    #expect(script.contains(">> '/Users/o'\\''neil/Library/Application Support/GlossWire/AttackDetection/pflog.txt'"))
    #expect(script.contains("/bin/kill -0 4242"))
    #expect(script.contains("-i pflog0"))
}
