import Foundation
import Testing
@testable import FwdCore

@Suite struct DiagnosticsTests {
    let now = ISO8601DateFormatter().date(from: "2026-10-15T12:00:00-04:00")!

    func card(_ name: String, _ state: HostState, error: String? = nil, off: Bool = false) -> HostCard {
        HostCard(name: name, state: state, statusLine: "", pills: [], configPills: [], lastError: error, inConfig: true, off: off)
    }

    func text(_ cards: [HostCard], log: String = "") -> String {
        Diagnostics.text(cards: cards, version: "0.6.1", macOS: "26.6", log: log, home: "/Users/pat", user: "pat", now: now)
    }

    @Test func listsHostsThatMatterAndHidesNames() {
        let t = text([card("devbox", .connected), card("quietbox", .idle), card("old", .off, off: true),
                      card("lab", .needsAttention("sign in"), error: "pat@lab.example.com: Permission denied (10.1.2.3)")])
        #expect(t.contains("Hosts: 3 shown, 1 hidden, 1 connected"))
        #expect(t.contains("host1: connected, 0 of 0 ports on"))
        #expect(t.contains("NEEDS YOU (sign in)"))
        #expect(t.contains("Permission denied ([ip])"))
        for secret in ["devbox", "quietbox", "lab", "example.com", "pat@"] { #expect(!t.contains(secret), "\(secret)") }
    }

    @Test func addsOnlyTheLastFifteenMinutesOfLog() {
        let t = text([], log: """
            2026-10-15T11:30:00.000-04:00 too old
            2026-10-15T11:55:00.000-04:00 event: networkUp
            2026-10-15T11:56:00.000-04:00 event: networkUp
            """)
        #expect(!t.contains("too old"))
        #expect(t.contains("event: networkUp  [×2, last 11:56:00]"))
        #expect(!text([]).contains("Log, last"))
    }
}
