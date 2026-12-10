import Foundation

extension FirewallDashboardViewModel {
    /// Wires detector output into event logging and optional auto-blocking. Called from init.
    func configureAttackDetection() {
        attackDetection.onDetections = { [weak self] detections in
            self?.handleAttackDetections(detections)
        }
    }

    func handleAttackDetections(_ detections: [AttackDetection]) {
        for detection in detections where loggedAttackDetectionIDs.insert(detection.id).inserted {
            try? database.insertEvent(
                type: "Attack detected",
                message: "\(detection.kind.rawValue) from \(detection.source == "*" ? "many sources" : detection.source)",
                detail: "\(detection.severity.label): \(detection.summary)",
                succeeded: true
            )
        }
        guard settings.autoBlockDetectedAttacks, !settings.isBlockingPaused else { return }
        let toBlock = detections.filter(shouldAutoBlock)
        guard !toBlock.isEmpty else { return }
        let added = addAttackBlocks(toBlock, notePrefix: "Auto-blocked by attack detection")
        guard added > 0 else { return }
        scheduleAutoBlockApply()
    }

    /// Whether a detection qualifies for automatic blocking under the current settings.
    func shouldAutoBlock(_ detection: AttackDetection) -> Bool {
        guard detection.canBlock,
              !detection.isAlreadyBlocked,
              detection.severity >= settings.autoBlockMinimumSeverity else { return false }
        if detection.isPrivateSource && !settings.autoBlockPrivateSources { return false }
        return !isAllowlisted(detection.source) && !isManuallyBlocked(detection.source)
    }

    func isAllowlisted(_ address: String) -> Bool {
        let evaluation = FirewallRuleEvaluator().evaluate(address: address, blockRules: [], allowlist: allowlist)
        return evaluation.decision == .allowed && evaluation.matchingRule != nil
    }

    func isManuallyBlocked(_ address: String) -> Bool {
        manualBlocks.contains { $0.isEnabled && $0.address == address }
    }

    /// One click: add the source(s) to Blocked IPs and apply rules (asks first if that setting is on).
    public func blockDetectedAttackers(_ detections: [AttackDetection]) async {
        let blockable = detections.filter { $0.canBlock && !isManuallyBlocked($0.source) }
        let refusedAllowlisted = blockable.filter { isAllowlisted($0.source) }
        if !refusedAllowlisted.isEmpty {
            errorMessage = "Not blocked because they are on the trusted allowlist: \(refusedAllowlisted.map(\.source).joined(separator: ", "))"
        }
        let added = addAttackBlocks(blockable.filter { !isAllowlisted($0.source) }, notePrefix: "Blocked from attack detection")
        if added > 0 {
            await applyRulesIfAllowed()
        }
    }

    @discardableResult
    private func addAttackBlocks(_ detections: [AttackDetection], notePrefix: String) -> Int {
        var added = 0
        var seen = Set<String>()
        for detection in detections where seen.insert(detection.source).inserted {
            let note = "\(notePrefix): \(detection.kind.rawValue), \(detection.summary)"
            let result = addManualBlocks(fromText: detection.source, note: note, direction: .both)
            added += result.accepted.count
            attackDetection.forget(source: detection.source)
        }
        return added
    }

    /// Auto-blocks are batched so a burst of detections causes one PF reload, not dozens.
    private func scheduleAutoBlockApply() {
        guard autoBlockApplyTask == nil else { return }
        autoBlockApplyTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard let self else { return }
            self.autoBlockApplyTask = nil
            await self.applyRules()
        }
    }

    public func setAttackLoggingEnabled(_ enabled: Bool) {
        settings.attackLoggingEnabled = enabled
        saveSettings()
    }

    public func setAttackRateLimitEnabled(_ enabled: Bool) {
        settings.attackRateLimitEnabled = enabled
        saveSettings()
    }

    public func setAttackRateLimit(connections: Int, seconds: Int) {
        settings.attackRateLimitConnections = min(10_000, max(1, connections))
        settings.attackRateLimitSeconds = min(3_600, max(1, seconds))
        saveSettings()
    }

    public func setAutoBlockDetectedAttacks(_ enabled: Bool) {
        settings.autoBlockDetectedAttacks = enabled
        saveSettings()
    }

    public func setAutoBlockMinimumSeverity(_ severity: AttackSeverity) {
        settings.autoBlockMinimumSeverity = severity
        saveSettings()
    }

    public func setAutoBlockPrivateSources(_ enabled: Bool) {
        settings.autoBlockPrivateSources = enabled
        saveSettings()
    }

    /// Whether the rules PF has loaded include the logging rules. Approximated from the last
    /// successful reload versus the last settings change, so the UI can nudge "Apply Rules".
    public var attackLoggingRulesInPreview: Bool {
        rulePreview.contains("pass in log on ! lo0")
    }

    /// Lists addresses PF's rate limiter has put in the overload table (administrator prompt).
    public func showRateLimitedSources() async {
        await runAttackerTableCommand("show")
    }

    /// Empties PF's rate-limit overload table (administrator prompt).
    public func flushRateLimitedSources() async {
        await runAttackerTableCommand("flush")
    }

    private func runAttackerTableCommand(_ command: String) async {
        let script = "/sbin/pfctl -a \(PFLogMonitorService.shellQuote(settings.anchorName)) -t \(FirewallRuleGenerator.attackerTable) -T \(command) 2>&1"
        do {
            let output = try await CommandRunner().runAppleScriptWithAdministratorPrivileges(shellScript: script)
            let addresses = output.split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { PFLogParser.canonicalAddress($0) != nil }
            rateLimitedSources = addresses
            rateLimitTableMessage = command == "flush"
                ? "Rate-limit table cleared. \(output)"
                : (addresses.isEmpty ? "No sources are rate-limited right now." : "\(addresses.count) source(s) rate-limited.")
        } catch {
            rateLimitTableMessage = error.localizedDescription
        }
    }
}
