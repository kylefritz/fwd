import Foundation
import Testing
@testable import FwdCore

/// The session's state machine, driven with a scripted connection.
@MainActor
@Suite struct HostSessionTests {
    let fast = Timing(retrySchedule: [0.05, 0.05], steadyRetry: 0.1, scanInterval: 0.05, settle: 0.01)

    final class Factory {
        var made: [FakeConnection] = []
        var configure: (FakeConnection) -> Void = { _ in }
        func make() -> Connection {
            let c = FakeConnection()
            configure(c)
            made.append(c)
            return c
        }
    }

    func session(_ factory: Factory, power: FakePower = FakePower(),
                 allocator: PortAllocator = PortAllocator(isFree: { _ in true })) -> HostSession {
        HostSession(host: "devbox", makeConnection: factory.make, allocator: allocator, power: power,
                    timing: fast, log: Log(file: tempPaths().logFile))
    }

    // MARK: When to connect

    @Test func portsOnButNothingAskingWaitsInStandby() async throws {
        let factory = Factory()
        let s = session(factory)
        await s.setEntries([Entry(port: "3000")])
        #expect(s.state == .standby)
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(factory.made.isEmpty, "no ssh session, no click, nothing kept: don't connect")
    }

    @Test func aClickConnectsOnceAndADropDoesNotReconnect() async throws {
        let factory = Factory()
        let s = session(factory)
        await s.setEntries([Entry(port: "3000")])
        await s.connect()
        try await eventually("up") { s.active[3000] != nil }
        factory.made[0].die()
        try await eventually("back to standby") { s.state == .standby }
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(factory.made.count == 1, "must not reconnect on its own")
        #expect(s.active.isEmpty)
    }

    @Test func aCancelThatFailsIsAskedAgain() async throws {
        let factory = Factory()
        factory.configure = { $0.cancelFailures = 2 }
        let s = session(factory)
        await s.setEntries([Entry(port: "3000"), Entry(port: "4000")])
        await s.connect()
        try await eventually("both up") { s.active.count == 2 }
        await s.setEntries([Entry(port: "4000")])
        #expect(s.active[3000] != nil, "ssh still has it, so it isn't called gone")
        try await eventually("gone after another try") { s.active[3000] == nil }
        #expect(factory.made[0].forwards.map(\.remote) == [4000])
    }

    @Test func aReplacementWaitsForTheCancel() async throws {
        let factory = Factory()
        factory.configure = { $0.cancelFailures = 1 }
        let s = session(factory)
        await s.setEntries([Entry(port: "3000")])
        await s.connect()
        try await eventually("up") { s.active[3000]?.local == 3000 }
        await s.setEntries([Entry(port: "3000 -> 5000")])
        #expect(s.active[3000]?.local == 3000, "the old one is still there, so it's still tracked")
        try await eventually("moved") { s.active[3000]?.local == 5000 }
        #expect(factory.made[0].forwards.map(\.local) == [5000], "nothing left behind")
    }

    @Test func aCancelThatNeverWorksIsGivenUp() async throws {
        let factory = Factory()
        factory.configure = { $0.cancelFailures = 100 }
        let s = session(factory)
        await s.setEntries([Entry(port: "3000"), Entry(port: "4000")])
        await s.connect()
        try await eventually("both up") { s.active.count == 2 }
        await s.setEntries([Entry(port: "4000")])
        try await eventually("given up") { s.active[3000] == nil }
        #expect(factory.made[0].cancelFailures == 97)
    }

    @Test func aClickGivesUpAfterTheShortSchedule() async throws {
        let factory = Factory()
        factory.configure = { $0.startError = .unreachable("Operation timed out") }
        let s = session(factory)
        await s.setEntries([Entry(port: "3000")])
        await s.connect()
        try await eventually("gave up") { s.state == .standby }
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(factory.made.count == fast.retrySchedule.count + 1)
        #expect(s.lastError == "Operation timed out", "the card can still say why")
    }

    @Test func yourSshSessionConnectsAndReconnectsUntilItEnds() async throws {
        let factory = Factory()
        let s = session(factory)
        await s.setEntries([Entry(port: "3000")])
        await s.setUserSession(true)
        try await eventually("up") { s.active[3000] != nil }
        factory.made[0].die()
        try await eventually("reconnected while your session is open") {
            factory.made.count == 2 && s.state == .connected
        }
        await s.setUserSession(false)
        #expect(s.state == .standby)
        #expect(s.active.isEmpty)
        #expect(factory.made[1].stopCount == 1)
    }

    @Test func aSessionThatEndsDuringASignInWaitsForAClick() async throws {
        // The bug in #18: something kept retrying ssh, and each try made fwd
        // connect too, opening another sign-in tab every time.
        let factory = Factory()
        factory.configure = { $0.waitsForSignIn = true }
        let s = session(factory)
        await s.setEntries([Entry(port: "3000")])
        await s.setUserSession(true)
        try await eventually("signing in") { factory.made.first?.waitingForSignIn == true }
        await s.setUserSession(false)
        #expect(s.state == .needsAttention(HostSession.signInNeeded))

        await s.setUserSession(true)
        await s.handle(.networkUp)
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(factory.made.count == 1, "no second sign-in until you click")

        factory.configure = { _ in }
        await s.connect()
        try await eventually("a click signs in") { s.state == .connected }
    }

    // MARK: Sign-in pages only open for a click (#28, #29)

    @Test func aConnectionNobodyAskedForIsQuiet() async throws {
        let factory = Factory()
        let s = session(factory)
        await s.setEntries([Entry(port: "3000", keep: true)])
        try await eventually("up") { s.state == .connected }
        #expect(factory.made[0].quietSignIn, "a kept port connects without a person")

        factory.made[0].die()
        try await eventually("reconnected") { factory.made.count == 2 && s.state == .connected }
        #expect(factory.made[1].quietSignIn, "so does a reconnect")
        await s.shutdown()
    }

    @Test func yourSshSessionAndTheCommandLineAreQuietToo() async throws {
        let factory = Factory()
        let s = session(factory)
        await s.setEntries([Entry(port: "3000")])
        await s.setUserSession(true)
        try await eventually("up") { s.state == .connected }
        #expect(factory.made[0].quietSignIn)
        await s.setUserSession(false)

        await s.connect(unattended: true)
        try await eventually("up again") { factory.made.count == 2 && s.state == .connected }
        #expect(factory.made[1].quietSignIn, "a script may have nobody behind it")
        await s.shutdown()
    }

    @Test func aClickMayOpenASignInPageButTheReconnectAfterItMayNot() async throws {
        let factory = Factory()
        let s = session(factory)
        await s.setEntries([Entry(port: "3000", keep: true)])
        try await eventually("up") { s.state == .connected }
        factory.configure = { $0.startError = .needsAttention(ConnectionError.signInNeeded) }
        factory.made[0].die()
        try await eventually("waiting for a click") { s.state == .needsAttention(ConnectionError.signInNeeded) }
        #expect(factory.made[1].quietSignIn)

        factory.configure = { _ in }
        await s.connect()
        try await eventually("signed in") { factory.made.count == 3 && s.state == .connected }
        #expect(!factory.made[2].quietSignIn, "the click is a person asking")

        factory.made[2].die()
        try await eventually("reconnected") { factory.made.count == 4 && s.state == .connected }
        #expect(factory.made[3].quietSignIn, "the click was used up when it connected")
        await s.shutdown()
    }

    @Test func aClickDuringAQuietAttemptStartsItAgainSoThePageCanOpen() async throws {
        let factory = Factory()
        factory.configure = { $0.startDelay = 5 }
        let s = session(factory)
        await s.setEntries([Entry(port: "3000", keep: true)])
        try await eventually("connecting") { factory.made.count == 1 }
        #expect(factory.made[0].quietSignIn)

        factory.configure = { _ in }
        await s.connect()
        try await eventually("connected by the click") { s.state == .connected }
        #expect(factory.made.count == 2)
        #expect(factory.made[0].stopCount >= 1, "the quiet attempt was stopped")
        #expect(!factory.made[1].quietSignIn)
        await s.shutdown()
    }

    @Test func aNetworkChangeDoesNotRestartASignIn() async throws {
        let factory = Factory()
        factory.configure = { $0.waitsForSignIn = true }
        let s = session(factory)
        await s.setEntries([Entry(port: "3000")])
        await s.setUserSession(true)
        try await eventually("signing in") { factory.made.first?.waitingForSignIn == true }
        await s.handle(.networkUp)
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(factory.made.count == 1, "the ssh that opened the browser keeps waiting")
        #expect(factory.made[0].stopCount == 0)
        await s.shutdown()
    }

    @Test func theCommandLineDoesNotRestartAHostWaitingForAPerson() async throws {
        // The bug in #21: something ran `fwd host 7440` again each time it
        // failed, and every run restarted the sign-in and opened a new tab.
        let factory = Factory()
        factory.configure = { $0.startError = .needsAttention("sign in") }
        let s = session(factory)
        await s.setEntries([Entry(port: "7440", keep: true)])
        try await eventually("needs attention") { s.state == .needsAttention("sign in") }
        for _ in 0..<5 { await s.connect(unattended: true) }
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(factory.made.count == 1, "no new attempt, so no new sign-in tab")
        #expect(s.state == .needsAttention("sign in"))

        factory.configure = { _ in }
        await s.connect()
        try await eventually("Retry and fwd connect still work") { s.state == .connected }
    }

    @Test func theCommandLineStillConnectsAHostThatIsOnlyWaiting() async throws {
        let factory = Factory()
        let s = session(factory)
        await s.setEntries([Entry(port: "3000")])
        #expect(s.state == .standby)
        await s.connect(unattended: true)
        try await eventually("up") { s.active[3000] != nil }
    }

    @Test func nothingConnectsWhileTheLaptopIsAsleep() async throws {
        let factory = Factory()
        let s = session(factory)
        await s.setEntries([Entry(port: "7440", keep: true)])
        try await eventually("up") { s.state == .connected }
        await s.handle(.willSleep)
        await s.connect(unattended: true)
        await s.connect()
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(factory.made.count == 1, "a request during sleep must not start ssh")
        #expect(s.state == .paused("asleep"))

        await s.handle(.didWake)
        try await eventually("the kept port comes back on wake") { s.state == .connected }
        #expect(factory.made.count == 2)
    }

    @Test func sleepingDuringASignInWaitsForAClick() async throws {
        // #20: the lid shut with a sign-in tab open, and opening it started
        // a second sign-in.
        let factory = Factory()
        factory.configure = { $0.waitsForSignIn = true }
        let s = session(factory)
        await s.setEntries([Entry(port: "3000", keep: true)])
        try await eventually("signing in") { factory.made.first?.waitingForSignIn == true }
        await s.handle(.willSleep)
        #expect(s.state == .needsAttention(HostSession.signInNeeded))
        await s.handle(.didWake)
        await s.handle(.networkUp)
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(factory.made.count == 1, "no second sign-in until you click")

        factory.configure = { _ in }
        await s.connect()
        try await eventually("a click signs in") { s.state == .connected }
    }

    @Test func losingTheNetworkDoesNotRestartASignIn() async throws {
        let factory = Factory()
        factory.configure = { $0.waitsForSignIn = true }
        let power = FakePower()
        let s = session(factory, power: power)
        await s.setEntries([Entry(port: "3000", keep: true)])
        try await eventually("signing in") { factory.made.first?.waitingForSignIn == true }
        power.networkUp = false
        await s.handle(.networkDown)
        power.networkUp = true
        await s.handle(.networkUp)
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(factory.made.count == 1, "the ssh that opened the browser keeps waiting")
        #expect(factory.made[0].stopCount == 0)
        await s.shutdown()
    }

    @Test func aBurstOfNetworkChangesStartsOneConnection() async throws {
        let factory = Factory()
        let slowStart = Timing(retrySchedule: [0.05], steadyRetry: 0.1, scanInterval: 0.05, settle: 0.2)
        let s = HostSession(host: "devbox", makeConnection: factory.make, allocator: PortAllocator(isFree: { _ in true }),
                            power: FakePower(), timing: slowStart, log: Log(file: tempPaths().logFile))
        await s.setEntries([Entry(port: "3000", keep: true)])
        try await eventually("up") { s.state == .connected }
        await s.handle(.willSleep)
        await s.handle(.didWake)
        // A waking laptop reports the network several times in a second.
        for _ in 0..<4 { await s.handle(.networkUp) }
        try await eventually("back") { s.state == .connected }
        #expect(factory.made.count == 2, "one start for the whole burst")
        await s.shutdown()
    }

    @Test func aNetworkChangeLetsAnAttemptInFlightFinish() async throws {
        // An ssh a second old may be about to open a sign-in tab; restarting
        // it on every network change opened one tab per restart.
        let factory = Factory()
        factory.configure = { $0.startDelay = 0.4 }
        let s = session(factory)
        await s.setEntries([Entry(port: "3000", keep: true)])
        try await eventually("an attempt is under way") { factory.made.count == 1 }
        for _ in 0..<3 { await s.handle(.networkUp) }
        try await eventually("it connects") { s.state == .connected }
        #expect(factory.made.count == 1, "the same ssh, not a restarted one")
        #expect(factory.made[0].stopCount == 0)
        await s.shutdown()
    }

    @Test func anAttemptThatHangsTooLongIsRestartedOnANetworkChange() async throws {
        let factory = Factory()
        factory.configure = { $0.startDelay = 5 }
        let hurried = Timing(retrySchedule: [0.05], steadyRetry: 0.1, scanInterval: 0.05, settle: 0.01, attemptGrace: 0.1)
        let s = HostSession(host: "devbox", makeConnection: factory.make, allocator: PortAllocator(isFree: { _ in true }),
                            power: FakePower(), timing: hurried, log: Log(file: tempPaths().logFile))
        await s.setEntries([Entry(port: "3000", keep: true)])
        try await eventually("an attempt is under way") { factory.made.count == 1 }
        try await Task.sleep(nanoseconds: 200_000_000)
        factory.configure = { _ in }
        await s.handle(.networkUp)
        try await eventually("a fresh attempt connects") { s.state == .connected }
        #expect(factory.made.count == 2)
        #expect(factory.made[0].stopCount >= 1, "the hung ssh was stopped")
        await s.shutdown()
    }

    @Test func aHostTurnedOffConnectsForNoReason() async throws {
        // #18, #20: hosts you don't care about must stay quiet.
        let factory = Factory()
        let s = session(factory)
        await s.setEntries([Entry(port: "8765", keep: true)])
        try await eventually("kept, so up") { s.state == .connected }

        await s.setOff(true)
        #expect(s.state == .off)
        #expect(s.active.isEmpty)
        #expect(factory.made[0].stopCount == 1)

        await s.setUserSession(true)
        await s.connect()
        await s.connect(unattended: true)
        await s.handle(.willSleep)
        await s.handle(.didWake)
        await s.handle(.networkUp)
        await s.setEntries([Entry(port: "8765", keep: true), Entry(port: "3000")])
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(factory.made.count == 1, "no session, kept port, click, wake or edit connects it")
        #expect(s.state == .off)

        await s.setOff(false)
        try await eventually("back on: the kept port connects again") { s.state == .connected && s.active.count == 2 }
        #expect(factory.made.count == 2)
    }

    @Test func turningOffDuringAReconnectStaysOff() async throws {
        // A network change was halfway through restarting the connection
        // (waiting for the old ssh to exit) when the host was turned off.
        let factory = Factory()
        factory.configure = { $0.stopDelay = 0.3 }
        let s = session(factory)
        await s.setEntries([Entry(port: "8765", keep: true)])
        try await eventually("up") { s.state == .connected }
        factory.made[0].alive = false
        let resuming = Task { await s.handle(.networkUp) }
        try await Task.sleep(nanoseconds: 100_000_000)
        await s.setOff(true)
        await resuming.value
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(s.state == .off)
        #expect(factory.made.count == 1, "the pending reconnect must not start")
    }

    @Test func aClickedConnectionOutlivesYourSshSession() async throws {
        let factory = Factory()
        let s = session(factory)
        await s.setEntries([Entry(port: "5900 -> 5901")])
        await s.setUserSession(true)
        try await eventually("up") { s.state == .connected }
        await s.connect()
        await s.setUserSession(false)
        #expect(s.state == .connected, "Screen Sharing keeps working after you exit ssh")
        #expect(factory.made.count == 1, "a click on a live connection doesn't reconnect")
    }

    @Test func wakeDoesNotReconnectAHostThatWasOnlyClicked() async throws {
        let factory = Factory()
        let s = session(factory)
        await s.setEntries([Entry(port: "3000")])
        await s.connect()
        try await eventually("up") { s.state == .connected }
        await s.handle(.willSleep)
        await s.handle(.didWake)
        await s.handle(.networkUp)
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(s.state == .standby)
        #expect(factory.made.count == 1)
    }

    @Test func keepConnectedHoldsWithoutASessionUntilItIsTurnedOff() async throws {
        let factory = Factory()
        let s = session(factory)
        await s.setEntries([Entry(port: "8765", keep: true), Entry(port: "8080")])
        try await eventually("connects by itself") { s.active.count == 2 }
        factory.made[0].die()
        try await eventually("reconnected") { factory.made.count == 2 && s.active.count == 2 }

        await s.setEntries([Entry(port: "8765"), Entry(port: "8080")])
        #expect(s.state == .standby)
        // A kept entry that is turned off doesn't hold the host either.
        await s.setEntries([Entry(port: "8765", on: false, keep: true), Entry(port: "8080")])
        #expect(s.state == .standby)
        #expect(factory.made.count == 2)
    }

    @Test func aClickWhileOfflineDoesNotConnectLaterOnItsOwn() async throws {
        let factory = Factory()
        let power = FakePower()
        power.networkUp = false
        let s = session(factory, power: power)
        await s.setEntries([Entry(port: "3000"), Entry(port: "3001")])
        await s.connect()
        try await eventually("paused") { s.state == .paused("no network") }
        power.networkUp = true
        await s.handle(.networkUp)
        #expect(s.state == .standby)
        // Some unrelated edit later must not start a connection.
        await s.setEntries([Entry(port: "3000")])
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(factory.made.isEmpty)
        #expect(s.state == .standby)
    }

    @Test func holdingAConnectionInUseKeepsItThroughLosingKeep() async throws {
        let factory = Factory()
        let s = session(factory)
        await s.setEntries([Entry(port: "5432", keep: true), Entry(port: "3000")])
        try await eventually("up") { s.active.count == 2 }
        s.holdWhileConnected()
        await s.setEntries([Entry(port: "5432", on: false, keep: true), Entry(port: "3000")])
        #expect(s.state == .connected, "turning the kept port off must not drop 3000")
        #expect(factory.made.count == 1)
        #expect(factory.made[0].stopCount == 0)
    }

    @Test func connectsOnlyWhileSomethingIsEnabled() async throws {
        let factory = Factory()
        let s = session(factory)
        await s.setEntries([Entry(port: "3000", on: false)])
        #expect(s.state == .idle)
        #expect(factory.made.isEmpty)
        await s.connect()
        #expect(factory.made.isEmpty, "a click with nothing on does nothing")

        await s.setEntries([Entry(port: "3000", on: true)])
        await s.connect()
        try await eventually("forward added") { s.active[3000]?.local == 3000 }
        #expect(s.state == .connected)

        await s.setEntries([Entry(port: "3000", on: false)])
        #expect(s.state == .idle)
        #expect(s.active.isEmpty)
        #expect(factory.made[0].stopCount == 1)
    }

    @Test func invalidEntriesAreIgnoredNotFatal() async throws {
        let factory = Factory()
        let s = session(factory)
        await s.setEntries([Entry(port: "banana"), Entry(port: "80")])
        #expect(s.state == .idle)
        await s.setEntries([Entry(port: "banana"), Entry(port: "3000")])
        await s.connect()
        try await eventually("valid entry forwarded") { s.active.keys.sorted() == [3000] }
    }

    @Test func wildcardFollowsTheScan() async throws {
        let factory = Factory()
        factory.configure = { $0.listening = "#fwd:ss\nLISTEN 0 1 127.0.0.1:3001 0.0.0.0:*\n" }
        let s = session(factory)
        await s.setEntries([Entry(port: "3*** -> 4***")])
        await s.connect()
        try await eventually("3001 forwarded") { s.active[3001]?.local == 4001 }
        factory.made[0].listening = "#fwd:ss\nLISTEN 0 1 127.0.0.1:3002 0.0.0.0:*\n"
        try await eventually("follows to 3002") { s.active.keys.sorted() == [3002] }
        #expect(factory.made[0].forwards.map(\.remote) == [3002])
    }

    @Test func unscannableRemoteStillForwardsSinglePorts() async throws {
        let factory = Factory()
        factory.configure = { $0.listening = "#fwd:none\n" }
        let s = session(factory)
        await s.setEntries([Entry(port: "3000"), Entry(port: "31**")])
        await s.connect()
        try await eventually("single port forwarded") { s.active[3000] != nil }
        #expect(s.scanUnavailable)
        #expect(s.active.count == 1)
    }

    @Test func manyWildcardPortsAtOnceGetDistinctLaptopPorts() async throws {
        let factory = Factory()
        let lines = (3000..<3040).map { "LISTEN 0 1 127.0.0.1:\($0) 0.0.0.0:*" }.joined(separator: "\n")
        factory.configure = { $0.listening = "#fwd:ss\n\(lines)\n" }
        // Odd laptop ports are taken by other programs.
        let s = session(factory, allocator: PortAllocator(isFree: { $0 % 2 == 0 }))
        await s.setEntries([Entry(port: "30**")])
        await s.connect()
        try await eventually("all forwarded") { s.active.count == 40 }
        let locals = s.active.values.map(\.local)
        #expect(Set(locals).count == 40)
        #expect(locals.allSatisfy { $0 % 2 == 0 })
    }

    @Test func blockedWhenNoLaptopPortIsFree() async throws {
        let factory = Factory()
        let s = session(factory, allocator: PortAllocator(isFree: { _ in false }))
        await s.setEntries([Entry(port: "3000")])
        await s.connect()
        try await eventually("reported blocked") { s.blocked[3000] != nil }
        #expect(s.active.isEmpty)
    }

    @Test func retriesOnAScheduleUntilItConnects() async throws {
        let factory = Factory()
        factory.configure = { [factory] c in
            if factory.made.count < 3 { c.startError = .unreachable("Connection refused") }
        }
        let s = session(factory)
        await s.setEntries([Entry(port: "3000", keep: true)])
        try await eventually("connected on the fourth try") { s.state == .connected }
        #expect(factory.made.count == 4)
    }

    @Test func authFailureStopsAndWaitsForAPerson() async throws {
        let factory = Factory()
        factory.configure = { $0.startError = .needsAttention("Permission denied (publickey).") }
        let s = session(factory)
        await s.setEntries([Entry(port: "3000")])
        await s.connect()
        try await eventually("needs attention") { s.state == .needsAttention("Permission denied (publickey).") }
        try await Task.sleep(nanoseconds: 400_000_000)
        #expect(factory.made.count == 1, "must not keep retrying")

        factory.configure = { _ in }
        await s.connect()
        try await eventually("connects after retry") { s.state == .connected }
    }

    @Test func sleepAndNetworkChangesDoNotClearNeedsAttention() async throws {
        let factory = Factory()
        factory.configure = { $0.startError = .needsAttention("sign in") }
        let power = FakePower()
        let s = session(factory, power: power)
        await s.setEntries([Entry(port: "3000", keep: true)])
        try await eventually("needs attention") { s.state == .needsAttention("sign in") }
        await s.handle(.willSleep)
        await s.handle(.didWake)
        power.networkUp = false
        await s.handle(.networkDown)
        power.networkUp = true
        await s.handle(.networkUp)
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(s.state == .needsAttention("sign in"))
        #expect(factory.made.count == 1, "no new attempt, so no new sign-in tab")
    }

    @Test func reconnectsAndRestoresForwardsWhenTheLinkDies() async throws {
        let factory = Factory()
        let s = session(factory)
        await s.setEntries([Entry(port: "3000", keep: true), Entry(port: "3001")])
        try await eventually("forwards up") { s.active.count == 2 }
        factory.made[0].die()
        // The session records each forward just after the connection accepts
        // it, so wait for both views to agree rather than check one after.
        try await eventually("second connection has both forwards") {
            factory.made.count == 2 && factory.made[1].forwards.count == 2 && s.state == .connected
                && s.active.count == 2
        }
    }

    @Test func linkDyingDuringAForwardCallReconnectsExactlyOnce() async throws {
        let factory = Factory()
        factory.configure = { [factory] c in
            if factory.made.isEmpty {
                c.onAddForward = { conn, _, _ in
                    conn.die()
                    throw ConnectionError.failed("mux_client_forward: master died")
                }
            }
        }
        let s = session(factory)
        await s.setEntries([Entry(port: "3000", keep: true)])
        try await eventually("recovered") { s.state == .connected && s.active[3000]?.local == 3000 }
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(factory.made.count == 2, "one death should cause one reconnect")
        #expect(s.blocked.isEmpty)
    }

    @Test func sleepPausesAndWakeRestores() async throws {
        let factory = Factory()
        let s = session(factory)
        await s.setEntries([Entry(port: "3000", keep: true)])
        try await eventually("up") { s.active.count == 1 }

        await s.handle(.willSleep)
        #expect(s.state == .paused("asleep"))
        #expect(s.active.isEmpty)
        #expect(factory.made[0].stopCount == 1)
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(factory.made.count == 1, "nothing may run while asleep")

        await s.handle(.didWake)
        try await eventually("back after wake") { s.state == .connected && s.active.count == 1 }
        #expect(factory.made.count == 2)
    }

    @Test func noPollingWithoutANetwork() async throws {
        let factory = Factory()
        let power = FakePower()
        let s = session(factory, power: power)
        await s.setEntries([Entry(port: "3000", keep: true)])
        try await eventually("up") { s.active.count == 1 }

        power.networkUp = false
        await s.handle(.networkDown)
        #expect(s.state == .paused("no network"))
        try await Task.sleep(nanoseconds: 400_000_000)
        #expect(factory.made.count == 1, "must not try to connect with no network")

        power.networkUp = true
        await s.handle(.networkUp)
        try await eventually("back when network returns") { s.state == .connected && s.active.count == 1 }
    }

    @Test func networkChangeWithAHealthyLinkLeavesItAlone() async throws {
        let factory = Factory()
        let s = session(factory)
        await s.setEntries([Entry(port: "3000")])
        await s.connect()
        try await eventually("up") { s.active.count == 1 }
        await s.handle(.networkUp)
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(factory.made.count == 1)
        #expect(s.state == .connected)
    }

    @Test func closedLidUsesTheSlowRetryInterval() async throws {
        let factory = Factory()
        factory.configure = { $0.startError = .unreachable("down") }
        let power = FakePower()
        power.lidClosed = true
        let slow = Timing(retrySchedule: [0.02, 0.02], steadyRetry: 5, scanInterval: 0.05, settle: 0.01)
        let s = HostSession(host: "devbox", makeConnection: factory.make, allocator: PortAllocator(isFree: { _ in true }),
                            power: power, timing: slow, log: Log(file: tempPaths().logFile))
        await s.setEntries([Entry(port: "3000", keep: true)])
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(factory.made.count == 1, "with the lid shut it should wait the long interval")
        await s.shutdown()
    }
}
