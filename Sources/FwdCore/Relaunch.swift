import Foundation

/// Opens the new copy of the app once this one has quit. A small shell script
/// does it, since the app itself is gone by then; it tries more than once and
/// writes what happened to fwd's log. Quitting closes each ssh connection in
/// turn, up to 2 s apiece, so it waits minutes for that, not seconds.
public enum Relaunch {
    static let script = """
    pid=$1 bundle=$2 log=$3 pattern=$4 opener=$5 pause=$6
    say() { printf '%s relaunch: %s\\n' "$(date +%Y-%m-%dT%H:%M:%S%z)" "$1" >> "$log"; }
    n=0
    while kill -0 "$pid" 2>/dev/null; do
      n=$((n + 1))
      if [ "$n" -ge 1500 ]; then say "the old fwd was still running after 5 minutes, so the new one wasn't opened"; exit 1; fi
      sleep 0.2
    done
    for try in 1 2 3 4 5; do
      err=$("$opener" "$bundle" 2>&1) || say "open failed on try $try: $(printf %s "$err" | tr '\\n' ' ')"
      sleep "$pause"
      if /usr/bin/pgrep -f -- "$pattern" >/dev/null; then say "fwd is running after try $try"; exit 0; fi
    done
    say "fwd didn't start after 5 tries"
    exit 1
    """

    /// The process to run just before quitting.
    public static func process(bundle: URL, log: URL, pid: Int32 = ProcessInfo.processInfo.processIdentifier,
                               opener: String = "/usr/bin/open", pause: Double = 2) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        // The app runs with no arguments, unlike the `fwd` command, which is the same file.
        let executable = bundle.appendingPathComponent("Contents/MacOS/fwd").path
        let pattern = "^" + NSRegularExpression.escapedPattern(for: executable) + "$"
        process.arguments = ["-c", script, "fwd-relaunch", "\(pid)", bundle.path, log.path, pattern, opener, "\(pause)"]
        process.standardInput = FileHandle.nullDevice
        return process
    }

    /// Whether a process still exists. NSRunningApplication can go on listing
    /// an app for a moment after it has quit.
    public static func isAlive(_ pid: Int32) -> Bool {
        pid > 0 && (kill(pid, 0) == 0 || errno == EPERM)
    }
}
