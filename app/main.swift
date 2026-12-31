// Read Aloud: a small Mac app around server.py. It starts the local server,
// shows the page in its own window, and adds a menu bar icon.
import Cocoa
import WebKit
import PDFKit
import Carbon.HIToolbox
import Sparkle

// READ_ALOUD_PORT lets a test copy run beside the real one.
let pageURL = URL(string: "http://127.0.0.1:\(ProcessInfo.processInfo.environment["READ_ALOUD_PORT"] ?? "4777")/")!

// The text of every page, or nil if the PDF can't be opened or is locked.
func pdfText(_ url: URL) -> String? {
    guard let doc = PDFDocument(url: url), !doc.isLocked else { return nil }
    return (0..<doc.pageCount).compactMap { doc.page(at: $0)?.string }.joined(separator: "\n\n")
}

// "--pdf-text <path>" prints a PDF's text and exits, without starting the app.
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--pdf-text" {
    guard let text = pdfText(URL(fileURLWithPath: CommandLine.arguments[2])) else {
        FileHandle.standardError.write(Data("Can't open PDF: \(CommandLine.arguments[2])\n".utf8))
        exit(1)
    }
    print(text)
    exit(0)
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, WKNavigationDelegate, NSMenuDelegate {
    var window: NSWindow!
    var webView: WKWebView!
    var statusItem: NSStatusItem!
    var server: Process?
    var deadline = Date()
    var pageReady = false
    var pendingJS: [String] = []
    var hotKey: EventHotKeyRef?
    var updater: SPUStandardUpdaterController?   // nil in a local build, which has no update feed

    func applicationDidFinishLaunching(_ note: Notification) {
        if Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil {
            updater = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
        }
        buildMenu()
        buildWindow()
        buildStatusItem()
        registerHotKey()
        NSApp.servicesProvider = self
        if let python = findPython() {
            startServer(python)
            showMessage("Starting Read Aloud…")
            deadline = Date().addingTimeInterval(150)
            waitForServer()
        } else {
            showMessage("<span>Read Aloud needs Python 3. <a style='color:#5cc8c2' href='https://www.python.org/downloads/macos/'>Install it from python.org</a>, then reopen Read Aloud.</span>")
        }
        showWindow()
    }

    // MARK: server

    func findPython() -> String? {
        let pythons = ["/Library/Frameworks/Python.framework/Versions/Current/bin/python3",
                       "/opt/homebrew/bin/python3", "/usr/local/bin/python3"]
        if let found = pythons.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) { return found }
        // macOS always has /usr/bin/python3, but it only works once Apple's command line tools are installed.
        let check = Process()
        check.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        check.arguments = ["-p"]
        check.standardOutput = FileHandle.nullDevice
        check.standardError = FileHandle.nullDevice
        guard (try? check.run()) != nil else { return nil }
        check.waitUntilExit()
        return check.terminationStatus == 0 ? "/usr/bin/python3" : nil
    }

    func startServer(_ python: String) {
        let res = Bundle.main.resourceURL!
        let p = Process()
        p.executableURL = URL(fileURLWithPath: python)
        p.arguments = [res.appendingPathComponent("server.py").path]
        p.currentDirectoryURL = res
        var env = ProcessInfo.processInfo.environment
        let home = NSHomeDirectory()
        env["PATH"] = "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:" + (env["PATH"] ?? "")
        env["READ_ALOUD_NO_OPEN"] = "1"
        p.environment = env
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run(); server = p } catch { server = nil }
    }

    func waitForServer() {
        var req = URLRequest(url: pageURL)
        req.timeoutInterval = 3
        req.cachePolicy = .reloadIgnoringLocalCacheData
        URLSession.shared.dataTask(with: req) { _, response, _ in
            DispatchQueue.main.async {
                if (response as? HTTPURLResponse)?.statusCode == 200 {
                    self.webView.load(URLRequest(url: pageURL))
                } else if Date() < self.deadline {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self.waitForServer() }
                } else {
                    self.showMessage("Read Aloud could not start. Quit and open it again.")
                }
            }
        }.resume()
    }

    func applicationWillTerminate(_ note: Notification) {
        server?.terminate()
    }

    // MARK: window

    func buildWindow() {
        let config = WKWebViewConfiguration()
        config.mediaTypesRequiringUserActionForPlayback = []
        webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = self
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1080, height: 740),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = "Read Aloud"
        window.minSize = NSSize(width: 560, height: 520)
        window.appearance = NSAppearance(named: .darkAqua)
        window.titlebarAppearsTransparent = true
        window.backgroundColor = NSColor(srgbRed: 0x16/255.0, green: 0x18/255.0, blue: 0x1d/255.0, alpha: 1)
        webView.setValue(false, forKey: "drawsBackground")
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = webView
        window.center()
        window.setFrameAutosaveName("ReadAloudEditor")
    }

    func showMessage(_ text: String) {
        let html = """
        <html><head><meta name="color-scheme" content="dark"></head>
        <body style="font:16px -apple-system;display:flex;align-items:center;justify-content:center;height:100vh;margin:0;color:#8d95a3;background:#16181d">\(text)</body></html>
        """
        webView.loadHTMLString(html, baseURL: nil)
    }

    @objc func showWindow() {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)  // nil if a file is opened before launch finishes
    }

    // Closing the window keeps the app (and any reading) going; the Dock or menu bar icon brings it back.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return true
    }

    // Links to other sites open in the browser, not in this window.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let url = action.request.url, let host = url.host, host != "127.0.0.1",
           url.scheme == "http" || url.scheme == "https" {
            NSWorkspace.shared.open(url)
            decisionHandler(.cancel)
        } else {
            decisionHandler(.allow)
        }
    }

    // MARK: page calls

    // Calls a global page function with one string, waiting for the page to load if needed.
    func send(_ function: String, _ text: String) {
        guard let json = try? JSONSerialization.data(withJSONObject: [text]),
              let arg = String(data: json, encoding: .utf8) else { return }
        let js = "\(function)(\(arg)[0])"
        if pageReady { webView.evaluateJavaScript(js, completionHandler: nil) } else { pendingJS.append(js) }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        pageReady = false
    }

    // Also fires for the "Starting…" message, which is not the page.
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView.url?.host == "127.0.0.1" else { return }
        pageReady = true
        for js in pendingJS { webView.evaluateJavaScript(js, completionHandler: nil) }
        pendingJS = []
    }

    // MARK: opening files

    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        guard let path = filenames.first else { return }
        let url = URL(fileURLWithPath: path)
        let text = url.pathExtension.lowercased() == "pdf" ? pdfText(url)
            : (try? String(contentsOf: url, encoding: .utf8)) ?? (try? String(contentsOf: url, encoding: .isoLatin1))
        showWindow()
        if let text = text, !isBlank(text) {
            send("openText", text)
            sender.reply(toOpenOrPrint: .success)
        } else {
            sender.reply(toOpenOrPrint: .failure)
            DispatchQueue.main.async {  // don't hold up launch with a modal
                let alert = NSAlert()
                alert.messageText = "No text to read in \(url.lastPathComponent)"
                alert.runModal()
            }
        }
    }

    // MARK: reading from other apps

    func isBlank(_ text: String) -> Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    // Selected text of the frontmost app. Nil without Accessibility access (never prompts here).
    func selectedText() -> String? {
        guard AXIsProcessTrusted() else { return nil }
        var focused: CFTypeRef?
        var selected: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let element = focused,
              AXUIElementCopyAttributeValue(element as! AXUIElement, kAXSelectedTextAttribute as CFString, &selected) == .success
        else { return nil }
        return selected as? String
    }

    // Reads the selection, or the clipboard if there is none. Used by the hotkey and the menu.
    @objc func readSelection() {
        // Look before showWindow, which moves focus to this app.
        if let text = selectedText(), !isBlank(text) {
            showWindow()
            send("readNow", text)
        } else {
            readClipboard()
        }
    }

    @objc func readClipboard() {
        showWindow()
        guard let text = NSPasteboard.general.string(forType: .string), !isBlank(text) else { return }
        send("readNow", text)
    }

    // "Read Aloud" in the Services and right-click menus (NSServices in build.sh).
    @objc func readSelectionService(_ pboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        guard let text = pboard.string(forType: .string), !isBlank(text) else {
            error.pointee = "No text to read."
            return
        }
        showWindow()
        send("readNow", text)
    }

    // Control+Option+R from any app. Carbon hotkeys need no permission.
    func registerHotKey() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, userData in
            Unmanaged<AppDelegate>.fromOpaque(userData!).takeUnretainedValue().readSelection()
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil)
        RegisterEventHotKey(UInt32(kVK_ANSI_R), UInt32(controlKey | optionKey),
                            EventHotKeyID(signature: 0x52644164, id: 1), GetApplicationEventTarget(), 0, &hotKey)
    }

    @objc func allowSelectionAccess() {
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    }

    // MARK: menu bar

    func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "speaker.wave.2.fill", accessibilityDescription: "Read Aloud")
        let menu = NSMenu()
        menu.delegate = self
        menuNeedsUpdate(menu)
        statusItem.menu = menu
    }

    // Rebuilt on each open, so the access item goes away once access is granted.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.addItem(withTitle: "Open Read Aloud", action: #selector(showWindow), keyEquivalent: "").target = self
        let selection = menu.addItem(withTitle: "Read Selection", action: #selector(readSelection), keyEquivalent: "r")
        selection.keyEquivalentModifierMask = [.control, .option]
        selection.target = self
        menu.addItem(withTitle: "Read Clipboard", action: #selector(readClipboard), keyEquivalent: "").target = self
        if !AXIsProcessTrusted() {
            menu.addItem(withTitle: "Allow Reading Selected Text…", action: #selector(allowSelectionAccess), keyEquivalent: "").target = self
        }
        menu.addItem(.separator())
        addUpdateItem(to: menu)
        menu.addItem(withTitle: "Quit Read Aloud", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    func addUpdateItem(to menu: NSMenu) {
        guard let updater = updater else { return }
        menu.addItem(withTitle: "Check for Updates…", action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)), keyEquivalent: "").target = updater
    }

    // MARK: main menu (needed for Cmd+V, Cmd+C, Cmd+Q to work)

    func buildMenu() {
        let main = NSMenu()
        let app = NSMenu()
        app.addItem(withTitle: "About Read Aloud", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        addUpdateItem(to: app)
        app.addItem(.separator())
        app.addItem(withTitle: "Hide Read Aloud", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: "Quit Read Aloud", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let win = NSMenu(title: "Window")
        win.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        win.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        win.addItem(withTitle: "Read Aloud", action: #selector(showWindow), keyEquivalent: "0").target = self
        for menu in [app, edit, win] {
            let item = NSMenuItem()
            item.submenu = menu
            main.addItem(item)
        }
        NSApp.mainMenu = main
        NSApp.windowsMenu = win
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
