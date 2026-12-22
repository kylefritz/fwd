import Foundation

/// What fwd is doing right now, as text to paste to someone (or something) helping with a problem.
/// The log says how it got here; this says where it is.
public enum Diagnostics {
    public static func text(
        cards: [HostCard], version: String, macOS: String, log: String, home: String, user: String, now: Date
    ) -> String {
        let shown = cards.filter { !$0.off }
        var out = [
            "fwd diagnostics, \(now.formatted(.iso8601))",
            "fwd \(version), macOS \(macOS)",
            "Hosts: \(shown.count) shown, \(cards.count - shown.count) hidden, \(shown.count { $0.state == .connected }) connected",
        ]
        // A host with nothing on and nothing wrong would only be noise.
        for card in shown where card.state != .idle || card.lastError != nil {
            let on = card.pills.filter(\.on)
            out.append("- \(card.name): \(state(card.state)), \(on.count) of \(card.pills.count) ports on"
                + (on.isEmpty ? "" : " (\(on.map(\.label).joined(separator: ", ")))")
                + (card.guarded ? ", sign-in guard on" : ""))
            if let error = card.lastError { out.append("  last error: \(error)") }
        }
        let recent = IssueReport.excerpt(log, since: now.addingTimeInterval(-900))
        if !recent.isEmpty {
            out += ["", "Log, last 15 minutes:"]
            out += IssueReport.collapse(recent).split(separator: "\n").suffix(40).map(String.init)
        }
        return IssueReport.redact(out.joined(separator: "\n"), hosts: cards.map(\.name), hideHosts: true, home: home, user: user)
    }

    private static func state(_ s: HostState) -> String {
        switch s {
        case .idle: "idle"
        case .standby: "standing by"
        case .connecting: "connecting"
        case .connected: "connected"
        case .retrying: "retrying"
        case let .paused(why): "paused (\(why))"
        case let .needsAttention(why): "NEEDS YOU (\(why))"
        case .off: "off"
        }
    }
}
