import AppKit
import WebKit

/// The ops board as a macOS application rather than a browser tab.
///
/// The board itself is untouched: this spawns `python3 scripts/board` exactly as
/// `just board` does and shows the page it serves in a `WKWebView`. What it buys
/// is what a tab cannot give — a window of its own that ⌘-tab reaches, a trackpad
/// pinch that does nothing instead of magnifying the page, no page cache to
/// defeat, and a server whose lifetime is the window's rather than something
/// left running after the tab is closed.
///
/// It does not make the board's CSS any better, and Shift-Enter in the terminal
/// still depends on the page's own `ESC CR` binding. Those are page and terminal
/// concerns, not browser ones, so a native window does not touch them.
private enum Shell {
    /// Baked into the bundle by `build.sh`, because a double-clicked `.app` gets
    /// no arguments and no working directory worth the name. This deliberately
    /// ties a built shell to the checkout that built it, which is the honest
    /// arrangement for a developer tool run against a specific tree.
    static let repoRootKey = "PatchlyBoardRepoRoot"
    /// The interpreter, baked for the same reason and then some. An app launched
    /// from Finder gets launchd's `PATH` (`/usr/bin:/bin:/usr/sbin:/sbin`), not
    /// the shell's, so `/usr/bin/env python3` finds Xcode's Python 3.9 rather
    /// than whichever modern one `just board` uses — and the board imports
    /// `tomllib`, which is 3.11+. The build resolves the interpreter it can
    /// prove works and writes the absolute path here, so nothing depends on the
    /// environment the app happens to be launched with.
    static let pythonKey = "PatchlyBoardPython"
    /// The building shell's `PATH`, baked for the reason above taken one layer
    /// out. The interpreter is only the first thing launchd's `PATH` hides: the
    /// board shells out to `tmux` for its sessions, `gh` for the pull requests
    /// and the merge queue, and `just` for the build lanes, all of them in
    /// Homebrew and none of them reachable from `/usr/bin:/bin:/usr/sbin:/sbin`.
    /// A board that cannot see them is not an app that fails to start — it is a
    /// board that renders, refuses every session, and reports a machine with
    /// nothing on it, which is worse.
    static let pathKey = "PatchlyBoardPath"
    static let windowAutosaveName = "PatchlyBoardWindow"
}

// MARK: - The board server

/// The `scripts/board` child process, owned by this app.
final class BoardServer {
    enum StartError: LocalizedError {
        case notConfigured
        case exited(code: Int32, output: String)

        var errorDescription: String? {
            switch self {
            case .notConfigured:
                "This build is missing its repo root or its Python interpreter. "
                    + "Rebuild it with `just board-app`."
            case let .exited(code, output):
                "The board server exited with status \(code).\n\n\(output)"
            }
        }
    }

    private let process = Process()
    private let errPipe = Pipe()
    /// Everything the child has written to stderr, kept only until the URL turns
    /// up so that a failed launch can be shown to the user in full.
    private var transcript = ""
    private var onURL: ((Result<URL, Error>) -> Void)?
    private let lock = NSLock()

    var isRunning: Bool {
        process.isRunning
    }

    /// Start the board and call back with the tokenised URL it prints.
    ///
    /// Port 0 rather than the board's default 8787: the shell always runs its own
    /// server, so it can never collide with a `just board` started by hand, and
    /// the board reports the port it actually bound rather than the one it was
    /// asked for.
    func start(_ completion: @escaping (Result<URL, Error>) -> Void) {
        guard let root = Bundle.main.object(forInfoDictionaryKey: Shell.repoRootKey) as? String,
              let python = Bundle.main.object(forInfoDictionaryKey: Shell.pythonKey) as? String,
              !root.isEmpty, !python.isEmpty
        else {
            completion(.failure(StartError.notConfigured))
            return
        }

        onURL = completion
        // The interpreter is run directly rather than through `env`, so the
        // child pid is python's own and the terminate below reaches the server
        // rather than a surviving wrapper.
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = ["scripts/board", "--no-open", "--port", "0"]
        process.currentDirectoryURL = URL(fileURLWithPath: root)
        process.environment = Self.childEnvironment(
            path: Bundle.main.object(forInfoDictionaryKey: Shell.pathKey) as? String
        )
        process.standardError = errPipe

        errPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            self?.absorb(String(decoding: data, as: UTF8.self))
        }

        process.terminationHandler = { [weak self] proc in
            self?.deliver(.failure(StartError.exited(
                code: proc.terminationStatus,
                output: self?.snapshotTranscript() ?? ""
            )))
        }

        do {
            try process.run()
        } catch {
            deliver(.failure(error))
        }
    }

    /// This process's environment with the baked `PATH` substituted in.
    ///
    /// Everything else is inherited rather than built from nothing, so the child
    /// keeps `HOME`, `TMPDIR` and anything else the board or the tools it calls
    /// read. An absent or empty key leaves the inherited `PATH` alone: a shell
    /// built before this was baked still runs, on the terms it always had.
    static func childEnvironment(path: String?) -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        if let path, !path.isEmpty {
            environment["PATH"] = path
        }
        return environment
    }

    private func snapshotTranscript() -> String {
        lock.lock()
        defer { lock.unlock() }
        return transcript
    }

    /// Scan the child's stderr for the URL, then keep draining it for good.
    ///
    /// The draining is not optional: an unread pipe fills at 64 KB and the write
    /// that fills it blocks, which would wedge the server rather than merely lose
    /// its logging. Forwarding to this process's stderr keeps that output
    /// somewhere a developer can still read it.
    private func absorb(_ chunk: String) {
        FileHandle.standardError.write(Data(chunk.utf8))

        lock.lock()
        guard onURL != nil else {
            lock.unlock()
            return
        }
        transcript += chunk
        let found = Self.firstLoopbackURL(in: transcript)
        lock.unlock()

        if let found {
            deliver(.success(found))
        }
    }

    /// The board announces itself as `board: <name> on http://127.0.0.1:<port>/?…`.
    static func firstLoopbackURL(in text: String) -> URL? {
        let pattern = #"http://127\.0\.0\.1:\d+/\S*"#
        guard let range = text.range(of: pattern, options: .regularExpression) else { return nil }
        return URL(string: String(text[range]))
    }

    /// Call the completion at most once, whichever of URL or death arrives first.
    private func deliver(_ result: Result<URL, Error>) {
        lock.lock()
        let handler = onURL
        onURL = nil
        if case .success = result { transcript = "" }
        lock.unlock()

        guard let handler else { return }
        DispatchQueue.main.async { handler(result) }
    }

    /// Stop the board. Every ordinary quit comes through here, including a
    /// `SIGTERM` from a terminal, which the app traps for this reason. Only
    /// `SIGKILL` escapes it, because nothing can run on that path.
    func stop() {
        errPipe.fileHandleForReading.readabilityHandler = nil
        process.terminationHandler = nil
        guard process.isRunning else { return }
        process.terminate()
        // A moment to honour SIGTERM before the harder option, so the server
        // closes its socket rather than leaving the port in TIME_WAIT.
        if !process.waitUntilExit(before: Date().addingTimeInterval(3)) {
            kill(process.processIdentifier, SIGKILL)
        }
    }
}

private extension Process {
    /// `waitUntilExit` with a deadline, so a wedged child cannot hang the quit.
    func waitUntilExit(before deadline: Date) -> Bool {
        while isRunning, Date() < deadline {
            usleep(50000)
        }
        return !isRunning
    }
}

// MARK: - The application

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let server = BoardServer()
    private var window: NSWindow!
    private var webView: WKWebView!

    /// Held for the app's lifetime: a cancelled or deallocated signal source
    /// stops firing, which would silently restore the orphaning this prevents.
    private var signalSources: [DispatchSourceSignal] = []

    func applicationDidFinishLaunching(_: Notification) {
        buildMenu()
        buildWindow()
        trapTerminationSignals()
        server.start { [weak self] result in
            switch result {
            case let .success(url):
                self?.webView.load(URLRequest(url: url))
            case let .failure(error):
                self?.presentFatal(error)
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool {
        true
    }

    func applicationWillTerminate(_: Notification) {
        server.stop()
    }

    /// Route `SIGTERM` / `SIGINT` through the normal quit.
    ///
    /// AppKit installs no handler for either, so their default action ends the
    /// process without ever running `applicationWillTerminate` — which orphans
    /// the server and leaves it holding its port. A plain `kill <pid>` is an
    /// ordinary way to stop a windowed app from a terminal, so it has to clean
    /// up like any other quit. `SIGKILL` still cannot be caught, and that one
    /// case does leave the Python behind.
    private func trapTerminationSignals() {
        for sig in [SIGTERM, SIGINT] {
            // The default action must be disabled first, or it fires before the
            // dispatch source is ever consulted.
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { NSApp.terminate(nil) }
            source.resume()
            signalSources.append(source)
        }
    }

    private func buildWindow() {
        let config = WKWebViewConfiguration()
        // The board drives real work — reordering builds, putting a build on a
        // phone — so its page must not be resurrected from a store that outlives
        // the server whose token authorised it.
        config.websiteDataStore = .nonPersistent()

        webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        // A large part of why this app exists: a trackpad pinch over the board
        // magnified the page instead of doing nothing.
        webView.allowsMagnification = false

        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1440, height: 900),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Patchly Board"
        window.contentView = webView
        window.setFrameAutosaveName(Shell.windowAutosaveName)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func presentFatal(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "The board could not start"
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .critical
        alert.addButton(withTitle: "Quit")
        alert.runModal()
        NSApp.terminate(nil)
    }

    @objc private func reloadPage() {
        webView.reload()
    }

    /// The menu is not decoration. Without an Edit menu the standard editing
    /// selectors have nothing bound to them and ⌘C / ⌘V stop working inside the
    /// web view, which on a page whose main surface is a terminal is the
    /// difference between usable and not.
    private func buildMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(
            withTitle: "Hide Patchly Board",
            action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h"
        )
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "Quit Patchly Board",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(
            withTitle: "Select All",
            action: #selector(NSText.selectAll(_:)),
            keyEquivalent: "a"
        )
        editItem.submenu = editMenu
        main.addItem(editItem)

        let viewItem = NSMenuItem()
        let viewMenu = NSMenu(title: "View")
        viewMenu.addItem(withTitle: "Reload", action: #selector(reloadPage), keyEquivalent: "r")
        viewMenu.addItem(
            withTitle: "Enter Full Screen",
            action: #selector(NSWindow.toggleFullScreen(_:)),
            keyEquivalent: "f"
        )
        viewItem.submenu = viewMenu
        main.addItem(viewItem)

        NSApp.mainMenu = main
    }
}

// MARK: - Navigation

extension AppDelegate: WKNavigationDelegate, WKUIDelegate {
    /// Keep the window on the board and hand everything else to the real browser.
    /// Without this, clicking a PR link would navigate the shell to GitHub and
    /// leave no way back: the window has no address bar and no history UI, by
    /// design.
    func webView(
        _: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }
        if url.host == "127.0.0.1" || url.host == "localhost" || url.scheme == "about" {
            decisionHandler(.allow)
        } else {
            NSWorkspace.shared.open(url)
            decisionHandler(.cancel)
        }
    }

    /// A `target="_blank"` never gets a second web view; it goes to the browser
    /// for the same reason as above.
    func webView(
        _: WKWebView,
        createWebViewWith _: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures _: WKWindowFeatures
    ) -> WKWebView? {
        if let url = navigationAction.request.url {
            NSWorkspace.shared.open(url)
        }
        return nil
    }

    /// JavaScript's dialogs, which a `WKWebView` will not show on its own.
    ///
    /// WebKit routes `alert`, `confirm` and `prompt` through the UI delegate and
    /// does nothing at all when it declines them — `confirm()` then returns
    /// `false` without anything appearing on screen. The board guards its one
    /// destructive action, removing a saved prompt, behind exactly such a
    /// `confirm`, so in this window that button silently did nothing: no
    /// question asked and no removal performed.
    ///
    /// All three are implemented rather than only the one in use today, because
    /// the failure is silent in both directions — a later `alert` would vanish
    /// unseen and a later `prompt` would read as an empty answer — and a page
    /// cannot tell that its dialog never appeared.
    func webView(
        _: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame _: WKFrameInfo,
        completionHandler: @escaping () -> Void
    ) {
        panel(message, buttons: ["OK"]) { _ in completionHandler() }
    }

    func webView(
        _: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame _: WKFrameInfo,
        completionHandler: @escaping (Bool) -> Void
    ) {
        // Cancel first in the returned order but second on screen: `NSAlert`
        // makes the first button the default, and the default on a destructive
        // question should not be the one that goes through with it.
        panel(message, buttons: ["OK", "Cancel"]) { response in
            completionHandler(response == .alertFirstButtonReturn)
        }
    }

    func webView(
        _: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame _: WKFrameInfo,
        completionHandler: @escaping (String?) -> Void
    ) {
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 22))
        field.stringValue = defaultText ?? ""
        panel(prompt, buttons: ["OK", "Cancel"], accessory: field) { response in
            // nil, not "": the page distinguishes a cancelled prompt from an
            // empty answer, and reporting the wrong one is a silent lie.
            completionHandler(response == .alertFirstButtonReturn ? field.stringValue : nil)
        }
    }

    /// Show one dialog as a sheet on the board's own window.
    ///
    /// A sheet rather than a free-floating modal because the dialog belongs to
    /// this window, and `beginSheetModal` does not block the main thread the way
    /// `runModal` would — WebKit is waiting on the completion handler, and a
    /// blocked main thread while it waits is a deadlock in the making.
    private func panel(
        _ message: String,
        buttons: [String],
        accessory: NSView? = nil,
        done: @escaping (NSApplication.ModalResponse) -> Void
    ) {
        let alert = NSAlert()
        // The board writes these as a sentence plus context separated by blank
        // lines, so the first line is the question and the rest is detail.
        let parts = message.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        alert.messageText = String(parts.first ?? "")
        alert.informativeText = parts.count > 1
            ? String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            : ""
        for title in buttons {
            alert.addButton(withTitle: title)
        }
        if let accessory {
            alert.accessoryView = accessory
        }
        guard let window else {
            done(alert.runModal())
            return
        }
        alert.beginSheetModal(for: window, completionHandler: done)
        if let field = accessory {
            window.makeFirstResponder(field)
        }
    }

    func webView(_: WKWebView, didFail _: WKNavigation!, withError error: Error) {
        presentLoadFailure(error)
    }

    func webView(_: WKWebView, didFailProvisionalNavigation _: WKNavigation!, withError error: Error) {
        presentLoadFailure(error)
    }

    /// A load can fail transiently while the server is alive, and the page's own
    /// retry covers that. A load that fails once the server is gone cannot
    /// recover, and a blank window with no explanation is the worst outcome.
    private func presentLoadFailure(_ error: Error) {
        guard !server.isRunning else { return }
        presentFatal(error)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
