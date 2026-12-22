import AppKit
import FwdCore
import SwiftUI

@main
struct FwdApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    init() {
        // Build step: `fwd --write-iconset <dir>` draws the app icon and exits.
        if let flag = CommandLine.arguments.firstIndex(of: "--write-iconset"), flag + 1 < CommandLine.arguments.count {
            do {
                try FwdMark.writeIconset(to: URL(fileURLWithPath: CommandLine.arguments[flag + 1]))
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("couldn't write the iconset: \(error)\n".utf8))
                exit(1)
            }
        }
    }

    var body: some Scene {
        MenuBarExtra {
            PanelView(model: delegate.model, updater: delegate.updater, app: delegate, inWindow: false)
                .frame(width: 440)
        } label: {
            MenuBarIcon(model: delegate.model, updater: delegate.updater)
        }
        .menuBarExtraStyle(.window)
    }
}

/// The menu bar glyph: the fwd mark, dimmed when idle, with a dot at the top
/// for attention and at the bottom when an update is waiting. Never relies
/// on color.
struct MenuBarIcon: View {
    @ObservedObject var model: AppModel
    @ObservedObject var updater: Updater

    var body: some View {
        Image(nsImage: FwdMark.menuBarImage(look))
            .accessibilityLabel(label)
    }

    private var updateWaiting: Bool {
        if case .ready = updater.state { return true }
        return false
    }

    private var look: FwdMark.Look {
        if updateWaiting { return .updateReady }
        switch model.overall {
        case .idle: return .idle
        case .forwarding: return .forwarding
        case .attention: return .attention
        }
    }

    private var label: String {
        if updateWaiting { return "fwd, update ready" }
        switch model.overall {
        case .idle: return "fwd, idle"
        case .forwarding: return "fwd, forwarding"
        case .attention: return "fwd, needs attention"
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let paths = Paths.fromEnvironment()
    let power = SystemPowerMonitor()
    lazy var model = AppModel(paths: paths, power: power)
    lazy var updater = Updater(
        releasesURL: paths.releasesURL, releasesListURL: paths.releasesListURL, bundleURL: Bundle.main.bundleURL,
        currentVersion: AppDelegate.version, log: model.log,
        statsServer: paths.statsServer, installID: model.store.installID(), updatesDir: paths.updatesDir,
        sendStats: { [store = model.store] in store.loadPreferences().sendUsageStats },
        channel: { [store = model.store] in store.loadPreferences().updateChannel })

    private var window: NSWindow?
    private var reportWindow: NSWindow?
    private var namesWindow: NSWindow?
    private var commandsWindow: NSWindow?
    private var visibleSurfaces = 0
    private var updateTimer: Timer?
    private var controlServer: ControlServer?
    private var isDuplicate = false
    private var restarting = false

    static var version: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "dev"
    }

    /// The short commit the bundle was built from, `-dirty` if uncommitted
    /// changes went in. Nil for builds without git, such as Homebrew's.
    static var commit: String? {
        (Bundle.main.infoDictionary?["FwdCommit"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The footer's version: a dev build shows its commit, since "dev" alone
    /// doesn't say which code is running.
    /// The pull request a preview build came from, like `PR #42`.
    static var preview: String? {
        (Bundle.main.infoDictionary?["FwdPreview"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    static var displayVersion: String {
        if let preview { return "v\(version) · \(preview)" }
        guard version == "dev" else { return "v\(version)" }
        return commit.map { "dev · \($0)" } ?? "dev build"
    }

    /// The version a bug report gives, with the commit when there is one.
    static var reportVersion: String {
        let base = commit.map { "\(version) (\($0))" } ?? version
        return preview.map { "\(base) \($0)" } ?? base
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        // Two copies would close each other's connections. If one is already
        // running, hand over to it and leave.
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Paths.bundleIdentifier)
            .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && Relaunch.isAlive($0.processIdentifier) }
        if Bundle.main.bundleIdentifier == Paths.bundleIdentifier, let running = others.first,
           !CommandLine.arguments.contains("--snapshot") {
            isDuplicate = true
            let log = Log(file: paths.logFile)
            log.write("fwd \(AppDelegate.version) opened while another copy is running (pid \(running.processIdentifier)); leaving it to that one")
            log.flush()
            running.activate()
            NSApp.terminate(nil)
            return
        }
        power.start()
        Task {
            await model.start()
            startControlServer()
            if model.store.loadPreferences().checkForUpdates {
                await updater.check()
            }
        }
        updateTimer = Timer.scheduledTimer(withTimeInterval: 6 * 60 * 60, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.model.store.loadPreferences().checkForUpdates else { return }
                await self.updater.check()
            }
        }
        if CommandLine.arguments.contains("--show-window") {
            showWindow()
        }
        if let flag = CommandLine.arguments.firstIndex(of: "--snapshot"), flag + 1 < CommandLine.arguments.count {
            snapshot(to: URL(fileURLWithPath: CommandLine.arguments[flag + 1]))
        }
        if let flag = CommandLine.arguments.firstIndex(of: "--snapshot-panel"), flag + 1 < CommandLine.arguments.count {
            snapshotPanel(to: URL(fileURLWithPath: CommandLine.arguments[flag + 1]))
        }
        if let flag = CommandLine.arguments.firstIndex(of: "--snapshot-hero"), flag + 1 < CommandLine.arguments.count {
            snapshotPanel(to: URL(fileURLWithPath: CommandLine.arguments[flag + 1]),
                          AnyView(HeroSnapshot(panel: PanelView(model: model, updater: updater, app: self, inWindow: false))))
        }
        if let flag = CommandLine.arguments.firstIndex(of: "--snapshot-report"), flag + 1 < CommandLine.arguments.count {
            snapshotPanel(to: URL(fileURLWithPath: CommandLine.arguments[flag + 1]),
                          AnyView(ReportView(kind: .bug, app: self, model: model) {}.frame(width: 560)))
        }
        if let flag = CommandLine.arguments.firstIndex(of: "--snapshot-commands"), flag + 1 < CommandLine.arguments.count {
            snapshotPanel(to: URL(fileURLWithPath: CommandLine.arguments[flag + 1]), AnyView(CommandsSnapshot()))
        }
        if let flag = CommandLine.arguments.firstIndex(of: "--snapshot-herdr"), flag + 1 < CommandLine.arguments.count {
            snapshotPanel(to: URL(fileURLWithPath: CommandLine.arguments[flag + 1]), AnyView(HerdrSnapshot()))
        }
        if let flag = CommandLine.arguments.firstIndex(of: "--snapshot-guard"), flag + 1 < CommandLine.arguments.count {
            snapshotPanel(to: URL(fileURLWithPath: CommandLine.arguments[flag + 1]), AnyView(GuardSnapshot(model: model, app: self)))
        }
        if let flag = CommandLine.arguments.firstIndex(of: "--snapshot-names"), flag + 1 < CommandLine.arguments.count {
            snapshotPanel(to: URL(fileURLWithPath: CommandLine.arguments[flag + 1]), AnyView(NamesSnapshot()))
        }
    }

    /// Development aid: `--snapshot <file.png>` draws the window to an image
    /// after a few seconds and quits. Used for README screenshots and for
    /// checking the layout on a machine with no one at the screen.
    private func snapshot(to file: URL) {
        showWindow()
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self, let view = self.window?.contentView,
                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
                NSApp.terminate(nil)
                return
            }
            view.cacheDisplay(in: view.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: file)
            NSApp.terminate(nil)
        }
    }

    /// Like `--snapshot`, but draws the menu bar panel at the size it picks for itself,
    /// at 2x whatever the screen. `--light` draws it in light mode whatever the system uses.
    private func snapshotPanel(to file: URL, _ content: AnyView? = nil) {
        let view = NSHostingView(rootView:
            (content ?? AnyView(PanelView(model: model, updater: updater, app: self, inWindow: false)
                .frame(width: 440)))
                .background(.windowBackground))
        if CommandLine.arguments.contains("--light") { view.appearance = NSAppearance(named: .aqua) }
        let w = RetinaWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 100),
                               styleMask: [.borderless], backing: .buffered, defer: false)
        w.contentView = view
        w.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
            w.setContentSize(view.fittingSize)
            view.layoutSubtreeIfNeeded()
            if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: file)
            }
            NSApp.terminate(nil)
        }
    }

    /// Opening the app again (Finder, `open -a`, the `fwd` command) shows the window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return false
    }

    /// Quitting closes the ssh connections first, synchronously, so that a
    /// logout or restart is never held up or cancelled by fwd. Each
    /// connection gets a couple of seconds at most.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if !isDuplicate {
            controlServer?.stop()
            SSHConnection.closeAllBlocking(paths: paths)
            model.log.write("fwd stopped")
            model.log.flush()
        }
        return .terminateNow
    }

    func showWindow() {
        closePanel()
        if window == nil {
            let hosting = NSHostingController(
                rootView: PanelView(model: model, updater: updater, app: self, inWindow: true))
            let w = NSWindow(contentViewController: hosting)
            w.title = "fwd"
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            w.setContentSize(NSSize(width: 440, height: 600))
            w.contentMinSize = NSSize(width: 360, height: 320)
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    /// Closes the menu bar panel if it's open, so what a menu item opened
    /// isn't left behind it (#18). SwiftUI gives no call for this. Clicking
    /// fwd's own menu bar item is what a person would do, and it keeps the
    /// item's highlight right; closing the panel's window directly is the
    /// fallback.
    func closePanel() {
        guard let panel = NSApp.windows.first(where: { $0.isVisible && $0.className.contains("MenuBarExtra") }) else { return }
        // After the menu that asked has finished with its click.
        DispatchQueue.main.async { [log = model.log] in
            guard panel.isVisible else { return }
            let button = NSApp.windows.lazy
                .filter { $0.className.contains("NSStatusBarWindow") }
                .compactMap { $0.contentView.flatMap(Self.statusButton) }.first
            if let button {
                button.performClick(nil)
                log.write("closed the panel after a menu item (clicked the menu bar item)")
            } else {
                panel.close()
                log.write("closed the panel after a menu item (no menu bar button found, so closed its window)")
            }
        }
    }

    private static func statusButton(in view: NSView) -> NSStatusBarButton? {
        if let button = view as? NSStatusBarButton { return button }
        return view.subviews.lazy.compactMap(statusButton).first
    }

    /// Panel and window each report when they appear and disappear; live
    /// status is only sampled while at least one is showing.
    func surfaceAppeared() {
        visibleSurfaces += 1
        model.setVisible(true)
        updater.noticeHomebrewUpgrade()
    }

    func surfaceDisappeared() {
        visibleSurfaces = max(0, visibleSurfaces - 1)
        model.setVisible(visibleSurfaces > 0)
    }

    // MARK: Actions the views can't do themselves

    func openLog() {
        closePanel()
        if !FileManager.default.fileExists(atPath: paths.logFile.path) {
            model.log.write("log opened")
            model.log.flush()
        }
        NSWorkspace.shared.open(paths.logFile)
    }

    /// Opens the ssh config in VS Code, else `$EDITOR` in Terminal, else
    /// TextEdit. Creates an empty one first if there's none.
    func openSSHConfig() {
        closePanel()
        let file = model.paths.sshConfig
        do {
            try SSHConfigFile.ensureExists(file)
        } catch {
            model.log.write("couldn't create \(file.path): \(error.localizedDescription)")
            return
        }
        openInEditor(file, name: "ssh config")
    }

    /// Opens config.yaml, writing one with every option explained first if
    /// there isn't one.
    func openSettings() {
        closePanel()
        do {
            try model.store.ensurePreferencesFile()
        } catch {
            model.log.write("couldn't create \(model.paths.preferencesFile.path): \(error.localizedDescription)")
            return
        }
        openInEditor(model.paths.preferencesFile, name: "settings")
    }

    /// Opens `file` in VS Code if it's installed, else `$EDITOR` in Terminal,
    /// else TextEdit.
    private func openInEditor(_ file: URL, name: String) {
        let vsCode = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.microsoft.VSCode")
        Task {
            let editor = vsCode == nil ? await loginShellEditor() : nil
            switch SSHConfigFile.chooseEditor(vsCode: vsCode, editor: editor) {
            case .app(let app):
                _ = try? await NSWorkspace.shared.open([file], withApplicationAt: app,
                                                       configuration: NSWorkspace.OpenConfiguration())
            case .terminal(let command):
                runInTerminal(name: "edit-\(Paths.shortHash(file.path))", command: "\(command) \(shellQuote(file.path))")
            case .textEdit:
                if let textEdit = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.TextEdit") {
                    _ = try? await NSWorkspace.shared.open([file], withApplicationAt: textEdit,
                                                           configuration: NSWorkspace.OpenConfiguration())
                }
            }
            model.log.write("opened the \(name)")
        }
    }

    /// Writes an example host into an ssh config that has none, then opens it.
    func addExampleHost() throws {
        try SSHConfigFile.addExample(to: model.paths.sshConfig, user: NSUserName())
        model.log.write("added an example host to the ssh config")
        openSSHConfig()
    }

    /// Apps opened from the Dock or at login don't inherit the shell's
    /// environment, so ask the login shell what `$EDITOR` is.
    private func loginShellEditor() async -> String? {
        if let editor = ProcessInfo.processInfo.environment["EDITOR"], !editor.isEmpty { return editor }
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        // A marker, because shell startup files can print greetings.
        let result = await Shell.run(shell, ["-l", "-c", "printf '__fwd_editor__%s\\n' \"$EDITOR\""], timeout: 5)
        guard let line = result.stdout.split(whereSeparator: \.isNewline)
            .last(where: { $0.hasPrefix("__fwd_editor__") }) else { return nil }
        let editor = line.dropFirst("__fwd_editor__".count).trimmingCharacters(in: .whitespaces)
        return editor.isEmpty ? nil : editor
    }

    private func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// Runs `command` in a new terminal window (iTerm2 if installed) through
    /// the user's login shell, so their PATH applies.
    /// iTerm2 if it's installed: people who install it want their terminals
    /// there, whatever app opens ssh:// links by default.
    private var iTerm: URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.googlecode.iterm2")
    }

    @discardableResult
    private func runInTerminal(name: String, command: String) -> Bool {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fwd-terminal")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let script = dir.appendingPathComponent("\(name).command")
        let body = "#!/bin/sh\nexec \"${SHELL:-/bin/zsh}\" -l -c \(shellQuote(command))\n"
        do {
            try body.write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
            if let iTerm {
                NSWorkspace.shared.open([script], withApplicationAt: iTerm, configuration: NSWorkspace.OpenConfiguration())
            } else {
                NSWorkspace.shared.open(script)
            }
            return true
        } catch {
            model.log.write("couldn't open a terminal: \(error.localizedDescription)")
            return false
        }
    }

    /// Lets the `fwd` command line drive the app. Without it the app still
    /// works; only the command can't reach it.
    private func startControlServer() {
        let handler = ControlHandler(model: model, open: { NSWorkspace.shared.open($0) },
                                     openInVSCode: { [weak self] host in try await self?.openInVSCode(host: host) },
                                     switchBuild: { [weak self] target, timeout in
                                         guard let self else { throw SwitchError.failed("fwd is quitting") }
                                         return try await self.switchBuild(to: target, timeout: timeout)
                                     })
        let server = ControlServer(path: paths.controlSocket.path, handleFrom: { await handler.handle($0, caller: $1) })
        do {
            try SSHConnection.prepareSocketDir(paths.socketDir)
            try server.start()
            controlServer = server
        } catch {
            model.log.write("the command line is unavailable: \(error)")
        }
    }

    /// Opens the window for reporting a bug or requesting a feature.
    func showReport(_ kind: IssueReport.Kind) {
        closePanel()
        reportWindow?.close()
        let view = ReportView(kind: kind, app: self, model: model) { [weak self] in self?.reportWindow?.close() }
        let w = NSWindow(contentViewController: NSHostingController(rootView: view))
        w.title = "Report to fwd on GitHub"
        w.styleMask = [.titled, .closable, .resizable]
        w.isReleasedWhenClosed = false
        w.center()
        reportWindow = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    /// Opens the window for turning forwards by name on and off.
    func showNames() {
        closePanel()
        namesWindow?.close()
        let view = NamesView(model: model, open: { [weak self] in self?.open($0) },
                             close: { [weak self] in self?.namesWindow?.close() })
        let w = NSWindow(contentViewController: NSHostingController(rootView: view))
        w.title = "Open Forwards by Name"
        w.styleMask = [.titled, .closable]
        w.isReleasedWhenClosed = false
        w.center()
        namesWindow = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    /// Opens the window listing the `fwd` commands run and what ran them.
    func showCommands() {
        closePanel()
        if commandsWindow == nil {
            let view = CommandsView(log: model.commands, copy: { [weak self] in self?.copy($0) })
            let w = NSWindow(contentViewController: NSHostingController(rootView: view))
            w.title = "Command Line Activity"
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            w.setContentSize(NSSize(width: 580, height: 420))
            w.isReleasedWhenClosed = false
            w.center()
            commandsWindow = w
        }
        model.log.write("opened Command Line Activity (\(model.commands.entries.count) rows)")
        NSApp.activate(ignoringOtherApps: true)
        commandsWindow?.makeKeyAndOrderFront(nil)
    }

    /// A log too long for the issue link: copied, and saved to a file opened
    /// in a text editor behind the browser, so it can be pasted into the
    /// issue's Log field or looked over first.
    func handOver(log: String) {
        copy(log)
        let lines = log.split(separator: "\n").count
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fwd-report")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current,
                                                formatOptions: [.withFullDate, .withTime])
        let file = dir.appendingPathComponent("fwd-log-\(stamp).txt")
        do {
            try log.write(to: file, atomically: true, encoding: .utf8)
        } catch {
            model.log.write("report: copied the log (\(lines) lines) but couldn't save it to a file: \(error.localizedDescription)")
            return
        }
        // Not activated, so the browser's issue form stays in front.
        let quiet = NSWorkspace.OpenConfiguration()
        quiet.activates = false
        NSWorkspace.shared.open(file, configuration: quiet) { [log = model.log] _, error in
            if let error {
                log.write("report: no app opened \(file.lastPathComponent) (\(error.localizedDescription)); showing it in Finder")
                DispatchQueue.main.async { NSWorkspace.shared.activateFileViewerSelecting([file]) }
            }
        }
        model.log.write("report: the log (\(lines) lines) is too long for the link; copied it and opened \(file.lastPathComponent)")
    }

    func copyLogLocation() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(paths.logFile.path, forType: .string)
    }

    /// Host names, addresses and the user name are always hidden: this gets pasted places.
    func copyDiagnostics() {
        let text = Diagnostics.text(
            cards: model.cards, version: AppDelegate.reportVersion, macOS: Updater.systemVersion,
            log: IssueReport.readLog(paths.logFile), home: NSHomeDirectory(), user: NSUserName(), now: Date())
        copy(text)
        model.log.write("copied diagnostics: \(model.cards.count) hosts, \(text.count) characters")
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Runs `ssh <host>` in the user's terminal so they can answer whatever
    /// ssh is asking for. A `.command` file opens in the default terminal app
    /// without needing automation permission.
    /// A guarded host's terminal gets `FWD_UNGUARDED=1` (#36): someone
    /// clicked for it, so its sign-in page may open.
    func openInTerminal(host: String, guarded: Bool = false) {
        // An ssh:// link runs plain `ssh <host>` in the terminal app, with no
        // script in between. It can't carry -F, or -- before a host that looks
        // like an option, so those still go through the script.
        var link = URLComponents()
        link.scheme = "ssh"
        link.host = host
        if !guarded, paths.sshConfigOverride == nil, !host.hasPrefix("-"), let url = link.url, url.host == host {
            if let iTerm {
                NSWorkspace.shared.open([url], withApplicationAt: iTerm, configuration: NSWorkspace.OpenConfiguration())
            } else {
                NSWorkspace.shared.open(url)
            }
            model.log.write("opened a terminal for the user", host: host)
            return
        }
        // The host name only ever appears single-quoted, so nothing in it
        // can be read by the shell as code.
        var command = "printf 'fwd: connecting to %s\\n' \(shellQuote(host)); exec "
            + (guarded ? "env \(SSHGuard.exemption)=1 " : "") + "ssh"
        if let config = paths.sshConfigOverride { command += " -F \(shellQuote(config.path))" }
        command += " -- \(shellQuote(host))"
        if runInTerminal(name: "ssh-\(Paths.shortHash(host))", command: command) {
            model.log.write("opened a terminal for the user", host: host)
        }
    }

    func open(_ url: URL) {
        NSWorkspace.shared.open(url)
    }

    /// The first VS Code-like editor installed, for the host card's button.
    /// None when fwd reads another ssh config: Remote-SSH only reads its own.
    /// The README screenshot is drawn from a demo config, so it keeps the button.
    var vsCode: (editor: VSCode.Editor, app: URL)? {
        guard paths.sshConfigOverride == nil || CommandLine.arguments.contains("--snapshot-hero") else { return nil }
        for editor in VSCode.editors {
            if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: editor.bundleID) {
                return (editor, app)
            }
        }
        return nil
    }

    /// Opens a Remote-SSH window on `host` in VS Code, on
    /// `folder` if given.
    func openInVSCode(host: String, folder: String? = nil) async throws {
        if let config = paths.sshConfigOverride { throw VSCodeError.customSSHConfig(config.path) }
        guard let (editor, app) = vsCode else { throw VSCodeError.notInstalled }
        try await VSCode.open(host: host, folder: folder, app: app, editor: editor)
        model.log.write("opened \(editor.name)" + (folder.map { " on \($0)" } ?? ""), host: host)
    }

    /// Whether the VS Code button offers the host's herdr directories.
    var herdrMenu: Bool { model.store.loadPreferences().herdr }

    /// `fwd try`: readies the build, then restarts into it a moment after
    /// returning, so the command line gets its answer first.
    func switchBuild(to target: SwitchTarget, timeout: Double) async throws -> String {
        let version = try await updater.switchTo(target, timeout: timeout)
        Task {
            try? await Task.sleep(nanoseconds: 500_000_000)
            await restartToUpdate()
        }
        return version
    }

    /// Switches to the prepared update: launch the new copy once this one
    /// has gone, then quit.
    func restartToUpdate() async {
        guard !restarting else { return }
        restarting = true
        defer { restarting = false }
        do {
            let bundle: URL
            do {
                bundle = try await updater.install()
            } catch Updater.UpdateError.damaged {
                await updater.check()
                bundle = try await updater.install()
            }
            try relaunch(bundle)
        } catch {
            model.log.write("update install failed: \(error.localizedDescription)")
            if let url = URL(string: "https://github.com/\(Paths.repository)/releases/latest") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    private func relaunch(_ bundle: URL) throws {
        try Relaunch.process(bundle: bundle, log: paths.logFile).run()
        model.log.write("restarting into \(bundle.path)")
        NSApp.terminate(nil)
    }
}
