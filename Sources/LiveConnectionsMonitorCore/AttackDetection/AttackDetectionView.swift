import SwiftUI

public struct AttackDetectionView: View {
    @ObservedObject var viewModel: FirewallDashboardViewModel
    @ObservedObject var detection: AttackDetectionViewModel
    @State private var rateConnections = 40
    @State private var rateSeconds = 5

    public init(viewModel: FirewallDashboardViewModel) {
        self.viewModel = viewModel
        self.detection = viewModel.attackDetection
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                statusPanel
                setupPanel
                detectionsPanel
                defencePanel
                recentAttemptsPanel
            }
            .padding(14)
        }
        .onAppear {
            rateConnections = viewModel.settings.attackRateLimitConnections
            rateSeconds = viewModel.settings.attackRateLimitSeconds
        }
    }

    // MARK: Status

    private var statusPanel: some View {
        GroupBox {
            HStack(alignment: .center, spacing: 18) {
                Image(systemName: detection.isRunning ? "bolt.shield.fill" : "bolt.shield")
                    .font(.system(size: 30))
                    .foregroundStyle(detection.isRunning ? Color.green : Color.secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text(detection.isRunning ? "Watching inbound attempts" : "Attack detection is off").font(.headline)
                    Text(detection.statusMessage).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                metric("New attempts / min", "\(detection.attemptsLastMinute)")
                metric("Seen this session", "\(detection.totalAttempts)")
                metric("Open local ports", detection.listeningPortCount.map(String.init) ?? "–")
                metric("Active detections", "\(detection.detections.count)")
                if detection.isRunning {
                    Button("Stop") { Task { await detection.stop() } }
                } else {
                    Button(detection.isStarting ? "Starting…" : "Start") { Task { await detection.start() } }
                        .buttonStyle(.borderedProminent)
                        .disabled(detection.isStarting)
                }
            }
            if let error = detection.errorMessage {
                Text(error)
                    .font(.caption.monospaced())
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func metric(_ title: String, _ value: String) -> some View {
        VStack(alignment: .trailing, spacing: 2) {
            Text(value).font(.title3.monospacedDigit().weight(.semibold))
            Text(title).font(.caption2).foregroundStyle(.secondary)
        }
    }

    // MARK: Setup

    private var setupPanel: some View {
        GroupBox("How it works") {
            VStack(alignment: .leading, spacing: 8) {
                Text("GlossWire asks PF to log each new inbound connection attempt (TCP SYN, new UDP flows, pings) and reads that log live. Established-connection polling cannot see scans, because scanned ports never become connections.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Toggle("1. Log new inbound attempts in PF", isOn: Binding(
                    get: { viewModel.settings.attackLoggingEnabled },
                    set: { viewModel.setAttackLoggingEnabled($0) }
                ))
                HStack {
                    Text("2. Load the logging rules into PF")
                    Spacer()
                    Button("Apply Rules") { Task { await viewModel.applyRulesIfAllowed() } }
                        .disabled(!viewModel.settings.attackLoggingEnabled)
                }
                HStack {
                    Text("3. Start the live reader (asks for your administrator password once)")
                    Spacer()
                    Button(detection.isRunning ? "Running" : "Start Reader") { Task { await detection.start() } }
                        .disabled(detection.isRunning || detection.isStarting || !viewModel.settings.attackLoggingEnabled)
                }
                Text("The logging rules only record attempts. They do not open or close anything. Inbound blocks also get logged, so you can see blocked sources that keep knocking.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Detections

    private var detectionsPanel: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("Detections", systemImage: "exclamationmark.shield").font(.headline)
                    Spacer()
                    let blockable = detection.detections.filter { $0.canBlock && !$0.isAlreadyBlocked }
                    Button("Block All (\(blockable.count))") {
                        Task { await viewModel.blockDetectedAttackers(blockable) }
                    }
                    .disabled(blockable.isEmpty)
                    Button("Clear") { detection.clearAll() }
                        .disabled(detection.detections.isEmpty)
                }
                if detection.detections.isEmpty {
                    Text(detection.isRunning ? "Nothing suspicious so far." : "Start the reader to see port scans, floods and probes here.")
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 6)
                } else {
                    ForEach(detection.detections) { item in
                        detectionRow(item)
                        Divider()
                    }
                }
                autoBlockControls
            }
        }
    }

    private func detectionRow(_ item: AttackDetection) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(item.severity.label)
                .font(.caption.weight(.bold))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(severityColor(item.severity).opacity(0.22), in: Capsule())
                .foregroundStyle(severityColor(item.severity))
                .frame(width: 70, alignment: .leading)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.kind.rawValue).font(.headline)
                    Text(item.source == "*" ? "many sources" : item.source)
                        .font(.body.monospaced())
                        .textSelection(.enabled)
                    if item.isPrivateSource {
                        Text("LAN").font(.caption2.weight(.bold)).foregroundStyle(.blue)
                    }
                    if item.isAlreadyBlocked {
                        Text("Already dropped by PF").font(.caption2.weight(.bold)).foregroundStyle(.green)
                    }
                }
                Text(item.summary).font(.callout)
                Text(item.kind.explanation).font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    if !item.samplePorts.isEmpty {
                        Text("Ports: " + item.samplePorts.map(String.init).joined(separator: ", ") + (item.distinctPorts > item.samplePorts.count ? " …" : ""))
                    }
                    Text("\(item.attemptCount) attempts")
                    Text("Last seen \(item.lastSeen.formatted(date: .omitted, time: .standard))")
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }
            Spacer()
            if item.canBlock && !item.isAlreadyBlocked {
                Button("Block") { Task { await viewModel.blockDetectedAttackers([item]) } }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
            }
            Button("Dismiss") { detection.dismiss(item) }
        }
        .padding(.vertical, 2)
    }

    private func severityColor(_ severity: AttackSeverity) -> Color {
        switch severity {
        case .low: .gray
        case .medium: .yellow
        case .high: .orange
        case .critical: .red
        }
    }

    private var autoBlockControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
            Toggle("Automatically block detected attackers", isOn: Binding(
                get: { viewModel.settings.autoBlockDetectedAttacks },
                set: { viewModel.setAutoBlockDetectedAttacks($0) }
            ))
            HStack {
                Picker("Minimum severity", selection: Binding(
                    get: { viewModel.settings.autoBlockMinimumSeverity },
                    set: { viewModel.setAutoBlockMinimumSeverity($0) }
                )) {
                    ForEach(AttackSeverity.allCases) { Text($0.label).tag($0) }
                }
                .frame(maxWidth: 260)
                Toggle("Also auto-block LAN devices", isOn: Binding(
                    get: { viewModel.settings.autoBlockPrivateSources },
                    set: { viewModel.setAutoBlockPrivateSources($0) }
                ))
            }
            .disabled(!viewModel.settings.autoBlockDetectedAttacks)
            Text("Auto-blocked addresses go into Blocked IPs with a note, and rules are reloaded a few seconds later (macOS asks for your administrator password each time). Allowlisted addresses are never auto-blocked. For instant blocking without a password prompt, use the rate limiter below.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Defence

    private var defencePanel: some View {
        GroupBox("First line of defence: PF rate limiter") {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Drop sources that open TCP connections too fast", isOn: Binding(
                    get: { viewModel.settings.attackRateLimitEnabled },
                    set: { viewModel.setAttackRateLimitEnabled($0) }
                ))
                HStack {
                    Stepper("More than \(rateConnections) connections", value: $rateConnections, in: 5...1000, step: 5)
                    Stepper("in \(rateSeconds) s", value: $rateSeconds, in: 1...60)
                    Button("Save") { viewModel.setAttackRateLimit(connections: rateConnections, seconds: rateSeconds) }
                        .disabled(rateConnections == viewModel.settings.attackRateLimitConnections && rateSeconds == viewModel.settings.attackRateLimitSeconds)
                }
                .disabled(!viewModel.settings.attackRateLimitEnabled)
                Text("PF itself puts an offending source into the \(FirewallRuleGenerator.attackerTable) table and drops all its traffic, with no password prompt and no delay. It counts completed TCP connections, so it stops connection floods and brute-force bursts; half-open SYN scans are caught by detection instead. The table is emptied whenever rules are reloaded. Changes take effect after Apply Rules.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    Button("Show Rate-Limited Sources") { Task { await viewModel.showRateLimitedSources() } }
                    Button("Clear Table") { Task { await viewModel.flushRateLimitedSources() } }
                    if !viewModel.rateLimitedSources.isEmpty {
                        Button("Move \(viewModel.rateLimitedSources.count) to Blocked IPs") {
                            viewModel.addManualBlocks(fromText: viewModel.rateLimitedSources.joined(separator: "\n"), note: "From PF rate limiter")
                        }
                    }
                }
                .disabled(!viewModel.settings.attackRateLimitEnabled)
                if let message = viewModel.rateLimitTableMessage {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                }
                if !viewModel.rateLimitedSources.isEmpty {
                    Text(viewModel.rateLimitedSources.joined(separator: "\n"))
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Recent attempts

    private var recentAttemptsPanel: some View {
        GroupBox("Latest inbound attempts") {
            if detection.recentAttempts.isEmpty {
                Text("None yet.").foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(detection.recentAttempts.prefix(60).enumerated()), id: \.offset) { _, attempt in
                        HStack(spacing: 10) {
                            Text(attempt.timestamp.formatted(date: .omitted, time: .standard)).frame(width: 90, alignment: .leading)
                            Text(attempt.action == .block ? "dropped" : "seen")
                                .foregroundStyle(attempt.action == .block ? Color.green : Color.secondary)
                                .frame(width: 60, alignment: .leading)
                            Text(attempt.proto.rawValue).frame(width: 44, alignment: .leading)
                            Text(attempt.source).frame(minWidth: 180, alignment: .leading)
                            Text("→ " + (attempt.destinationPort.map { "port \($0)" } ?? attempt.destination))
                            Text(attempt.interface).foregroundStyle(.secondary)
                        }
                        .font(.caption.monospaced())
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            }
        }
    }
}
