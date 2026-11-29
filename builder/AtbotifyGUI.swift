// AtbotifyGUI.swift — a tiny AppKit front-end over the `atbotify` engine. Bundles the
// precompiled `atbotify` CLI + the dylib in its Resources and shells out to them, so the
// whole thing is one self-contained .app a person double-clicks. No Xcode/Python/Node.
import AppKit

final class Controller: NSObject, NSApplicationDelegate {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 404),
                          styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
    let tweetbotField = NSTextField(string: "/Applications/Tweetbot.app")
    let handleField = NSTextField(string: "")
    let pwField = NSSecureTextField(string: "")
    let pwCreate = NSButton(title: "Create password", target: nil, action: nil)
    static let appPasswordsURL = URL(string: "https://bsky.app/settings/app-passwords")!
    let log = NSTextView()
    let button = NSButton(title: "Create atbot…", target: nil, action: nil)

    /// The app is built without a nib, so it has no menu bar unless we make one. Without it
    /// there is no Quit / ⌘Q, and ⌘V doesn't work in the text fields (key equivalents for
    /// paste live on the Edit menu) — which matters for pasting an app password.
    func buildMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem(); main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About Make atbot", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Make atbot", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let others = appMenu.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        others.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Make atbot", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        let editItem = NSMenuItem(); main.addItem(editItem)
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit

        let windowItem = NSMenuItem(); main.addItem(windowItem)
        let win = NSMenu(title: "Window")
        win.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        win.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowItem.submenu = win
        NSApp.windowsMenu = win

        NSApp.mainMenu = main
    }

    /// One window, nothing to come back to: closing it quits.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationDidFinishLaunching(_ note: Notification) {
        buildMenu()
        window.title = "Make atbot"
        window.center()
        let v = NSView(frame: window.contentView!.bounds)

        func label(_ s: String, _ y: CGFloat) -> NSTextField {
            let l = NSTextField(labelWithString: s); l.frame = NSRect(x: 20, y: y, width: 480, height: 18); return l
        }
        func field(_ f: NSTextField, _ y: CGFloat, placeholder: String) {
            f.frame = NSRect(x: 20, y: y, width: 480, height: 24); f.placeholderString = placeholder
        }

        let title = NSTextField(labelWithString: "Turn your Tweetbot into a Bluesky client")
        title.font = .boldSystemFont(ofSize: 15); title.frame = NSRect(x: 20, y: 364, width: 480, height: 22)
        let sub = NSTextField(wrappingLabelWithString: "Point this at your installed Tweetbot and sign in with a Bluesky app password. Your copy is transformed on this Mac; nothing is uploaded.")
        sub.font = .systemFont(ofSize: 11); sub.textColor = .secondaryLabelColor; sub.frame = NSRect(x: 20, y: 314, width: 480, height: 46)

        v.addSubview(title); v.addSubview(sub)
        v.addSubview(label("Tweetbot app", 294)); field(tweetbotField, 270, placeholder: "/Applications/Tweetbot.app"); v.addSubview(tweetbotField)
        v.addSubview(label("Bluesky handle", 238)); field(handleField, 214, placeholder: "you.bsky.social"); v.addSubview(handleField)
        // No PDS field: atbot finds the account's PDS from the handle (its DID document).
        v.addSubview(label("App password", 182)); field(pwField, 158, placeholder: "xxxx-xxxx-xxxx-xxxx"); v.addSubview(pwField)
        // The button comes first on the row: make one in the browser, then paste it in.
        pwCreate.bezelStyle = .rounded
        pwCreate.toolTip = "Opens Bluesky's App Passwords settings in your browser"
        if let icon = defaultBrowserIcon() { pwCreate.image = icon; pwCreate.imagePosition = .imageLeading; pwCreate.imageHugsTitle = true }
        pwCreate.sizeToFit()
        let bw = max(pwCreate.frame.width + 8, 140)
        pwCreate.frame = NSRect(x: 16, y: 155, width: bw, height: 30)
        pwCreate.target = self; pwCreate.action = #selector(openAppPasswords); v.addSubview(pwCreate)
        pwField.frame = NSRect(x: 16 + bw + 8, y: 158, width: 500 - (16 + bw + 8), height: 24)
        let dmHint = NSTextField(labelWithString: "Tick “Allow access to your direct messages” for your DMs.")
        dmHint.font = .systemFont(ofSize: 11); dmHint.textColor = .secondaryLabelColor
        dmHint.frame = NSRect(x: 20, y: 128, width: 330, height: 16); v.addSubview(dmHint)

        button.frame = NSRect(x: 360, y: 118, width: 140, height: 32); button.bezelStyle = .rounded
        button.target = self; button.action = #selector(create); v.addSubview(button)

        let scroll = NSScrollView(frame: NSRect(x: 20, y: 20, width: 480, height: 88))
        scroll.hasVerticalScroller = true; scroll.borderType = .bezelBorder
        // The log has to start as wide as the scroll view and follow it: NSTextView() is
        // zero-sized, and with widthTracksTextView its text wrapped to a zero-width column,
        // so nothing ever showed (only a scroller for the invisible text).
        let content = scroll.contentSize
        log.frame = NSRect(origin: .zero, size: content)
        log.minSize = NSSize(width: 0, height: content.height)
        log.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        log.isVerticallyResizable = true; log.isHorizontallyResizable = false
        log.autoresizingMask = [.width]
        log.textContainer?.containerSize = NSSize(width: content.width, height: .greatestFiniteMagnitude)
        log.textContainer?.widthTracksTextView = true
        log.textContainerInset = NSSize(width: 2, height: 4)
        log.isEditable = false; log.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
        scroll.documentView = log; v.addSubview(scroll)

        window.contentView = v
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        // Testing: ATBOTIFY_TEST_OUT=<path> builds straight there with dummy credentials (no
        // save panel, nothing opened afterwards), so the log can be checked without typing.
        if let test = ProcessInfo.processInfo.environment["ATBOTIFY_TEST_OUT"] {
            build(to: URL(fileURLWithPath: test), handle: "test.invalid", pw: "test", openWhenDone: false)
        }
    }

    func append(_ s: String) {
        DispatchQueue.main.async {
            self.log.textStorage?.append(NSAttributedString(string: s, attributes: [.foregroundColor: NSColor.textColor, .font: NSFont.monospacedSystemFont(ofSize: 10, weight: .regular)]))
            self.log.scrollToEndOfDocument(nil)
        }
    }

    @objc func openAppPasswords() {
        NSWorkspace.shared.open(Controller.appPasswordsURL)
    }

    /// The icon of whichever browser opens web links, at button size. (LSCopy… rather than
    /// NSWorkspace.urlForApplication(toOpen:), which needs macOS 12.)
    func defaultBrowserIcon() -> NSImage? {
        guard let app = LSCopyDefaultApplicationURLForURL(Controller.appPasswordsURL as CFURL, .all, nil)?.takeRetainedValue() as URL? else { return nil }
        let icon = NSWorkspace.shared.icon(forFile: app.path)
        icon.size = NSSize(width: 16, height: 16)
        return icon
    }

    @objc func create() {
        guard let res = Bundle.main.resourcePath else { return }
        let atbotify = res + "/atbotify"
        let dylib = res + "/libtweetbot-atproto.dylib"
        guard FileManager.default.fileExists(atPath: atbotify), FileManager.default.fileExists(atPath: dylib) else {
            append("✗ bundled atbotify/dylib missing\n"); return
        }
        let handle = handleField.stringValue.trimmingCharacters(in: .whitespaces)
        let pw = pwField.stringValue.trimmingCharacters(in: .whitespaces)
        if handle.isEmpty || pw.isEmpty { append("✗ enter your Bluesky handle and app password\n"); return }

        let save = NSSavePanel()
        save.nameFieldStringValue = "atbot.app"
        save.directoryURL = URL(fileURLWithPath: (NSHomeDirectory() as NSString).appendingPathComponent("Applications"))
        save.begin { resp in
            guard resp == .OK, let out = save.url else { return }
            self.build(to: out, handle: handle, pw: pw, openWhenDone: true)
        }
    }

    func build(to out: URL, handle: String, pw: String, openWhenDone: Bool) {
        guard let res = Bundle.main.resourcePath else { return }
        let atbotify = res + "/atbotify", dylib = res + "/libtweetbot-atproto.dylib"
        self.button.isEnabled = false
        self.append("Building \(out.path)…\n")
        let args = ["--tweetbot", self.tweetbotField.stringValue, "--out", out.path,
                    "--dylib", dylib, "--handle", handle, "--app-password", pw]

        DispatchQueue.global().async {
            let p = Process(); p.executableURL = URL(fileURLWithPath: atbotify); p.arguments = args
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
            // Hand the log whole lines only: a read can end mid-way through a multi-byte
            // character ("→", "✓"), which wouldn't decode on its own.
            let lock = NSLock(); var pending = Data()
            func flush(_ chunk: Data, final: Bool) {
                lock.lock(); pending.append(chunk)
                var take = Data()
                if final { take = pending; pending.removeAll() }
                else if let nl = pending.lastIndex(of: 0x0a) { take = pending[...nl]; pending.removeSubrange(...nl) }
                lock.unlock()
                if !take.isEmpty { self.append(String(decoding: take, as: UTF8.self)) }
            }
            pipe.fileHandleForReading.readabilityHandler = { h in
                let d = h.availableData
                if !d.isEmpty { flush(d, final: false) }
            }
            var launched = false
            do { try p.run(); launched = true; p.waitUntilExit() } catch { self.append("✗ \(error)\n") }
            pipe.fileHandleForReading.readabilityHandler = nil
            flush(pipe.fileHandleForReading.readDataToEndOfFile(), final: true) // whatever was still in the pipe
            let status = launched ? p.terminationStatus : -1
            DispatchQueue.main.async {
                self.button.isEnabled = true
                if status == 0 {
                    self.append(openWhenDone ? "\n✓ Done. Launching atbot…\n" : "\n✓ Done.\n")
                    if openWhenDone { NSWorkspace.shared.open(out) }
                } else if launched {
                    self.append("\n✗ atbot wasn't created (exit \(status))\n")
                }
            }
        }
    }
}

let app = NSApplication.shared
let delegate = Controller()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
