import Foundation
import Testing
@testable import FwdCore

@Suite struct RelaunchTests {
    let work = FileManager.default.temporaryDirectory.appendingPathComponent("fwd-relaunch-\(UUID().uuidString)")

    /// Runs the script with a stand-in for `open` that starts "the app" (a
    /// process with the app's name and no arguments) on its `startsOn`th try.
    func relaunch(startsOn: Int, pid: Int32 = 999_999) async throws -> (ok: Bool, log: String) {
        let bundle = work.appendingPathComponent("My (test) fwd.app")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        let log = work.appendingPathComponent("fwd.log")
        let opener = work.appendingPathComponent("open.sh")
        try """
        #!/bin/bash
        echo x >> "\(work.path)/tries"
        if [ $(wc -l < "\(work.path)/tries") -lt \(startsOn) ]; then echo "error -600" >&2; exit 1; fi
        (exec -a "$1/Contents/MacOS/fwd" /bin/cat < <(sleep 5)) >/dev/null 2>&1 &
        """.write(to: opener, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: opener.path)
        let process = Relaunch.process(bundle: bundle, log: log, pid: pid, opener: opener.path, pause: 0.3)
        await withCheckedContinuation { done in
            process.terminationHandler = { _ in done.resume() }
            do { try process.run() } catch { done.resume() }
        }
        return (process.terminationStatus == 0, (try? String(contentsOf: log, encoding: .utf8)) ?? "")
    }

    @Test func triesAgainUntilTheAppRuns() async throws {
        let (ok, log) = try await relaunch(startsOn: 3)
        #expect(ok)
        #expect(log.contains("relaunch: open failed on try 2: error -600"))
        #expect(log.contains("relaunch: fwd is running after try 3"))
    }

    @Test func givesUpAndSaysSo() async throws {
        let (ok, log) = try await relaunch(startsOn: 99)
        #expect(!ok)
        #expect(log.contains("relaunch: fwd didn't start after 5 tries"))
    }

    @Test func waitsForTheOldCopyToQuit() async throws {
        let old = Process()
        old.executableURL = URL(fileURLWithPath: "/bin/sleep")
        old.arguments = ["1"]
        try old.run()
        let start = Date()
        let (ok, _) = try await relaunch(startsOn: 1, pid: old.processIdentifier)
        #expect(ok)
        #expect(Date().timeIntervalSince(start) >= 0.9)
        #expect(!Relaunch.isAlive(old.processIdentifier))
    }

    @Test func updatesDontWaitInTheTemporaryFolder() {
        let paths = Paths.fromEnvironment([:])
        #expect(paths.updatesDir.path.hasSuffix("Library/Application Support/fwd/updates"))
        #expect(Paths.fromEnvironment(["FWD_HOME": "/x"]).updatesDir.path == "/x/updates")
    }
}
