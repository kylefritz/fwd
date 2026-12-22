import Foundation

/// Keeps other programs' ssh from opening a host's sign-in page (#36).
///
/// fwd never opens a sign-in page by itself, but anything else that runs
/// `ssh <host>` in the background (a terminal multiplexer checking a saved
/// machine, an editor's remote extension) runs the host's ProxyCommand, and a
/// sign-in proxy like cloudflared then opens a browser tab each time. The only
/// place every one of those passes through is the ssh config, so a guarded
/// host gets a block there that runs its own ProxyCommand with a do-nothing
/// `open` first on PATH, the way `QuietProxy` does for fwd's quiet attempts.
///
/// The user's own `Host` blocks aren't edited. fwd adds one `Include` line at
/// the top of the config, naming a file it owns; ssh keeps the first value it
/// reads for an option, so a block there wins over the host's own. Each block
/// is skipped when `FWD_UNGUARDED` is set. fwd sets that only on the ssh that
/// connects a host and the ones that read its real ProxyCommand, so its Sign
/// In button still opens the page. It is never set for fwd as a whole: a
/// program fwd starts (an editor, say) would inherit it and get past the guard.
public enum SSHGuard {
    /// Set in the environment of an ssh that may open the sign-in page.
    public static let exemption = "FWD_UNGUARDED"

    /// What another program's ssh sees: fwd's own environment without the exemption.
    static func outsideEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var env = env
        env[exemption] = nil
        return env
    }

    /// One guarded host and the ProxyCommand its own config gives it.
    public struct Entry: Equatable, Sendable {
        public let host: String
        public let command: String

        public init(host: String, command: String) {
            self.host = host
            self.command = command
        }
    }

    public enum Failure: Error, Equatable, CustomStringConvertible {
        case hostName(String)
        case noProxy(String)
        case cantWrap(String, shell: String)
        case unreadable(String, why: String)
        case didntTake(String)

        public var description: String {
            switch self {
            case .hostName(let host):
                return "fwd can't guard \"\(host)\": its name has characters an ssh config pattern would read specially."
            case .noProxy(let host):
                return "\(host) has no ProxyCommand in your ssh config, so there is no sign-in page to keep from opening."
            case .cantWrap(let host, let shell):
                return "fwd can't guard \(host): its ProxyCommand is more than one program (a pipeline, or a shell word "
                    + "like exec), your shell (\(shell)) isn't one fwd knows, or fwd's folder name needs quoting."
            case .unreadable(let host, let why):
                return "fwd couldn't read \(host)'s ssh config (\(why)), so it left the config alone."
            case .didntTake(let host):
                return "fwd added the guard for \(host) but ssh still runs the host's own ProxyCommand, so fwd took "
                    + "the guard back out. Something earlier in the ssh config may set ProxyCommand first."
            }
        }
    }

    // MARK: The file fwd owns

    static let header = """
        # Written by fwd, which rewrites this file: edits here are lost.
        #
        # Each block runs a host's own ProxyCommand with a do-nothing `open` first
        # on PATH, so an ssh that another program starts can't open the host's
        # sign-in page in your browser. fwd's Sign In button still opens it, and
        # so does an ssh run with \(exemption)=1.
        #
        # Turn a host's guard off in fwd (the host's ••• menu), or: fwd guard <host> --off

        """

    /// Letters, digits, dots, dashes and underscores: nothing `Match` reads
    /// as a pattern or a list, and nothing a path or a shell reads specially.
    static func isPlainHost(_ host: String) -> Bool {
        !host.isEmpty && !host.hasPrefix("-") && !host.hasPrefix(".") && host.unicodeScalars.allSatisfy {
            ($0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0))) || "._-".unicodeScalars.contains($0)
        }
    }

    static func standInDir(host: String, paths: Paths) -> URL {
        paths.guardDir.appendingPathComponent(host)
    }

    /// What goes in front of the host's command.
    static func prefix(standIn: String) -> String { "env PATH=\"\(standIn):$PATH\" " }

    static func render(_ entries: [Entry], paths: Paths) -> String {
        var text = header
        for entry in entries {
            let standIn = standInDir(host: entry.host, paths: paths).path
            text += "\nMatch originalhost \(entry.host) !exec \"printenv \(exemption)\"\n"
            text += "  ProxyCommand \(prefix(standIn: standIn))\(entry.command)\n"
        }
        return text
    }

    /// The hosts in a guard file and the commands they had when it was written.
    static func parse(_ text: String) -> [Entry] {
        var entries: [Entry] = []
        var host: String?
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("Match originalhost ") {
                host = line.split(separator: " ").dropFirst(2).first.map(String.init)
            } else if line.hasPrefix("ProxyCommand env PATH=\""), let name = host,
                      let end = line.range(of: ":$PATH\" ") {
                entries.append(Entry(host: name, command: String(line[end.upperBound...])))
                host = nil
            }
        }
        return entries
    }

    static func read(paths: Paths) -> [Entry] {
        guard let text = try? String(contentsOf: paths.guardFile, encoding: .utf8) else { return [] }
        return parse(text)
    }

    private static func write(_ entries: [Entry], paths: Paths) throws {
        try FileManager.default.createDirectory(at: paths.configDir, withIntermediateDirectories: true)
        try render(entries, paths: paths).write(to: paths.guardFile, atomically: true, encoding: .utf8)
        // ssh refuses a config file other accounts can write to.
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: paths.guardFile.path)
    }

    // MARK: The line in the user's config

    static let includeNote = "# fwd's guard: fwd adds and removes this line and the next. The file says what it does."

    static func includeLine(paths: Paths) -> String { "Include \"\(paths.guardFile.path)\"" }

    /// A path ssh reads as written inside double quotes: no quote, and none of
    /// the characters `Include` expands (a glob, a leading `~`).
    static func isPlainIncludePath(_ path: String) -> Bool {
        path.hasPrefix("/") && !path.contains { "\"*?[]{}\\\n".contains($0) }
    }

    static func hasInclude(_ config: String, paths: Paths) -> Bool {
        config.split(whereSeparator: \.isNewline).contains { line in
            let tokens = SSHConfig.tokenize(String(line))
            return tokens.count == 2 && tokens[0].lowercased() == "include" && tokens[1] == paths.guardFile.path
        }
    }

    /// The config with the Include first, where it applies to every host
    /// and is read before any of the user's own blocks.
    static func addingInclude(_ config: String, paths: Paths) -> String {
        "\(includeNote)\n\(includeLine(paths: paths))\n\n" + config
    }

    /// The config as it was before `addingInclude`.
    static func removingInclude(_ config: String, paths: Paths) -> String {
        var lines = config.components(separatedBy: "\n")
        guard let index = lines.firstIndex(where: { line in
            let tokens = SSHConfig.tokenize(line)
            return tokens.count == 2 && tokens[0].lowercased() == "include" && tokens[1] == paths.guardFile.path
        }) else { return config }
        var range = index...index
        if index > 0, lines[index - 1] == includeNote { range = (index - 1)...index }
        // The blank line `addingInclude` put after it.
        if range.upperBound + 1 < lines.count, lines[range.upperBound + 1].isEmpty {
            range = range.lowerBound...(range.upperBound + 1)
        }
        lines.removeSubrange(range)
        return lines.joined(separator: "\n")
    }

    /// Writes in place, so the file keeps its permissions and a symlinked
    /// config stays a symlink.
    private static func overwrite(_ url: URL, with text: String) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data(text.utf8))
    }

    // MARK: The stand-in

    /// A do-nothing `open` for the host's guarded ssh sessions. It adds a
    /// byte to `asked` each time it runs, so fwd can count the pages it kept
    /// from opening. The URL holds a sign-in token, so it isn't kept.
    private static func makeStandIn(host: String, paths: Paths) throws {
        let dir = standInDir(host: host, paths: paths)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let asked = dir.appendingPathComponent("asked").path
        let quoted = "'" + asked.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let script = "#!/bin/sh\n# fwd's guard for \(host): see SSHGuard.swift in fwd.\nprintf . >> \(quoted)\nexit 0\n"
        let file = dir.appendingPathComponent("open")
        try script.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
    }

    /// How many times the host's stand-in has run since `resetKept`.
    public static func kept(host: String, paths: Paths) -> Int {
        let asked = standInDir(host: host, paths: paths).appendingPathComponent("asked").path
        return ((try? FileManager.default.attributesOfItem(atPath: asked))?[.size] as? NSNumber)?.intValue ?? 0
    }

    public static func resetKept(host: String, paths: Paths) {
        try? FileManager.default.removeItem(at: standInDir(host: host, paths: paths).appendingPathComponent("asked"))
    }

    // MARK: Asking ssh

    public enum Original: Equatable, Sendable {
        /// The ProxyCommand the host's own config gives it, or nil for none.
        case command(String?)
        case unreadable(String)
    }

    /// The host's ProxyCommand with the guard skipped.
    static func original(host: String, paths: Paths) async -> Original {
        var env = ProcessInfo.processInfo.environment
        env[exemption] = "1"
        let result = await Shell.run(SSHConnection.sshPath, SSHConnection.baseOptions(paths: paths) + ["-G", "--", host],
                                     timeout: 5, environment: env)
        guard result.ok else {
            return .unreadable(result.status == -1 ? "ssh -G timed out"
                               : SSHConnection.lastLine(result.stderr.isEmpty ? "exit \(result.status)" : result.stderr))
        }
        return .command(QuietProxy.command(sshG: result.stdout))
    }

    /// Whether an ssh another program starts gets the guarded command.
    static func takes(host: String, paths: Paths) async -> Bool {
        let result = await Shell.run(SSHConnection.sshPath, SSHConnection.baseOptions(paths: paths) + ["-G", "--", host],
                                     timeout: 5, environment: outsideEnvironment())
        let standIn = standInDir(host: host, paths: paths).path
        return result.ok && QuietProxy.command(sshG: result.stdout)?.hasPrefix(prefix(standIn: standIn)) == true
    }

    // MARK: Turning it on and off

    /// The hosts guarded right now: listed in fwd's file, which the ssh
    /// config still includes.
    public static func guarded(paths: Paths) -> Set<String> {
        let entries = read(paths: paths)
        guard !entries.isEmpty, let config = try? String(contentsOf: paths.sshConfig, encoding: .utf8),
              hasInclude(config, paths: paths) else { return [] }
        return Set(entries.map(\.host))
    }

    /// Guards `host`, or throws saying why it can't. `shell` is the shell
    /// ssh will run the ProxyCommand with (`$SHELL`).
    public static func turnOn(host: String, paths: Paths, log: Log, shell: String?) async throws {
        guard isPlainHost(host) else { throw Failure.hostName(host) }
        let command: String
        switch await original(host: host, paths: paths) {
        case .unreadable(let why): throw Failure.unreadable(host, why: why)
        case .command(nil): throw Failure.noProxy(host)
        case .command(let found?): command = found
        }
        let standIn = standInDir(host: host, paths: paths).path
        guard isPlainIncludePath(paths.guardFile.path),
              QuietProxy.wrapped(command, standIn: standIn, shell: shell) != nil else {
            throw Failure.cantWrap(host, shell: QuietProxy.name(ofShell: shell))
        }
        let before = read(paths: paths)
        let config = try String(contentsOf: paths.sshConfig, encoding: .utf8)
        let addInclude = !hasInclude(config, paths: paths)

        try makeStandIn(host: host, paths: paths)
        resetKept(host: host, paths: paths)
        try write(before.filter { $0.host != host } + [Entry(host: host, command: command)], paths: paths)
        if addInclude {
            try overwrite(paths.sshConfig, with: addingInclude(config, paths: paths))
            log.write("guard: added an Include line for \(paths.guardFile.path) at the top of the ssh config")
        }
        guard await takes(host: host, paths: paths) else {
            // Put everything back as it was.
            try? write(before, paths: paths)
            // From the file as it is now: it may have been saved again meanwhile.
            if addInclude, let now = try? String(contentsOf: paths.sshConfig, encoding: .utf8) {
                try? overwrite(paths.sshConfig, with: removingInclude(now, paths: paths))
            }
            if before.isEmpty { try? FileManager.default.removeItem(at: paths.guardFile) }
            try? FileManager.default.removeItem(at: standInDir(host: host, paths: paths))
            log.write("guard: ssh still runs the host's own ProxyCommand with the guard in place, so it was taken back out",
                      host: host)
            throw Failure.didntTake(host)
        }
        // Never the command itself: it may hold a token.
        log.write("guard: on. Another program's ssh to this host now runs its ProxyCommand with a do-nothing open "
                  + "first on PATH, so it can't open the sign-in page", host: host)
    }

    public static func turnOff(host: String, paths: Paths, log: Log) throws {
        let remaining = read(paths: paths).filter { $0.host != host }
        if remaining.isEmpty {
            // The Include goes first, so the config never names a file that isn't there.
            if let config = try? String(contentsOf: paths.sshConfig, encoding: .utf8), hasInclude(config, paths: paths) {
                try overwrite(paths.sshConfig, with: removingInclude(config, paths: paths))
                log.write("guard: no guarded hosts left, so the Include line was taken out of the ssh config")
            }
            try? FileManager.default.removeItem(at: paths.guardFile)
        } else {
            try write(remaining, paths: paths)
        }
        try? FileManager.default.removeItem(at: standInDir(host: host, paths: paths))
        log.write("guard: off", host: host)
    }

    /// Brings fwd's file up to date after the ssh config changed: a host
    /// whose ProxyCommand changed gets its block rewritten, and one that
    /// lost its ProxyCommand (or left the config) loses its guard. Returns
    /// the hosts still guarded.
    public static func refresh(paths: Paths, log: Log, shell: String?) async -> Set<String> {
        let entries = read(paths: paths)
        guard !entries.isEmpty else { return [] }
        guard let config = try? String(contentsOf: paths.sshConfig, encoding: .utf8), hasInclude(config, paths: paths) else {
            log.write("guard: the ssh config no longer includes \(paths.guardFile.path), so no host is guarded "
                      + "(\(entries.map(\.host).joined(separator: ", ")) were). Turn the guard on again to put the line back")
            return []
        }
        var kept: [Entry] = []
        for entry in entries {
            switch await original(host: entry.host, paths: paths) {
            case .unreadable(let why):
                log.write("guard: couldn't read the ssh config (\(why)); left the guard as it was", host: entry.host)
                kept.append(entry)
            case .command(nil):
                log.write("guard: this host has no ProxyCommand any more, so its guard was taken out", host: entry.host)
                try? FileManager.default.removeItem(at: standInDir(host: entry.host, paths: paths))
            case .command(let command?) where command == entry.command:
                kept.append(entry)
            case .command(let command?):
                let standIn = standInDir(host: entry.host, paths: paths).path
                if QuietProxy.wrapped(command, standIn: standIn, shell: shell) != nil {
                    log.write("guard: this host's ProxyCommand changed, so its guard was rewritten to match", host: entry.host)
                    kept.append(Entry(host: entry.host, command: command))
                } else {
                    log.write("guard: this host's ProxyCommand changed to one fwd can't guard (more than one program), "
                              + "so its guard was taken out", host: entry.host)
                    try? FileManager.default.removeItem(at: standInDir(host: entry.host, paths: paths))
                }
            }
        }
        if kept != entries {
            do {
                if kept.isEmpty {
                    // Read again: asking ssh took a while, and the file may have been saved since.
                    let now = try String(contentsOf: paths.sshConfig, encoding: .utf8)
                    try overwrite(paths.sshConfig, with: removingInclude(now, paths: paths))
                    try? FileManager.default.removeItem(at: paths.guardFile)
                } else {
                    try write(kept, paths: paths)
                }
            } catch {
                log.write("guard: couldn't rewrite \(paths.guardFile.path): \(error.localizedDescription)")
            }
        }
        return Set(kept.map(\.host))
    }
}
