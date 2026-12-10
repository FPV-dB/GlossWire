import SwiftUI

/// Red banner shown at the top of the dashboard while lockdown is active.
struct LockdownStatusBanner: View {
    @ObservedObject var viewModel: FirewallDashboardViewModel

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: "lock.shield.fill")
                .font(.system(size: 30, weight: .semibold))
                .foregroundStyle(.white)
            VStack(alignment: .leading, spacing: 4) {
                Text("LOCKDOWN ACTIVE")
                    .font(.caption.weight(.bold))
                    .tracking(1.3)
                    .foregroundStyle(.white.opacity(0.85))
                Text("All network traffic is blocked")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.white)
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(Self.detail(settings: viewModel.settings, now: context.date))
                        .font(.callout)
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.9))
                }
            }
            Spacer()
            Button {
                Task { await viewModel.liftLockdown() }
            } label: {
                Label("Lift Lockdown", systemImage: "lock.open.fill")
            }
            .buttonStyle(.borderedProminent)
            .tint(.white)
            .foregroundStyle(.red)
            .controlSize(.large)
            .disabled(viewModel.isChangingEmergencyBlockingState)
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.red.gradient))
        .accessibilityElement(children: .combine)
    }

    static func detail(settings: FirewallSettings, now: Date) -> String {
        var parts: [String] = []
        if let expiresAt = settings.lockdownExpiresAt {
            let remaining = max(0, Int(expiresAt.timeIntervalSince(now)))
            parts.append(remaining > 0
                ? "Lifts automatically in \(String(format: "%d:%02d:%02d", remaining / 3600, remaining / 60 % 60, remaining % 60))"
                : "Lifting now…")
        } else {
            parts.append("Stays on until you lift it")
        }
        if !settings.lockdownReason.isEmpty {
            parts.append(settings.lockdownReason)
        }
        return parts.joined(separator: " · ")
    }

    static func confirmationMessage(settings: FirewallSettings, allowlistCount: Int) -> String {
        var exceptions = ["loopback"]
        if settings.lockdownAllowDNS { exceptions.append("DNS") }
        if settings.lockdownAllowDHCP { exceptions.append("DHCP") }
        if allowlistCount > 0 { exceptions.append("\(allowlistCount) Trusted Allowlist \(allowlistCount == 1 ? "entry" : "entries")") }
        let timing = settings.lockdownDuration.seconds == nil
            ? "It stays on until you lift it."
            : "It lifts automatically after \(settings.lockdownDuration.label), even if GlossWire quits."
        return "GlossWire will drop all inbound and outbound traffic, including your LAN, and cut open connections. Still allowed: \(exceptions.joined(separator: ", ")). \(timing) Administrator approval is required."
    }
}
