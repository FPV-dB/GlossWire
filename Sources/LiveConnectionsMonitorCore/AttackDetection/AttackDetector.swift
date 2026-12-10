import Foundation

public enum AttackKind: String, Sendable, Hashable, CaseIterable, Identifiable {
    case portScan = "Port scan"
    case slowPortScan = "Slow port scan"
    case flood = "Flood"
    case probe = "Probe"
    case distributedFlood = "Distributed flood"

    public var id: String { rawValue }

    public var explanation: String {
        switch self {
        case .portScan: "One source tried many different local ports within a minute."
        case .slowPortScan: "One source tried many different local ports spread over several minutes."
        case .flood: "One source opened new connections or sent new packets far faster than normal traffic."
        case .probe: "One source kept knocking on ports that have nothing listening, or that the firewall blocks."
        case .distributedFlood: "Many sources together sent a burst of new inbound attempts. No single address can be blocked for this."
        }
    }
}

public enum AttackSeverity: Int, Sendable, Hashable, CaseIterable, Comparable, Identifiable {
    case low = 1
    case medium = 2
    case high = 3
    case critical = 4

    public var id: Int { rawValue }
    public var label: String {
        switch self {
        case .low: "Low"
        case .medium: "Medium"
        case .high: "High"
        case .critical: "Critical"
        }
    }

    public static func < (lhs: AttackSeverity, rhs: AttackSeverity) -> Bool { lhs.rawValue < rhs.rawValue }
}

public struct AttackDetection: Identifiable, Sendable, Hashable {
    /// "<kind>|<source>"; the distributed flood uses "*" as its source.
    public var id: String { "\(kind.rawValue)|\(source)" }
    public var kind: AttackKind
    public var source: String
    public var severity: AttackSeverity
    public var firstSeen: Date
    public var lastSeen: Date
    /// Attempts inside the window that triggered (or last re-triggered) this detection.
    public var attemptCount: Int
    public var distinctPorts: Int
    /// Up to 20 targeted ports, lowest first.
    public var samplePorts: [Int]
    public var protocols: Set<InboundProtocol>
    /// Attempts that PF already dropped (the source is already blocked or rate-limited).
    public var blockedByFirewall: Int
    public var isPrivateSource: Bool
    public var summary: String

    /// True when every recent attempt was already dropped by PF.
    public var isAlreadyBlocked: Bool { attemptCount > 0 && blockedByFirewall >= attemptCount }
    public var canBlock: Bool { kind != .distributedFlood }
}

public struct AttackDetectionThresholds: Sendable, Hashable {
    public var scanDistinctPorts = 12
    public var scanWindow: TimeInterval = 60
    public var slowScanDistinctPorts = 25
    public var slowScanWindow: TimeInterval = 600
    public var floodAttempts = 150
    public var floodWindow: TimeInterval = 10
    public var probeClosedAttempts = 6
    public var probeWindow: TimeInterval = 300
    public var distributedFloodAttempts = 800
    public var distributedFloodMinimumSources = 25
    public var distributedFloodWindow: TimeInterval = 10

    public init() {}

    var longestWindow: TimeInterval { max(scanWindow, slowScanWindow, floodWindow, probeWindow, distributedFloodWindow) }
}

/// Answers whether a local port had something listening when an attempt arrived.
public struct LocalPortState: Sendable, Hashable {
    public var tcpListening: Set<Int>
    public var udpBound: Set<Int>
    /// False until the first netstat read succeeds; probes are then judged only on PF blocks.
    public var isKnown: Bool

    public init(tcpListening: Set<Int> = [], udpBound: Set<Int> = [], isKnown: Bool = false) {
        self.tcpListening = tcpListening
        self.udpBound = udpBound
        self.isKnown = isKnown
    }

    public func isClosed(_ attempt: InboundAttempt) -> Bool {
        guard isKnown, let port = attempt.destinationPort else { return false }
        switch attempt.proto {
        case .tcp: return !tcpListening.contains(port)
        case .udp: return !udpBound.contains(port)
        case .icmp, .other: return false
        }
    }
}

/// Sliding-window detector for port scans, floods and probes from PF-logged inbound attempts.
/// Pure value type: feed it attempts and it returns what is detected, so it is easy to test.
public struct AttackDetector: Sendable {
    /// Ports attackers commonly go after; probes of these raise severity.
    public static let sensitivePorts: Set<Int> = [21, 22, 23, 25, 135, 137, 138, 139, 445, 1433, 3283, 3306, 3389, 5432, 5900, 5985, 6379, 8080, 27017]

    struct Sample: Sendable {
        var time: Date
        var port: Int?
        var proto: InboundProtocol
        var closed: Bool
        var blocked: Bool
    }

    public var thresholds: AttackDetectionThresholds
    private(set) var samplesBySource: [String: [Sample]] = [:]
    private(set) var allAttempts: [(time: Date, source: String)] = []
    public private(set) var detections: [String: AttackDetection] = [:]
    private let maxSamplesPerSource = 4000
    private let maxSources = 20000
    private let validator = IPAddressValidator()

    public init(thresholds: AttackDetectionThresholds = AttackDetectionThresholds()) {
        self.thresholds = thresholds
    }

    /// Adds attempts and returns detections that are new or have changed since the last call.
    @discardableResult
    public mutating func ingest(_ attempts: [InboundAttempt], ports: LocalPortState, now: Date = Date()) -> [AttackDetection] {
        var touched = Set<String>()
        for attempt in attempts {
            let sample = Sample(
                time: attempt.timestamp,
                port: attempt.destinationPort,
                proto: attempt.proto,
                closed: ports.isClosed(attempt),
                blocked: attempt.action == .block
            )
            samplesBySource[attempt.source, default: []].append(sample)
            if samplesBySource[attempt.source]!.count > maxSamplesPerSource {
                samplesBySource[attempt.source]!.removeFirst(samplesBySource[attempt.source]!.count - maxSamplesPerSource)
            }
            allAttempts.append((attempt.timestamp, attempt.source))
            touched.insert(attempt.source)
        }
        prune(now: now)

        var changed: [AttackDetection] = []
        for source in touched.sorted() {
            guard let samples = samplesBySource[source] else { continue }
            for detection in evaluate(source: source, samples: samples, now: now) {
                if record(detection) { changed.append(detection) }
            }
        }
        if let distributed = evaluateDistributed(now: now), record(distributed) {
            changed.append(distributed)
        }
        return changed
    }

    public mutating func clear(source: String? = nil) {
        if let source {
            samplesBySource[source] = nil
            detections = detections.filter { $0.value.source != source }
        } else {
            samplesBySource = [:]
            allAttempts = []
            detections = [:]
        }
    }

    /// Returns true when the detection is new or materially changed.
    private mutating func record(_ detection: AttackDetection) -> Bool {
        guard var existing = detections[detection.id] else {
            detections[detection.id] = detection
            return true
        }
        let changed = detection.severity != existing.severity
            || detection.attemptCount != existing.attemptCount
            || detection.distinctPorts != existing.distinctPorts
        existing.severity = max(existing.severity, detection.severity)
        existing.lastSeen = detection.lastSeen
        existing.attemptCount = detection.attemptCount
        existing.distinctPorts = max(existing.distinctPorts, detection.distinctPorts)
        existing.samplePorts = Array(Set(existing.samplePorts).union(detection.samplePorts).sorted().prefix(20))
        existing.protocols.formUnion(detection.protocols)
        existing.blockedByFirewall = detection.blockedByFirewall
        existing.summary = detection.summary
        detections[detection.id] = existing
        return changed
    }

    private mutating func prune(now: Date) {
        let cutoff = now.addingTimeInterval(-thresholds.longestWindow)
        for (source, samples) in samplesBySource {
            let kept = samples.filter { $0.time >= cutoff }
            samplesBySource[source] = kept.isEmpty ? nil : kept
        }
        let distributedCutoff = now.addingTimeInterval(-thresholds.distributedFloodWindow)
        allAttempts.removeAll { $0.time < distributedCutoff }
        if samplesBySource.count > maxSources {
            let oldest = samplesBySource
                .map { ($0.key, $0.value.last?.time ?? .distantPast) }
                .sorted { $0.1 < $1.1 }
                .prefix(samplesBySource.count - maxSources)
            for (source, _) in oldest { samplesBySource[source] = nil }
        }
    }

    private func evaluate(source: String, samples: [Sample], now: Date) -> [AttackDetection] {
        var results: [AttackDetection] = []
        let isPrivate = validator.isPrivateOrReserved(source) || source.hasPrefix("169.254.") || source.hasPrefix("fe80")

        func window(_ seconds: TimeInterval) -> [Sample] {
            let cutoff = now.addingTimeInterval(-seconds)
            return samples.filter { $0.time >= cutoff }
        }

        func make(_ kind: AttackKind, _ recent: [Sample], _ severity: AttackSeverity, _ summary: String) -> AttackDetection {
            let ports = Set(recent.compactMap(\.port))
            return AttackDetection(
                kind: kind,
                source: source,
                severity: severity,
                firstSeen: recent.first?.time ?? now,
                lastSeen: recent.last?.time ?? now,
                attemptCount: recent.count,
                distinctPorts: ports.count,
                samplePorts: Array(ports.sorted().prefix(20)),
                protocols: Set(recent.map(\.proto)),
                blockedByFirewall: recent.filter(\.blocked).count,
                isPrivateSource: isPrivate,
                summary: summary
            )
        }

        // Fast port scan: many distinct ports in a short window.
        let scanSamples = window(thresholds.scanWindow)
        let scanPorts = Set(scanSamples.compactMap(\.port))
        var flaggedFastScan = false
        if scanPorts.count >= thresholds.scanDistinctPorts {
            flaggedFastScan = true
            let sensitive = scanPorts.intersection(Self.sensitivePorts).count
            let severity: AttackSeverity = scanPorts.count >= thresholds.scanDistinctPorts * 8 ? .critical
                : (scanPorts.count >= thresholds.scanDistinctPorts * 3 || sensitive >= 3) ? .high : .medium
            results.append(make(.portScan, scanSamples, severity,
                                "\(scanPorts.count) ports in \(Int(thresholds.scanWindow))s"))
        }

        // Slow scan: spread out to slip under the fast threshold.
        var flaggedScan = flaggedFastScan
        if !flaggedFastScan {
            let slowSamples = window(thresholds.slowScanWindow)
            let slowPorts = Set(slowSamples.compactMap(\.port))
            if slowPorts.count >= thresholds.slowScanDistinctPorts {
                flaggedScan = true
                results.append(make(.slowPortScan, slowSamples, slowPorts.count >= thresholds.slowScanDistinctPorts * 3 ? .high : .medium,
                                    "\(slowPorts.count) ports in \(Int(thresholds.slowScanWindow / 60)) min"))
            }
        }

        // Flood: raw rate of new attempts.
        let floodSamples = window(thresholds.floodWindow)
        if floodSamples.count >= thresholds.floodAttempts {
            let rate = Double(floodSamples.count) / thresholds.floodWindow
            let protoNames = Set(floodSamples.map(\.proto.rawValue)).sorted().joined(separator: "/")
            results.append(make(.flood, floodSamples, floodSamples.count >= thresholds.floodAttempts * 3 ? .critical : .high,
                                String(format: "%@ flood, %.0f new attempts/s", protoNames, rate)))
        }

        // Probe: repeated hits on closed or firewall-blocked ports, below scan level.
        if !flaggedScan {
            let probeSamples = window(thresholds.probeWindow).filter { $0.closed || $0.blocked }
            if probeSamples.count >= thresholds.probeClosedAttempts {
                let ports = Set(probeSamples.compactMap(\.port))
                let sensitive = ports.intersection(Self.sensitivePorts)
                let severity: AttackSeverity = sensitive.isEmpty ? .low : .medium
                let label = sensitive.isEmpty
                    ? "\(probeSamples.count) hits on closed or blocked ports"
                    : "\(probeSamples.count) hits on closed or blocked ports, including \(sensitive.sorted().map(String.init).joined(separator: ", "))"
                results.append(make(.probe, probeSamples, severity, label))
            }
        }
        return results
    }

    private func evaluateDistributed(now: Date) -> AttackDetection? {
        guard allAttempts.count >= thresholds.distributedFloodAttempts else { return nil }
        let sources = Set(allAttempts.map(\.source))
        guard sources.count >= thresholds.distributedFloodMinimumSources else { return nil }
        let rate = Double(allAttempts.count) / thresholds.distributedFloodWindow
        return AttackDetection(
            kind: .distributedFlood,
            source: "*",
            severity: allAttempts.count >= thresholds.distributedFloodAttempts * 3 ? .critical : .high,
            firstSeen: allAttempts.first?.time ?? now,
            lastSeen: allAttempts.last?.time ?? now,
            attemptCount: allAttempts.count,
            distinctPorts: 0,
            samplePorts: [],
            protocols: [],
            blockedByFirewall: 0,
            isPrivateSource: false,
            summary: String(format: "%.0f new attempts/s from %d sources", rate, sources.count)
        )
    }
}
