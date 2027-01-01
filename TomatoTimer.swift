import Cocoa
import WebKit
import CryptoKit

// Tomato Timer Lab for Mac: a small native shell around the same page the Windows app uses.

// A test build (compiled with -D KETCHUP_TEST) is a separate app for trying changes: it keeps its own folder, settings
// and web storage, never looks for updates, never installs a login item, and shows the page from the folder named in
// its Info.plist (KetchupTestSite). The real app is built without that flag, so none of this applies to it.
#if KETCHUP_TEST
let isTestBuild = true
#else
let isTestBuild = false
#endif

func testSiteDir() -> URL? {
    guard isTestBuild, let p = Bundle.main.object(forInfoDictionaryKey: "KetchupTestSite") as? String, !p.isEmpty else { return nil }
    return URL(fileURLWithPath: p, isDirectory: true)
}

func supportDir() -> URL {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    return base.appendingPathComponent(isTestBuild ? "KetchupTest" : "TomatoTimerLab", isDirectory: true)
}

func hexColor(_ hex: String, fallback: NSColor) -> NSColor {
    var s = hex.trimmingCharacters(in: .whitespaces)
    if s.hasPrefix("#") { s.removeFirst() }
    if s.count == 3 { s = s.map { "\($0)\($0)" }.joined() }   // #fff -> #ffffff
    guard s.count == 6, let n = UInt32(s, radix: 16) else { return fallback }
    return NSColor(calibratedRed: CGFloat((n >> 16) & 255) / 255,
                   green: CGFloat((n >> 8) & 255) / 255,
                   blue: CGFloat(n & 255) / 255, alpha: 1)
}

// Serves the page and photos from the app itself, so nothing needs a server or a browser.
final class SiteHandler: NSObject, WKURLSchemeHandler {
    let bundleSite: URL
    let userSite: URL

    override init() {
        bundleSite = testSiteDir() ?? Bundle.main.resourceURL!.appendingPathComponent("site", isDirectory: true)
        userSite = supportDir().appendingPathComponent("site", isDirectory: true)
        super.init()
    }

    func mime(_ ext: String) -> String {
        switch ext.lowercased() {
        case "html": return "text/html"
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "json": return "application/json"
        case "js": return "text/javascript"
        case "css": return "text/css"
        case "ico": return "image/x-icon"
        default: return "application/octet-stream"
        }
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(URLError(.badURL)); return
        }
        var path = url.path
        if path.isEmpty || path == "/" { path = "/index.html" }
        let rel = String(path.dropFirst())
        if rel.contains("..") { urlSchemeTask.didFailWithError(URLError(.badURL)); return }
        // Use the downloaded copy only when it is at least as new as the one built into the app.
        func ver(_ dir: URL) -> Int {
            guard let t = try? String(contentsOf: dir.appendingPathComponent("version.txt"), encoding: .utf8) else { return 0 }
            return Int(t.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        }
        let order = ver(userSite) >= ver(bundleSite) ? [userSite, bundleSite] : [bundleSite, userSite]
        for base in order {
            let file = base.appendingPathComponent(rel)
            if let data = try? Data(contentsOf: file) {
                let ext = file.pathExtension
                let type = mime(ext)
                let charset: String? = (type.hasPrefix("text/") || type == "application/json") ? "utf-8" : nil
                let resp = URLResponse(url: url, mimeType: type, expectedContentLength: data.count, textEncodingName: charset)
                urlSchemeTask.didReceive(resp)
                urlSchemeTask.didReceive(data)
                urlSchemeTask.didFinish()
                return
            }
        }
        urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
}

// The small always-on-top timer: tomato icon, time, play/pause. Follows you across Spaces and full-screen apps.
final class MiniPanel: NSPanel {
    var onToggle: (() -> Void)?
    var onClosed: (() -> Void)?
    var onShowMain: (() -> Void)?
    // The float timer, redesigned (Ketchup 1.2): a frosted-glass card like the page's Glass look. The play button wears
    // the time left as a ring; the time and the task sit beside it. It takes its tint from the page's Glass colour
    // ("piptone") and turns dark red with a red ring in focus mode ("pipmode").
    static let W: CGFloat = 214
    static let H: CGFloat = 44
    static let narrowW: CGFloat = 132
    let root = NSView(frame: NSRect(x: 0, y: 0, width: 236, height: 58))
    // A soft dark haze behind the bare timer (no shape, no edge), so it reads on light windows too.
    let haze = CALayer()
    let blur = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: 236, height: 58))
    let tint = NSView(frame: NSRect(x: 0, y: 0, width: 236, height: 58))
    let timeLabel = NSTextField(labelWithString: "25:00")
    let tagLabel = NSTextField(labelWithString: "")
    let button = NSButton(frame: NSRect(x: 15, y: 15, width: 28, height: 28))
    let ringHost = NSView(frame: NSRect(x: 10, y: 10, width: 38, height: 38))
    let ringTrack = CAShapeLayer()
    let ringFill = CAShapeLayer()
    let closeButton = NSButton(frame: NSRect(x: 210, y: 34, width: 16, height: 16))
    var isRunning = false
    var engaged = false
    var toneTint = NSColor(calibratedRed: 0.12, green: 0.25, blue: 0.59, alpha: 1)
    var toneInk = NSColor(calibratedRed: 0.11, green: 0.28, blue: 0.71, alpha: 1)
    let red = NSColor(calibratedRed: 1, green: 0.176, blue: 0.29, alpha: 1)
    // Light looks get a light card: pale frosted glass, dark text, and the look's accent on the ring and button.
    var light = false
    var accentC = NSColor(calibratedRed: 1, green: 0.42, blue: 0.29, alpha: 1)
    var lastAccent = ""
    // Bare style (the default): no card at all, just the ring, the button and the time, with a soft shadow so they
    // read on any background. Card style is the frosted glass card.
    var bare = true
    func setBare(_ on: Bool) {
        guard on != bare else { return }
        bare = on
        applyColours(animated: false)
    }

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: MiniPanel.W, height: MiniPanel.H),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        level = .statusBar
        isFloatingPanel = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isMovableByWindowBackground = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        // Real macOS frosted glass behind everything, with a thin tint and edge on top.
        blur.material = .hudWindow
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.wantsLayer = true
        blur.layer?.cornerRadius = 6
        blur.layer?.masksToBounds = true
        contentView = root
        root.wantsLayer = true
        haze.shadowColor = NSColor.black.cgColor
        haze.shadowOffset = .zero
        haze.shadowRadius = 12
        haze.shadowOpacity = 0.55
        root.layer?.addSublayer(haze)
        blur.autoresizingMask = [.width, .height]
        root.addSubview(blur)
        tint.wantsLayer = true
        tint.layer?.cornerRadius = 6
        tint.layer?.borderWidth = 1
        tint.autoresizingMask = [.width, .height]
        blur.addSubview(tint)
        // Progress ring round the play button: time left, starting full.
        ringHost.wantsLayer = true
        let path = CGPath(ellipseIn: CGRect(x: 1, y: 1, width: 28, height: 28), transform: nil)
        for l in [ringTrack, ringFill] {
            l.path = path
            l.fillColor = NSColor.clear.cgColor
            l.lineWidth = 2
            l.frame = CGRect(x: 0, y: 0, width: 30, height: 30)
            ringHost.layer?.addSublayer(l)
        }
        ringFill.lineCap = .butt
        ringFill.strokeEnd = 1
        // Start at the top and run clockwise (the layer's own y axis points up, so mirror it).
        ringFill.setAffineTransform(CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0))
        root.addSubview(ringHost)
        button.isBordered = false
        button.wantsLayer = true
        button.layer?.cornerRadius = 11
        button.imagePosition = .imageOnly
        button.imageScaling = .scaleNone
        button.toolTip = "Start or pause"
        button.target = self
        button.action = #selector(tapped)
        root.addSubview(button)
        setPlayIcon(running: false)
        timeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 20, weight: .heavy)
        timeLabel.textColor = NSColor(calibratedWhite: 0.98, alpha: 1)
        root.addSubview(timeLabel)
        tagLabel.font = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
        tagLabel.textColor = NSColor(calibratedWhite: 1, alpha: 0.72)
        tagLabel.lineBreakMode = .byTruncatingTail
        tagLabel.maximumNumberOfLines = 1
        tagLabel.isHidden = true
        root.addSubview(tagLabel)
        closeButton.isBordered = false
        if #available(macOS 11.0, *), let img = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close") {
            closeButton.image = img.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 9, weight: .bold))
            closeButton.imagePosition = .imageOnly
        } else { closeButton.title = "\u{2715}" }
        closeButton.contentTintColor = NSColor(calibratedWhite: 1, alpha: 0.7)
        closeButton.toolTip = "Close the floating timer"
        closeButton.target = self
        closeButton.action = #selector(closeTapped)
        root.addSubview(closeButton)
        closeButton.alphaValue = 0
        root.addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
        applyColours(animated: false)
        layout(width: MiniPanel.narrowW, showTask: false)
        pinToCorner(width: MiniPanel.narrowW)
    }
    static let margin: CGFloat = 12
    // Bottom-right corner of the screen Ketchup's window is on, fully on screen.
    func pinToCorner(width W: CGFloat, on screen: NSScreen? = nil) {
        guard let sc = screen ?? NSApp.mainWindow?.screen ?? NSScreen.main else { return }
        let f = sc.visibleFrame
        setFrame(NSRect(x: f.maxX - W - MiniPanel.margin, y: f.minY + MiniPanel.margin, width: W, height: MiniPanel.H), display: true)
    }
    // Keep a rect inside the visible part of its screen (after a resize or a screen change).
    func onScreen(_ r: NSRect) -> NSRect {
        guard let sc = screen ?? NSScreen.main else { return r }
        let f = sc.visibleFrame.insetBy(dx: MiniPanel.margin, dy: MiniPanel.margin)
        var o = r.origin
        o.x = min(max(o.x, f.minX), f.maxX - r.width)
        o.y = min(max(o.y, f.minY), f.maxY - r.height)
        return NSRect(origin: o, size: r.size)
    }
    // The page's Glass colour: a tint for the card and the ink used on the white play button.
    var lastTone = ""
    func setTone(tint t: String, ink: String) {
        guard t + ink != lastTone else { return }   // the page sends it every second; only act on a change
        lastTone = t + ink
        toneTint = hexColor(t, fallback: toneTint)
        toneInk = hexColor(ink, fallback: toneInk)
        // The icon sits on a white button, so a pale ink (dark Glass sends white) becomes near-black.
        if let ik = toneInk.usingColorSpace(.deviceRGB),
           0.2126 * ik.redComponent + 0.7152 * ik.greenComponent + 0.0722 * ik.blueComponent > 0.6 { toneInk = NSColor(calibratedWhite: 0.1, alpha: 1) }
        if let rgb = toneTint.usingColorSpace(.deviceRGB) {
            light = 0.2126 * rgb.redComponent + 0.7152 * rgb.greenComponent + 0.0722 * rgb.blueComponent > 0.6
        }
        blur.appearance = NSAppearance(named: light ? .aqua : .darkAqua)
        blur.material = light ? .popover : .hudWindow
        applyColours(animated: true)
    }
    func setEngaged(_ on: Bool) {
        guard on != engaged else { return }
        engaged = on
        applyColours(animated: true)
    }
    private func applyColours(animated: Bool) {
        // Focus mode is always the dark red card; otherwise the card follows the look, light or dark.
        let lightCard = light && !engaged && !bare
        blur.appearance = NSAppearance(named: lightCard ? .aqua : .darkAqua)
        blur.material = lightCard ? .popover : .hudWindow
        // Focus mode matches the dial: carbon black, a thin neon-red ring over a soft red glow, white digits that glow red.
        let bg = engaged ? NSColor(calibratedRed: 0.035, green: 0.008, blue: 0.014, alpha: 0.93)
                         : toneTint.withAlphaComponent(lightCard ? 0.55 : 0.62)
        let edge = engaged ? red.withAlphaComponent(0.55) : (lightCard ? NSColor(calibratedWhite: 0, alpha: 0.14) : NSColor(calibratedWhite: 1, alpha: 0.32))
        let track = engaged ? red.withAlphaComponent(0.16) : (lightCard ? accentC.withAlphaComponent(0.2) : NSColor(calibratedWhite: 1, alpha: 0.24))
        let fill = engaged ? red : (lightCard ? accentC : NSColor.white)
        let btnBg = engaged ? NSColor.clear : (lightCard ? accentC : NSColor.white)
        timeLabel.textColor = lightCard ? NSColor(calibratedWhite: 0.1, alpha: 1) : NSColor(calibratedWhite: 0.98, alpha: 1)
        tagLabel.textColor = lightCard ? NSColor(calibratedWhite: 0.1, alpha: 0.62) : NSColor(calibratedWhite: 1, alpha: 0.72)
        closeButton.contentTintColor = lightCard ? NSColor(calibratedWhite: 0, alpha: 0.55) : NSColor(calibratedWhite: 1, alpha: 0.7)
        blur.isHidden = bare
        haze.isHidden = true   // no haze: the bare timer has no background at all
        hasShadow = !bare
        set(tint.layer, "backgroundColor", bg.cgColor, animated)
        set(tint.layer, "borderColor", edge.cgColor, animated)
        set(ringTrack, "strokeColor", track.cgColor, animated)
        set(ringFill, "strokeColor", fill.cgColor, animated)
        set(button.layer, "backgroundColor", btnBg.cgColor, animated)
        button.layer?.borderWidth = 0
        ringFill.lineWidth = engaged ? 1.3 : 2
        ringTrack.lineWidth = engaged ? 4.5 : 2
        let halo = NSShadow()
        halo.shadowColor = NSColor(calibratedWhite: 0, alpha: 0.9)
        halo.shadowBlurRadius = 3
        halo.shadowOffset = NSSize(width: 0, height: -1)
        if engaged {
            let glow = NSShadow()
            glow.shadowColor = NSColor(calibratedRed: 1, green: 0.12, blue: 0.24, alpha: bare ? 0.8 : 0.55)
            glow.shadowBlurRadius = bare ? 9 : 7
            glow.shadowOffset = .zero
            timeLabel.shadow = glow
        } else { timeLabel.shadow = bare ? halo : nil }
        tagLabel.shadow = bare ? halo : nil
        ringHost.shadow = bare ? halo : nil
        closeButton.shadow = bare ? halo : nil
        button.layer?.borderColor = red.withAlphaComponent(0.55).cgColor
        var onAccent = NSColor.white
        if let rgb = accentC.usingColorSpace(.deviceRGB),
           0.2126 * rgb.redComponent + 0.7152 * rgb.greenComponent + 0.0722 * rgb.blueComponent > 0.6 { onAccent = NSColor(calibratedWhite: 0.08, alpha: 1) }
        button.contentTintColor = engaged ? NSColor(calibratedRed: 1, green: 0.17, blue: 0.27, alpha: 1) : (lightCard ? onAccent : toneInk)
    }
    private func set(_ layer: CALayer?, _ key: String, _ to: CGColor, _ animated: Bool) {
        guard let layer = layer else { return }
        if animated {
            let a = CABasicAnimation(keyPath: key)
            a.fromValue = layer.presentation()?.value(forKey: key) ?? layer.value(forKey: key)
            a.toValue = to
            a.duration = 0.6
            a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer.add(a, forKey: key)
        }
        layer.setValue(to, forKey: key)
    }
    func setPlayIcon(running: Bool) {
        isRunning = running
        if #available(macOS 11.0, *), let img = NSImage(systemSymbolName: running ? "pause.fill" : "play.fill", accessibilityDescription: running ? "Pause" : "Start") {
            button.image = img.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 9, weight: .heavy))
            button.title = ""
        } else {
            button.image = nil
            button.imagePosition = .noImage
            button.title = running ? "\u{275A}\u{275A}" : "\u{25B6}"
        }
    }
    private func layout(width W: CGFloat, showTask: Bool) {
        let H = MiniPanel.H
        let hz = CGRect(x: 10, y: 10, width: W - 20, height: H - 20)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        haze.frame = hz.offsetBy(dx: 0, dy: 0)
        haze.shadowPath = CGPath(roundedRect: CGRect(origin: .zero, size: hz.size), cornerWidth: 10, cornerHeight: 10, transform: nil)
        CATransaction.commit()
        ringHost.frame = NSRect(x: 8, y: (H - 30) / 2, width: 30, height: 30)
        button.frame = NSRect(x: 12, y: (H - 22) / 2, width: 22, height: 22)
        closeButton.frame = NSRect(x: W - 19, y: (H - 13) / 2, width: 13, height: 13)
        if showTask {
            timeLabel.frame = NSRect(x: 45, y: 18, width: 76, height: 24)
            tagLabel.frame = NSRect(x: 46, y: 5, width: W - 46 - 24, height: 14)
        } else {
            timeLabel.frame = NSRect(x: 45, y: (H - 24) / 2, width: 70, height: 24)
        }
    }
    func showExtras(_ show: Bool) {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.15
            closeButton.animator().alphaValue = show ? 1 : 0
        }
    }
    override func mouseEntered(with event: NSEvent) { showExtras(true) }
    override func mouseExited(with event: NSEvent) { showExtras(false) }
    override var canBecomeKey: Bool { return false }
    override var canBecomeMain: Bool { return false }
    @objc func tapped() { onToggle?() }
    // Double-click the floating timer (not its buttons) to jump back to the main window.
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown, event.clickCount == 2,
           let hit = contentView?.hitTest(event.locationInWindow), !(hit is NSButton) {
            onShowMain?()
            return
        }
        super.sendEvent(event)
    }
    @objc func closeTapped() { close() }
    override func close() {
        super.close()
        onClosed?()
    }
    func update(time: String, running: Bool, accent: String, tag: String, progress pct: Int = 0) {
        timeLabel.stringValue = time
        root.toolTip = tag
        let modeNames = ["focus", "short break", "long break", "break"]
        let showTask = !tag.isEmpty && !modeNames.contains(tag.lowercased())
        tagLabel.stringValue = showTask ? tag : ""
        tagLabel.isHidden = !showTask
        let W: CGFloat = showTask ? MiniPanel.W : MiniPanel.narrowW
        if abs(frame.size.width - W) > 1 || abs(frame.size.height - MiniPanel.H) > 1 {
            // Keep the right edge where it was, so the card grows or shrinks towards the left.
            setFrame(onScreen(NSRect(x: frame.maxX - W, y: frame.origin.y, width: W, height: MiniPanel.H)), display: true)
        }
        layout(width: W, showTask: showTask)
        if running != isRunning || button.image == nil { setPlayIcon(running: running) }
        if accent != lastAccent {
            lastAccent = accent
            accentC = hexColor(accent, fallback: accentC)
            if light { applyColours(animated: true) }
        }
        // The page sends time used (0-100); the ring shows time left, so it starts full and empties.
        let left = 1 - CGFloat(max(0, min(100, pct))) / 100
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.9)
        ringFill.strokeEnd = left
        CATransaction.commit()
    }
}
final class AppDelegate: NSObject, NSApplicationDelegate, WKScriptMessageHandler, WKUIDelegate, WKNavigationDelegate {
    var window: NSWindow!
    var web: WKWebView!
    var mini: MiniPanel?

    // Lets the page use the same host messages it uses in the Windows app.
    let shim = """
    (function () {
      if (window.chrome && window.chrome.webview) return;
      var listeners = [];
      window.chrome = window.chrome || {};
      window.__tomatoMac = true;
      // 1 = this shell can open in full screen by itself (the "startfull|on" message).
      window.__nativeFull = 1;
      // 1 = this shell can show a see-through window (the "glass|..." message). Not with Reduce Transparency
      // switched on in System Settings: then the look paints its own backdrop, as it does in a browser.
      window.__nativeGlass = \(NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency ? 0 : 1);
      window.chrome.webview = {
        postMessage: function (m) { window.webkit.messageHandlers.host.postMessage(String(m)); },
        addEventListener: function (t, f) { if (t === 'message') listeners.push(f); },
        removeEventListener: function (t, f) { listeners = listeners.filter(function (x) { return x !== f; }); }
      };
      window.__hostReceive = function (s) { listeners.forEach(function (f) { f({ data: s }); }); };
    })();
    """

    // The Ketchup icon arrives with updates as app-icon.png and is shown in the Dock while the app is open.
    // The app file itself is left untouched, so its icon in Finder stays as installed.
    func applyDockIcon() {
        let file = testSiteDir()?.appendingPathComponent("app-icon.png") ?? supportDir().appendingPathComponent("site/app-icon.png")
        if let img = NSImage(contentsOf: file), img.size.width > 16 { NSApp.applicationIconImage = img }
        showBadge()
    }

    // Red badge on the Dock icon: the number of deadlines that are due within 2 days, overdue or flagged urgent
    // (the page sends "badge|n" whenever that changes). The test build shows TEST when there are none.
    var urgentCount = 0
    func showBadge() {
        NSApp.dockTile.badgeLabel = urgentCount > 0 ? String(urgentCount) : (isTestBuild ? "TEST" : nil)
    }

    // macOS now and then ignores a full screen request made while an app is still launching, so look again after
    // 1.5 seconds and ask once more (4 tries at most). Stops for good once the window has been full screen.
    var fullDone = false
    var fullTries = 0
    var fullObserver: NSObjectProtocol?
    func openFull() {
        if fullDone || fullTries >= 4 { return }
        fullTries += 1
        if !window.styleMask.contains(.fullScreen) { window.toggleFullScreen(nil) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.openFull() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        buildMenu()
        applyDockIcon()

        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(SiteHandler(), forURLScheme: "tomato")
        config.mediaTypesRequiringUserActionForPlayback = []
        config.userContentController.add(self, name: "host")
        config.userContentController.addUserScript(
            WKUserScript(source: shim, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        #if KETCHUP_TEST
        // Its own web storage, so it can never see the real app's tasks or sync sign-in. test-seed.js (made-up tasks
        // and deadlines) runs once before the page loads, so the test app opens with something to look at.
        if #available(macOS 14.0, *), let id = UUID(uuidString: "6B1D5C0E-7A51-4C63-9E0B-4B45544B5550") {
            config.websiteDataStore = WKWebsiteDataStore(forIdentifier: id)
        }
        if let dir = testSiteDir(), let seed = try? String(contentsOf: dir.appendingPathComponent("test-seed.js"), encoding: .utf8) {
            config.userContentController.addUserScript(WKUserScript(source: seed, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        #endif

        web = WKWebView(frame: .zero, configuration: config)
        web.uiDelegate = self
        web.navigationDelegate = self
        web.setValue(false, forKey: "drawsBackground")

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 760),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = isTestBuild ? "Ketchup Test" : "Ketchup"
        window.minSize = NSSize(width: 380, height: 560)
        window.backgroundColor = AppDelegate.plainBack

        // The page sits on top of two plain views that only show for a see-through look: the blurred desktop
        // (glassView) and a colour wash over it (tintView). Both are hidden until the page asks with "glass|on|...".
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 760))
        glassView.blendingMode = .behindWindow
        glassView.state = .active            // keep the blur when Ketchup is not the app in front
        glassView.isHidden = true
        tintView.wantsLayer = true
        tintView.isHidden = true
        let layers: [NSView] = [glassView, tintView, web]
        for v in layers {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
        }
        window.contentView = root
        var pins = [NSLayoutConstraint]()
        for v in [glassView, tintView] as [NSView] {
            pins += [v.topAnchor.constraint(equalTo: root.topAnchor), v.bottomAnchor.constraint(equalTo: root.bottomAnchor),
                     v.leadingAnchor.constraint(equalTo: root.leadingAnchor), v.trailingAnchor.constraint(equalTo: root.trailingAnchor)]
        }
        // The page always starts below the title bar, also when the blur runs up behind the title bar.
        let pageTop = (window.contentLayoutGuide as? NSLayoutGuide)?.topAnchor ?? root.topAnchor
        pins += [web.topAnchor.constraint(equalTo: pageTop), web.bottomAnchor.constraint(equalTo: root.bottomAnchor),
                 web.leadingAnchor.constraint(equalTo: root.leadingAnchor), web.trailingAnchor.constraint(equalTo: root.trailingAnchor)]
        NSLayoutConstraint.activate(pins)

        window.center()
        window.setFrameAutosaveName(isTestBuild ? "KetchupTestMain" : "TomatoTimerMain")
        // Start the way the window was left (see-through or not), so it does not flash dark while the page loads.
        if let last = UserDefaults.standard.string(forKey: "glassState"),
           !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency { glassMessage(last) }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(transparencySettingChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        // Settings > "Open in full screen". Done once the window is up, the same as clicking the green button.
        if UserDefaults.standard.bool(forKey: "startFull") {
            fullObserver = NotificationCenter.default.addObserver(forName: NSWindow.didEnterFullScreenNotification,
                object: window, queue: .main) { [weak self] _ in self?.fullDone = true }
            DispatchQueue.main.async { [weak self] in self?.openFull() }
        }

        web.load(URLRequest(url: URL(string: "tomato://app/index.html")!))

        #if !KETCHUP_TEST
        updateQueue.asyncAfter(deadline: .now() + 4) { [weak self] in
            self?.checkForUpdate()
        }
        // Also look for updates every 30 minutes while the app stays open (one check at a time, on its own queue).
        Timer.scheduledTimer(withTimeInterval: 1800, repeats: true) { [weak self] _ in
            self?.updateQueue.async { self?.checkForUpdate() }
        }
        #endif
    }

    #if KETCHUP_TEST
    // A test build can be driven from Terminal, to check a change without clicking through it by hand:
    //   open -n --stdout out.txt "Ketchup Test.app" --args -eval "<the body of a JavaScript function>"
    // The body runs once the page has loaded; it may wait (await) and what it returns is printed after "EVAL: ".
    // The window's own state is printed first, so a check does not depend on being able to see the screen.
    var evalDone = false
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let a = CommandLine.arguments
        guard !evalDone, let i = a.firstIndex(of: "-eval"), i + 1 < a.count else { return }
        evalDone = true
        webView.callAsyncJavaScript(a[i + 1], arguments: [:], in: nil, in: .page) { result in
            let w = self.window!
            print("WINDOW: glass=\(self.glassOn) opaque=\(w.isOpaque) fullSize=\(w.styleMask.contains(.fullSizeContentView))"
                + " frame=\(Int(w.frame.width))x\(Int(w.frame.height)) page=\(Int(webView.frame.width))x\(Int(webView.frame.height))"
                + " full=\(w.styleMask.contains(.fullScreen)) tries=\(self.fullTries)"
                + " visible=\(w.occlusionState.contains(.visible)) activeSpace=\(w.isOnActiveSpace) badge=\(NSApp.dockTile.badgeLabel ?? "-")")
            switch result {
            case .success(let v): print("EVAL: \(v)")
            case .failure(let e): print("EVAL-ERROR: \(e)")
            }
            fflush(stdout)
        }
    }
    #endif

    // MARK: see-through window

    static let plainBack = NSColor(calibratedRed: 0.086, green: 0.075, blue: 0.059, alpha: 1)
    let glassView = NSVisualEffectView()
    let tintView = NSView()
    var glassOn = false

    // "glass|on|#rrggbb|alpha 0-100|material|dark or light" turns the see-through window on (or updates it);
    // "glass|off" puts the normal solid window back. The page sends it whenever the look, light/dark or mode changes.
    func glassMessage(_ msg: String) {
        let p = msg.split(separator: "|", maxSplits: 5, omittingEmptySubsequences: false).map(String.init)
        guard p.count > 1, p[0] == "glass", let w = window else { return }
        let wants = p[1] == "on" && p.count >= 4
        // Never see-through while "Reduce transparency" is on in System Settings, whatever the page asks for.
        let on = wants && !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        if on {
            let materials: [String: NSVisualEffectView.Material] = [
                "hud": .hudWindow, "full": .fullScreenUI, "under": .underWindowBackground, "side": .sidebar,
                "pop": .popover, "menu": .menu, "sheet": .sheet, "header": .headerView, "window": .windowBackground]
            glassView.material = materials[p.count > 4 ? p[4] : ""] ?? .hudWindow
            let dark = !(p.count > 5 && p[5] == "light")
            glassView.appearance = NSAppearance(named: dark ? .vibrantDark : .vibrantLight)
            let a = CGFloat(max(0, min(100, Int(p[3]) ?? 40))) / 100
            tintView.layer?.backgroundColor = hexColor(p[2], fallback: AppDelegate.plainBack).withAlphaComponent(a).cgColor
        }
        UserDefaults.standard.set(wants ? msg : "glass|off", forKey: "glassState")   // what the page asked for, replayed at the next launch
        if on == glassOn { return }
        glassOn = on
        glassView.isHidden = !on
        tintView.isHidden = !on
        // The blur runs up behind the title bar, so the whole window is one sheet of glass.
        // Changing the style keeps the content area's size, which would make the window a title bar shorter or
        // taller on every switch (and on every launch): put the frame back as it was.
        let frame = w.frame
        if on { w.styleMask.insert(.fullSizeContentView) } else { w.styleMask.remove(.fullSizeContentView) }
        w.setFrame(frame, display: true)
        w.titlebarAppearsTransparent = on
        w.titleVisibility = on ? .hidden : .visible
        w.isOpaque = !on
        w.backgroundColor = on ? .clear : AppDelegate.plainBack
        w.invalidateShadow()
    }

    // "Reduce transparency" was switched in System Settings while the app is open: tell the page whether a
    // see-through window is on offer, put the solid window back if it is not, and let the page ask again if it is.
    @objc func transparencySettingChanged() {
        DispatchQueue.main.async {
            let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
            if reduce { self.glassMessage(UserDefaults.standard.string(forKey: "glassState") ?? "glass|off") }
            self.web?.evaluateJavaScript("window.__nativeGlass = \(reduce ? 0 : 1); if (window.__glassResync) window.__glassResync();", completionHandler: nil)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) { mini?.close() }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { window.makeKeyAndOrderFront(nil) }
        return true
    }

    func buildMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem(); main.addItem(appItem)
        let appMenu = NSMenu(); appItem.submenu = appMenu
        appMenu.addItem(withTitle: "Hide Ketchup", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "Quit Ketchup", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let editItem = NSMenuItem(); main.addItem(editItem)
        let edit = NSMenu(title: "Edit"); editItem.submenu = edit
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(NSMenuItem.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        let winItem = NSMenuItem(); main.addItem(winItem)
        let win = NSMenu(title: "Window"); winItem.submenu = win
        win.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        win.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let full = win.addItem(withTitle: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        full.keyEquivalentModifierMask = [.control, .command]
        NSApp.mainMenu = main
        NSApp.windowsMenu = win
    }

    // MARK: messages from the page

    func send(_ message: String) {
        guard let data = try? JSONSerialization.data(withJSONObject: [message], options: []),
              var json = String(data: data, encoding: .utf8) else { return }
        json.removeFirst(); json.removeLast()   // strip the [ ] to leave a JS string literal
        web.evaluateJavaScript("window.__hostReceive && window.__hostReceive(\(json))", completionHandler: nil)
    }

    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let msg = message.body as? String else { return }
        let p = msg.split(separator: "|", maxSplits: 5, omittingEmptySubsequences: false).map(String.init)
        guard let kind = p.first else { return }
        if kind == "pip", p.count > 1 {
            if p[1] == "open" { openMini() } else { mini?.close() }
        } else if kind == "state", p.count >= 5 {
            mini?.update(time: p[1], running: p[2] == "1", accent: p[3], tag: p[4], progress: p.count > 5 ? (Int(p[5]) ?? 0) : 0)
        } else if kind == "pipmode", p.count >= 2 {
            mini?.setEngaged(p[1] == "1")
        } else if kind == "pipstyle", p.count >= 2 {
            mini?.setBare(p[1] != "card")
        } else if kind == "piptone", p.count >= 3 {
            mini?.setTone(tint: p[1], ink: p[2])
        } else if kind == "notify", p.count >= 3 {
            notice(title: p[1], body: p[2])
        } else if kind == "save", p.count >= 3 {
            saveFile(name: p[1], base64: p[2])
        } else if kind == "openfile", p.count >= 3 {
            openFile(name: p[1], base64: p[2])
        } else if kind == "badge", p.count >= 2 {
            urgentCount = max(0, min(99, Int(p[1]) ?? 0))
            showBadge()
        } else if kind == "glass" {
            glassMessage(msg)
        } else if kind == "autostart", p.count >= 2 {
            setAutostart(p[1] == "on")
        } else if kind == "startfull", p.count >= 2 {
            UserDefaults.standard.set(p[1] == "on", forKey: "startFull")
        } else if kind == "link", p.count >= 2 {
            // Web addresses only: Meta Business Suite, Drive links and the like open in the normal browser.
            if let url = URL(string: p[1]), let scheme = url.scheme?.lowercased() {
                if scheme == "https" || scheme == "http" {
                    NSWorkspace.shared.open(url)
                } else if scheme == "spotify" {
                    // spotify:playlist:ID opens the Spotify app straight to it; no app installed -> the web player.
                    if NSWorkspace.shared.urlForApplication(toOpen: url) != nil {
                        NSWorkspace.shared.open(url)
                    } else {
                        let parts = p[1].split(separator: ":").map(String.init)
                        if parts.count >= 3, let web = URL(string: "https://open.spotify.com/\(parts[1])/\(parts[2])") {
                            NSWorkspace.shared.open(web)
                        }
                    }
                } else if scheme == "claude" || scheme == "chatgpt" {
                    // Launch the installed desktop app; if it isn't installed, fall back to the website.
                    if NSWorkspace.shared.urlForApplication(toOpen: url) != nil {
                        NSWorkspace.shared.open(url)
                    } else if let web = URL(string: scheme == "claude" ? "https://claude.ai/new" : "https://chatgpt.com/") {
                        NSWorkspace.shared.open(web)
                    }
                }
            }
        }
    }

    // Opens a file from the Files tab in whatever program the Mac uses for it (Pages, Preview, Word...).
    // Programs and scripts are never launched this way; those go through the Save box instead.
    // Open at login: a small LaunchAgent that opens this app when you log in (removed again when switched off).
    func setAutostart(_ on: Bool) {
        if isTestBuild { return }
        let fm = FileManager.default
        let dir = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        let file = dir.appendingPathComponent("app.tomatotimer.lab.autostart.plist")
        if on {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let plist: [String: Any] = ["Label": "app.tomatotimer.lab.autostart",
                                        "ProgramArguments": ["/usr/bin/open", "-a", Bundle.main.bundlePath],
                                        "RunAtLoad": true]
            if let d = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
                try? d.write(to: file, options: .atomic)
            }
        } else {
            try? fm.removeItem(at: file)
        }
    }

    func openFile(name: String, base64: String) {
        guard let data = Data(base64Encoded: base64) else { return }
        var clean = (name as NSString).lastPathComponent.replacingOccurrences(of: "/", with: "-")
        if clean.isEmpty { clean = "file" }
        let ext = (clean as NSString).pathExtension.lowercased()
        let blocked = ["app", "command", "sh", "zsh", "bash", "pkg", "dmg", "scpt", "workflow", "terminal", "jar", "py", "pl", "rb", "js", "exe", "bat", "cmd", "action", "tool", "webloc", "url", "html", "htm", "svg"]
        if blocked.contains(ext) { saveFile(name: clean, base64: base64); return }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("TomatoTimerLab-open", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent(clean)
            try data.write(to: url)
            NSWorkspace.shared.open(url)
        } catch {}
    }

    // Lets the page save a file (the task log spreadsheet) through a normal Save box.
    func saveFile(name: String, base64: String) {
        guard let data = Data(base64Encoded: base64) else { send("savecancel"); return }
        send("saveopen")
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        if name.lowercased().hasSuffix(".csv") { panel.allowedFileTypes = ["csv"] }
        panel.beginSheetModal(for: window) { response in
            if response == .OK, let url = panel.url {
                do {
                    try data.write(to: url)
                    self.send("saved|" + url.path)
                } catch {
                    self.send("savecancel")
                }
            } else {
                self.send("savecancel")
            }
        }
    }

    func openMini() {
        if mini != nil { return }
        let m = MiniPanel()
        m.onToggle = { [weak self] in self?.send("toggle") }
        m.onShowMain = { [weak self] in
            guard let w = self?.window else { return }
            if w.isMiniaturized { w.deminiaturize(nil) }
            NSApp.activate(ignoringOtherApps: true)
            w.makeKeyAndOrderFront(nil)
        }
        m.onClosed = { [weak self] in self?.mini = nil; self?.send("pipclosed") }
        mini = m
        m.pinToCorner(width: m.frame.width, on: window?.screen)
        m.orderFrontRegardless()
    }

    func notice(title: String, body: String) {
        func esc(_ s: String) -> String {
            return s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        }
        let script = "display notification \"\(esc(body))\" with title \"\(esc(title))\""
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", script]
        try? proc.run()
        NSApp.requestUserAttention(.criticalRequest)
    }

    // MARK: page dialogs and windows

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        let a = NSAlert()
        a.messageText = message
        a.addButton(withTitle: "OK")
        a.addButton(withTitle: "Cancel")
        completionHandler(a.runModal() == .alertFirstButtonReturn)
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let a = NSAlert()
        a.messageText = message
        a.runModal()
        completionHandler()
    }

    // Lets the calendar's "Attach file" button open the normal file chooser.
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.beginSheetModal(for: window) { response in
            completionHandler(response == .OK ? panel.urls : nil)
        }
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        return nil
    }

    // MARK: updates from GitHub (applies next time the app opens)

    let updateQueue = DispatchQueue(label: "ketchup.update")
    var lastAsked = ""        // the update the restart question was last shown for (main thread only)
    var builtNative = 0       // native version already rebuilt while this copy is running (update queue only)
    // Bump native-version.txt on GitHub together with TomatoTimer.swift when the Mac app itself changes.
    let nativeVersion = 23

    // Updates must be signed with the release key kept on Jason's Mac (tools/sign.swift). The app only uses a
    // downloaded page, icon or app code if <file>.sig verifies against this public key for that exact name and
    // version, so code put on GitHub by anyone else is ignored.
    static let releaseKey = "NeP9E9TxJKwusTaXGYah9UftKBXydP99U+0B2MArOiA="
    func signed(_ body: Data, _ name: String, _ ver: String, _ fetch: (String) -> Data?) -> Bool {
        guard let kd = Data(base64Encoded: AppDelegate.releaseKey),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: kd),
              let sd = fetch(name + ".sig"), let st = String(data: sd, encoding: .utf8),
              let sig = Data(base64Encoded: st.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
        return key.isValidSignature(sig, for: "ketchup|\(name)|\(ver)|".data(using: .utf8)! + body)
    }

    // Asks once per new update: saying "Later" is remembered until something newer arrives.
    // Never pulls you over from another app or desktop: if Ketchup isn't the app you're using, its Dock icon
    // bounces once and the question waits until you next click into Ketchup. Then it shows on Ketchup's own window.
    var pendingRestart: String?
    var restartSheetShowing = false
    func askRestart(_ key: String) {
        if key == lastAsked { return }
        lastAsked = key
        pendingRestart = key
        if NSApp.isActive { showRestartQuestion() } else { NSApp.requestUserAttention(.informationalRequest) }
    }
    func applicationDidBecomeActive(_ notification: Notification) {
        if pendingRestart != nil { showRestartQuestion() }
    }
    func showRestartQuestion() {
        guard pendingRestart != nil, !restartSheetShowing, let w = window else { return }
        pendingRestart = nil
        restartSheetShowing = true
        let alert = NSAlert()
        alert.messageText = "Update ready"
        alert.informativeText = "A new version of Ketchup has been downloaded. Restart now to start using it? (A running timer will reset.)"
        alert.addButton(withTitle: "Restart now")
        alert.addButton(withTitle: "Later")
        alert.beginSheetModal(for: w) { [weak self] response in
            self?.restartSheetShowing = false
            guard response == .alertFirstButtonReturn else { return }
            let path = Bundle.main.bundlePath
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", "sleep 1; /usr/bin/open -n \"$1\"", "sh", path]
            try? p.run()
            NSApp.terminate(nil)
        }
    }

    func checkForUpdate() {
        let fm = FileManager.default
        let support = supportDir()
        let site = support.appendingPathComponent("site", isDirectory: true)
        var base = ""
        let cfgFiles = [support.appendingPathComponent("update-url.txt"),
                        Bundle.main.resourceURL!.appendingPathComponent("update-url.txt")]
        for f in cfgFiles {
            if let s = try? String(contentsOf: f, encoding: .utf8) {
                base = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !base.isEmpty { break }
            }
        }
        while base.hasSuffix("/") { base.removeLast() }
        if base.isEmpty { return }

        func readVersion(_ url: URL) -> Int {
            guard let s = try? String(contentsOf: url, encoding: .utf8) else { return 0 }
            return Int(s.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        }
        let bundled = readVersion(Bundle.main.resourceURL!.appendingPathComponent("site/version.txt"))
        let installed = readVersion(site.appendingPathComponent("version.txt"))
        let local = max(bundled, installed)
        let stamp = String(Int(Date().timeIntervalSince1970))

        func fetch(_ path: String) -> Data? {
            guard let url = URL(string: base + "/" + path + "?t=" + stamp) else { return nil }
            var req = URLRequest(url: url)
            req.cachePolicy = .reloadIgnoringLocalCacheData
            req.timeoutInterval = 20
            let sem = DispatchSemaphore(value: 0)
            var out: Data?
            URLSession.shared.dataTask(with: req) { d, r, _ in
                if let h = r as? HTTPURLResponse, h.statusCode == 200 { out = d }
                sem.signal()
            }.resume()
            _ = sem.wait(timeout: .now() + 25)
            return out
        }

        defer { rebuildNativeIfNeeded(fetch) }
        // Fetch the Dock icon once (a small picture); later launches use the saved copy.
        let iconFile = site.appendingPathComponent("app-icon.png")
        // iconRev goes up when app-icon.png changes on GitHub, so an icon already on this Mac is fetched again once.
        let iconRev = 2, haveRev = UserDefaults.standard.integer(forKey: "iconRev")
        if !fm.fileExists(atPath: iconFile.path) || haveRev < iconRev, let pic = fetch("app-icon.png"), pic.count > 1000, NSImage(data: pic) != nil, signed(pic, "app-icon.png", "icon", fetch) {
            try? fm.createDirectory(at: site, withIntermediateDirectories: true)
            try? pic.write(to: iconFile, options: .atomic)
            UserDefaults.standard.set(iconRev, forKey: "iconRev")
            DispatchQueue.main.async { [weak self] in self?.applyDockIcon() }
        }
        guard let vdata = fetch("version.txt"),
              let vtext = String(data: vdata, encoding: .utf8) else { return }
        let vstr = vtext.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let remote = Int(vstr), remote > local else { return }
        guard let page = fetch("index.html"), page.count > 20000,
              let text = String(data: page, encoding: .utf8), text.contains("Tomato Timer"),
              signed(page, "index.html", vstr, fetch) else { return }
        do {
            try fm.createDirectory(at: site, withIntermediateDirectories: true)
            try page.write(to: site.appendingPathComponent("index.html"), options: .atomic)
            try vstr.write(to: site.appendingPathComponent("version.txt"), atomically: true, encoding: .utf8)
            DispatchQueue.main.async { [weak self] in
                self?.askRestart("page \(vstr)")
            }
        } catch {}
    }

    // Rebuilds the Mac app itself from GitHub when the native code changed (needs Apple's Command Line Tools,
    // which the installer already required). The old app stays in place if anything fails.
    func rebuildNativeIfNeeded(_ fetch: (String) -> Data?) {
        guard let vd = fetch("native-version.txt"),
              let vs = String(data: vd, encoding: .utf8),
              let remote = Int(vs.trimmingCharacters(in: .whitespacesAndNewlines)),
              remote > nativeVersion, remote > builtNative else { return }
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/swiftc"),
              let src = fetch("TomatoTimer.swift"), src.count > 5000,
              let text = String(data: src, encoding: .utf8), text.contains("NSApplication"),
              signed(src, "TomatoTimer.swift", String(remote), fetch) else { return }
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("tomato-rebuild-\(UUID().uuidString)")
        do {
            try fm.createDirectory(at: work, withIntermediateDirectories: true)
            let swiftFile = work.appendingPathComponent("TomatoTimer.swift")
            let outBin = work.appendingPathComponent("TomatoTimerLab")
            try src.write(to: swiftFile)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/swiftc")
            p.arguments = ["-O", "-swift-version", "5", "-o", outBin.path, swiftFile.path, "-framework", "Cocoa", "-framework", "WebKit"]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run()
            p.waitUntilExit()
            guard p.terminationStatus == 0, fm.fileExists(atPath: outBin.path) else { try? fm.removeItem(at: work); return }
            let target = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/TomatoTimerLab")
            let staged = target.deletingLastPathComponent().appendingPathComponent("TomatoTimerLab.new")
            try? fm.removeItem(at: staged)
            try fm.copyItem(at: outBin, to: staged)
            _ = try fm.replaceItemAt(target, withItemAt: staged)
            let cs = Process()
            cs.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            cs.arguments = ["--force", "--deep", "-s", "-", Bundle.main.bundlePath]
            cs.standardOutput = FileHandle.nullDevice
            cs.standardError = FileHandle.nullDevice
            try? cs.run()
            cs.waitUntilExit()
            try? fm.removeItem(at: work)
            builtNative = remote
            DispatchQueue.main.async { [weak self] in self?.askRestart("app \(remote)") }
        } catch { try? fm.removeItem(at: work) }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
