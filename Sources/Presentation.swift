import Cocoa
import ApplicationServices

// ---------------------------------------------------------------------------
// Presentation — when the HUD is on screen and how it fades: with the menu-bar toggle,
// with Mission Control's own animations, and with the user's fingers during a swipe.
// ---------------------------------------------------------------------------
extension Controller {
    // Single source of truth for whether the panel is on screen. While a trackpad swipe is
    // steering the HUD, the swipe owns it; it hands back when the fingers lift.
    // Default fades: appear with Mission Control's opening animation; vanish at once when the
    // poll finds MC already gone (any delay there is exactly the leftover-HUD flash).
    func updateVisibility(fadeIn: TimeInterval = Fade.mission, fadeOut: TimeInterval = 0) {
        guard swipe?.active != true else { return }
        let want = visible
        if want != presented { present(want, over: want ? fadeIn : fadeOut) }
    }

    func present(_ show: Bool, over duration: TimeInterval) {
        let wasPresented = presented
        presented = show
        fadeGen &+= 1
        let gen = fadeGen
        if show {
            Spaces.ensureOnAll(panel)
            positionHUD(); view.refreshLive()
            if !wasPresented || !panel.isVisible {
                lastClockSync = Date()
                engine.syncNow()
            }
            if !panel.isVisible {
                setAlphaNow(0)
                panel.orderFrontRegardless()
            }
        }
        if !show { view.scrub = nil; view.pressed = .none; view.hovered = .none }
        let target: CGFloat = show ? 1 : 0
        guard duration > 0, panel.isVisible else {
            setAlphaNow(target)
            if !show { panel.orderOut(nil) }
            return
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = target
        }, completionHandler: { [weak self] in
            guard let self, self.fadeGen == gen, !show else { return }
            self.panel.orderOut(nil)
        })
    }

    // Sets the opacity at once, replacing any fade in flight (a plain alphaValue write would be
    // overwritten by the running animation on its next step).
    func setAlphaNow(_ alpha: CGFloat) {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0
            panel.animator().alphaValue = alpha
        }
    }

    // ---- Mission Control trackpad swipe: the HUD's opacity follows the fingers ----
    // Dock swipes arrive as CGS event type 30 with gesture type 23 (field 110). Field 132 is the
    // IOHID phase (1 began, 2 changed, 4 ended, 8 cancelled), 123 the axis (2 = vertical) and the
    // double in 124 the progress: 0→1 opening Mission Control, 0→-1 closing it (App Exposé mirrors
    // the signs, so direction=+1 means upward and direction=-1 means downward). 129 carries the
    // release velocity.
    //
    // Wait for the first non-zero progress event before activating HUD tracking: macOS still emits
    // downward Dock swipe events (negative progress) even when App Exposé trackpad gestures are
    // disabled, and emits wrong-direction events when Mission Control or App Exposé is already open.
    static func shouldTrackSwipe(opening: Bool, direction: Int,
                                 missionControlGestureEnabled: Bool,
                                 appExposeGestureEnabled: Bool,
                                 exposeMode: ExposeMode) -> Bool {
        guard direction != 0 else { return false }
        if opening {
            return direction > 0 ? missionControlGestureEnabled : appExposeGestureEnabled
        }
        switch exposeMode {
        case .missionControl: return direction < 0
        case .appExpose:      return direction > 0
        case .unknown:        return true
        }
    }

    func dockSwipe(phase: Int64, axis: Int64, progress: Double, velocity: Double) {
        guard showInMissionControl else {
            if phase == 4 || phase == 8 { swipe = nil }
            return
        }
        switch phase {
        case 1:
            // Only vertical swipes open and close Mission Control / App Exposé.
            guard axis == 2 else { return }
            // Ask the window list directly: the poll may be up to 100 ms stale here.
            let opening = !MissionControl.isActive()
            if !opening && (menuShowing || !presented) { return }
            swipe = Swipe(opening: opening)
        case 2:
            guard var s = swipe else { return }
            s.lastEvent = Date()
            if !s.active {
                guard abs(progress) > 0.001 else { swipe = s; return }
                let dir = progress > 0 ? 1 : -1
                guard Self.shouldTrackSwipe(opening: s.opening,
                                            direction: dir,
                                            missionControlGestureEnabled: MissionControl.missionControlGestureEnabled,
                                            appExposeGestureEnabled: MissionControl.appExposeGestureEnabled,
                                            exposeMode: exposeMode) else {
                    swipe = nil
                    return
                }
                s.direction = dir
                s.active = true
                fadeGen &+= 1                          // the fingers rule now: no fade completion may act
                if s.opening {
                    if menuShowing {
                        menuShowing = false
                        removeOutsideMonitor()
                    }
                    hiddenBy = nil
                    presented = true
                    lastClockSync = Date()
                    engine.syncNow()
                    if !panel.isVisible {
                        Spaces.ensureOnAll(panel)
                        positionHUD(); view.refreshLive()
                        setAlphaNow(0)
                        panel.orderFrontRegardless()
                    } else {
                        setAlphaNow(panel.alphaValue)  // stop a fade in flight where it is
                    }
                } else {
                    setAlphaNow(panel.alphaValue)
                }
            }
            s.progress = progress
            swipe = s
            let p = CGFloat(max(0, min(1, progress * Double(s.direction))))
            panel.alphaValue = s.opening ? p : 1 - p
        case 4, 8:
            // Settled whatever the axis or menu state now: a swipe must never be left unfinished.
            guard let s = swipe else { return }
            swipe = nil
            guard s.active else { return }
            let commits = phase == 4 && Self.swipeCommits(progress: s.progress, velocity: velocity, direction: s.direction)
            vlog("swipe \(s.opening ? "open" : "close") ended p=\(String(format: "%.2f", s.progress)) v=\(String(format: "%.2f", velocity)) -> \(commits ? "commit" : "cancel")")
            if s.opening && commits {
                exposeMode = s.direction > 0 ? .missionControl : .appExpose
            }
            // The outcome is a prediction; AXExposeShowAllWindows / AXExposeExit (and, last, the
            // poll) correct it within a few hundred ms if macOS decided otherwise.
            let showAfter = s.opening == commits
            if !showAfter { hide(because: .prediction) }
            present(showAfter || menuShowing, over: Fade.mission)
        default: break
        }
    }

    // Pure decision: does releasing a swipe here finish the transition? Moving on in the swipe's
    // direction commits, flicking back cancels, and a release at rest goes to the nearer end.
    static func swipeCommits(progress: Double, velocity: Double, direction: Int? = nil) -> Bool {
        let dir = Double(direction ?? (progress >= 0 ? 1 : -1))
        let along = velocity * dir
        if along > 0.1 { return true }
        if along < -0.1 { return false }
        return (progress * dir) >= 0.5
    }

    // Dock accessibility notifications. AXExposeShowAllWindows arrives once Mission Control has
    // finished opening; it can only undo our own wrong guess about a swipe, never a hide the user
    // caused (it may arrive after an Esc pressed during the opening animation). AXExposeExit
    // lands a few ms before the Dock's overlay windows are torn down, so hiding here (not on the
    // next poll) is what keeps the HUD from lingering alone at full opacity.
    func exposeShown(mode: ExposeMode) {
        guard showInMissionControl, MissionControl.isActive() else { return }
        exposeMode = mode
        guard swipe?.active != true, hiddenBy == .prediction else { return }
        hiddenBy = nil
        mcShowing = true
        updateVisibility()
    }
    func exposeExited() {
        exposeMode = .unknown
        guard swipe?.active != true else { return }
        if mcShowing { hide(because: .exposeExit) }
        if !visible && panel.isVisible { present(false, over: 0) }
    }

    func installDockObserver() {
        if let o = dockObserver {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(o), .commonModes)
            dockObserver = nil
        }
        let pid = MissionControl.dockPID
        guard pid > 0 else { return }
        var obs: AXObserver?
        let cb: AXObserverCallback = { _, _, note, _ in
            switch note as String {
            case "AXExposeShowAllWindows":   Controller.shared.exposeShown(mode: .missionControl)
            case "AXExposeShowFrontWindows": Controller.shared.exposeShown(mode: .appExpose)
            case "AXExposeExit":             Controller.shared.exposeExited()
            default: break
            }
        }
        guard AXObserverCreate(pid, cb, &obs) == .success, let o = obs else { vlog("dock observer NOT created"); return }
        dockObserverPID = pid
        let dock = AXUIElementCreateApplication(pid)
        for n in ["AXExposeShowAllWindows", "AXExposeShowFrontWindows", "AXExposeExit"] {
            AXObserverAddNotification(o, dock, n as CFString, nil)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(o), .commonModes)
        dockObserver = o
        vlog("dock observer installed")
    }

    // Fade out alongside Mission Control's close animation the moment the user does something
    // that closes it, rather than waiting for the window teardown.
    func triggerHide(because cause: HideCause) {
        guard mcShowing else { return }
        hide(because: cause)
        updateVisibility(fadeOut: Fade.mission)
    }
}
