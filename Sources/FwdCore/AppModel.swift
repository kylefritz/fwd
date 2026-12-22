import Combine
import Foundation

public enum PillState: Equatable, Sendable {
    case off
    /// Host isn't connected yet; the host's own status explains why.
    case pending
    /// Forwarded, nothing listening on the remote yet.
    case waiting
    /// A server is listening on the remote port.
    case live
    /// Live, with a connection open through it right now.
    case active
    case blocked(String)
    case invalid(String)
}

/// One forwarded port under a wildcard entry.
public struct PillPort: Identifiable, Equatable, Sendable {
    public let remote: Int
    /// Nil when no laptop port could be found for it.
    public let local: Int?
    public let state: PillState
    public var id: Int { remote }
    public var openURL: URL? { local.map { ScreenSharing.url(remote: remote, local: $0) } }
}

/// One entry in a host's history, as the UI shows it.
public struct Pill: Identifiable, Equatable, Sendable {
    public let text: String
    public let on: Bool
    public let state: PillState
    public let isWildcard: Bool
    /// The laptop port to open in a browser, for a single-port entry that is up.
    public let local: Int?
    /// What to display: the entry text, or the real mapping if it was moved.
    public let label: String
    public let moved: Bool
    public let ports: [PillPort]
    /// The remote port of a single-port entry.
    public let remote: Int?
    public let name: String?
    /// Keeps the host connected while on.
    public let keep: Bool
    public var id: String { text }
    public var openURL: URL? {
        guard let remote, let local else { return nil }
        return ScreenSharing.url(remote: remote, local: local)
    }
    public var isScreenSharing: Bool { remote.map(ScreenSharing.vncPorts.contains) ?? false }
}

public struct ConfigPill: Identifiable, Equatable, Sendable {
    public let forward: ConfigForward
    public let status: ConfigForwardStatus
    /// The `# comment` after the forward in the ssh config, if any.
    public var note: String? = nil
    public var id: String { "\(forward.kind.rawValue)-\(forward.listenPort)-\(forward.target)" }
}

public struct HostCard: Identifiable, Equatable, Sendable {
    public let name: String
    public let state: HostState
    public let statusLine: String
    public let pills: [Pill]
    public let configPills: [ConfigPill]
    public let lastError: String?
    /// False when the host has history but is no longer in the ssh config.
    public let inConfig: Bool
    /// Whether the host's Screen Sharing port is listening, from the last
    /// scan. nil until fwd has scanned it.
    public var screenSharing: Bool? = nil
    /// Turned off: fwd won't connect it, and the panel lists it under Hidden hosts.
    public var off = false
    /// Another program keeps starting ssh to this host and fwd isn't
    /// connected to it, so those may each be opening a sign-in tab.
    public var outsideTries: OutsideTries? = nil
    /// Other programs' ssh to this host can't open its sign-in page (#36).
    public var guarded = false
    /// Sign-in pages the guard has kept from opening since fwd started.
    public var guardKept = 0
    public var id: String { name }

    public init(name: String, state: HostState, statusLine: String, pills: [Pill], configPills: [ConfigPill],
                lastError: String?, inConfig: Bool, screenSharing: Bool? = nil, off: Bool = false,
                outsideTries: OutsideTries? = nil, guarded: Bool = false, guardKept: Int = 0) {
        self.name = name
        self.state = state
        self.statusLine = statusLine
        self.pills = pills
        self.configPills = configPills
        self.lastError = lastError
        self.inConfig = inConfig
        self.screenSharing = screenSharing
        self.off = off
        self.outsideTries = outsideTries
        self.guarded = guarded
        self.guardKept = guardKept
    }

    /// Hosts with nothing to show are listed compactly instead of as a card.
    public var isProminent: Bool { !pills.isEmpty || !configPills.isEmpty }
}

/// ssh sessions to one host that something other than fwd keeps starting
/// through a proxy, none of them old enough to count as yours yet.
public struct OutsideTries: Equatable, Sendable {
    /// How many started in the last ten minutes.
    public let count: Int
    /// The programs above the latest one, nearest first. Empty when unknown.
    public let startedBy: String

    public init(count: Int, startedBy: String) {
        self.count = count
        self.startedBy = startedBy
    }
}

public enum OverallState: Equatable, Sendable {
    case idle
    case forwarding
    case attention
}

/// Whether forwards are open by name, on port 80.
public enum NamesState: Equatable, Sendable {
    case off
    case on
    /// Couldn't listen, with what to show.
    case failed(String)
}

public enum AppModelError: Error, CustomStringConvertible {
    case portsFileBroken
    case hostOff(String)

    public var description: String {
        switch self {
        case .portsFileBroken: return "ports.yaml has an error. Fix or delete it, then try again."
        case .hostOff(let host): return "\(host) is turned off. Turn it on under Hidden hosts first."
        }
    }
}

/// Everything the views show and every action they can take. Owns the
/// sessions, the files and the shared port allocator.
@MainActor
public final class AppModel: ObservableObject {
    @Published public private(set) var cards: [HostCard] = []
    /// Set while ports.yaml can't be parsed; the app keeps its last good state.
    @Published public private(set) var fileError: String?
    @Published public private(set) var sshConfigMissing = false
    /// ssh's own complaint when it can't parse the config, if any.
    @Published public private(set) var sshConfigError: String?
    @Published public private(set) var overall: OverallState = .idle
    @Published public private(set) var namesState: NamesState = .off

    public let paths: Paths
    public let log: Log
    public let store: Store
    public let allocator: PortAllocator
    /// The `fwd` commands run since launch and who ran them.
    public let commands = CommandLog()

    private let power: PowerEvents
    private let timing: Timing
    private let makeConnection: (String) -> Connection
    private let cleansLeftovers: Bool
    private let userSessions: () async -> UserSessions.Found
    private let busyPorts: (Int32) async -> Set<Int>
    private let namesPort: UInt16
    private var nameProxy: NameProxy?

    /// Hosts turned off in the panel, kept in state.yaml.
    private var offHosts: Set<String> = []
    /// Hosts you have your own ssh session to, from the last look.
    private var openSessions: Set<String> = []
    /// The too-new proxied ssh processes already counted for each host
    /// (lowercased), most recent last. More than the last one: with two
    /// running at once, the older shows again when the newer exits.
    private var countedNewcomers: [String: [Int32]] = [:]
    /// When each too-new proxied ssh to a host was first seen, and who
    /// started the latest. Something that retries ssh shows up here.
    private var outsideTries: [String: [Date]] = [:]
    private var outsideStarter: [String: String] = [:]
    static let outsideWindow: TimeInterval = 600
    /// This many in the window is a loop worth telling you about.
    static let outsideNoticeAt = 3
    private var lookingForSessions = false
    private var refreshingStatus = false
    /// Hosts whose sign-in page other programs' ssh can't open, and how many
    /// pages each guard has kept from opening since fwd started.
    private var guardedHosts: Set<String> = []
    private var guardKept: [String: Int] = [:]

    struct ScreenSharingUse {
        let port: String
        let started: Date
        var lastUsed: Date?
    }
    /// Screen Sharing entries the button turned on, by host.
    private var screenSharing: [String: ScreenSharingUse] = [:]

    private var file = PortsFile()
    private var sessions: [String: HostSession] = [:]
    private var configHosts: [String] = []
    private var configForwards: [String: [ConfigForward]] = [:]
    private var configNotes: [String: [SSHConfig.ForwardKey: String]] = [:]
    private var configStatus: [String: [ConfigForward: ConfigForwardStatus]] = [:]
    private var busy: [String: Set<Int>] = [:]

    private var portsStamp: Date?
    private var sshConfigStamp: [Date?] = []
    private var sshConfigWatched: [URL] = []
    private var visible = false
    private var ticks = 0
    private var timer: Timer?
    private var rebuildQueued = false
    private var forwardsLoad: Task<Void, Never>?

    public init(paths: Paths = .fromEnvironment(), power: PowerEvents, timing: Timing = Timing(),
                log: Log? = nil, makeConnection: ((String) -> Connection)? = nil,
                isPortFree: @escaping (Int) -> Bool = PortAllocator.systemIsFree,
                userSessions: (() async -> UserSessions.Found)? = nil,
                busyPorts: @escaping (Int32) async -> Set<Int> = TrafficSampler.busyPorts,
                namesPort: UInt16 = 80) {
        self.paths = paths
        self.namesPort = namesPort
        self.userSessions = userSessions ?? { await UserSessions.current(paths: paths) }
        self.busyPorts = busyPorts
        self.power = power
        self.timing = timing
        let log = log ?? Log(file: paths.logFile)
        self.log = log
        self.store = Store(paths: paths)
        self.allocator = PortAllocator(sticky: Store(paths: paths).loadSticky(), isFree: isPortFree)
        self.cleansLeftovers = (makeConnection == nil)
        self.makeConnection = makeConnection ?? { host in SSHConnection(host: host, paths: paths, log: log) }
        allocator.onStickyChange = { [weak self] in
            guard let self else { return }
            self.store.saveSticky(self.allocator.sticky)
        }
    }

    // MARK: Lifecycle

    /// Loads files and begins forwarding. `runTimer` is off in tests, which
    /// call `tick()` themselves.
    public func start(runTimer: Bool = true) async {
        log.write("fwd started")
        if cleansLeftovers { await SSHConnection.closeLeftovers(paths: paths, log: log) }
        power.onEvent = { [weak self] event in
            Task { @MainActor in await self?.handle(event) }
        }
        offHosts = store.loadOffHosts()
        if !offHosts.isEmpty { log.write("hosts turned off: \(offHosts.sorted().joined(separator: ", "))") }
        guardedHosts = SSHGuard.guarded(paths: paths)
        if !guardedHosts.isEmpty { log.write("guard: on for \(guardedHosts.sorted().joined(separator: ", "))") }
        for host in guardedHosts { SSHGuard.resetKept(host: host, paths: paths) }
        reloadSSHConfig()
        openSessions = await userSessions().sessions
        await reloadPorts(initial: true)
        if store.loadOpenByName() { await startNames() }
        if runTimer {
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in await self?.tick() }
            }
        }
    }

    public func shutdown() async {
        timer?.invalidate()
        forwardsLoad?.cancel()
        nameProxy?.stop()
        for session in sessions.values { await session.shutdown() }
        log.write("fwd stopped")
        log.flush()
    }

    private func handle(_ event: PowerEvent) async {
        log.write("event: \(event)")
        for session in sessions.values { await session.handle(event) }
    }

    /// Tells the model whether a panel or window is showing, so it only
    /// samples traffic and config-forward status while someone is looking.
    public func setVisible(_ visible: Bool) {
        self.visible = visible
        if visible {
            reloadSSHConfigIfChanged()
            Task { await refreshLiveStatus() }
        }
    }

    /// One second of housekeeping: pick up file edits, refresh live status.
    public func tick() async {
        ticks += 1
        if store.portsModified() != portsStamp { await reloadPorts(initial: false) }
        reloadSSHConfigIfChanged()
        if ticks % 2 == 0 { await refreshUserSessions() }
        if ticks % 2 == 0 { checkGuards() }
        if ticks % 5 == 0, !screenSharing.isEmpty { await checkScreenSharing() }
        if visible, ticks % 3 == 0 { await refreshLiveStatus() }
    }

    /// Looks for your own ssh sessions and tells each host whether it has one.
    /// Skipped while no host has a port on, since then nothing depends on it.
    func refreshUserSessions() async {
        guard !lookingForSessions else { return }
        guard sessions.values.contains(where: \.hasEnabledEntries) else {
            // Not looked at, so not trusted when a port is turned on later.
            openSessions = []
            countedNewcomers = [:]
            return
        }
        lookingForSessions = true
        defer { lookingForSessions = false }
        let found = await userSessions()
        openSessions = found.sessions
        // Said once per new ssh, so a retrying one shows up in the log without
        // a line every two seconds.
        let now = Date()
        for (host, session) in sessions where session.hasEnabledEntries {
            let key = host.lowercased()
            guard let newcomer = found.newcomers[key], countedNewcomers[key]?.contains(newcomer.pid) != true else { continue }
            countedNewcomers[key] = Array(((countedNewcomers[key] ?? []) + [newcomer.pid]).suffix(50))
            let by = newcomer.startedBy.isEmpty ? "" : ", started by \(newcomer.startedBy)"
            log.write("an ssh session goes through a proxy and just started\(by); "
                      + "counting it once it has lasted \(Int(UserSessions.proxiedSettle))s", host: host)
            var tries = (outsideTries[host] ?? []).filter { now.timeIntervalSince($0) < Self.outsideWindow }
            tries.append(now)
            outsideTries[host] = tries
            if !newcomer.startedBy.isEmpty { outsideStarter[host] = newcomer.startedBy }
            if tries.count == Self.outsideNoticeAt || tries.count % 10 == 0 {
                log.write("something else keeps starting ssh to this host: \(tries.count) in the last "
                          + "\(Int(Self.outsideWindow / 60)) minutes\(by). If the host wants a sign-in, each one "
                          + "can open a browser page. fwd doesn't open those", host: host)
            }
        }
        // The card's count grows with each new one and runs out with time.
        if !outsideTries.isEmpty { rebuild() }
        for (host, session) in sessions { await session.setUserSession(hasUserSession(host)) }
    }

    /// Counts the sign-in pages each guard has kept from opening, and says
    /// so in the log: the first three, then every tenth.
    func checkGuards() {
        var changed = false
        for host in guardedHosts {
            let now = SSHGuard.kept(host: host, paths: paths)
            let before = guardKept[host] ?? 0
            guard now != before else { continue }
            guardKept[host] = now
            changed = true
            guard now > before else { continue }
            if now <= 3 || now / 10 != before / 10 {
                log.write("guard: kept a sign-in page from opening for an ssh that something other than fwd started "
                          + "(\(now) since fwd started)", host: host)
            }
        }
        if changed { rebuild() }
    }

    /// Turns a host's guard on or off (#36). On, fwd's file gets a block
    /// for the host and the ssh config an Include line for that file, if
    /// it has none yet.
    public func setGuard(host: String, on: Bool) async throws {
        guard on != guardedHosts.contains(host) else { return }
        do {
            if on {
                try await SSHGuard.turnOn(host: host, paths: paths, log: log,
                                          shell: ProcessInfo.processInfo.environment["SHELL"])
                guardedHosts.insert(host)
            } else {
                try SSHGuard.turnOff(host: host, paths: paths, log: log)
                guardedHosts.remove(host)
            }
        } catch {
            // The panel and the command line both come through here, so
            // the log has the reason whichever was used.
            log.write("guard: couldn't turn it \(on ? "on" : "off"): \(error)", host: host)
            throw error
        }
        guardKept[host] = nil
        // fwd wrote the ssh config itself; don't read that as a hand edit.
        reloadSSHConfig()
        rebuild()
    }

    /// ssh matches host names case-insensitively, and so does this.
    private func hasUserSession(_ host: String) -> Bool { openSessions.contains(host.lowercased()) }

    // MARK: Files

    private func reloadPorts(initial: Bool) async {
        portsStamp = store.portsModified()
        do {
            let loaded = try store.loadPorts()
            if fileError != nil { log.write("ports.yaml is readable again") }
            fileError = nil
            if loaded != file || initial {
                if !initial { log.write("ports.yaml changed on disk; reloading") }
                file = loaded
                await apply()
            }
        } catch {
            let message = "\(error)".split(whereSeparator: \.isNewline).first.map(String.init) ?? "unreadable"
            if fileError != message { log.write("ports.yaml can't be read: \(message)") }
            fileError = message
            if initial { await apply() }
        }
        rebuild()
    }

    private func save() throws {
        guard fileError == nil else { throw AppModelError.portsFileBroken }
        try store.savePorts(file)
        portsStamp = store.portsModified()
    }

    /// Modification dates of the config, its Includes and their folders (a
    /// new file matching an Include glob changes its folder). Only stats the
    /// paths found at the last reload; parsing the Include tree every second
    /// would be wasteful.
    private func sshConfigStamps() -> [Date?] {
        sshConfigWatched.map {
            (try? FileManager.default.attributesOfItem(atPath: $0.path))?[.modificationDate] as? Date
        }
    }

    private func reloadSSHConfigIfChanged() {
        if sshConfigStamps() != sshConfigStamp { reloadSSHConfig() }
    }

    private func reloadSSHConfig() {
        let files = SSHConfig.files(configPath: paths.sshConfig)
        sshConfigWatched = [paths.sshConfig] + files + Set(files.map { $0.deletingLastPathComponent() }).sorted { $0.path < $1.path }
        sshConfigStamp = sshConfigStamps()
        sshConfigMissing = !FileManager.default.fileExists(atPath: paths.sshConfig.path)
        let hosts = SSHConfig.hosts(configPath: paths.sshConfig)
        if hosts != configHosts { log.write("ssh config: \(hosts.count) hosts") }
        configHosts = hosts
        configNotes = SSHConfig.forwardNotes(configPath: paths.sshConfig)
        queueRebuild()

        // `ssh -G` per host is slow for big configs, so it runs off to the side.
        forwardsLoad?.cancel()
        let paths = self.paths
        let log = self.log
        forwardsLoad = Task { [weak self] in
            let problem = await ConfigForwards.configProblem(paths: paths)
            if Task.isCancelled { return }
            self?.noteConfigProblem(problem)
            // A guarded host's ProxyCommand may be what changed.
            if !SSHGuard.read(paths: paths).isEmpty {
                let guarded = await SSHGuard.refresh(paths: paths, log: log,
                                                     shell: ProcessInfo.processInfo.environment["SHELL"])
                if Task.isCancelled { return }
                self?.noteGuarded(guarded)
            }
            var found: [String: [ConfigForward]] = [:]
            for host in hosts {
                if Task.isCancelled { return }
                let forwards = await ConfigForwards.load(host: host, paths: paths)
                if !forwards.isEmpty { found[host] = forwards }
            }
            if Task.isCancelled { return }
            guard let self else { return }
            self.configForwards = found
            await self.refreshLiveStatus()
        }
    }

    private func noteGuarded(_ hosts: Set<String>) {
        guard hosts != guardedHosts else { return }
        guardedHosts = hosts
        guardKept = guardKept.filter { hosts.contains($0.key) }
        rebuild()
    }

    private func noteConfigProblem(_ problem: String?) {
        if let problem, problem != sshConfigError { log.write("ssh config problem: \(problem)") }
        sshConfigError = problem
    }

    // MARK: Actions

    /// Adds `text` (a port pattern, optionally followed by a name) and turns
    /// it on. An entry that's already there is turned on, and renamed if a
    /// name was given. `unattended` marks a caller that may be a script (the
    /// command line): it won't restart a host that is waiting for a person.
    public func add(host: String, text: String, unattended: Bool = false) async throws {
        guard !offHosts.contains(host) else { throw AppModelError.hostOff(host) }
        let (portText, name) = EntryName.split(text)
        let pattern = try PortPattern.parse(portText)
        await syncFromDisk()
        var entries = file.hosts[host] ?? []
        if let index = entries.firstIndex(where: { $0.port == pattern.text }) {
            entries[index].on = true
            if let name { entries[index].name = name }
        } else {
            entries.append(Entry(port: pattern.text, on: true, name: name))
        }
        try await update(host: host, entries: entries)
        await sessions[host]?.connect(unattended: unattended)
    }

    /// Sets or clears (with an empty string) an entry's name.
    public func rename(host: String, text: String, to name: String) async throws {
        await syncFromDisk()
        var entries = file.hosts[host] ?? []
        guard let index = entries.firstIndex(where: { $0.port == text }) else { return }
        entries[index].name = EntryName.clean(name)
        try await update(host: host, entries: entries)
    }

    public func toggle(host: String, text: String) async throws {
        await syncFromDisk()
        var entries = file.hosts[host] ?? []
        guard let index = entries.firstIndex(where: { $0.port == text }) else { return }
        entries[index].on.toggle()
        let turnedOn = entries[index].on
        if !turnedOn {
            forget(host: host, text: text)
            if entries[index].port == screenSharing[host]?.port { screenSharing[host] = nil }
        }
        try await update(host: host, entries: entries)
        if turnedOn { await sessions[host]?.connect() }
    }

    /// Turns an entry on, whatever it is now. For requests that can arrive
    /// twice, where a toggle would turn it back off.
    public func turnOn(host: String, text: String) async throws {
        await syncFromDisk()
        var entries = file.hosts[host] ?? []
        guard let index = entries.firstIndex(where: { $0.port == text }), !entries[index].on else { return }
        entries[index].on = true
        try await update(host: host, entries: entries)
        await sessions[host]?.connect()
    }

    /// Marks an entry keep connected, or not.
    public func setKeep(host: String, text: String, keep: Bool) async throws {
        await syncFromDisk()
        var entries = file.hosts[host] ?? []
        guard let index = entries.firstIndex(where: { $0.port == text }) else { return }
        entries[index].keep = keep
        if keep, entries[index].port == screenSharing[host]?.port { screenSharing[host] = nil }
        try await update(host: host, entries: entries)
    }

    public func remove(host: String, text: String) async throws {
        await syncFromDisk()
        let entries = (file.hosts[host] ?? []).filter { $0.port != text }
        forget(host: host, text: text)
        try await update(host: host, entries: entries)
    }

    public func clearAll(host: String) async throws {
        await syncFromDisk()
        allocator.forget(keyPrefix: "\(host)|")
        try await update(host: host, entries: [])
    }

    public func turnAllOff() async throws {
        await syncFromDisk()
        guard fileError == nil else { throw AppModelError.portsFileBroken }
        // A host that is turned off keeps its ports as they are, for when
        // it comes back.
        for (host, entries) in file.hosts where !offHosts.contains(host) {
            var off = entries
            for i in off.indices { off[i].on = false }
            file.hosts[host] = off
            allocator.forget(keyPrefix: "\(host)|")
        }
        try save()
        log.write("turned all off")
        screenSharing = [:]
        await apply()
    }

    /// Makes sure the host's Screen Sharing port is forwarded, adding or
    /// turning on its entry, and returns the `vnc://` URL once it's up.
    public func screenSharingURL(host: String, timeout: Double = 30) async throws -> URL {
        await syncFromDisk()
        // Only a forward this click turns on is turned off again afterwards;
        // one you had on already is yours.
        let turningOn = screenSharingEntry(host)?.on != true
        if let existing = screenSharingEntry(host) {
            if !existing.on { try await toggle(host: host, text: existing.port) }
        } else {
            try await add(host: host, text: "\(ScreenSharing.entryText) \(ScreenSharing.entryName)")
        }
        await sessions[host]?.connect()
        do {
            return try await waitForScreenSharing(host: host, timeout: timeout, track: turningOn)
        } catch {
            // Nothing to look at: put back what the click turned on.
            if turningOn, let entry = screenSharingEntry(host), entry.on, !entry.keep {
                try? await toggle(host: host, text: entry.port)
            }
            throw error
        }
    }

    private func waitForScreenSharing(host: String, timeout: Double, track: Bool) async throws -> URL {
        let user = await ScreenSharing.user(host: host, paths: paths)
        let remote = ScreenSharing.remotePort
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let session = sessions[host] {
                if case .needsAttention(let message) = session.state {
                    throw ScreenSharingError.hostProblem(message)
                }
                if let reason = session.blocked[remote] { throw ScreenSharingError.blocked(reason) }
                // The scan runs before forwards are added, so by now it has
                // answered whether anything listens on 5900.
                if session.state == .connected, let forward = session.active[remote] {
                    if let listening = session.listening, !listening.contains(remote) {
                        throw ScreenSharingError.notSharing(host)
                    }
                    log.write("opening Screen Sharing on localhost:\(forward.local)", host: host)
                    if track, let entry = screenSharingEntry(host), !entry.keep {
                        screenSharing[host] = ScreenSharingUse(port: entry.port, started: Date())
                    }
                    return ScreenSharing.url(local: forward.local, user: user)
                }
            }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        throw ScreenSharingError.timedOut(host)
    }

    /// The host's single-port entry for remote 5900, if it has one.
    private func screenSharingEntry(_ host: String) -> Entry? {
        (file.hosts[host] ?? []).first {
            guard let pattern = try? PortPattern.parse($0.port) else { return false }
            return !pattern.isWildcard && pattern.remoteRange.lowerBound == ScreenSharing.remotePort
        }
    }

    /// The directories open in `host`'s herdr. Uses fwd's connection when
    /// there is one; otherwise a one-off ssh, as VS Code is about to make its
    /// own connection anyway. Logs each step, since what herdr reports on a
    /// remote can't be seen from here.
    public func herdrDirectories(host: String) async -> Herdr.Listing {
        let started = Date()
        func elapsed() -> String { "\(Int(Date().timeIntervalSince(started) * 1000))ms" }
        guard let script = try? Herdr.loadScript() else {
            log.write("herdr: the check script is missing from fwd", host: host)
            return .failed("fwd's herdr check is missing. Reinstall fwd.")
        }
        let command = Herdr.command(script: script)
        var output: String?
        var stderr = ""
        do {
            if let live = try await sessions[host]?.runIfConnected(command) {
                log.write("herdr: asked over fwd's connection (\(elapsed()), \(live.utf8.count) bytes)", host: host)
                output = live
            }
        } catch {
            // The link dropped, or the check hung past the timeout.
            let message = (error as? ConnectionError)?.message ?? "\(error)"
            log.write("herdr: asking over fwd's connection failed after \(elapsed()): \(message); trying a one-off ssh", host: host)
        }
        if output == nil {
            log.write("herdr: asking with a one-off ssh", host: host)
            // ControlMaster=no with a control path in fwd's socket folder:
            // ssh finds no master there and connects directly, a
            // ControlMaster in the user's config can't leave one behind, and
            // UserSessions doesn't mistake this ssh for the user's own.
            let controlPath = paths.socketDir.appendingPathComponent("herdr-check").path
            let result = await Shell.run(SSHConnection.sshPath, SSHConnection.baseOptions(paths: paths)
                + ["-o", "ConnectTimeout=8", "-o", "ControlMaster=no", "-o", "ControlPath=\(controlPath)",
                   "--", host, command], timeout: 20)
            if result.status == -1 {
                log.write("herdr: the one-off ssh timed out after \(elapsed())", host: host)
                return .failed("\(host) didn't answer within 20 seconds.")
            }
            guard result.ok else {
                let message = SSHConnection.classify(stderr: result.stderr).message
                log.write("herdr: the one-off ssh failed after \(elapsed()): \(message)", host: host)
                return .failed("Couldn't reach \(host): \(message)")
            }
            log.write("herdr: one-off ssh answered (\(elapsed()), \(result.stdout.utf8.count) bytes)", host: host)
            output = result.stdout
            stderr = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let answer = Herdr.read(output ?? "")
        log.write("herdr: \(answer.details)", host: host)
        // Why the script printed nothing useful (no base64, say) is on stderr.
        if case .failed = answer.listing, !stderr.isEmpty {
            log.write("herdr: the host also said: \(stderr.prefix(300))", host: host)
        }
        return answer.listing
    }

    /// Turns a whole host off, or back on. Off, fwd drops its connection and
    /// won't connect it for any reason; its ports and their settings stay as
    /// they are for when it comes back.
    public func setHostOff(host: String, off: Bool) async {
        guard off != offHosts.contains(host) else { return }
        if off { offHosts.insert(host) } else { offHosts.remove(host) }
        store.saveOffHosts(offHosts)
        if off { screenSharing[host] = nil }
        if let session = sessions[host] {
            await session.setOff(off)
        } else {
            // No ports, so no session to say it.
            log.write(off ? "turned off" : "turned on", host: host)
        }
        rebuild()
    }

    /// The Retry and Connect buttons.
    public func connect(host: String) async {
        await sessions[host]?.connect()
    }

    // MARK: Forwards by name

    public var addressBook: AddressBook { AddressBook(cards: cards) }

    /// The setting, which stays on when port 80 was busy at launch, so the
    /// next launch tries again.
    public var openByNameSaved: Bool { store.loadOpenByName() }

    /// The switch in the Open Forwards by Name window. Turning on only sticks
    /// if fwd gets the port.
    public func setOpenByName(_ on: Bool) async {
        if on {
            await startNames()
            if namesState == .on { store.saveOpenByName(true) }
        } else {
            nameProxy?.stop()
            nameProxy = nil
            namesState = .off
            store.saveOpenByName(false)
            log.write("names: off")
        }
    }

    private func startNames() async {
        guard namesState != .on else { return }
        let proxy = NameProxy(port: namesPort, log: log, handler: NameProxy.Handler(
            route: { [weak self] header in
                await self?.routeName(header) ?? .page(.unknown(header))
            },
            perform: { [weak self] action, route in
                await self?.performName(action, route)
            }))
        proxy.onFailure = { [weak self] reason in
            Task { @MainActor in self?.namesFailed(reason) }
        }
        do {
            try await proxy.start()
            nameProxy = proxy
            namesState = .on
            log.write("names: listening on port \(namesPort), \(addressBook.addresses.count) addresses")
        } catch NameProxy.StartError.portInUse {
            let holder = await NameProxy.holder(ofPort: namesPort)
            log.write("names: port \(namesPort) is in use by \(holder ?? "something fwd can't see")")
            namesState = .failed("Port \(namesPort) is in use\(holder.map { " by \($0)" } ?? ""), so fwd can't listen there.")
        } catch {
            log.write("names: couldn't listen on port \(namesPort): \(error)")
            namesState = .failed("fwd couldn't listen on port \(namesPort): \(error)")
        }
    }

    private func namesFailed(_ reason: String) {
        log.write("names: stopped listening: \(reason)")
        nameProxy = nil
        namesState = .failed("fwd stopped listening on port \(namesPort): \(reason)")
    }

    private func routeName(_ header: String) -> NameRoute {
        rebuild()
        return addressBook.route(hostHeader: header)
    }

    /// A click on one of the proxy's pages. Only does what that page offered,
    /// in case the forward's state moved on since it was drawn.
    private func performName(_ action: NameAction, _ route: NameRoute) async {
        guard case .page(.down(let forward)) = route else { return }
        switch (action, forward.status) {
        case (.connect, .notConnected):
            await connect(host: forward.host)
        case (.turnOn, .off):
            do {
                try await turnOn(host: forward.host, text: forward.text)
            } catch {
                log.write("names: couldn't turn \(forward.text) on: \(error)", host: forward.host)
            }
        default:
            log.write("names: \(action) on \(forward.address) ignored: already \(forward.status)", host: forward.host)
        }
    }

    /// Turns a Screen Sharing entry the button turned on back off once the
    /// viewer has gone: no connection through it for a while after one was
    /// seen, or none at all for longer. A kept entry is left alone.
    func checkScreenSharing() async {
        let now = Date()
        for (host, use) in screenSharing {
            var use = use
            let session = sessions[host]
            if let session, session.state == .connected, let pid = session.masterPID,
               let forward = session.active[ScreenSharing.remotePort],
               await busyPorts(pid).contains(forward.local) {
                use.lastUsed = now
            }
            let idleFor = now.timeIntervalSince(use.lastUsed ?? use.started)
            let limit = use.lastUsed == nil ? timing.screenSharingUnused : timing.screenSharingIdle
            guard screenSharing[host] != nil else { continue }
            guard idleFor >= limit else {
                screenSharing[host] = use
                continue
            }
            screenSharing[host] = nil
            await syncFromDisk()
            guard var entries = file.hosts[host],
                  let index = entries.firstIndex(where: { $0.port == use.port && $0.on && !$0.keep }) else { continue }
            log.write("Screen Sharing not in use; turning \(use.port) off", host: host)
            entries[index].on = false
            try? await update(host: host, entries: entries)
        }
    }

    private func forget(host: String, text: String) {
        allocator.forget(keyPrefix: "\(host)|\(text)|")
    }

    /// A hand edit made a moment ago may not have been noticed yet. Load it
    /// before changing anything, so an action never overwrites it.
    private func syncFromDisk() async {
        if store.portsModified() != portsStamp { await reloadPorts(initial: false) }
    }

    private func update(host: String, entries: [Entry]) async throws {
        guard fileError == nil else { throw AppModelError.portsFileBroken }
        let previous = file
        // Losing the last kept port (unchecked, turned off or removed) counts
        // as a click, so the host's other forwards don't drop mid-use.
        func keeps(_ list: [Entry]?) -> Bool { list?.contains { $0.on && $0.keep } ?? false }
        if keeps(file.hosts[host]), !keeps(entries) { sessions[host]?.holdWhileConnected() }
        if entries.isEmpty { file.hosts[host] = nil } else { file.hosts[host] = entries }
        do {
            try save()
        } catch {
            file = previous
            throw error
        }
        let described = entries.map { "\($0.port)\($0.on ? "" : " (off)")\($0.keep ? " (keep)" : "")" }
        log.write("entries now: \(described.joined(separator: ", "))", host: host)
        await apply()
    }

    /// Pushes the desired entries into the sessions.
    private func apply() async {
        // Each step awaits, and another action can change `file` meanwhile,
        // so read the current entries at every step instead of a snapshot.
        for host in Array(file.hosts.keys) {
            guard let entries = file.hosts[host] else { continue }
            let session = session(for: host)
            await session.setOff(offHosts.contains(host))
            await session.setUserSession(hasUserSession(host))
            await session.setEntries(entries)
        }
        for (host, session) in sessions where file.hosts[host] == nil {
            guard file.hosts[host] == nil else { continue }
            await session.setEntries([])
        }
        rebuild()
    }

    private func session(for host: String) -> HostSession {
        if let existing = sessions[host] { return existing }
        let make = makeConnection
        let session = HostSession(host: host, makeConnection: { make(host) }, allocator: allocator,
                                  power: power, timing: timing, log: log)
        session.onChange = { [weak self] in self?.queueRebuild() }
        sessions[host] = session
        return session
    }

    // MARK: Live status

    private func refreshLiveStatus() async {
        // A slow pass isn't joined by a second one.
        guard !refreshingStatus else { return }
        refreshingStatus = true
        defer { refreshingStatus = false }
        let masters = Set(sessions.values.compactMap(\.masterPID))
        let ports = Set(configForwards.values.joined().filter { $0.kind == .local }.map(\.listenPort))
        let local = await ConfigForwards.localStatuses(ports: ports, fwdMasters: masters)
        var status: [String: [ConfigForward: ConfigForwardStatus]] = [:]
        for (host, forwards) in configForwards {
            for forward in forwards {
                switch forward.kind {
                case .local:
                    status[host, default: [:]][forward] = local[forward.listenPort] ?? .notForwarded
                case .remote:
                    if let session = sessions[host], session.state == .connected, let listening = session.listening {
                        status[host, default: [:]][forward] = listening.contains(forward.listenPort) ? .on : .notForwarded
                    } else {
                        status[host, default: [:]][forward] = .unknown
                    }
                }
            }
        }
        configStatus = status

        var nowBusy: [String: Set<Int>] = [:]
        for (host, session) in sessions where session.state == .connected {
            if let pid = session.masterPID, !session.active.isEmpty {
                nowBusy[host] = await busyPorts(pid)
            }
        }
        busy = nowBusy
        rebuild()
    }

    // MARK: Building what the views show

    private func queueRebuild() {
        guard !rebuildQueued else { return }
        rebuildQueued = true
        Task { @MainActor in
            self.rebuildQueued = false
            self.rebuild()
        }
    }

    private func rebuild() {
        var names = configHosts
        for host in file.hosts.keys.sorted() where !names.contains(host) { names.append(host) }
        let inConfig = Set(configHosts)

        var built = names.map { name -> HostCard in
            let session = sessions[name]
            // A host with no ports has no session to say it's off.
            let state = offHosts.contains(name) ? HostState.off : (session?.state ?? .idle)
            let pills = Self.displayOrder(file.hosts[name] ?? []).map { pill(for: $0, host: name, session: session) }
            let configPills = Self.configDisplayOrder(configForwards[name] ?? []).map {
                let key = SSHConfig.ForwardKey(kind: $0.kind, listenPort: $0.listenPort)
                return ConfigPill(forward: $0, status: configStatus[name]?[$0] ?? .unknown,
                                  note: configNotes[name]?[key] ?? configNotes["*"]?[key])
            }
            return HostCard(name: name, state: state,
                            statusLine: statusLine(state, session: session),
                            pills: pills, configPills: configPills,
                            lastError: session?.lastError, inConfig: inConfig.contains(name),
                            screenSharing: session?.listening.map { $0.contains(ScreenSharing.remotePort) },
                            off: offHosts.contains(name),
                            outsideTries: outsideNotice(name, state: state),
                            guarded: guardedHosts.contains(name), guardKept: guardKept[name] ?? 0)
        }
        // Hosts in use first, in config order; the stable sort keeps that order.
        built.sort { rank($0) < rank($1) }
        if built != cards { cards = built }

        let states = sessions.values.map(\.state)
        let newOverall: OverallState
        if fileError != nil || built.contains(where: { $0.outsideTries != nil && !$0.guarded }) || states.contains(where: {
            if case .needsAttention = $0 { return true }
            return $0 == .retrying || $0 == .connecting
        }) {
            newOverall = .attention
        } else if states.contains(.connected) {
            newOverall = .forwarding
        } else {
            newOverall = .idle
        }
        if newOverall != overall { overall = newOverall }
    }

    /// What to say about other programs retrying ssh to `host`, or nil when
    /// there's no loop to speak of. Nothing while fwd is connected (the
    /// host isn't asking for a sign-in then) or the host is off.
    private func outsideNotice(_ host: String, state: HostState) -> OutsideTries? {
        guard state != .connected, state != .off, state != .idle, let tries = outsideTries[host] else { return nil }
        let now = Date()
        let recent = tries.filter { now.timeIntervalSince($0) < Self.outsideWindow }
        if recent.count != tries.count { outsideTries[host] = recent.isEmpty ? nil : recent }
        guard recent.count >= Self.outsideNoticeAt else { return nil }
        // A shell inside a shell inside a shell reads as one on the card.
        var names: [Substring] = []
        for name in (outsideStarter[host] ?? "").split(separator: " ← ") where names.last != name { names.append(name) }
        return OutsideTries(count: recent.count, startedBy: names.joined(separator: " ← "))
    }

    /// How a card lists its ports: on before off, each by remote port (a range
    /// by where it starts), then anything that doesn't parse. ports.yaml keeps
    /// its own order.
    static func displayOrder(_ entries: [Entry]) -> [Entry] {
        func key(_ entry: Entry) -> (Int, Int, String) {
            guard let pattern = try? PortPattern.parse(entry.port) else { return (2, 0, entry.port) }
            return (entry.on ? 0 : 1, pattern.remoteRange.lowerBound, entry.port)
        }
        return entries.sorted { key($0) < key($1) }
    }

    /// How a card lists ssh_config forwards: by listening port, local before
    /// remote on a tie. ssh_config order isn't meaningful to read.
    static func configDisplayOrder(_ forwards: [ConfigForward]) -> [ConfigForward] {
        forwards.sorted { ($0.listenPort, $0.kind.rawValue) < ($1.listenPort, $1.kind.rawValue) }
    }

    private func rank(_ card: HostCard) -> Int {
        if !card.pills.isEmpty { return 0 }
        if !card.configPills.isEmpty { return 1 }
        return 2
    }

    private func statusLine(_ state: HostState, session: HostSession?) -> String {
        switch state {
        case .idle: return ""
        case .standby: return "Not connected · starts when you ssh in"
        case .connecting: return "Connecting…"
        case .connected:
            let count = session?.active.count ?? 0
            return count == 0 ? "Connected" : "Connected · \(count) forwarded"
        case .retrying:
            return "Reconnecting…" + (session?.lastError.map { " \($0)" } ?? "")
        case .paused(let why): return "Paused (\(why))"
        case .needsAttention(let message): return message
        case .off: return "Turned off"
        }
    }

    private func portState(remote: Int, local: Int, host: String, session: HostSession) -> PillState {
        guard session.listening?.contains(remote) == true else { return .waiting }
        return busy[host]?.contains(local) == true ? .active : .live
    }

    private func pill(for entry: Entry, host: String, session: HostSession?) -> Pill {
        var remote: Int?
        func make(_ state: PillState, wildcard: Bool = false, local: Int? = nil, label: String? = nil,
                  moved: Bool = false, ports: [PillPort] = []) -> Pill {
            Pill(text: entry.port, on: entry.on, state: state, isWildcard: wildcard, local: local,
                 label: label ?? entry.port, moved: moved, ports: ports, remote: remote, name: entry.name, keep: entry.keep)
        }
        let pattern: PortPattern
        do {
            pattern = try PortPattern.parse(entry.port)
        } catch {
            return make(.invalid("\(error)"))
        }
        remote = pattern.isWildcard ? nil : pattern.remoteRange.lowerBound
        guard entry.on else { return make(.off, wildcard: pattern.isWildcard) }
        guard let session, session.state == .connected else {
            return make(.pending, wildcard: pattern.isWildcard)
        }

        if pattern.isWildcard {
            if session.scanUnavailable {
                return make(.blocked("Can't scan this host for listening ports"), wildcard: true)
            }
            var ports = session.active.values
                .filter { $0.entry == pattern.text }
                .map { PillPort(remote: $0.remote, local: $0.local,
                                state: portState(remote: $0.remote, local: $0.local, host: host, session: session)) }
            for (remote, reason) in session.blocked
            where pattern.remoteRange.contains(remote) && session.active[remote] == nil {
                ports.append(PillPort(remote: remote, local: nil, state: .blocked(reason)))
            }
            ports.sort { $0.remote < $1.remote }
            let up = ports.filter { $0.local != nil }
            let state: PillState
            if ports.isEmpty {
                state = .waiting
            } else if up.isEmpty, case .blocked(let reason)? = ports.first?.state {
                state = .blocked(reason)
            } else {
                state = up.contains { $0.state == .active } ? .active : .live
            }
            return make(state, wildcard: true, ports: ports)
        }

        let remotePort = pattern.remoteRange.lowerBound
        if let reason = session.blocked[remotePort] { return make(.blocked(reason)) }
        guard let forward = session.active[remotePort] else { return make(.pending) }
        guard forward.entry == pattern.text else {
            return make(.blocked("Remote \(remotePort) is already forwarded by \(forward.entry)"))
        }
        let wanted = pattern.laptopPort(for: remotePort)
        let moved = forward.local != wanted
        let label = (forward.local == remotePort) ? "\(remotePort)" : "\(remotePort) → \(forward.local)"
        return make(portState(remote: remotePort, local: forward.local, host: host, session: session),
                    local: forward.local, label: label, moved: moved)
    }
}
