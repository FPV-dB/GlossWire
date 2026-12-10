import Foundation
import Testing
@testable import LiveConnectionsMonitorCore

private let googleRules = [
    BlockRule(group: .importedBlocklists, value: "192.178.0.0/15", direction: .both, source: .imported, note: "goog.json", isEnabled: true),
    BlockRule(group: .importedBlocklists, value: "142.250.0.0/15", direction: .both, source: .imported, note: "goog.json", isEnabled: true),
    BlockRule(group: .importedBlocklists, value: "74.125.0.0/16", direction: .both, source: .imported, note: "goog.json", isEnabled: true)
]

@Test(arguments: [
    ("mail.google.com", "192.178.188.18", "192.178.0.0/15"),
    ("maps.google.com", "192.178.187.100", "192.178.0.0/15"),
    ("fonts.googleapis.com", "192.178.188.95", "192.178.0.0/15"),
    ("youtube.com", "192.178.187.136", "192.178.0.0/15"),
    ("i.ytimg.com", "142.250.124.119", "142.250.0.0/15"),
    ("accounts.google.com", "74.125.68.84", "74.125.0.0/16")
])
func capturedGoogleResolutionIsBlocked(hostname: String, address: String, expectedRule: String) {
    let result = FirewallRuleEvaluator().evaluate(address: address, blockRules: googleRules, allowlist: [])
    #expect(result.decision == .blocked, "\(hostname) should be blocked")
    #expect(result.matchingRule == expectedRule)
    #expect(result.evaluations.last?.matched == true)
    #expect(result.evaluations.last?.reason == "Address is inside CIDR \(expectedRule).")
}

@Test func allowlistCIDRTakesPrecedenceOverBroaderBlockCIDR() {
    let allowlist = [AllowlistEntry(id: 1, value: "192.178.188.0/24", note: "trusted", dateAdded: Date(), isEnabled: true)]
    let result = FirewallRuleEvaluator().evaluate(address: "192.178.188.18", blockRules: googleRules, allowlist: allowlist)
    #expect(result.decision == .allowed)
    #expect(result.matchingRule == "192.178.188.0/24")
    #expect(result.evaluations.count == 1)
}

@Test func generatedAllowlistPassesBeforeBroaderBlockCIDR() {
    let allowlist = [AllowlistEntry(id: 1, value: "192.178.188.18", note: "trusted", dateAdded: Date(), isEnabled: true)]
    let rules = FirewallRuleGenerator().rules(for: googleRules, allowlist: allowlist, settings: FirewallSettings())
    let passRange = try! #require(rules.range(of: "pass out quick to 192.178.188.18"))
    let blockRange = try! #require(rules.range(of: "block drop out quick to 192.178.0.0/15"))
    #expect(passRange.lowerBound < blockRange.lowerBound)
}

@Test func serviceBlockingGeneratesBidirectionalRulesBeforeAllowlistExceptions() {
    var settings = FirewallSettings()
    settings.blockedServiceIDs = [
        NetworkServiceBlockPreset.vnc.id,
        NetworkServiceBlockPreset.remoteDesktop.id,
        NetworkServiceBlockPreset.ssh.id
    ]
    let allowlist = [AllowlistEntry(id: 1, value: "192.0.2.10", note: "trusted", dateAdded: Date(), isEnabled: true)]
    let rules = FirewallRuleGenerator().rules(for: [], allowlist: allowlist, settings: settings)

    #expect(rules.contains("block drop in quick proto tcp from any to any port 5900:5999"))
    #expect(rules.contains("block drop out quick proto udp from any to any port 5900:5999"))
    #expect(rules.contains("block drop in quick proto tcp from any to any port 3389"))
    #expect(rules.contains("block drop out quick proto tcp from any to any port 22"))
    let serviceRule = try! #require(rules.range(of: "block drop in quick proto tcp from any to any port 5900:5999"))
    let allowRule = try! #require(rules.range(of: "pass in quick from 192.0.2.10"))
    #expect(serviceRule.lowerBound < allowRule.lowerBound)
}

@Test func emergencyPauseGeneratesAnEmptyGlossWireAnchorWithoutDeletingSettings() {
    var settings = FirewallSettings()
    settings.isBlockingPaused = true
    settings.blockedServiceIDs = [NetworkServiceBlockPreset.vnc.id]
    let rules = FirewallRuleGenerator().rules(for: googleRules, allowlist: [], settings: settings)

    #expect(rules.contains("EMERGENCY PAUSE"))
    #expect(!rules.contains("block drop"))
    #expect(settings.blockedServiceIDs.contains(NetworkServiceBlockPreset.vnc.id))
}

@Test func internetKillSwitchAllowsLANBeforeBlockingPublicTraffic() {
    var settings = FirewallSettings()
    settings.internetKillSwitchEnabled = true
    let rules = FirewallRuleGenerator().rules(for: [], allowlist: [], settings: settings)
    let lan = try! #require(rules.range(of: "pass out quick inet to 192.168.0.0/16"))
    let publicBlock = try! #require(rules.range(of: "block drop out quick all"))
    #expect(lan.lowerBound < publicBlock.lowerBound)
    #expect(rules.contains("pass quick on lo0 all"))
    #expect(rules.contains("pass out quick inet6 to fc00::/7"))
    #expect(rules.contains("pass out quick inet6 to ff00::/8"))
    #expect(rules.contains("block drop in quick inet6 from any"))
}

@Test func emergencyPauseOverridesInternetKillSwitch() {
    var settings = FirewallSettings()
    settings.internetKillSwitchEnabled = true
    settings.isBlockingPaused = true
    let rules = FirewallRuleGenerator().rules(for: [], allowlist: [], settings: settings)
    #expect(rules.contains("EMERGENCY PAUSE"))
    #expect(!rules.contains("block drop out quick all"))
}

@Test func firewallSettingsPersistInternetKillSwitch() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("sqlite")
    defer { try? FileManager.default.removeItem(at: url) }
    let database = try FirewallDatabase(url: url)
    var settings = FirewallSettings(); settings.internetKillSwitchEnabled = true
    try database.save(settings: settings)
    #expect(try database.settings().internetKillSwitchEnabled)
}

@Test func evaluatorLogsFailedAndSuccessfulRuleReasons() {
    let result = FirewallRuleEvaluator().evaluate(address: "142.250.124.119", blockRules: googleRules, allowlist: [])
    #expect(result.evaluations[0].matched == false)
    #expect(result.evaluations[0].reason == "Address is outside CIDR 192.178.0.0/15.")
    #expect(result.evaluations[1].matched == true)
    #expect(result.evaluations[1].reason == "Address is inside CIDR 142.250.0.0/15.")
}

@Test func defaultAnchorIsReachableFromMacOSPFConfiguration() {
    #expect(FirewallBlockService.anchorName.hasPrefix("com.apple/"))
    #expect(FirewallSettings().anchorName == FirewallBlockService.anchorName)
    #expect(StartupProtectionService.startupAnchor.hasPrefix("com.apple/"))
    #expect(StartupProtectionService.rulesAnchor.hasPrefix("com.apple/"))
    #expect(StartupProtectionService.blocklistsAnchor.hasPrefix("com.apple/"))
}

@Test func strictStartupLockBlocksNetworkUntilRuntimeSynchronization() {
    let rules = StartupProtectionService.startupRules(mode: .strictStartupLock, rulePreview: "")
    #expect(rules.contains("pass quick on lo0 all"))
    #expect(rules.contains("block drop quick all"))
    #expect(!rules.contains("to port { 53 67 68 123 }"))
    #expect(!rules.contains("from port { 53 67 68 123 }"))
    #expect(StartupProtectionService.startupLaunchDaemonPath == "/Library/LaunchDaemons/com.connectionmanager.startup.plist")
}

@Test func legacySavedAnchorSettingsMigrateToConnectionManagerAnchor() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("sqlite")
    defer { try? FileManager.default.removeItem(at: url) }
    let database = try FirewallDatabase(url: url)
    var settings = FirewallSettings()
    settings.anchorName = FirewallBlockService.legacyAnchorName
    settings.anchorPath = FirewallBlockService.legacyAnchorPath
    try database.save(settings: settings)
    #expect(try database.settings().anchorName == FirewallBlockService.anchorName)
    #expect(try database.settings().anchorPath == FirewallBlockService.anchorPath)
}

@Test func lockdownBlocksEverythingAfterLoopbackDNSDHCPAndAllowlist() {
    var settings = FirewallSettings()
    settings.lockdownEnabled = true
    settings.lockdownToken = "abc123"
    let allowlist = [
        AllowlistEntry(id: 1, value: "192.0.2.10", note: "trusted", dateAdded: Date(), isEnabled: true),
        AllowlistEntry(id: 2, value: "198.51.100.7", note: "disabled", dateAdded: Date(), isEnabled: false)
    ]
    let rules = FirewallRuleGenerator().rules(for: googleRules, allowlist: allowlist, settings: settings)

    #expect(rules.hasPrefix("# GLOSSWIRE LOCKDOWN token=abc123"))
    let loopback = try! #require(rules.range(of: "pass quick on lo0 all"))
    let dns = try! #require(rules.range(of: "pass out quick proto { udp, tcp } from any to any port 53"))
    let dhcp = try! #require(rules.range(of: "pass out quick inet proto udp from any port 68 to any port 67"))
    let allow = try! #require(rules.range(of: "pass out quick to 192.0.2.10"))
    let blockOut = try! #require(rules.range(of: "block drop out quick all"))
    let blockIn = try! #require(rules.range(of: "block drop in quick all"))
    for pass in [loopback, dns, dhcp, allow] {
        #expect(pass.lowerBound < blockOut.lowerBound)
        #expect(pass.lowerBound < blockIn.lowerBound)
    }
    #expect(!rules.contains("198.51.100.7"))
    // LAN is not exempt, unlike the internet kill switch.
    #expect(!rules.contains("192.168.0.0/16"))
    // Individual block rules are redundant during lockdown and left out.
    #expect(!rules.contains("192.178.0.0/15"))
}

@Test func lockdownCanDropDNSAndDHCPExceptions() {
    var settings = FirewallSettings()
    settings.lockdownEnabled = true
    settings.lockdownAllowDNS = false
    settings.lockdownAllowDHCP = false
    let rules = FirewallRuleGenerator().rules(for: [], allowlist: [], settings: settings)
    #expect(!rules.contains("port 53"))
    #expect(!rules.contains("port 67"))
    #expect(!rules.contains("icmp6"))
    #expect(rules.contains("pass quick on lo0 all"))
    #expect(rules.contains("block drop in quick all"))
}

@Test func lockdownOverridesEmergencyPauseAndKillSwitch() {
    var settings = FirewallSettings()
    settings.isBlockingPaused = true
    settings.internetKillSwitchEnabled = true
    settings.lockdownEnabled = true
    let rules = FirewallRuleGenerator().rules(for: [], allowlist: [], settings: settings)
    #expect(rules.contains("LOCKDOWN"))
    #expect(!rules.contains("EMERGENCY PAUSE"))
    #expect(!rules.contains("pass in quick inet from 10.0.0.0/8"))
}

@Test func lockdownSettingsPersist() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("sqlite")
    defer { try? FileManager.default.removeItem(at: url) }
    let database = try FirewallDatabase(url: url)
    let expires = Date(timeIntervalSince1970: 1_800_000_000)
    var settings = FirewallSettings()
    settings.lockdownEnabled = true
    settings.lockdownToken = "tok"
    settings.lockdownExpiresAt = expires
    settings.lockdownReason = "Port scan detected"
    settings.lockdownAllowDNS = false
    settings.lockdownDuration = .oneHour
    try database.save(settings: settings)
    let reloaded = try database.settings()
    #expect(reloaded.lockdownEnabled)
    #expect(reloaded.lockdownToken == "tok")
    #expect(reloaded.lockdownExpiresAt == expires)
    #expect(reloaded.lockdownReason == "Port scan detected")
    #expect(!reloaded.lockdownAllowDNS)
    #expect(reloaded.lockdownAllowDHCP)
    #expect(reloaded.lockdownDuration == .oneHour)
}

@Test func lockdownExpiryOnlyAppliesToTimedActiveLockdowns() {
    let now = Date()
    var settings = FirewallSettings()
    settings.lockdownEnabled = true
    settings.lockdownExpiresAt = now.addingTimeInterval(-1)
    #expect(LockdownPolicy.isExpired(settings, now: now))
    settings.lockdownExpiresAt = now.addingTimeInterval(60)
    #expect(!LockdownPolicy.isExpired(settings, now: now))
    settings.lockdownExpiresAt = nil
    #expect(!LockdownPolicy.isExpired(settings, now: now))
    settings.lockdownEnabled = false
    settings.lockdownExpiresAt = now.addingTimeInterval(-1)
    #expect(!LockdownPolicy.isExpired(settings, now: now))
}

@Test func timedLockdownScriptFlushesStatesAndStartsTokenCheckedWatchdog() {
    let script = LockdownScriptBuilder.engageScript(
        lockdownRules: "# GLOSSWIRE LOCKDOWN token=deadbeef\nblock drop in quick all\n",
        restoreRules: "# normal\n",
        settings: FirewallSettings(),
        token: "deadbeef",
        revertAfter: 900
    )
    #expect(script.contains("/sbin/pfctl -F states"))
    #expect(script.contains("sleep 930;"))
    #expect(script.contains("grep -q \"token=deadbeef\""))
    #expect(script.contains(LockdownPolicy.restorePath(for: FirewallBlockService.anchorPath)))
    #expect(script.contains(">/dev/null 2>&1 &"))
}

@Test func indefiniteLockdownScriptHasNoWatchdog() {
    let script = LockdownScriptBuilder.engageScript(
        lockdownRules: "block drop in quick all\n",
        restoreRules: "# normal\n",
        settings: FirewallSettings(),
        token: "deadbeef",
        revertAfter: nil
    )
    #expect(!script.contains("nohup"))
    #expect(!script.contains("sleep"))
}
