import AppKit
import FwdCore
import SwiftUI

/// Draws at 2x on any screen, so snapshots taken on a 1x display stay sharp.
final class RetinaWindow: NSWindow {
    override var backingScaleFactor: CGFloat { 2 }
}

/// For the README: the panel hanging from fwd's icon in a menu bar, drawn
/// by `--snapshot-hero`. The bar's other items are stand-ins; the icon and
/// the panel are the app's own.
struct HeroSnapshot<Panel: View>: View {
    let panel: Panel

    private let width: CGFloat = 640
    private let barHeight: CGFloat = 26
    /// Where fwd's icon sits in the bar, and the panel's left edge under it.
    private let iconX: CGFloat = 150
    private let panelX: CGFloat = 112

    var body: some View {
        ZStack(alignment: .topLeading) {
            LinearGradient(colors: [Color(red: 0.36, green: 0.55, blue: 0.85), Color(red: 0.55, green: 0.42, blue: 0.78)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)

            menuBar

            panel
                .frame(width: 440)
                .background(.windowBackground)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.3), radius: 18, y: 8)
                .padding(.top, barHeight + 6)
                .padding(.leading, panelX)
                .padding(.bottom, 28)
        }
        .frame(width: width)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var menuBar: some View {
        ZStack(alignment: .leading) {
            Rectangle().fill(.bar).frame(height: barHeight)
            Image(nsImage: FwdMark.menuBarImage(.forwarding))
                .padding(.horizontal, 6).padding(.vertical, 2)
                // How the bar marks the item whose menu is open.
                .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.14)))
                .offset(x: iconX - 6)
            HStack(spacing: 16) {
                Image(systemName: "wifi")
                Image(systemName: "battery.75percent")
                Image(systemName: "magnifyingglass")
                Text(verbatim: "Thu 9:41")
            }
            .font(.system(size: 13, weight: .medium))
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.trailing, 14)
        }
        .frame(width: width, height: barHeight)
    }
}

/// `--snapshot-herdr`: the VS Code button's menu in each state, side by side:
/// this Mac's own herdr, and a list too long to fit, which scrolls. For
/// checking the layout.
struct HerdrSnapshot: View {
    @State private var live: Herdr.Listing?

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            menu(nil)
            menu(live)
            menu(.notInstalled)
            menu(.notRunning)
            menu(.found(Self.long))
        }
        .padding(16)
        .task {
            let result = await Shell.run("/bin/sh", ["-c", Herdr.command(script: (try? Herdr.loadScript()) ?? "")])
            live = Herdr.parse(result.stdout)
        }
    }

    /// More agents and folders than fit on a screen.
    private static let long = Herdr.Found(
        agents: (1...30).map {
            Herdr.Agent(id: "\($0)", title: "agent \($0)", path: "/home/me/repo-\($0)",
                        display: "~/repo-\($0)", status: $0 % 7 == 0 ? .blocked : .agent)
        },
        folders: (1...30).map { Herdr.Directory(path: "/home/me/repo-\($0)", display: "~/repo-\($0)") })

    private func menu(_ listing: Herdr.Listing?) -> some View {
        HerdrMenu(host: "devbox", editor: "VS Code", listing: listing, open: { _ in })
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.3)))
            .fixedSize()
    }
}

/// `--snapshot-guard`: a host card while something else keeps starting ssh
/// to it, before the guard is on and after (#36).
struct GuardSnapshot: View {
    let model: AppModel
    let app: AppDelegate

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            card(guarded: false)
            card(guarded: true)
        }
        .padding(12)
        .frame(width: 440)
    }

    private func card(guarded: Bool) -> some View {
        HostCardView(card: HostCard(
            name: "devbox", state: .needsAttention(ConnectionError.signInNeeded),
            statusLine: ConnectionError.signInNeeded, pills: [], configPills: [], lastError: nil, inConfig: true,
            outsideTries: OutsideTries(count: 14, startedBy: "herdr-core ← launchd"),
            guarded: guarded, guardKept: guarded ? 14 : 0), model: model, app: app, report: { _ in })
    }
}
