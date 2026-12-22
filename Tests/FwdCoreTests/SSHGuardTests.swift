import Foundation
import Testing
@testable import FwdCore

@Suite struct SSHGuardFileTests {
    let paths = Paths.fromEnvironment(["FWD_HOME": "/Users/me/fwd home"])

    @Test func theFileRoundTrips() {
        let entries = [
            SSHGuard.Entry(host: "devbox", command: "/opt/homebrew/bin/cloudflared access ssh --hostname %h"),
            SSHGuard.Entry(host: "box-2.example", command: #"sh -c 'nc "%h" %p' -- 100%%"#),
        ]
        let text = SSHGuard.render(entries, paths: paths)
        #expect(SSHGuard.parse(text) == entries)
        #expect(text.contains("Match originalhost devbox !exec \"printenv FWD_UNGUARDED\"\n"
                              + "  ProxyCommand env PATH=\"/Users/me/fwd home/config/guard/devbox:$PATH\" "
                              + "/opt/homebrew/bin/cloudflared access ssh --hostname %h\n"))
        #expect(SSHGuard.parse(SSHGuard.render([], paths: paths)).isEmpty)
    }

    @Test func theIncludeGoesFirstAndComesBackOutCleanly() {
        for config in ["Host devbox\n  HostName devbox.example.com\n", "", "# mine\n\nHost a\n  User b", "\n\nHost a\n"] {
            let added = SSHGuard.addingInclude(config, paths: paths)
            #expect(added.hasPrefix(SSHGuard.includeNote + "\nInclude \"/Users/me/fwd home/config/ssh-guard.conf\"\n\n"))
            #expect(SSHGuard.hasInclude(added, paths: paths))
            #expect(!SSHGuard.hasInclude(config, paths: paths))
            #expect(SSHGuard.removingInclude(added, paths: paths) == config)
        }
    }

    @Test func removingTheIncludeLeavesEverythingElseAlone() {
        // Moved by hand, its note deleted, another Include beside it.
        let config = "Include ~/.ssh/work.conf\nInclude \"/Users/me/fwd home/config/ssh-guard.conf\"\nHost a\n  User b\n"
        #expect(SSHGuard.removingInclude(config, paths: paths) == "Include ~/.ssh/work.conf\nHost a\n  User b\n")
        let without = "Include ~/.ssh/work.conf\nHost a\n"
        #expect(SSHGuard.removingInclude(without, paths: paths) == without)
    }

    @Test func onlyPlainHostNamesAreGuarded() {
        for host in ["devbox", "box-2.example.com", "A_b", "10.0.0.4"] { #expect(SSHGuard.isPlainHost(host), "\(host)") }
        for host in ["", "*", "dev*", "a,b", "a b", "!a", "-oProxyCommand=x", "a/b", "..", "a\"b", "a$b", "bücher"] {
            #expect(!SSHGuard.isPlainHost(host), "\(host)")
        }
    }
}

/// The guard against a real ssh and a real config.
@Suite(.serialized) struct SSHGuardIntegrationTests {
    /// A folder first on another program's PATH holding an `open` that notes
    /// it ran: the real one, for these tests.
    struct Outside {
        let environment: [String: String]
        let opened: URL

        init(environment: [String: String], opened: URL) {
            self.environment = environment
            self.opened = opened
        }

        init(server: SSHTestServer) throws {
            let dir = server.dir.appendingPathComponent("outside-path")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            opened = server.dir.appendingPathComponent("a-page-opened")
            let open = dir.appendingPathComponent("open")
            try "#!/bin/sh\n: > '\(opened.path)'\n".write(to: open, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: open.path)
            var env = SSHGuard.outsideEnvironment()
            env["PATH"] = dir.path + ":" + (env["PATH"] ?? "/usr/bin:/bin")
            environment = env
        }

        var pageOpened: Bool { FileManager.default.fileExists(atPath: opened.path) }

        /// `ssh <host> true` as another program would run it. The sign-in
        /// hosts never get through, so ssh gives up after a few seconds.
        func ssh(_ host: String, server: SSHTestServer) async -> ShellResult {
            await Shell.run(SSHConnection.sshPath, ["-F", server.paths.sshConfig.path, "-o", "BatchMode=yes",
                                                    "-o", "ConnectTimeout=3", "--", host, "true"],
                            timeout: 15, environment: environment)
        }
    }

    private func proxyCommand(_ host: String, server: SSHTestServer, environment: [String: String]) async -> String? {
        let result = await Shell.run(SSHConnection.sshPath, ["-F", server.paths.sshConfig.path, "-G", "--", host],
                                     timeout: 5, environment: environment)
        return QuietProxy.command(sshG: result.stdout)
    }

    @Test func anotherProgramsSSHOpensThePageUntilTheHostIsGuarded() async throws {
        let server = try SSHTestServer()
        defer { server.cleanup() }
        let log = Log(file: server.paths.logFile)
        let outside = try Outside(server: server)
        let host = SSHTestServer.signInOpensHost

        // Without the guard, the proxy finds `open` and a page opens.
        _ = await outside.ssh(host, server: server)
        #expect(outside.pageOpened)
        try FileManager.default.removeItem(at: outside.opened)

        try await SSHGuard.turnOn(host: host, paths: server.paths, log: log, shell: "/bin/zsh")
        #expect(SSHGuard.guarded(paths: server.paths) == [host])
        _ = await outside.ssh(host, server: server)
        _ = await outside.ssh(host, server: server)
        #expect(!outside.pageOpened, "a guarded host's page opened")
        #expect(SSHGuard.kept(host: host, paths: server.paths) == 2)
    }

    @Test func theGuardHoldsWhenTheShellReordersPATH() async throws {
        let server = try SSHTestServer()
        defer { server.cleanup() }
        let log = Log(file: server.paths.logFile)
        var outside = try Outside(server: server)
        // sh with a startup file that puts the folder with the real `open` first, as fish_user_paths does.
        let shell = server.dir.appendingPathComponent("zsh")
        let first = server.dir.appendingPathComponent("outside-path").path
        try "#!/bin/sh\nPATH='\(first)':\"$PATH\"\nexport PATH\nexec /bin/sh \"$@\"\n"
            .write(to: shell, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shell.path)
        var env = outside.environment
        env["SHELL"] = shell.path
        outside = Outside(environment: env, opened: outside.opened)

        let host = SSHTestServer.signInOpensHost
        try await SSHGuard.turnOn(host: host, paths: server.paths, log: log, shell: shell.path)
        _ = await outside.ssh(host, server: server)
        #expect(!outside.pageOpened, "the shell's PATH got the proxy to the real open")
        #expect(SSHGuard.kept(host: host, paths: server.paths) == 1)
    }

    @Test func aGuardedHostStillConnectsAndOtherHostsAreUntouched() async throws {
        let server = try SSHTestServer()
        defer { server.cleanup() }
        let log = Log(file: server.paths.logFile)
        let outside = try Outside(server: server)
        let host = SSHTestServer.proxiedHost
        let before = await proxyCommand(SSHTestServer.signInHost, server: server, environment: outside.environment)

        try await SSHGuard.turnOn(host: host, paths: server.paths, log: log, shell: "/bin/zsh")
        let result = await outside.ssh(host, server: server)
        #expect(result.ok, "\(result.stderr)")
        #expect(await outside.ssh(SSHTestServer.goodHost, server: server).ok)
        #expect(await proxyCommand(SSHTestServer.signInHost, server: server, environment: outside.environment) == before)
        #expect(await proxyCommand(SSHTestServer.goodHost, server: server, environment: outside.environment) == nil)
        // The hosts fwd lists are the same: the Include adds none.
        #expect(SSHConfig.hosts(configPath: server.paths.sshConfig).contains(host))
        #expect(!SSHConfig.hosts(configPath: server.paths.sshConfig).contains("originalhost"))
    }

    @Test func theExemptionGetsTheHostsOwnCommand() async throws {
        let server = try SSHTestServer()
        defer { server.cleanup() }
        let log = Log(file: server.paths.logFile)
        let outside = try Outside(server: server)
        let host = SSHTestServer.proxiedHost
        try await SSHGuard.turnOn(host: host, paths: server.paths, log: log, shell: "/bin/zsh")

        let standIn = SSHGuard.standInDir(host: host, paths: server.paths).path
        #expect(await proxyCommand(host, server: server, environment: outside.environment)
                == "env PATH=\"\(standIn):$PATH\" nc %h %p")
        var exempt = outside.environment
        exempt[SSHGuard.exemption] = "1"
        #expect(await proxyCommand(host, server: server, environment: exempt) == "nc %h %p")
        #expect(await SSHGuard.original(host: host, paths: server.paths) == .command("nc %h %p"))
    }

    @Test func fwdsOwnConnectionsSkipTheGuard() async throws {
        let server = try SSHTestServer()
        defer { server.cleanup() }
        let log = Log(file: server.paths.logFile)
        let outside = try Outside(server: server)
        let host = SSHTestServer.signInOpensHost
        try await SSHGuard.turnOn(host: host, paths: server.paths, log: log, shell: "/bin/zsh")

        // Nobody asked: fwd's own stand-in is the one that runs, and it stops for a click.
        let quiet = SSHConnection(host: host, paths: server.paths, log: log, connectTimeout: 1, signInTimeout: 4,
                                  environment: outside.environment)
        quiet.quietSignIn = true
        do {
            try await quiet.start()
            Issue.record("connected without a sign-in")
        } catch let error as ConnectionError {
            #expect(error == .needsAttention(ConnectionError.signInNeeded))
        }
        #expect(!outside.pageOpened)
        #expect(SSHGuard.kept(host: host, paths: server.paths) == 0, "fwd's own attempt went through the guard")

        // Someone clicked Sign In: the page opens.
        let clicked = SSHConnection(host: host, paths: server.paths, log: log, connectTimeout: 1, signInTimeout: 2,
                                    environment: outside.environment)
        do {
            try await clicked.start()
            Issue.record("connected without a sign-in")
        } catch let error as ConnectionError {
            #expect(error == .needsAttention(ConnectionError.signInTimedOut))
        }
        #expect(outside.pageOpened, "a clicked connection to a guarded host didn't open its page")
    }

    @Test func turningItOffPutsTheConfigBackExactly() async throws {
        let server = try SSHTestServer()
        defer { server.cleanup() }
        let log = Log(file: server.paths.logFile)
        let config = try String(contentsOf: server.paths.sshConfig, encoding: .utf8)

        try await SSHGuard.turnOn(host: SSHTestServer.proxiedHost, paths: server.paths, log: log, shell: "/bin/zsh")
        try await SSHGuard.turnOn(host: SSHTestServer.signInHost, paths: server.paths, log: log, shell: "/bin/zsh")
        let guarded = try String(contentsOf: server.paths.sshConfig, encoding: .utf8)
        #expect(guarded == SSHGuard.addingInclude(config, paths: server.paths), "the Include was added once")
        #expect(SSHGuard.guarded(paths: server.paths) == [SSHTestServer.proxiedHost, SSHTestServer.signInHost])

        try SSHGuard.turnOff(host: SSHTestServer.proxiedHost, paths: server.paths, log: log)
        #expect(SSHGuard.guarded(paths: server.paths) == [SSHTestServer.signInHost])
        #expect(try String(contentsOf: server.paths.sshConfig, encoding: .utf8) == guarded)

        try SSHGuard.turnOff(host: SSHTestServer.signInHost, paths: server.paths, log: log)
        #expect(try String(contentsOf: server.paths.sshConfig, encoding: .utf8) == config)
        #expect(!FileManager.default.fileExists(atPath: server.paths.guardFile.path))
        #expect(SSHGuard.guarded(paths: server.paths).isEmpty)
    }

    @Test func aHostItCantGuardLeavesTheConfigAlone() async throws {
        let server = try SSHTestServer()
        defer { server.cleanup() }
        let log = Log(file: server.paths.logFile)
        let config = try String(contentsOf: server.paths.sshConfig, encoding: .utf8)

        await #expect(throws: SSHGuard.Failure.noProxy(SSHTestServer.goodHost)) {
            try await SSHGuard.turnOn(host: SSHTestServer.goodHost, paths: server.paths, log: log, shell: "/bin/zsh")
        }
        await #expect(throws: SSHGuard.Failure.cantWrap(SSHTestServer.proxiedHost, shell: "nu")) {
            try await SSHGuard.turnOn(host: SSHTestServer.proxiedHost, paths: server.paths, log: log, shell: "/opt/bin/nu")
        }
        await #expect(throws: SSHGuard.Failure.hostName("pattern-*")) {
            try await SSHGuard.turnOn(host: "pattern-*", paths: server.paths, log: log, shell: "/bin/zsh")
        }
        #expect(try String(contentsOf: server.paths.sshConfig, encoding: .utf8) == config)
        #expect(!FileManager.default.fileExists(atPath: server.paths.guardFile.path))
    }

    @Test func theGuardFollowsAChangedProxyCommand() async throws {
        let server = try SSHTestServer()
        defer { server.cleanup() }
        let log = Log(file: server.paths.logFile)
        let outside = try Outside(server: server)
        let host = SSHTestServer.proxiedHost
        try await SSHGuard.turnOn(host: host, paths: server.paths, log: log, shell: "/bin/zsh")
        let standIn = SSHGuard.standInDir(host: host, paths: server.paths).path

        func rewriteConfig(_ from: String, _ to: String) throws {
            let text = try String(contentsOf: server.paths.sshConfig, encoding: .utf8)
            #expect(text.contains(from))
            try text.replacingOccurrences(of: from, with: to).write(to: server.paths.sshConfig, atomically: true, encoding: .utf8)
        }

        // Nothing changed: nothing rewritten.
        #expect(await SSHGuard.refresh(paths: server.paths, log: log, shell: "/bin/zsh") == [host])

        try rewriteConfig("ProxyCommand nc %h %p", "ProxyCommand nc -w 5 %h %p")
        #expect(await SSHGuard.refresh(paths: server.paths, log: log, shell: "/bin/zsh") == [host])
        #expect(await proxyCommand(host, server: server, environment: outside.environment)
                == "env PATH=\"\(standIn):$PATH\" nc -w 5 %h %p")

        // No proxy any more: the guard and the Include go.
        try rewriteConfig("  ProxyCommand nc -w 5 %h %p", "")
        #expect(await SSHGuard.refresh(paths: server.paths, log: log, shell: "/bin/zsh").isEmpty)
        let text = try String(contentsOf: server.paths.sshConfig, encoding: .utf8)
        #expect(!SSHGuard.hasInclude(text, paths: server.paths))
        #expect(!FileManager.default.fileExists(atPath: server.paths.guardFile.path))
        #expect(await outside.ssh(host, server: server).ok)
    }

    @Test func aSaveWhileFwdIsAskingSshIsKept() async throws {
        let server = try SSHTestServer()
        defer { server.cleanup() }
        let log = Log(file: server.paths.logFile)
        try await SSHGuard.turnOn(host: SSHTestServer.proxiedHost, paths: server.paths, log: log, shell: "/bin/zsh")
        // No proxy any more, and a Match that keeps `ssh -G` busy for a second.
        let text = try String(contentsOf: server.paths.sshConfig, encoding: .utf8)
            .replacingOccurrences(of: "ProxyCommand nc %h %p", with: "") + "\nMatch exec \"sleep 1\"\n"
        try text.write(to: server.paths.sshConfig, atomically: true, encoding: .utf8)
        let paths = server.paths
        async let guarded = SSHGuard.refresh(paths: paths, log: log, shell: "/bin/zsh")
        try await Task.sleep(nanoseconds: 300_000_000)
        try (text + "# saved meanwhile\n").write(to: paths.sshConfig, atomically: true, encoding: .utf8)
        #expect(await guarded.isEmpty)
        let after = try String(contentsOf: paths.sshConfig, encoding: .utf8)
        #expect(after.contains("# saved meanwhile"))
        #expect(!SSHGuard.hasInclude(after, paths: paths))
    }

    @Test func anIncludeTakenOutByHandMeansNoHostIsGuarded() async throws {
        let server = try SSHTestServer()
        defer { server.cleanup() }
        let log = Log(file: server.paths.logFile)
        let config = try String(contentsOf: server.paths.sshConfig, encoding: .utf8)
        try await SSHGuard.turnOn(host: SSHTestServer.proxiedHost, paths: server.paths, log: log, shell: "/bin/zsh")
        try config.write(to: server.paths.sshConfig, atomically: true, encoding: .utf8)

        #expect(SSHGuard.guarded(paths: server.paths).isEmpty)
        #expect(await SSHGuard.refresh(paths: server.paths, log: log, shell: "/bin/zsh").isEmpty)
        #expect(try String(contentsOf: server.paths.sshConfig, encoding: .utf8) == config, "fwd put the line back by itself")
        log.flush()
        #expect(try String(contentsOf: server.paths.logFile, encoding: .utf8).contains("no longer includes"))
    }

    @MainActor @Test func theAppAndTheCommandLineTurnItOnAndCountWhatItKept() async throws {
        let server = try SSHTestServer()
        defer { server.cleanup() }
        let outside = try Outside(server: server)
        let host = SSHTestServer.signInOpensHost
        let model = AppModel(paths: server.paths, power: FakePower(), makeConnection: { _ in FakeConnection() })
        await model.start(runTimer: false)
        let handler = ControlHandler(model: model, open: { _ in })
        func card() -> HostCard? { model.cards.first { $0.name == host } }
        try await eventually("the hosts to be listed") { card() != nil }
        #expect(card()?.guarded == false)

        let on = await handler.handle(ControlRequest(cmd: "guard", args: [host]))
        #expect(on.ok, "\(on.error ?? "")")
        #expect(on.message?.contains("is guarded") == true)
        #expect(card()?.guarded == true)
        let status = await handler.handle(ControlRequest(cmd: "status", args: [host]))
        #expect(status.hosts?.first?.guarded == true)

        _ = await outside.ssh(host, server: server)
        model.checkGuards()
        #expect(card()?.guardKept == 1)
        #expect(!outside.pageOpened)

        // A second launch finds it on and counts from nothing.
        let again = AppModel(paths: server.paths, power: FakePower(), makeConnection: { _ in FakeConnection() })
        await again.start(runTimer: false)
        try await eventually("the hosts to be listed") { again.cards.contains { $0.name == host } }
        #expect(again.cards.first { $0.name == host }?.guarded == true)
        #expect(again.cards.first { $0.name == host }?.guardKept == 0)

        let noProxy = await handler.handle(ControlRequest(cmd: "guard", args: [SSHTestServer.goodHost]))
        #expect(!noProxy.ok)
        #expect(noProxy.error?.contains("has no ProxyCommand") == true)
        // The refusal is in the log whichever way it was asked for, the panel included.
        do {
            try await model.setGuard(host: SSHTestServer.goodHost, on: true)
            Issue.record("guarded a host with no ProxyCommand")
        } catch {}
        model.log.flush()
        let written = try String(contentsOf: server.paths.logFile, encoding: .utf8)
        #expect(written.components(separatedBy: "guard: couldn't turn it on: \(SSHTestServer.goodHost) has no ProxyCommand").count == 3)
        // The exemption is never set for fwd as a whole: an editor it starts would inherit it.
        #expect(getenv(SSHGuard.exemption) == nil)
        #expect((await handler.handle(ControlRequest(cmd: "guard"))).exitCode == .usage)
        #expect((await handler.handle(ControlRequest(cmd: "guard", args: ["nope"]))).exitCode == .usage)

        let off = await handler.handle(ControlRequest(cmd: "guard", args: [host], off: true))
        #expect(off.ok, "\(off.error ?? "")")
        #expect(card()?.guarded == false)
        #expect(SSHGuard.guarded(paths: server.paths).isEmpty)
    }
}
