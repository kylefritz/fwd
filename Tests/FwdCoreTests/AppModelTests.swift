import Foundation
import Testing
@testable import FwdCore

@MainActor
@Suite struct AppModelTests {
    @MainActor final class Rig {
        let paths = tempPaths()
        let model: AppModel

        init(sshConfig: String = "Host devbox\nHost homelab\nHost staging\n", namesPort: Int = 0) throws {
            var paths = self.paths
            let config = paths.configDir.deletingLastPathComponent().appendingPathComponent("ssh_config")
            try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
            try sshConfig.write(to: config, atomically: true, encoding: .utf8)
            paths.sshConfigOverride = config
            let box = Box()
            model = AppModel(paths: paths, power: FakePower(),
                             timing: Timing(retrySchedule: [0.05], steadyRetry: 0.1, scanInterval: 0.05, settle: 0.01,
                                            screenSharingIdle: 0.3, screenSharingUnused: 0.6),
                             makeConnection: { host in
                                 let c = FakeConnection()
                                 c.listening = box.listening
                                 c.startError = box.startError
                                 box.made[host, default: []].append(c)
                                 return c
                             },
                             // These tests are about the model, not this machine's ports or ssh sessions.
                             isPortFree: { _ in true },
                             userSessions: {
                                 UserSessions.Found(sessions: box.sessions, settling: Set(box.newcomers.keys),
                                                    newcomers: box.newcomers)
                             },
                             busyPorts: { _ in box.busy },
                             namesPort: UInt16(namesPort))
            self.box = box
        }

        final class Box {
            var made: [String: [FakeConnection]] = [:]
            /// What new connections report from the remote scan.
            var listening = "#fwd:ss\n"
            /// What new connections fail with, if anything.
            var startError: ConnectionError?
            /// Hosts you have your own ssh session to.
            var sessions: Set<String> = []
            /// Proxied ssh sessions too new to count, by host.
            var newcomers: [String: UserSessions.Newcomer] = [:]
            /// Laptop ports with a connection open through them.
            var busy: Set<Int> = []
        }
        let box: Box

        func card(_ name: String) -> HostCard? { model.cards.first { $0.name == name } }
        func pill(_ host: String, _ text: String) -> Pill? { card(host)?.pills.first { $0.text == text } }
        var portsText: String { (try? String(contentsOf: model.paths.portsFile, encoding: .utf8)) ?? "" }
    }

    @Test func somethingElseRetryingSshIsCountedAndNamed() async throws {
        // #28: another program started ssh to a host every 40 seconds, each
        // one opening a sign-in tab that looked like fwd's doing.
        let rig = try Rig()
        await rig.model.start(runTimer: false)
        // The port is on but fwd isn't connected: it tried once and gave up.
        rig.box.startError = .unreachable("Operation timed out")
        try await rig.model.add(host: "devbox", text: "3000")
        try await eventually("gave up") {
            rig.box.made["devbox"]?.count == 2 && rig.card("devbox")?.state == .standby && rig.model.overall == .idle
        }
        let attempts = rig.box.made["devbox"]?.count
        for pid in [Int32(101), 102] {
            rig.box.newcomers = ["devbox": .init(pid: pid, startedBy: "zsh ← Code Helper ← launchd")]
            await rig.model.refreshUserSessions()
            await rig.model.refreshUserSessions()  // still running: not counted twice
        }
        // The first is still running when the second exits, and shows again.
        rig.box.newcomers = ["devbox": .init(pid: 101, startedBy: "zsh ← Code Helper ← launchd")]
        await rig.model.refreshUserSessions()
        #expect(rig.card("devbox")?.outsideTries == nil, "two isn't a loop yet")
        #expect(rig.model.overall == .idle)

        rig.box.newcomers = ["devbox": .init(pid: 103, startedBy: "zsh ← Code Helper ← launchd")]
        await rig.model.refreshUserSessions()
        #expect(rig.card("devbox")?.outsideTries == OutsideTries(count: 3, startedBy: "zsh ← Code Helper ← launchd"))
        #expect(rig.model.overall == .attention, "the menu bar icon says so too")
        #expect(rig.box.made["devbox"]?.count == attempts, "none of them lasted, so fwd didn't connect for them")

        rig.model.log.flush()
        let log = try String(contentsOf: rig.model.paths.logFile, encoding: .utf8)
        #expect(log.contains("just started, started by zsh ← Code Helper ← launchd"))
        #expect(log.contains("something else keeps starting ssh to this host: 3 in the last 10 minutes"))
    }

    @Test func listsConfigHostsAndStartsIdle() async throws {
        let rig = try Rig()
        await rig.model.start(runTimer: false)
        try await eventually("cards built") { rig.model.cards.count == 3 }
        #expect(rig.model.cards.map(\.name) == ["devbox", "homelab", "staging"])
        #expect(rig.model.overall == .idle)
        #expect(rig.box.made.isEmpty)
        #expect(!rig.model.sshConfigMissing)
    }

    @Test func addingAPortForwardsItAndSavesIt() async throws {
        let rig = try Rig()
        await rig.model.start(runTimer: false)
        try await rig.model.add(host: "homelab", text: " 3000 ")
        try await eventually("pill is up") { rig.pill("homelab", "3000")?.local == 3000 }
        #expect(rig.model.overall == .forwarding)
        #expect(rig.model.cards.first?.name == "homelab", "hosts in use sort first")
        #expect(try Store(paths: rig.model.paths).loadPorts().hosts == ["homelab": [Entry(port: "3000")]])
        await rig.model.shutdown()
    }

    @Test func cardsKnowWhetherTheHostSharesItsScreenOnceScanned() async throws {
        let rig = try Rig()
        rig.box.listening = "#fwd:ss\nLISTEN 0 128 0.0.0.0:5900 0.0.0.0:*\n"
        await rig.model.start(runTimer: false)
        try await eventually("cards built") { rig.card("homelab") != nil }
        #expect(rig.card("homelab")?.screenSharing == nil, "not scanned yet")
        try await rig.model.add(host: "homelab", text: "3000")
        try await eventually("scanned") { rig.card("homelab")?.screenSharing == true }

        rig.box.listening = "#fwd:ss\n"
        try await rig.model.add(host: "staging", text: "3000")
        try await eventually("scanned") { rig.card("staging")?.screenSharing == false }
        await rig.model.shutdown()
    }

    @Test func badInputIsRejectedAndNothingIsStored() async throws {
        let rig = try Rig()
        await rig.model.start(runTimer: false)
        await #expect(throws: PortPattern.ParseError.self) { try await rig.model.add(host: "devbox", text: "nope") }
        #expect(!FileManager.default.fileExists(atPath: rig.model.paths.portsFile.path))
    }

    @Test func enteringAnExistingEntryTurnsItOnInsteadOfDuplicating() async throws {
        let rig = try Rig()
        await rig.model.start(runTimer: false)
        try await rig.model.add(host: "devbox", text: "3000 -> 4000")
        try await rig.model.toggle(host: "devbox", text: "3000 -> 4000")
        #expect(rig.pill("devbox", "3000 -> 4000")?.on == false || rig.card("devbox")?.state == .idle)
        try await rig.model.add(host: "devbox", text: "3000->4000")
        try await eventually("back on, once") {
            rig.card("devbox")?.pills.count == 1 && rig.pill("devbox", "3000 -> 4000")?.local == 4000
        }
        await rig.model.shutdown()
    }

    @Test func turningTheLastEntryOffDisconnects() async throws {
        let rig = try Rig()
        await rig.model.start(runTimer: false)
        try await rig.model.add(host: "devbox", text: "3000")
        try await eventually("up") { rig.pill("devbox", "3000")?.local == 3000 }
        try await rig.model.toggle(host: "devbox", text: "3000")
        try await eventually("idle") { rig.card("devbox")?.state == .idle && rig.pill("devbox", "3000")?.state == .off }
        #expect(rig.box.made["devbox"]?.first?.stopCount == 1)
        #expect(rig.model.overall == .idle)
    }

    @Test func secondHostOnTheSamePortIsMovedAndShowsIt() async throws {
        let rig = try Rig()
        await rig.model.start(runTimer: false)
        try await rig.model.add(host: "devbox", text: "3000")
        try await eventually("first up") { rig.pill("devbox", "3000")?.local == 3000 }
        try await rig.model.add(host: "homelab", text: "3000")
        try await eventually("second up") { rig.pill("homelab", "3000")?.local != nil }
        let pill = try #require(rig.pill("homelab", "3000"))
        #expect(pill.local == 3001)
        #expect(pill.moved)
        #expect(pill.label == "3000 → 3001")
        #expect(Store(paths: rig.model.paths).loadSticky() == ["homelab|3000|3000": 3001])

        // Toggling off forgets the sticky choice.
        try await rig.model.toggle(host: "homelab", text: "3000")
        #expect(Store(paths: rig.model.paths).loadSticky().isEmpty)
        await rig.model.shutdown()
    }

    @Test func aHandEditedPortWaitsForASessionAndYourSessionBringsItUp() async throws {
        let rig = try Rig()
        await rig.model.start(runTimer: false)
        try FileManager.default.createDirectory(at: rig.model.paths.configDir, withIntermediateDirectories: true)
        try "hosts:\n  staging:\n    - port: 5173\n".write(to: rig.model.paths.portsFile, atomically: true, encoding: .utf8)
        await rig.model.tick()
        try await eventually("waiting") { rig.card("staging")?.state == .standby }
        #expect(rig.box.made["staging"] == nil)
        #expect(rig.model.overall == .idle)

        rig.box.sessions = ["staging"]
        await rig.model.refreshUserSessions()
        try await eventually("up with your session") { rig.pill("staging", "5173")?.local == 5173 }

        rig.box.sessions = []
        await rig.model.refreshUserSessions()
        try await eventually("down when your session ends") { rig.card("staging")?.state == .standby }
        #expect(rig.box.made["staging"]?.count == 1)
        await rig.model.shutdown()
    }

    @Test func keepConnectedIsSavedAndUncheckingItDoesNotDropAHostInUse() async throws {
        let rig = try Rig()
        await rig.model.start(runTimer: false)
        try await rig.model.add(host: "devbox", text: "8765 lanes")
        try await rig.model.setKeep(host: "devbox", text: "8765", keep: true)
        #expect(rig.pill("devbox", "8765")?.keep == true)
        #expect(rig.portsText.contains("keep: true"))
        try await eventually("up") { rig.pill("devbox", "8765")?.local == 8765 }
        rig.box.made["devbox"]?.last?.die()
        try await eventually("kept: reconnects") { rig.box.made["devbox"]?.count == 2 && rig.card("devbox")?.state == .connected }

        try await rig.model.setKeep(host: "devbox", text: "8765", keep: false)
        #expect(!rig.portsText.contains("keep"))
        #expect(rig.card("devbox")?.state == .connected)
        #expect(rig.box.made["devbox"]?.count == 2, "unchecking must not drop and reconnect")
        #expect(rig.box.made["devbox"]?.last?.stopCount == 0)
        await rig.model.shutdown()
    }

    @Test func screenSharingTurnsItselfOffOnceTheViewerLeaves() async throws {
        let rig = try Rig()
        rig.box.listening = "#fwd:ss\nLISTEN 0 1 127.0.0.1:5900 0.0.0.0:*\n"
        await rig.model.start(runTimer: false)
        _ = try await rig.model.screenSharingURL(host: "devbox", timeout: 5)
        #expect(rig.pill("devbox", "5900 -> 5901")?.on == true)

        // In use: stays on.
        rig.box.busy = [5901]
        try await Task.sleep(nanoseconds: 400_000_000)
        await rig.model.checkScreenSharing()
        #expect(rig.pill("devbox", "5900 -> 5901")?.on == true)

        // Viewer closed: off after the idle time, and the host disconnects.
        rig.box.busy = []
        await rig.model.checkScreenSharing()
        try await Task.sleep(nanoseconds: 400_000_000)
        await rig.model.checkScreenSharing()
        #expect(rig.pill("devbox", "5900 -> 5901")?.on == false)
        #expect(rig.card("devbox")?.state == .idle)
        await rig.model.shutdown()
    }

    @Test func screenSharingLeavesAForwardYouTurnedOnYourself() async throws {
        let rig = try Rig()
        rig.box.listening = "#fwd:ss\nLISTEN 0 1 127.0.0.1:5900 0.0.0.0:*\n"
        await rig.model.start(runTimer: false)
        try await rig.model.add(host: "devbox", text: "5900 -> 5901 vnc")
        _ = try await rig.model.screenSharingURL(host: "devbox", timeout: 5)
        try await Task.sleep(nanoseconds: 700_000_000)
        await rig.model.checkScreenSharing()
        #expect(rig.pill("devbox", "5900 -> 5901")?.on == true)
        await rig.model.shutdown()
    }

    @Test func aFailedScreenSharingClickLeavesNothingOn() async throws {
        let rig = try Rig()
        await rig.model.start(runTimer: false)  // nothing listens on 5900
        await #expect(throws: ScreenSharingError.notSharing("devbox")) {
            _ = try await rig.model.screenSharingURL(host: "devbox", timeout: 5)
        }
        #expect(rig.pill("devbox", "5900 -> 5901")?.on == false)
        await rig.model.shutdown()
    }

    @Test func aSecondEntryForTheSameRemotePortSaysWhy() async throws {
        let rig = try Rig()
        await rig.model.start(runTimer: false)
        try await rig.model.add(host: "devbox", text: "3000")
        try await rig.model.add(host: "devbox", text: "3000 -> 4000 web")
        try await eventually("first is up") { rig.pill("devbox", "3000")?.local == 3000 }
        try await eventually("second explains") {
            if case .blocked(let why) = rig.pill("devbox", "3000 -> 4000")?.state { return why.contains("3000") }
            return false
        }
        await rig.model.shutdown()
    }

    @Test func screenSharingNobodyOpenedTurnsOffToo() async throws {
        let rig = try Rig()
        rig.box.listening = "#fwd:ss\nLISTEN 0 1 127.0.0.1:5900 0.0.0.0:*\n"
        await rig.model.start(runTimer: false)
        _ = try await rig.model.screenSharingURL(host: "devbox", timeout: 5)
        await rig.model.checkScreenSharing()
        #expect(rig.pill("devbox", "5900 -> 5901")?.on == true, "give the viewer time to open")
        try await Task.sleep(nanoseconds: 700_000_000)
        await rig.model.checkScreenSharing()
        #expect(rig.pill("devbox", "5900 -> 5901")?.on == false)
        await rig.model.shutdown()
    }

    @Test func portsShowOnFirstThenByNumber() async throws {
        let rig = try Rig()
        try FileManager.default.createDirectory(at: rig.model.paths.configDir, withIntermediateDirectories: true)
        try """
            hosts:
              devbox:
              - port: '9229'
                on: false
              - port: 8000 -> 18000
              - port: banana
              - port: 42**
              - port: '5173'
              - port: '3000'
                on: false
            """.write(to: rig.model.paths.portsFile, atomically: true, encoding: .utf8)
        await rig.model.start(runTimer: false)
        try await eventually("cards built") { rig.card("devbox")?.pills.count == 6 }
        #expect(rig.card("devbox")?.pills.map(\.text) == ["42**", "5173", "8000 -> 18000", "3000", "9229", "banana"])
        #expect(rig.portsText.hasPrefix("hosts:\n  devbox:\n  - port: '9229'"), "only the display is sorted")
        await rig.model.shutdown()
    }

    @Test func handEditsApplyOnTheNextTick() async throws {
        let rig = try Rig()
        await rig.model.start(runTimer: false)
        try FileManager.default.createDirectory(at: rig.model.paths.configDir, withIntermediateDirectories: true)
        try "hosts:\n  staging:\n    - port: 5173\n      keep: true\n".write(to: rig.model.paths.portsFile, atomically: true, encoding: .utf8)
        await rig.model.tick()
        try await eventually("picked up") { rig.pill("staging", "5173")?.local == 5173 }
        await rig.model.shutdown()
    }

    @Test func anActionRightAfterAHandEditKeepsTheEdit() async throws {
        let rig = try Rig()
        await rig.model.start(runTimer: false)
        try await rig.model.add(host: "devbox", text: "3000")
        // Edited by hand; no tick has happened yet.
        try "hosts:\n  devbox:\n    - port: 3000\n  staging:\n    - port: 5173\n".write(to: rig.model.paths.portsFile, atomically: true, encoding: .utf8)
        try await rig.model.add(host: "homelab", text: "8080")
        let saved = try Store(paths: rig.model.paths).loadPorts()
        #expect(saved.hosts.keys.sorted() == ["devbox", "homelab", "staging"])

        // And a broken hand edit blocks the action instead of being replaced.
        let broken = "hosts: [oops\n"
        try broken.write(to: rig.model.paths.portsFile, atomically: true, encoding: .utf8)
        await #expect(throws: AppModelError.self) { try await rig.model.add(host: "homelab", text: "9090") }
        #expect(rig.portsText == broken)
        await rig.model.shutdown()
    }

    @Test func aBrokenFileKeepsRunningStateAndIsNeverOverwritten() async throws {
        let rig = try Rig()
        await rig.model.start(runTimer: false)
        try await rig.model.add(host: "devbox", text: "3000")
        try await eventually("up") { rig.pill("devbox", "3000")?.local == 3000 }

        let broken = "hosts:\n  devbox: [oops\n"
        try broken.write(to: rig.model.paths.portsFile, atomically: true, encoding: .utf8)
        await rig.model.tick()
        #expect(rig.model.fileError != nil)
        #expect(rig.pill("devbox", "3000")?.local == 3000, "still forwarding on the last good state")
        #expect(rig.model.overall == .attention)

        await #expect(throws: AppModelError.self) { try await rig.model.add(host: "devbox", text: "4000") }
        await #expect(throws: AppModelError.self) { try await rig.model.turnAllOff() }
        #expect(rig.portsText == broken, "the user's file must be left alone")

        try "hosts:\n  devbox:\n    - port: 3000\n    - port: 4000\n".write(to: rig.model.paths.portsFile, atomically: true, encoding: .utf8)
        await rig.model.tick()
        #expect(rig.model.fileError == nil)
        try await eventually("fixed file applied") { rig.pill("devbox", "4000")?.local == 4000 }
        await rig.model.shutdown()
    }

    @Test func removeClearAllAndTurnAllOff() async throws {
        let rig = try Rig()
        await rig.model.start(runTimer: false)
        try await rig.model.add(host: "devbox", text: "3000")
        try await rig.model.add(host: "devbox", text: "31**")
        try await rig.model.add(host: "homelab", text: "8080")
        try await rig.model.remove(host: "devbox", text: "3000")
        #expect(try Store(paths: rig.model.paths).loadPorts().hosts["devbox"] == [Entry(port: "31**")])

        try await rig.model.turnAllOff()
        let saved = try Store(paths: rig.model.paths).loadPorts()
        let allOff = saved.hosts.values.allSatisfy { $0.allSatisfy { !$0.on } }
        #expect(allOff)
        try await eventually("everything idle") { rig.model.overall == .idle }

        try await rig.model.clearAll(host: "devbox")
        #expect(try Store(paths: rig.model.paths).loadPorts().hosts.keys.sorted() == ["homelab"])
        try await eventually("card has no pills") { rig.card("devbox")?.pills.isEmpty == true }
    }

    @Test func turningAHostOffDropsItKeepsItsPortsAndSurvivesARestart() async throws {
        let rig = try Rig()
        await rig.model.start(runTimer: false)
        try await rig.model.add(host: "devbox", text: "3000")
        try await rig.model.setKeep(host: "devbox", text: "3000", keep: true)
        try await eventually("up") { rig.pill("devbox", "3000")?.local == 3000 }

        await rig.model.setHostOff(host: "devbox", off: true)
        try await eventually("off") { rig.card("devbox")?.off == true && rig.card("devbox")?.state == .off }
        #expect(rig.box.made["devbox"]?.last?.stopCount == 1)
        #expect(rig.pill("devbox", "3000")?.on == true, "its ports are kept as they were")
        #expect(rig.model.overall == .idle)
        await #expect(throws: AppModelError.self) { try await rig.model.add(host: "devbox", text: "4000") }
        #expect(Store(paths: rig.model.paths).loadOffHosts() == ["devbox"])
        // A host with no ports can be hidden too.
        await rig.model.setHostOff(host: "homelab", off: true)
        #expect(Store(paths: rig.model.paths).loadOffHosts() == ["devbox", "homelab"])

        // Turn all off is about the hosts you can see.
        try await rig.model.add(host: "staging", text: "8080")
        try await rig.model.turnAllOff()
        #expect(rig.pill("staging", "8080")?.on == false)
        #expect(rig.pill("devbox", "3000")?.on == true, "a hidden host's ports stay as they were")

        // Your own ssh session doesn't bring it back.
        rig.box.sessions = ["devbox"]
        await rig.model.refreshUserSessions()
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(rig.box.made["devbox"]?.count == 1)
        await rig.model.shutdown()

        // A new launch reads the same state and doesn't connect the kept port.
        let again = AppModel(paths: rig.model.paths, power: FakePower(), makeConnection: { host in
            let c = FakeConnection()
            rig.box.made[host, default: []].append(c)
            return c
        }, isPortFree: { _ in true }, userSessions: { UserSessions.Found() })
        await again.start(runTimer: false)
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(again.cards.first { $0.name == "devbox" }?.off == true)
        #expect(rig.box.made["devbox"]?.count == 1, "still off after a restart")

        await again.setHostOff(host: "devbox", off: false)
        try await eventually("on again: the kept port reconnects") { rig.box.made["devbox"]?.count == 2 }
        #expect(Store(paths: rig.model.paths).loadOffHosts() == ["homelab"])
        await again.shutdown()
    }

    @Test func aHostMissingFromTheConfigKeepsItsCardMarked() async throws {
        let rig = try Rig()
        try FileManager.default.createDirectory(at: rig.model.paths.configDir, withIntermediateDirectories: true)
        try "hosts:\n  retired:\n    - port: 3000\n      on: false\n".write(to: rig.model.paths.portsFile, atomically: true, encoding: .utf8)
        await rig.model.start(runTimer: false)
        try await eventually("card present") { rig.card("retired") != nil }
        #expect(rig.card("retired")?.inConfig == false)
        #expect(rig.card("devbox")?.inConfig == true)
    }

    @Test func missingSSHConfigIsReported() async throws {
        let paths = tempPaths()
        var p = paths
        p.sshConfigOverride = paths.configDir.appendingPathComponent("no-such-config")
        let model = AppModel(paths: p, power: FakePower(), makeConnection: { _ in FakeConnection() })
        await model.start(runTimer: false)
        #expect(model.sshConfigMissing)
        #expect(model.cards.isEmpty)
    }

    @Test func statusParsers() {
        #expect(ConfigForwards.interpret(lsofFields: "", fwdMasters: []).isEmpty)
        #expect(ConfigForwards.interpret(lsofFields: "p412\ncssh\nf5\nn127.0.0.1:3000\nf6\nn[::1]:3000\n", fwdMasters: []) == [3000: .on])
        #expect(ConfigForwards.interpret(lsofFields: "p412\ncssh\nf5\nn127.0.0.1:3000\n", fwdMasters: [412]) == [3000: .taken("fwd")])
        #expect(ConfigForwards.interpret(lsofFields: "p77\ncnode\nf9\nn*:8080\np412\ncssh\nf5\nn127.0.0.1:3000\n", fwdMasters: [])
                == [8080: .taken("node"), 3000: .on], "one lsof answers for every port")

        let nettop = """
        ,bytes_in,bytes_out,
        ssh.92152,12174,5802,
        tcp4 127.0.0.1:18556<->*:*,,,
        tcp6 ::1.18000<->*.*,,,
        tcp4 127.0.0.1:50075<->203.0.113.9:22,12174,5802,
        tcp4 127.0.0.1:3000<->127.0.0.1:61022,120,340,
        """
        #expect(TrafficSampler.parse(nettop) == [50075, 3000])
    }

    @Test func configForwardsListByPort() {
        let forwards = [
            ConfigForward(kind: .local, listenPort: 8080, target: "localhost:80"),
            ConfigForward(kind: .remote, listenPort: 3000, target: "localhost:3000"),
            ConfigForward(kind: .local, listenPort: 5432, target: "db:5432"),
            ConfigForward(kind: .local, listenPort: 3000, target: "localhost:3001"),
        ]
        let ordered = AppModel.configDisplayOrder(forwards)
        #expect(ordered.map(\.listenPort) == [3000, 3000, 5432, 8080])
        #expect(ordered.prefix(2).map(\.kind) == [.local, .remote], "local before remote on the same port")
    }
}

/// Config-forward status against real processes.
@MainActor
@Suite(.serialized) struct ConfigForwardIntegrationTests {
    @Test func readsForwardsThroughSSHAndReportsLocalStatus() async throws {
        let server = try SSHTestServer()
        defer { server.cleanup() }
        let forwards = await ConfigForwards.load(host: SSHTestServer.goodHost, paths: server.paths)
        #expect(forwards.map(\.kind) == [.local, .remote])
        #expect(forwards.map(\.listenPort) == [server.configLocalForward, server.configRemoteForward])
        #expect(await ConfigForwards.load(host: SSHTestServer.secondHost, paths: server.paths).isEmpty)

        let port = server.configLocalForward
        #expect(await ConfigForwards.localStatus(port: port, fwdMasters: []) == .notForwarded)

        // Some other program takes the port.
        let squatter = try TestListener(port: port)
        guard case .taken = await ConfigForwards.localStatus(port: port, fwdMasters: []) else {
            Issue.record("expected the port to be reported as taken")
            return
        }
        squatter.stop()

        // The user's own ssh session opens the config's forwards.
        let own = Process()
        own.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        own.arguments = ["-F", server.paths.sshConfig.path, "-N", "-o", "BatchMode=yes", SSHTestServer.goodHost]
        own.standardInput = FileHandle.nullDevice
        own.standardOutput = FileHandle.nullDevice
        own.standardError = FileHandle.nullDevice
        try own.run()
        defer { own.terminate() }
        try await eventually("the user's ssh has the port") {
            await ConfigForwards.localStatus(port: port, fwdMasters: []) == .on
        }
        #expect(await ConfigForwards.localStatus(port: port, fwdMasters: [own.processIdentifier]) == .taken("fwd"))
    }
}
