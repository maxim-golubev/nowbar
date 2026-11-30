import Cocoa
import ApplicationServices
import ServiceManagement

// ---------------------------------------------------------------------------
// Controller — wires everything together
// ---------------------------------------------------------------------------
final class Controller: NSObject {
    static let shared = Controller()
    let engine = Engine()
    var statusItem: NSStatusItem!
    let panel: HUDPanel
    let view: HUDView

    // visibility is driven by two independent reasons:
    static let showInMissionControlKey = "showInMissionControl"
    var showInMissionControl: Bool = UserDefaults.standard.object(forKey: Controller.showInMissionControlKey) as? Bool ?? true
    enum ExposeMode { case unknown, missionControl, appExpose }
    var exposeMode: ExposeMode = .unknown
    var mcShowing = false        // shown because Mission Control is open (hide when it closes)
    var menuShowing = false      // shown because the menu-bar icon was clicked (hide on click-outside)
    var visible: Bool { mcShowing || menuShowing }

    // Why the HUD is hidden while Mission Control may still be open, and since when. Each cause
    // has its own grace: if MC is still open once it runs out, the hide was wrong and the HUD
    // comes back. Cleared once MC is fully gone.
    enum HideCause {
        case input          // a key or click that closes MC
        case spacesBarClick // a click on a desktop in the spaces bar: switches to it and closes MC,
                            // but a click on an empty spot doesn't, so it gets a short grace
        case otherButton    // a middle-button press, which a mouse utility may map to Mission Control
        case prediction     // our reading of a released swipe
        case exposeExit     // the Dock said MC is closing
        var grace: TimeInterval {
            switch self {
            case .input: return 1.5
            case .spacesBarClick, .otherButton: return 0.6
            case .prediction, .exposeExit: return 0.8
            }
        }
    }
    var hiddenBy: HideCause?
    var hiddenAt = Date.distantPast
    func hide(because cause: HideCause) { hiddenBy = cause; hiddenAt = Date(); mcShowing = false }
    var outsideMonitor: Any?     // global click monitor for popover-style dismissal
    var outsideDismissedFromMenuBarAt = Date.distantPast   // guards macOS 27 out-of-process status-bar click toggle
    var outsideDismissedAtPoint: NSPoint?
    var menuPending = false

    // presentation: `presented` is the intent; the panel may still be fading toward it
    var presented = false
    var fadeGen = 0              // invalidates the completion of a superseded fade
    var swipe: Swipe?            // a vertical Mission Control trackpad swipe currently steering the HUD
    struct Swipe {
        let opening: Bool
        var direction: Int = 0   // +1 = up, -1 = down, 0 = undecided
        var active = false       // true once direction is validated and HUD presentation started
        var progress = 0.0
        var lastEvent = Date()
    }
    enum Fade {
        static let mission: TimeInterval = 0.22   // matches Mission Control's own open/close animation
        static let menu: TimeInterval = 0.12
    }
    var gestureTap: CFMachPort?  // listen-only: Dock swipe gesture events (no keys, no clicks)
    var dockObserver: AXObserver?  // AXExposeShowAllWindows / AXExposeExit from the Dock
    var dockObserverPID: pid_t = 0

    // geometry the tap reads (CG top-left coords), refreshed when the HUD moves
    var hudGlobalRect = CGRect.zero
    var mcActive = false
    var eventTap: CFMachPort?    // HID tap: intercept clicks in Mission Control
    var moveTap: CFMachPort?     // session tap: suppress hover-through highlight
    var hudOwnsPress = false     // a press that began on the HUD through the MC tap: its drags and release are ours
    var scrubTrackKey = ""       // track the active scrub belongs to; cancelled if the song changes mid-drag
    var clickOrigin: CGPoint?    // where a press outside the HUD began; released in place, it's a click that closes MC
    var clickInSpacesBar = false // ...and whether it began in the spaces bar
    var primaryHeight: CGFloat = Controller.currentPrimaryHeight()
    var lastClockSync = Date.distantPast
    var timer: Timer?

    static func currentPrimaryHeight() -> CGFloat {
        (NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.screens.first)?.frame.height ?? 1080
    }

    override init() {
        let frame = NSRect(x: 0, y: 0, width: Layout.W, height: Layout.H)
        view = HUDView(frame: frame)
        panel = HUDPanel(contentRect: frame,
                         styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
        panel.level = NSWindow.Level(rawValue: 25)              // above Mission Control's layer-20 overlay
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = true
        panel.ignoresMouseEvents = false
        panel.acceptsMouseMovedEvents = true
        panel.contentView = view
    }

    func start() {
        setupStatusItem()
        if !engine.available { view.notice = "media-control not found" }
        engine.onUpdate = { [weak self] np in
            guard let self else { return }
            if VERBOSE, np.playing != self.view.np.playing || np.trackKey != self.view.np.trackKey {
                vlog("state: playing=\(np.playing) title=\(np.title) @\(String(format: "%.1f", np.liveElapsed()))")
            }
            if self.view.scrub != nil, np.trackKey != self.scrubTrackKey { self.view.scrub = nil }
            self.view.np = np; self.view.art = self.engine.artwork
            self.updateStatusTitle(np)
        }
        engine.start()
        if showInMissionControl { requestAccessibility() }
        if AXIsProcessTrusted() { installTap() }

        let nc = NotificationCenter.default
        nc.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.primaryHeight = Self.currentPrimaryHeight()
            if self.panel.isVisible { self.positionHUD() } else { self.refreshGlobalRect() }
        }
        nc.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            self?.engine.stop()
        }

        // .common so it keeps ticking while the status menu is tracking; tolerance lets the
        // system coalesce wake-ups.
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in self?.tick() }
        t.tolerance = 0.02
        RunLoop.main.add(t, forMode: .common)
        timer = t
        vlog("controller started")
    }

    func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let b = statusItem.button {
            b.image = Self.makeMenuBarIcon()
            b.target = self; b.action = #selector(statusClicked(_:))
            b.sendAction(on: [.leftMouseDown, .rightMouseDown])
        }
    }

    // Frameless 2-tier template glyph matching native macOS menu-bar marks (Wi-Fi, Control Center):
    // a crisp rounded play triangle floating above a miniature scrubber + optical-halo bead.
    static func makeMenuBarIcon() -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let img = NSImage(size: size, flipped: false) { _ in
            let cfg = NSImage.SymbolConfiguration(pointSize: 8.2, weight: .bold)
                .applying(NSImage.SymbolConfiguration(paletteColors: [.black]))
            if let play = NSImage(systemSymbolName: "play.fill", accessibilityDescription: nil)?.withSymbolConfiguration(cfg) {
                let s = play.size
                play.draw(in: NSRect(x: size.width / 2 - s.width / 2 + 0.45,
                                     y: 11.7 - s.height / 2,
                                     width: s.width, height: s.height))
            }

            let bar = NSRect(x: 2.0, y: 3.4, width: 14.0, height: 2.0)
            NSColor(white: 0, alpha: 0.32).setFill()
            NSBezierPath(roundedRect: bar, xRadius: 1.0, yRadius: 1.0).fill()

            var fill = bar; fill.size.width = 8.6
            NSColor.black.setFill()
            NSBezierPath(roundedRect: fill, xRadius: 1.0, yRadius: 1.0).fill()

            let d: CGFloat = 3.8, halo: CGFloat = 5.4
            let cx = fill.maxX, cy = bar.midY
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current?.compositingOperation = .destinationOut
            NSColor.black.setFill()
            NSBezierPath(ovalIn: NSRect(x: cx - halo / 2, y: cy - halo / 2, width: halo, height: halo)).fill()
            NSGraphicsContext.restoreGraphicsState()

            NSColor.black.setFill()
            NSBezierPath(ovalIn: NSRect(x: cx - d / 2, y: cy - d / 2, width: d, height: d)).fill()
            return true
        }
        img.isTemplate = true
        img.accessibilityDescription = "NowBar"
        return img
    }

    func updateStatusTitle(_ np: NowPlaying) {
        // keep menubar compact: just the glyph; tooltip carries the track
        let tip = np.isEmpty ? "NowBar" : (np.artist.isEmpty ? np.title : "\(np.title) — \(np.artist)")
        if statusItem.button?.toolTip != tip { statusItem.button?.toolTip = tip }
    }

    @objc func statusClicked(_ sender: NSStatusBarButton) {
        let e = NSApp.currentEvent
        if e?.type == .rightMouseDown || e?.type == .rightMouseUp || e?.modifierFlags.contains(.control) == true {
            scheduleShowMenu()
        } else {
            toggleMenuPopover()
        }
    }

    // Defer opening the modal NSMenu until `.default` run-loop mode so
    // NSStatusBarButtonCell.trackMouse: finishes receiving mouseUp first.
    // Running a modal menu loop synchronously (or via DispatchQueue.main.async,
    // which also drains in `.eventTracking` mode) steals mouseUp from trackMouse:,
    // leaving the button tracking loop stuck and swallowing the next click.
    func scheduleShowMenu() {
        guard !menuPending else { return }
        menuPending = true
        RunLoop.main.perform(inModes: [.default]) { [weak self] in
            guard let self, self.menuPending else { return }
            self.menuPending = false
            self.showMenu()
        }
    }

    func showMenu() {
        let m = NSMenu()
        let toggleItem = NSMenuItem(title: menuShowing ? "Hide controller" : "Show controller",
                                    action: menuShowing ? #selector(hideMenuPopover) : #selector(showMenuPopover),
                                    keyEquivalent: "")
        toggleItem.target = self
        m.addItem(toggleItem)
        m.addItem(.separator())
        let mcItem = NSMenuItem(title: "Show in Mission Control", action: #selector(toggleShowInMissionControl), keyEquivalent: "")
        mcItem.target = self
        mcItem.state = showInMissionControl ? .on : .off
        m.addItem(mcItem)
        let login = NSMenuItem(title: "Launch at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        m.addItem(login)
        m.addItem(.separator())
        m.addItem(NSMenuItem(title: "Quit NowBar", action: #selector(NSApp.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = m
        statusItem.button?.performClick(nil)
        statusItem.menu = nil   // restore click-to-toggle for next time
        outsideDismissedFromMenuBarAt = .distantPast
        outsideDismissedAtPoint = nil
    }

    @objc func toggleShowInMissionControl() {
        setShowInMissionControl(!showInMissionControl)
    }

    func setShowInMissionControl(_ enabled: Bool, persist: Bool = true) {
        showInMissionControl = enabled
        if persist { UserDefaults.standard.set(enabled, forKey: Self.showInMissionControlKey) }
        if enabled {
            followDockRelaunch()
            if eventTap == nil {
                requestAccessibility()
                if AXIsProcessTrusted() { installTap() }
            } else if let gt = gestureTap {
                CGEvent.tapEnable(tap: gt, enable: true)
            }
        } else {
            if let gt = gestureTap { CGEvent.tapEnable(tap: gt, enable: false) }
            swipe = nil
            hiddenBy = nil
            clickOrigin = nil
            exposeMode = .unknown
            mcShowing = false
            if mcActive {
                mcActive = false
                setTaps(enabled: false)
                view.hovered = .none
                if hudOwnsPress { hudOwnsPress = false; view.pressed = .none; view.scrub = nil }
            }
            updateVisibility(fadeOut: Fade.menu)
        }
    }

    @objc func toggleLaunchAtLogin() {
        let svc = SMAppService.mainApp
        do {
            if svc.status == .enabled { try svc.unregister() } else { try svc.register() }
            if svc.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        } catch {
            NSApp.activate(ignoringOtherApps: true)
            let a = NSAlert()
            a.messageText = "Couldn't change Launch at Login"
            a.informativeText = error.localizedDescription
            a.runModal()
        }
    }

    // Menu-bar click: show as a popover that dismisses on a click outside it.
    // On macOS 27+, status items live in an out-of-process menu-bar scene, so clicking the
    // NowBar status icon while open fires `outsideMonitor` a few ms before `statusClicked`
    // arrives over XPC. Consuming `outsideDismissedFromMenuBarAt` prevents re-opening it.
    // Pure toggle decision: returns the new `menuShowing` state, or `nil` when `outsideMonitor`
    // already dismissed the popover for this exact menu-bar click a few ms earlier.
    static func nextMenuShowing(currentlyShowing: Bool, outsideDismissedAgo: TimeInterval,
                                dismissDistance: CGFloat = 0) -> Bool? {
        if currentlyShowing { return false }
        if outsideDismissedAgo < 0.35 && dismissDistance < 32 { return nil }
        return true
    }

    @objc func showMenuPopover() {
        outsideDismissedFromMenuBarAt = .distantPast
        outsideDismissedAtPoint = nil
        guard !menuShowing else { return }
        menuShowing = true
        installOutsideMonitor()
        updateVisibility(fadeIn: Fade.menu, fadeOut: Fade.menu)
    }

    @objc func hideMenuPopover() {
        outsideDismissedFromMenuBarAt = .distantPast
        outsideDismissedAtPoint = nil
        guard menuShowing else { return }
        menuShowing = false
        removeOutsideMonitor()
        updateVisibility(fadeIn: Fade.menu, fadeOut: Fade.menu)
    }

    @objc func toggleMenuPopover() {
        let ago = Date().timeIntervalSince(outsideDismissedFromMenuBarAt)
        let dist = outsideDismissedAtPoint.map { hypot(NSEvent.mouseLocation.x - $0.x, NSEvent.mouseLocation.y - $0.y) } ?? 0
        outsideDismissedFromMenuBarAt = .distantPast
        outsideDismissedAtPoint = nil
        guard let want = Self.nextMenuShowing(currentlyShowing: menuShowing, outsideDismissedAgo: ago, dismissDistance: dist) else { return }
        menuShowing = want
        if want { installOutsideMonitor() } else { removeOutsideMonitor() }
        updateVisibility(fadeIn: Fade.menu, fadeOut: Fade.menu)   // positions on the active monitor when it becomes visible
    }

    static func isPointInMenuBar(_ pt: NSPoint) -> Bool {
        for s in NSScreen.screens where NSMouseInRect(pt, s.frame, false) {
            return pt.y >= s.visibleFrame.maxY - 2
        }
        return false
    }

    static func shouldIgnoreOutsideClick(isRightClick: Bool, hasControl: Bool, inMenuBar: Bool) -> Bool {
        (isRightClick || hasControl) && inMenuBar
    }

    func installOutsideMonitor() {
        guard outsideMonitor == nil else { return }
        // Fires for clicks delivered to other apps (including macOS 27's out-of-process status
        // bar scene, handled via `outsideDismissedFromMenuBarAt` above).
        outsideMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] ev in
            guard let self, self.menuShowing else { return }
            let mouse = NSEvent.mouseLocation
            if let b = self.statusItem?.button, let bw = b.window, bw.frame.width > 0,
               bw.convertToScreen(b.convert(b.bounds, to: nil)).insetBy(dx: -4, dy: -4).contains(mouse) {
                return
            }
            let inMenuBar = Self.isPointInMenuBar(mouse)
            if Self.shouldIgnoreOutsideClick(isRightClick: ev.type == .rightMouseDown,
                                             hasControl: ev.modifierFlags.contains(.control),
                                             inMenuBar: inMenuBar) { return }
            self.outsideDismissedFromMenuBarAt = inMenuBar ? Date() : .distantPast
            self.outsideDismissedAtPoint = inMenuBar ? mouse : nil
            self.menuShowing = false
            self.removeOutsideMonitor()
            self.updateVisibility(fadeOut: Fade.menu)
        }
    }
    func removeOutsideMonitor() {
        if let m = outsideMonitor { NSEvent.removeMonitor(m); outsideMonitor = nil }
    }

    func positionHUD() {
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })
                ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let vf = screen.visibleFrame
        let margin: CGFloat = 12
        let origin = NSPoint(x: vf.maxX - Layout.W - margin, y: vf.maxY - Layout.H - margin)
        panel.setFrameOrigin(origin)
        refreshGlobalRect()
    }

    func refreshGlobalRect() {
        let f = panel.frame
        hudGlobalRect = CGRect(x: f.minX, y: primaryHeight - f.maxY, width: f.width, height: f.height)
    }

    // ---- interaction shared by native mouse events and the Mission Control tap ----
    // `p` is in view-local (bottom-left) coords.
    func press(at p: NSPoint) {
        let reg = Layout.region(at: p)
        view.pressed = reg
        switch reg {
        case .prev: engine.previous()
        case .next: engine.next()
        case .playpause:
            if !engine.np.isEmpty {
                let play = !view.np.playing
                let now = Date()
                var updated = view.np
                updated.elapsed = updated.liveElapsed(at: now)
                updated.stamp = now
                updated.playing = play
                view.np = updated
                engine.setPlaying(play)
            }
        case .seek(let f):
            if engine.np.duration > 0 {
                view.scrub = f; scrubTrackKey = engine.np.trackKey
            }
        case .none: break
        }
    }
    func drag(to p: NSPoint) {
        guard view.scrub != nil else { return }
        view.scrub = Layout.barFraction(p.x)
    }
    // One seek on release instead of one command per drag event.
    // Update `view.np` synchronously on the main thread before clearing `view.scrub` so the bar
    // never flashes one frame of the old pre-seek position while `engine.seek` hops through `q`.
    func release() {
        view.pressed = .none
        guard let f = view.scrub else { return }
        guard engine.np.trackKey == scrubTrackKey else { view.scrub = nil; return }
        let dur = engine.np.duration
        if dur > 0 {
            let target = dur * f
            var updated = view.np
            updated.elapsed = target
            updated.stamp = Date()
            view.np = updated
            view.scrub = nil
            engine.seek(target)
        } else {
            view.scrub = nil
        }
    }

    // ---- per-tick housekeeping ----
    // The poll is how Mission Control *opening* is noticed (without a swipe), and the safety
    // net for everything else. Closing is event-driven: the closing keys and clicks (see
    // handleTap), the swipe, and AXExposeExit. The click and hover taps run only while MC is open.
    func tick() {
        if eventTap == nil && AXIsProcessTrusted() { installTap() }
        if showInMissionControl { followDockRelaunch() }
        if view.notice != nil, engine.available { view.notice = nil }
        let rawMC = (showInMissionControl || menuShowing) ? MissionControl.isActive() : false
        if showInMissionControl {
            let nowMC = rawMC
            if nowMC != mcActive {
                mcActive = nowMC
                setTaps(enabled: nowMC)               // click and hover taps run only during Mission Control
                if nowMC, menuShowing {
                    // Hand ownership to Mission Control so closing MC (Esc, swipe, window click)
                    // cleanly dismisses the HUD instead of leaving a stale menu popover behind.
                    menuShowing = false
                    removeOutsideMonitor()
                }
                if !nowMC {
                    hiddenBy = nil                    // reset once MC is fully gone
                    clickOrigin = nil
                    exposeMode = .unknown
                    view.hovered = .none
                    if hudOwnsPress { hudOwnsPress = false; view.pressed = .none; view.scrub = nil }
                }
            }
            // Safety net: if we hid but MC is still open well past its close animation, the hide was
            // wrong (a space switch, a misread swipe) — bring the HUD back.
            if let cause = hiddenBy, nowMC, swipe?.active != true, Date().timeIntervalSince(hiddenAt) > cause.grace {
                hiddenBy = nil
            }
            mcShowing = nowMC && hiddenBy == nil
        } else {
            if rawMC, menuShowing {
                menuShowing = false
                removeOutsideMonitor()
            }
            mcShowing = false
        }
        // A swipe whose end never arrived (a dropped event) must not keep the HUD half-faded.
        // Generous, because a finger resting mid-swipe sends nothing either.
        if let s = swipe, Date().timeIntervalSince(s.lastEvent) > 5 {
            vlog("swipe ended without an end event; settling")
            swipe = nil
            if s.active { present(visible, over: Fade.mission) }
        }
        updateVisibility()
        if VERBOSE {
            for (name, t) in [("click", eventTap), ("hover", moveTap)] {
                if let t, CGEvent.tapIsEnabled(tap: t) != mcActive { vlog("WARN \(name) tap enabled=\(!mcActive) while mcActive=\(mcActive)") }
            }
            if let gt = gestureTap, CGEvent.tapIsEnabled(tap: gt) != showInMissionControl {
                vlog("WARN gesture tap enabled=\(!showInMissionControl) while showInMissionControl=\(showInMissionControl)")
            }
        }
        if visible {
            if view.np.playing || engine.np.playing || view.scrub != nil { view.refreshLive() }
            if engine.np.playing, view.scrub == nil, Date().timeIntervalSince(lastClockSync) >= 2.5 {
                lastClockSync = Date()
                engine.syncNow()
            }
        }
    }

    // The Dock is a UI-element app, so NSWorkspace never announces its relaunch (`killall Dock`,
    // a crash): notice the old process is gone and follow the new one, or MC detection and the
    // Dock notifications would stay pointed at a dead PID.
    func followDockRelaunch() {
        let wm = MissionControl.wmPID
        if wm <= 0 || (kill(wm, 0) != 0 && errno == ESRCH) {
            let nowWM = MissionControl.pid(for: "com.apple.WindowManager")
            if nowWM > 0 && nowWM != wm { vlog("WindowManager is now pid \(nowWM)") }
            if nowWM > 0 { MissionControl.wmPID = nowWM }
        }
        let pid = MissionControl.dockPID
        let alive = pid > 0 && (kill(pid, 0) == 0 || errno != ESRCH)
        if alive && dockObserverPID == pid { return }
        let now = alive ? pid : MissionControl.pid(for: "com.apple.dock")
        guard now > 0 else { return }
        if now != pid { vlog("Dock is now pid \(now)") }
        MissionControl.dockPID = now
        if AXIsProcessTrusted() { installDockObserver() }
    }
}
