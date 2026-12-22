import Foundation

/// Whether a forward from the user's own ssh config is currently in effect.
public enum ConfigForwardStatus: Equatable, Sendable {
    /// Being forwarded (by an ssh process, or seen listening on the remote).
    case on
    case notForwarded
    /// The port is held by something that isn't the user's ssh; named here.
    case taken(String)
    /// Can't tell: fwd has no connection to that host.
    case unknown
}

public enum ConfigForwards {
    /// The forwards ssh would apply for `host`, read with `ssh -G` so that
    /// `Include` and `Match` resolve exactly as ssh resolves them.
    public static func load(host: String, paths: Paths) async -> [ConfigForward] {
        var args: [String] = []
        if let config = paths.sshConfigOverride { args += ["-F", config.path] }
        args += ["-G", "--", host]
        let result = await Shell.run(SSHConnection.sshPath, args, timeout: 10)
        guard result.ok else { return [] }
        return SSHConfig.parseForwards(sshG: result.stdout)
    }

    /// ssh's complaint if it can't read the config at all, or nil if it can.
    public static func configProblem(paths: Paths) async -> String? {
        guard FileManager.default.fileExists(atPath: paths.sshConfig.path) else { return nil }
        var args: [String] = []
        if let config = paths.sshConfigOverride { args += ["-F", config.path] }
        args += ["-G", "--", "fwd-config-check"]
        let result = await Shell.run(SSHConnection.sshPath, args, timeout: 10)
        guard !result.ok else { return nil }
        let lines = result.stderr.split(whereSeparator: \.isNewline).map(String.init)
        return lines.first ?? "ssh couldn't read the config"
    }

    /// Who, if anyone, is listening on a laptop port.
    public static func localStatus(port: Int, fwdMasters: Set<Int32>) async -> ConfigForwardStatus {
        await localStatuses(ports: [port], fwdMasters: fwdMasters)[port] ?? .notForwarded
    }

    /// The same for several ports, with one `lsof`. Ports nobody listens on are left out.
    public static func localStatuses(ports: Set<Int>, fwdMasters: Set<Int32>) async -> [Int: ConfigForwardStatus] {
        guard !ports.isEmpty else { return [:] }
        let list = ports.sorted().map(String.init).joined(separator: ",")
        let result = await Shell.run("/usr/sbin/lsof", ["-nP", "-iTCP:\(list)", "-sTCP:LISTEN", "-Fpcn"], timeout: 5)
        return interpret(lsofFields: result.stdout, fwdMasters: fwdMasters)
    }

    /// `lsof -F pcn` prints `p<pid>` and `c<command>` per process, then `n<address>:<port>`
    /// per socket. The first process listed for a port is the one named.
    static func interpret(lsofFields: String, fwdMasters: Set<Int32>) -> [Int: ConfigForwardStatus] {
        var found: [Int: ConfigForwardStatus] = [:]
        var pid: Int32?
        var command: String?
        for line in lsofFields.split(whereSeparator: \.isNewline) {
            let value = line.dropFirst()
            switch line.first {
            case "p": (pid, command) = (Int32(value), nil)
            case "c": command = String(value)
            case "n":
                guard let pid, let port = value.split(separator: ":").last.flatMap({ Int($0) }), found[port] == nil else { continue }
                found[port] = fwdMasters.contains(pid) ? .taken("fwd") : command == "ssh" ? .on : .taken(command ?? "pid \(pid)")
            default: break
            }
        }
        return found
    }
}
