import Foundation
import Testing
@testable import LiveConnectionsMonitorCore

@Test func bulkParserAcceptsPastedIPv4AndIPv6List() {
    let pasted = """
    2a0f:85c1:b73:2a5::a
    23.95.244.137
    206.206.124.94
    166.0.39.204
    204.217.160.43
    """
    let result = BulkIPEntryParser().parse(pasted)
    #expect(result.accepted == [
        "2a0f:85c1:b73:2a5::a",
        "23.95.244.137",
        "206.206.124.94",
        "166.0.39.204",
        "204.217.160.43"
    ])
    #expect(result.rejected.isEmpty)
    #expect(result.duplicateCount == 0)
}

@Test func bulkParserHandlesMixedSeparatorsCommentsAndCIDRs() {
    let pasted = "23.95.244.137, 206.206.124.94;166.0.39.204 | 204.217.160.0/24\t[2001:db8::1]  # trailing comment\n# full comment line\n"
    let result = BulkIPEntryParser().parse(pasted)
    #expect(result.accepted == ["23.95.244.137", "206.206.124.94", "166.0.39.204", "204.217.160.0/24", "2001:db8::1"])
}

@Test func bulkParserDeduplicatesEquivalentIPv6Forms() {
    let pasted = """
    2A0F:85C1:0B73:02A5:0000:0000:0000:000A
    2a0f:85c1:b73:2a5::a
    23.95.244.137
    23.95.244.137
    """
    let result = BulkIPEntryParser().parse(pasted)
    #expect(result.accepted == ["2a0f:85c1:b73:2a5::a", "23.95.244.137"])
    #expect(result.duplicateCount == 2)
}

@Test func bulkParserReportsInvalidAndUnsafeValues() {
    let pasted = """
    not-an-ip
    300.1.1.1
    1.2.3
    zz::zz
    10.0.0.0/33
    127.0.0.1
    ::1
    224.0.0.5
    93.184.216.34
    """
    let result = BulkIPEntryParser().parse(pasted)
    #expect(result.accepted == ["93.184.216.34"])
    #expect(result.rejected.map(\.value) == ["not-an-ip", "300.1.1.1", "1.2.3", "zz::zz", "10.0.0.0/33", "127.0.0.1", "::1", "224.0.0.5"])
}

@Test func bulkParserSkipsAlreadyBlockedAndKeepsPrivateWarnings() {
    let result = BulkIPEntryParser().parse(
        "23.95.244.137\n2A0F:85C1:B73:2A5::A\n192.168.1.10\n",
        existing: ["23.95.244.137", "2a0f:85c1:b73:2a5::a"]
    )
    #expect(result.alreadyBlocked == ["23.95.244.137", "2a0f:85c1:b73:2a5::a"])
    #expect(result.accepted == ["192.168.1.10"])
    #expect(result.warnings.count == 1)
    #expect(result.summary == "1 to add, 2 already blocked, 1 warning")
}
