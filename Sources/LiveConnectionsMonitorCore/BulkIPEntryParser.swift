import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// A token from pasted text that could not be added to the blocklist.
public struct BulkIPRejectedEntry: Hashable, Sendable {
    public let value: String
    public let reason: String

    public init(value: String, reason: String) {
        self.value = value
        self.reason = reason
    }
}

public struct BulkIPEntryResult: Hashable, Sendable {
    /// Canonical addresses (or CIDRs) to add, in the order they were pasted.
    public var accepted: [String] = []
    /// Accepted values that carry a warning, formatted as "value: message".
    public var warnings: [String] = []
    /// Tokens that are not valid IPs/CIDRs or are refused as unsafe to block.
    public var rejected: [BulkIPRejectedEntry] = []
    /// Values already present in the existing blocklist.
    public var alreadyBlocked: [String] = []
    /// Repeats of a value earlier in the same paste.
    public var duplicateCount = 0

    public init() {}

    public var summary: String {
        var parts = ["\(accepted.count) to add"]
        if !alreadyBlocked.isEmpty { parts.append("\(alreadyBlocked.count) already blocked") }
        if duplicateCount > 0 { parts.append("\(duplicateCount) duplicate\(duplicateCount == 1 ? "" : "s")") }
        if !rejected.isEmpty { parts.append("\(rejected.count) invalid") }
        if !warnings.isEmpty { parts.append("\(warnings.count) warning\(warnings.count == 1 ? "" : "s")") }
        return parts.joined(separator: ", ")
    }
}

/// Parses free-form pasted text (one per line, or separated by spaces, commas,
/// semicolons or pipes) into a deduplicated list of IPv4/IPv6 addresses and CIDRs.
public struct BulkIPEntryParser: Sendable {
    private let validator: IPAddressValidator

    public init(validator: IPAddressValidator = IPAddressValidator()) {
        self.validator = validator
    }

    public func parse(_ text: String, existing: [String] = []) -> BulkIPEntryResult {
        let existingCanonical = Set(existing.map { canonicalize($0) ?? validator.normalize($0) })
        var result = BulkIPEntryResult()
        var seen = Set<String>()

        for token in tokens(in: text) {
            guard let canonical = canonicalize(token) else {
                result.rejected.append(BulkIPRejectedEntry(value: token, reason: "Not a valid IPv4/IPv6 address or CIDR"))
                continue
            }
            guard seen.insert(canonical).inserted else {
                result.duplicateCount += 1
                continue
            }
            let validation = validator.validate(canonical)
            if case let .refused(reason) = validation {
                result.rejected.append(BulkIPRejectedEntry(value: token, reason: reason))
                continue
            }
            if existingCanonical.contains(canonical) {
                result.alreadyBlocked.append(canonical)
                continue
            }
            if case let .warning(message) = validation {
                result.warnings.append("\(canonical): \(message)")
            }
            result.accepted.append(canonical)
        }
        return result
    }

    /// Splits pasted text into candidate tokens, dropping `#` comments.
    func tokens(in text: String) -> [String] {
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;|"))
        return text
            .split(whereSeparator: \.isNewline)
            .flatMap { line -> [String] in
                let content = line.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
                return content.components(separatedBy: separators)
            }
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "[]\"'")) }
            .filter { !$0.isEmpty }
    }

    /// Returns the canonical text form of an IPv4/IPv6 address or CIDR, or nil if it is not one.
    /// IPv6 is lowercased and compressed so `2A0F:85C1:0B73::A` and `2a0f:85c1:b73::a` dedupe.
    public func canonicalize(_ rawValue: String) -> String? {
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = value.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard let address = parts.first, !address.isEmpty else { return nil }

        let family: Int32
        let canonicalAddress: String
        if let v4 = Self.presentation(of: address, family: AF_INET) {
            family = AF_INET
            canonicalAddress = v4
        } else if let v6 = Self.presentation(of: address, family: AF_INET6) {
            family = AF_INET6
            canonicalAddress = v6
        } else {
            return nil
        }

        guard parts.count == 2 else { return canonicalAddress }
        let maxPrefix = family == AF_INET ? 32 : 128
        guard !parts[1].isEmpty, parts[1].allSatisfy(\.isASCII), parts[1].allSatisfy(\.isNumber),
              let prefix = Int(parts[1]), (0...maxPrefix).contains(prefix) else {
            return nil
        }
        return "\(canonicalAddress)/\(prefix)"
    }

    private static func presentation(of address: String, family: Int32) -> String? {
        var buffer = [UInt8](repeating: 0, count: 16)
        let parsed = buffer.withUnsafeMutableBytes { inet_pton(family, address, $0.baseAddress) }
        guard parsed == 1 else { return nil }
        var output = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        let formatted = buffer.withUnsafeBytes { bytes in
            inet_ntop(family, bytes.baseAddress, &output, socklen_t(output.count))
        }
        guard formatted != nil else { return nil }
        return String(cString: output).lowercased()
    }
}
