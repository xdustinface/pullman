import AppKit
import WebKit

/// The ops board as a macOS application rather than a browser tab.
///
/// The board itself is untouched: this spawns `python3 <pullman clone>` in the
/// project's checkout, as running it by hand does, and shows the page it serves
/// in a `WKWebView`. What it buys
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
    /// ties a built shell to one project's main checkout.
    static let repoRootKey = "PullmanRepoRoot"
    /// The Pullman clone the server runs from, baked for the same reason.
    static let homeKey = "PullmanHome"
    /// The interpreter, baked for the same reason and then some. An app launched
    /// from Finder gets launchd's `PATH` (`/usr/bin:/bin:/usr/sbin:/sbin`), not
    /// the shell's, so `/usr/bin/env python3` finds Xcode's Python 3.9 rather
    /// than whichever modern one the shell would use — and the board imports
    /// `tomllib`, which is 3.11+. The build resolves the interpreter it can
    /// prove works and writes the absolute path here, so nothing depends on the
    /// environment the app happens to be launched with.
    static let pythonKey = "PullmanPython"
    /// The building shell's `PATH`, baked for the reason above taken one layer
    /// out. The interpreter is only the first thing launchd's `PATH` hides: the
    /// board shells out to `zmx` for its sessions, `gh` for the pull requests
    /// and the merge queue, and `just` for the build lanes, all of them in
    /// Homebrew and none of them reachable from `/usr/bin:/bin:/usr/sbin:/sbin`.
    /// A board that cannot see them is not an app that fails to start — it is a
    /// board that renders, refuses every session, and reports a machine with
    /// nothing on it, which is worse.
    static let pathKey = "PullmanPath"
    static let windowAutosaveName = "PullmanWindow"
    /// The bundle's own name, "Pullman · <name>", so each project's window says which it is.
    static var appName: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Pullman"
    }
    /// What the page posts to move the window from one of its own bars.
    /// `web/js/terminal.js` names it too, as `WINDOW_DRAG_MESSAGE`.
    static let windowDragMessage = "windowDrag"
    /// How old a press may be and still start a drag, in seconds. The page's
    /// request lands a few milliseconds after the press, never this late.
    static let windowDragWindow: TimeInterval = 0.5
}

// MARK: - The board server

/// The board server child process, owned by this app.
final class BoardServer {
    enum StartError: LocalizedError {
        case notConfigured
        case exited(code: Int32, output: String)

        var errorDescription: String? {
            switch self {
            case .notConfigured:
                "This build is missing its repo root, its Pullman clone or its Python "
                    + "interpreter. Rebuild it with `pullman/shell/build.sh <repo>`."
            case let .exited(code, output):
                "The board server exited with status \(code).\n\n\(output)"
            }
        }
    }

    private let process = Process()
    private let errPipe = Pipe()
    /// The child's stdin, held open for as long as this app lives and never
    /// written to. It exists so the kernel can do what the quit path cannot: on
    /// `SIGKILL`, a force quit or a crash, `applicationWillTerminate` never
    /// runs and `stop()` is never called, but every fd this process holds is
    /// closed regardless — and the server, blocked reading the other end, sees
    /// end-of-file and stops itself. Without it an orphaned server keeps its
    /// port and the state directory, so the next start is refused and the user
    /// is left restarting an app that cannot replace what is already there.
    private let lifelinePipe = Pipe()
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
    /// Port 0 rather than the port derived from the board's name: the shell
    /// always runs its own server, so it can never collide with a board
    /// started by hand, and the board reports the port it actually bound
    /// rather than the one it was asked for.
    func start(_ completion: @escaping (Result<URL, Error>) -> Void) {
        guard let root = Bundle.main.object(forInfoDictionaryKey: Shell.repoRootKey) as? String,
              let home = Bundle.main.object(forInfoDictionaryKey: Shell.homeKey) as? String,
              let python = Bundle.main.object(forInfoDictionaryKey: Shell.pythonKey) as? String,
              !root.isEmpty, !home.isEmpty, !python.isEmpty
        else {
            completion(.failure(StartError.notConfigured))
            return
        }

        onURL = completion
        // The interpreter is run directly rather than through `env`, so the
        // child pid is python's own and the terminate below reaches the server
        // rather than a surviving wrapper.
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = [home, "--no-open", "--port", "0", "--exit-with-parent"]
        process.currentDirectoryURL = URL(fileURLWithPath: root)
        process.environment = Self.childEnvironment(
            path: Bundle.main.object(forInfoDictionaryKey: Shell.pathKey) as? String
        )
        process.standardError = errPipe
        // The read end becomes the child's stdin; the write end stays here.
        process.standardInput = lifelinePipe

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

    /// The board announces itself as `pullman: <name> on http://127.0.0.1:<port>/?…`.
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
    /// `SIGTERM` from a terminal, which the app traps for this reason. This is
    /// the fast path, not the guarantee: `SIGKILL` and a crash still escape it,
    /// because nothing can run on those, and the lifeline pipe is what covers
    /// them.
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

    private var quitHold: QuitHold?
    private var keyMonitor: Any?
    /// The press a window drag starts from, kept because the page asks for the
    /// drag a few milliseconds after the press reached it.
    private var lastMouseDown: NSEvent?
    private var mouseMonitor: Any?

    func applicationDidFinishLaunching(_: Notification) {
        buildMenu()
        buildWindow()
        watchForQuit()
        watchForDragPresses()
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
    /// up like any other quit. `SIGKILL` still cannot be caught, and the
    /// lifeline pipe on the child's stdin is what stops the board in that case.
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
        // Tell the page it is in this window, so it can keep its top-left corner
        // clear of the traffic lights that now float over it. The same page is
        // served to a browser by a board started by hand, where there is no title bar and
        // an inset would be a gap for nothing, so this cannot be assumed in CSS.
        //
        // At document start, or the first paint happens before the class lands
        // and the header jumps down as it arrives.
        config.userContentController.addUserScript(WKUserScript(
            source: "document.documentElement.classList.add('shell')",
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        // The page's own bars move the window, the way a title bar does. The
        // window keeps its real title bar, but the page runs up underneath it,
        // so only the strip it covers could drag: the lower part of the band
        // took every press and the window would not move from it. A web view
        // cannot mark a drag region itself, so the page names the press and
        // this side starts the drag from it.
        config.userContentController.add(self, name: Shell.windowDragMessage)

        webView = ClickThroughWebView(frame: .zero, configuration: config)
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
        window.title = Shell.appName
        // Seamless rather than frameless: the page runs the full height of the
        // window and paints its own background behind the title bar, so there is
        // no separate band in a colour the board did not choose — and the theme
        // follows the page for free, which a window background set from here
        // could not do without being told about every day/night switch.
        //
        // The frame itself is kept. Losing `.titled` would take the traffic
        // lights and the drag region with it, leaving a window that cannot be
        // moved or closed except through the menu.
        window.styleMask.insert(.fullSizeContentView)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.contentView = webView
        window.setFrameAutosaveName(Shell.windowAutosaveName)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Watch for ⌘Q by hand, because quitting has to be held rather than pressed.
    ///
    /// The board is a window full of live sessions, and quitting it takes every
    /// one of them down. ⌘Q sits one key away from ⌘W, which closes a view, and
    /// on this keyboard that is a slip worth a deliberate hold.
    ///
    /// A local monitor rather than a menu shortcut: a key equivalent is delivered
    /// once, on the way down, with nothing said about how long it stayed there.
    private func watchForQuit() {
        let matching: NSEvent.EventTypeMask = [.keyDown, .flagsChanged]
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: matching) { [weak self] event in
            guard let self else { return event }
            if event.type == .flagsChanged {
                // Letting go of Command is letting go of the shortcut, and it is
                // the release that actually arrives: macOS withholds key-up while
                // Command is down, so watching for a `q` release alone would wait
                // for an event that never comes.
                if !event.modifierFlags.contains(.command) { quitHold?.cancel() }
                return event
            }
            let onlyCommand = event.modifierFlags
                .intersection(.deviceIndependentFlagsMask)
                .subtracting(.function) == .command
            guard onlyCommand, event.charactersIgnoringModifiers?.lowercased() == "q" else {
                return event
            }
            // Auto-repeat while the key is held is not a second press.
            if !event.isARepeat { beginQuitHold() }
            return nil
        }
    }

    private func beginQuitHold() {
        if let hold = quitHold {
            // Still counting means this is the same press arriving again, and
            // restarting it would make the hold unreachable by holding.
            if hold.isCounting { return }
            // Otherwise it is the last one winding down — its warning showing, or
            // its panel fading. Pressing again is a fresh intent and must be
            // treated as one: waiting out somebody else's animation reads as ⌘Q
            // being ignored, which is exactly what a shortcut must never do.
            hold.abort()
            quitHold = nil
        }
        let hold = QuitHold(over: window)
        quitHold = hold
        hold.start(
            onQuit: { NSApp.terminate(nil) },
            // Only if it is still the current one: a hold replaced mid-wind-down
            // finishes after its replacement started, and clearing blindly would
            // drop the live one on the floor.
            onEnd: { [weak self, weak hold] in
                if self?.quitHold === hold { self?.quitHold = nil }
            }
        )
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
            withTitle: "Hide \(Shell.appName)",
            action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h"
        )
        appMenu.addItem(.separator())
        // Deliberately carries no key equivalent. A menu shortcut fires once on
        // key-down and quits there and then, which is the whole thing being
        // prevented — ⌘Q is watched for by hand below so it can be held rather
        // than pressed. Choosing Quit from the menu still quits at once, because
        // reaching into a menu is already the deliberate act the hold exists to
        // require.
        appMenu.addItem(
            withTitle: "Quit \(Shell.appName)",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: ""
        )
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        // A text box in the page only undoes when a menu item sends `undo:` to
        // it, so without these ⌘Z does nothing anywhere on the board.
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        let plainPaste = editMenu.addItem(
            withTitle: "Paste and Match Style",
            action: #selector(NSTextView.pasteAsPlainText(_:)),
            keyEquivalent: "V"
        )
        plainPaste.keyEquivalentModifierMask = [.command, .option]
        editMenu.addItem(withTitle: "Delete", action: #selector(NSText.delete(_:)), keyEquivalent: "")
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

extension AppDelegate: WKScriptMessageHandler {
    /// Keep the latest left press. `performDrag` needs the event that began
    /// the gesture, and the page's request arrives after that event has gone.
    private func watchForDragPresses() {
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            self?.lastMouseDown = event
            return event
        }
    }

    func userContentController(_: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == Shell.windowDragMessage,
              let press = lastMouseDown,
              press.window === window,
              // Still held and still recent. A quick click is over before the
              // message lands, and a drag started from it would follow a button
              // that is no longer down.
              NSEvent.pressedMouseButtons & 1 == 1,
              ProcessInfo.processInfo.systemUptime - press.timestamp < Shell.windowDragWindow
        else { return }
        window.performDrag(with: press)
    }
}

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
            handOff(url)
            decisionHandler(.cancel)
        }
    }

    /// Give a URL to the browser, but only one the browser can be expected to
    /// take.
    ///
    /// Everything here arrives from a terminal transcript, where the link addon
    /// finds URLs in whatever a program happened to print. Handing an arbitrary
    /// scheme to `NSWorkspace` asks LaunchServices to find an *application* to
    /// register it, and when there is none macOS puts a Finder dialog on screen
    /// saying "The application can't be opened. -50" — a modal error about a
    /// word in a log line, which the reader cannot act on and did not ask for.
    ///
    /// So the schemes a link is allowed to be are named, and anything else is
    /// dropped. Dropping is the right failure: the alternative is a dialog for
    /// text that was never a link.
    private func handOff(_ url: URL) {
        guard let scheme = url.scheme?.lowercased(),
              ["http", "https", "mailto", "file"].contains(scheme)
        else { return }
        NSWorkspace.shared.open(url)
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
            handOff(url)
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

// MARK: - Clicking into the window

/// A web view whose first click does the thing it was aimed at.
///
/// AppKit's default is to spend the click that activates a window: the window
/// comes forward and the view underneath never hears about it. On an ordinary
/// document that is a kindness, since a stray click cannot edit anything by
/// accident. This window is a deck of buttons somebody glances at while working
/// elsewhere, so it turns every action into two clicks — and the first one looks
/// like the board ignoring them, which is worse than the accident it prevents.
private final class ClickThroughWebView: WKWebView {
    override func acceptsFirstMouse(for _: NSEvent?) -> Bool {
        true
    }
}

// MARK: - Holding ⌘Q

/// The hold that stands between ⌘Q and every running session, and the strip of
/// progress that shows it filling.
///
/// Presented as a panel over the window rather than drawn into the page: the web
/// view is showing a terminal that may be mid-repaint, and the one moment this
/// has to be legible is the moment somebody is trying to leave.
private final class QuitHold {
    /// Long enough that a slip cannot reach it, short enough that meaning it is
    /// not a chore. ⌘Q is one key from ⌘W, which is what makes the slip likely.
    private static let required: TimeInterval = 0.9
    /// Under this, the key was tapped rather than held, and the panel says so
    /// instead of vanishing — a bar that appears and disappears explains nothing.
    private static let tap: TimeInterval = 0.35
    private static let qKeyCode: CGKeyCode = 12

    private let panel: NSPanel
    private let bar: NSView
    private let barWidth: NSLayoutConstraint
    private let label: NSTextField
    private let track: NSView
    private weak var over: NSWindow?

    private var began = Date()
    private var ticker: Timer?
    private var onEnd: (() -> Void)?

    init(over window: NSWindow?) {
        self.over = window
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 260, height: 64),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        // Never takes focus: the key being held belongs to the window underneath,
        // and a panel that stole first responder would end the hold by existing.
        panel.ignoresMouseEvents = true

        let blur = NSVisualEffectView(frame: panel.contentRect(forFrameRect: panel.frame))
        blur.material = .hudWindow
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.wantsLayer = true
        blur.layer?.cornerRadius = 12
        blur.layer?.masksToBounds = true
        panel.contentView = blur

        label = NSTextField(labelWithString: "Hold ⌘Q to quit")
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = .labelColor
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        blur.addSubview(label)

        track = NSView()
        track.wantsLayer = true
        track.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.15).cgColor
        track.layer?.cornerRadius = 2
        track.translatesAutoresizingMaskIntoConstraints = false
        blur.addSubview(track)

        bar = NSView()
        bar.wantsLayer = true
        bar.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        bar.layer?.cornerRadius = 2
        bar.translatesAutoresizingMaskIntoConstraints = false
        track.addSubview(bar)

        barWidth = bar.widthAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: blur.centerXAnchor),
            label.topAnchor.constraint(equalTo: blur.topAnchor, constant: 16),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: blur.leadingAnchor, constant: 14),

            track.centerXAnchor.constraint(equalTo: blur.centerXAnchor),
            track.topAnchor.constraint(equalTo: label.bottomAnchor, constant: 12),
            track.widthAnchor.constraint(equalToConstant: 200),
            track.heightAnchor.constraint(equalToConstant: 4),

            bar.leadingAnchor.constraint(equalTo: track.leadingAnchor),
            bar.topAnchor.constraint(equalTo: track.topAnchor),
            bar.bottomAnchor.constraint(equalTo: track.bottomAnchor),
            barWidth
        ])
    }

    func start(onQuit: @escaping () -> Void, onEnd: @escaping () -> Void) {
        self.onEnd = onEnd
        began = Date()
        show()
        // Polled rather than driven by key-up, because macOS does not deliver
        // key-up while Command is held — the key's own state is the only reading
        // that stays true for the whole hold.
        //
        // Added to the run loop's common modes by hand rather than through
        // `Timer.scheduledTimer`, which installs in the default mode alone. A key
        // being held is exactly when AppKit runs the loop in event-tracking mode
        // instead, and a default-mode timer does not fire there — so the bar
        // stalled part-filled and the hold only elapsed once the loop came
        // back, which is felt as a hold far longer than the one being asked for.
        let ticking = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            let held = Date().timeIntervalSince(began)
            let down = CGEventSource.keyState(.combinedSessionState, key: Self.qKeyCode)
                && NSEvent.modifierFlags.contains(.command)
            if held >= Self.required {
                finish()
                onQuit()
                return
            }
            if !down {
                if held < Self.tap { warn() } else { finish() }
                return
            }
            barWidth.constant = 200 * CGFloat(min(1, held / Self.required))
        }
        RunLoop.main.add(ticking, forMode: .common)
        ticker = ticking
    }

    /// Whether the clock is still running. False once the key is let go, while
    /// the warning is showing or the panel is fading — the window in which a
    /// fresh press must replace this one rather than be swallowed by it.
    var isCounting: Bool {
        ticker != nil
    }

    /// Tear down at once, with no fade and no completion.
    ///
    /// For the case where another hold is taking over: an animated dismissal
    /// would leave two panels on screen and call back after its replacement had
    /// already started.
    func abort() {
        ticker?.invalidate()
        ticker = nil
        onEnd = nil
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
    }

    /// Let go early. A hold that had visibly started just closes; a tap says why
    /// nothing happened, because otherwise ⌘Q reads as a shortcut that is broken.
    func cancel() {
        guard ticker != nil else { return }
        if Date().timeIntervalSince(began) < Self.tap { warn() } else { finish() }
    }

    private func warn() {
        ticker?.invalidate()
        ticker = nil
        // Kept in step with `required` rather than spelled out, so shortening
        // the hold can never leave the panel asking for a duration nobody is
        // being held to.
        label.stringValue = "Keep ⌘Q held to quit"
        barWidth.constant = 0
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in self?.finish() }
    }

    private func show() {
        guard let over, let screen = over.screen ?? NSScreen.main else { return }
        let frame = over.frame
        let size = panel.frame.size
        // Low on the window, where a HUD belongs and where it cannot cover the
        // session header somebody may be reading as they decide to leave.
        panel.setFrameOrigin(NSPoint(
            x: frame.midX - size.width / 2,
            y: max(screen.visibleFrame.minY + 24, frame.minY + 90)
        ))
        panel.alphaValue = 0
        over.addChildWindow(panel, ordered: .above)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.12
            panel.animator().alphaValue = 1
        }
    }

    private func finish() {
        ticker?.invalidate()
        ticker = nil
        let done = onEnd
        onEnd = nil
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            panel.animator().alphaValue = 0
        } completionHandler: { [panel] in
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
            done?()
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
