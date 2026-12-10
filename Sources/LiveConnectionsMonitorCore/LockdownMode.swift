import Foundation

/// How long a lockdown lasts before GlossWire lifts it automatically.
public enum LockdownDuration: String, CaseIterable, Identifiable, Sendable {
    case fiveMinutes = "5m"
    case fifteenMinutes = "15m"
    case oneHour = "1h"
    case fourHours = "4h"
    case untilTurnedOff = "manual"

    public var id: String { rawValue }

    public var seconds: TimeInterval? {
        switch self {
        case .fiveMinutes: 5 * 60
        case .fifteenMinutes: 15 * 60
        case .oneHour: 60 * 60
        case .fourHours: 4 * 60 * 60
        case .untilTurnedOff: nil
        }
    }

    public var label: String {
        switch self {
        case .fiveMinutes: "5 minutes"
        case .fifteenMinutes: "15 minutes"
        case .oneHour: "1 hour"
        case .fourHours: "4 hours"
        case .untilTurnedOff: "Until I turn it off"
        }
    }
}

public enum LockdownPolicy {
    /// Marker written at the top of a lockdown anchor. The root watchdog only reverts an anchor
    /// that still carries the token of the lockdown it was started for.
    public static let marker = "# GLOSSWIRE LOCKDOWN"

    /// Extra time the root watchdog waits after the app's own timer, so the app normally lifts
    /// lockdown first and the watchdog only acts if the app has quit, hung or crashed.
    public static let watchdogGraceSeconds: TimeInterval = 30

    public static func isExpired(_ settings: FirewallSettings, now: Date = Date()) -> Bool {
        guard settings.lockdownEnabled, let expiresAt = settings.lockdownExpiresAt else { return false }
        return expiresAt <= now
    }

    public static func restorePath(for anchorPath: String) -> String {
        anchorPath + ".pre-lockdown"
    }
}

public enum LockdownRuleBuilder {
    /// PF rules that drop every inbound and outbound packet except loopback, the optional
    /// DHCP/neighbour-discovery and DNS exceptions, and the enabled Trusted Allowlist entries.
    public static func anchorText(allowlist: [AllowlistEntry], settings: FirewallSettings, token: String? = nil) -> String {
        let allowed = Set(allowlist.filter(\.isEnabled).map { $0.value.trimmingCharacters(in: .whitespacesAndNewlines) })
            .filter { !$0.isEmpty }
        var lines = [
            token.map { "\(LockdownPolicy.marker) token=\($0)" } ?? LockdownPolicy.marker,
            "# Managed by GlossWire.",
            "# Dedicated PF anchor: \(settings.anchorName)",
            "# LOCKDOWN: all traffic is dropped except the exceptions below.",
            "# Saved block rules are preserved and return when lockdown is lifted.",
            "",
            "# Loopback",
            "pass quick on lo0 all",
            ""
        ]
        if settings.lockdownAllowDHCP {
            lines.append(contentsOf: [
                "# Keep the network link alive: DHCP, DHCPv6 and IPv6 neighbour/router discovery",
                "pass out quick inet proto udp from any port 68 to any port 67",
                "pass in quick inet proto udp from any port 67 to any port 68",
                "pass out quick inet6 proto udp from any port 546 to any port 547",
                "pass in quick inet6 proto udp from any port 547 to any port 546",
                "pass quick inet6 proto icmp6 all icmp6-type { 133, 134, 135, 136 }",
                ""
            ])
        }
        if settings.lockdownAllowDNS {
            lines.append(contentsOf: [
                "# Outbound DNS",
                "pass out quick proto { udp, tcp } from any to any port 53",
                ""
            ])
        }
        if !allowed.isEmpty {
            lines.append("# \(FirewallRuleGroup.trustedAllowlist.rawValue)")
            for value in allowed.sorted() {
                lines.append("pass in quick from \(value)")
                lines.append("pass out quick to \(value)")
            }
            lines.append("")
        }
        lines.append(contentsOf: [
            "# Drop everything else",
            "block drop out quick all",
            "block drop in quick all"
        ])
        return lines.joined(separator: "\n") + "\n"
    }
}

public enum LockdownScriptBuilder {
    /// Shell script (run as root) that loads the lockdown anchor, drops existing connection state
    /// so open sessions are cut, and, for timed lockdowns, starts a detached root watchdog that
    /// restores the pre-lockdown rules if the app has not lifted lockdown by the deadline.
    public static func engageScript(
        lockdownRules: String,
        restoreRules: String,
        settings: FirewallSettings,
        token: String,
        revertAfter: TimeInterval?
    ) -> String {
        let anchorPath = settings.anchorPath
        let anchorName = settings.anchorName
        let restorePath = LockdownPolicy.restorePath(for: anchorPath)
        let backupCommand = settings.backupAnchorBeforeRewrite
            ? "if [ -f \"\(anchorPath)\" ]; then /bin/cp \"\(anchorPath)\" \"\(anchorPath).bak.$(/bin/date +%Y%m%d%H%M%S)\"; fi"
            : ":"
        var script = """
        set -e
        tmp="$(/usr/bin/mktemp)"
        /bin/cat > "$tmp" <<'GLOSSWIRE_LOCKDOWN_EOF'
        \(lockdownRules)
        GLOSSWIRE_LOCKDOWN_EOF
        restore_tmp="$(/usr/bin/mktemp)"
        /bin/cat > "$restore_tmp" <<'GLOSSWIRE_RESTORE_EOF'
        \(restoreRules)
        GLOSSWIRE_RESTORE_EOF
        /usr/bin/install -m 0644 "$restore_tmp" "\(restorePath)"
        /bin/rm -f "$restore_tmp"
        \(backupCommand)
        /usr/bin/install -m 0644 "$tmp" "\(anchorPath)"
        /bin/rm -f "$tmp"
        /sbin/pfctl -a "\(anchorName)" -f "\(anchorPath)"
        /sbin/pfctl -e >/dev/null 2>&1 || true
        /sbin/pfctl -F states >/dev/null 2>&1 || true
        """
        if let revertAfter {
            let delay = Int((revertAfter + LockdownPolicy.watchdogGraceSeconds).rounded(.up))
            script += "\n" + """
            /usr/bin/nohup /bin/sh -c 'sleep \(delay); if /usr/bin/grep -q "token=\(token)" "\(anchorPath)"; then /usr/bin/install -m 0644 "\(restorePath)" "\(anchorPath)" && /sbin/pfctl -a "\(anchorName)" -f "\(anchorPath)"; fi' >/dev/null 2>&1 &
            """
        }
        return script
    }

    /// Shell script (run as root) that replaces the lockdown anchor with the normal rules.
    public static func liftScript(rules: String, settings: FirewallSettings) -> String {
        """
        set -e
        tmp="$(/usr/bin/mktemp)"
        /bin/cat > "$tmp" <<'GLOSSWIRE_RULES_EOF'
        \(rules)
        GLOSSWIRE_RULES_EOF
        /usr/bin/install -m 0644 "$tmp" "\(settings.anchorPath)"
        /bin/rm -f "$tmp" "\(LockdownPolicy.restorePath(for: settings.anchorPath))"
        /sbin/pfctl -a "\(settings.anchorName)" -f "\(settings.anchorPath)"
        /sbin/pfctl -e >/dev/null 2>&1 || true
        """
    }
}
