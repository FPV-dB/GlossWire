import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public enum InboundProtocol: String, Sendable, Hashable, CaseIterable {
    case tcp = "TCP"
    case udp = "UDP"
    case icmp = "ICMP"
    case other = "Other"
}

public enum PFLogAction: String, Sendable, Hashable {
    case pass
    case block
}

/// One new inbound connection attempt, as logged by PF to pflog0.
public struct InboundAttempt: Sendable, Hashable {
    public var timestamp: Date
    public var action: PFLogAction
    public var interface: String
    public var source: String
    public var sourcePort: Int?
    public var destination: String
    public var destinationPort: Int?
    public var proto: InboundProtocol

    public init(timestamp: Date, action: PFLogAction, interface: String, source: String, sourcePort: Int?, destination: String, destinationPort: Int?, proto: InboundProtocol) {
        self.timestamp = timestamp
        self.action = action
        self.interface = interface
        self.source = source
        self.sourcePort = sourcePort
        self.destination = destination
        self.destinationPort = destinationPort
        self.proto = proto
    }
}

/// Parses `tcpdump -n -e -q -l -tt -i pflog0` text output.
///
/// Example lines:
///   1702238400.123456 rule 0/0(match): block in on en0: 203.0.113.5.51234 > 192.168.1.20.22: tcp 0
///   1702238400.2 rule 3.com.apple/com.connectionmanager.blocked.0/0(match): pass in on en0: 2001:db8::5.40000 > 2001:db8::20.443: tcp 0
///   1702238400.3 rule 5/0(match): pass in on en0: 198.51.100.7 > 192.168.1.20: ICMP echo request, id 1, seq 0, length 64
public struct PFLogParser: Sendable {
    public init() {}

    /// Parses one line. Returns nil for outbound packets, packets to loopback,
    /// multicast or broadcast destinations, and lines that are not pflog packet lines.
    public func parse(_ rawLine: String) -> InboundAttempt? {
        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let ruleRange = line.range(of: "rule ") else { return nil }
        let prefix = line[..<ruleRange.lowerBound].trimmingCharacters(in: .whitespaces)
        let timestamp = Double(prefix.split(separator: " ").first ?? "").map(Date.init(timeIntervalSince1970:)) ?? Date()

        let afterRule = line[ruleRange.upperBound...]
        guard let close = afterRule.range(of: "): ") else { return nil }
        let words = afterRule[close.upperBound...].split(separator: " ", maxSplits: 4, omittingEmptySubsequences: true)
        guard words.count == 5, words[2] == "on" else { return nil }

        let actionWord = words[0].lowercased()
        let action: PFLogAction
        if actionWord.hasPrefix("block") {
            action = .block
        } else if actionWord.hasPrefix("pass") {
            action = .pass
        } else {
            return nil
        }
        guard words[1] == "in" else { return nil }
        let interface = String(words[3].dropLast(words[3].hasSuffix(":") ? 1 : 0))
        guard interface != "lo0" else { return nil }

        let payload = words[4]
        guard let arrow = payload.range(of: " > ") else { return nil }
        let sourceText = String(payload[..<arrow.lowerBound])
        let afterArrow = payload[arrow.upperBound...]
        guard let colon = afterArrow.range(of: ": ") else { return nil }
        let destinationText = String(afterArrow[..<colon.lowerBound])
        let info = afterArrow[colon.upperBound...].lowercased()

        guard let source = Self.endpoint(sourceText), let destination = Self.endpoint(destinationText) else { return nil }
        guard !Self.isMulticastOrBroadcast(destination.address), !Self.isLoopback(source.address) else { return nil }

        let proto: InboundProtocol
        if info.hasPrefix("tcp") || info.hasPrefix("flags [") {
            proto = .tcp
        } else if info.hasPrefix("udp") {
            proto = .udp
        } else if info.hasPrefix("icmp") {
            proto = .icmp
        } else if destination.port != nil {
            // Decoded application protocols (DNS etc.) imply UDP or TCP; treat ported traffic as UDP when unsure.
            proto = .udp
        } else {
            proto = .other
        }

        return InboundAttempt(
            timestamp: timestamp,
            action: action,
            interface: interface,
            source: source.address,
            sourcePort: source.port,
            destination: destination.address,
            destinationPort: proto == .icmp ? nil : destination.port,
            proto: proto
        )
    }

    public func parse(lines text: String) -> [InboundAttempt] {
        text.split(whereSeparator: \.isNewline).compactMap { parse(String($0)) }
    }

    /// Splits tcpdump's `address.port` notation. Bare addresses (ICMP) have no port.
    static func endpoint(_ text: String) -> (address: String, port: Int?)? {
        if let address = canonicalAddress(text) {
            return (address, nil)
        }
        guard let dot = text.lastIndex(of: ".") else { return nil }
        let addressPart = String(text[..<dot])
        let portPart = text[text.index(after: dot)...]
        guard let port = Int(portPart), (0...65535).contains(port), let address = canonicalAddress(addressPart) else { return nil }
        return (address, port)
    }

    static func canonicalAddress(_ text: String) -> String? {
        for family in [AF_INET, AF_INET6] {
            var buffer = [UInt8](repeating: 0, count: 16)
            let parsed = buffer.withUnsafeMutableBytes { inet_pton(family, text, $0.baseAddress) }
            guard parsed == 1 else { continue }
            var output = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            let formatted = buffer.withUnsafeBytes { inet_ntop(family, $0.baseAddress, &output, socklen_t(output.count)) }
            guard formatted != nil else { return nil }
            let bytes = output.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
            return String(decoding: bytes, as: UTF8.self).lowercased()
        }
        return nil
    }

    static func isMulticastOrBroadcast(_ address: String) -> Bool {
        if address.hasPrefix("ff") { return true }
        if address == "255.255.255.255" || (address.contains(".") && address.hasSuffix(".255")) { return true }
        if let first = address.split(separator: ".").first.flatMap({ Int($0) }), address.split(separator: ".").count == 4 {
            return (224...239).contains(first)
        }
        return false
    }

    static func isLoopback(_ address: String) -> Bool {
        address == "::1" || address.hasPrefix("127.")
    }
}

/// Parses `netstat -an -p tcp` / `netstat -an -p udp` output into the set of local ports
/// that have a listening (TCP) or bound (UDP) socket. Needs no administrator rights.
public struct ListeningPortsParser: Sendable {
    public init() {}

    public func tcpListeningPorts(netstatOutput: String) -> Set<Int> {
        ports(in: netstatOutput) { columns in
            columns.first?.hasPrefix("tcp") == true && columns.last == "LISTEN"
        }
    }

    public func udpBoundPorts(netstatOutput: String) -> Set<Int> {
        ports(in: netstatOutput) { columns in
            columns.first?.hasPrefix("udp") == true
        }
    }

    private func ports(in output: String, where include: ([Substring]) -> Bool) -> Set<Int> {
        var result = Set<Int>()
        for line in output.split(whereSeparator: \.isNewline) {
            let columns = line.split(separator: " ", omittingEmptySubsequences: true)
            guard columns.count >= 5, include(columns) else { continue }
            let local = columns[3]
            guard let dot = local.lastIndex(of: "."), let port = Int(local[local.index(after: dot)...]) else { continue }
            result.insert(port)
        }
        return result
    }
}
