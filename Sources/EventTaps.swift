import Cocoa
import ApplicationServices

// ---------------------------------------------------------------------------
// Event taps — clicks and hover on the HUD while Mission Control is open, the keys and
// clicks that close it, and the trackpad swipe that drives the fade.
// ---------------------------------------------------------------------------
extension Controller {
    func setTaps(enabled: Bool) {
        if let t = eventTap { CGEvent.tapEnable(tap: t, enable: enabled) }
        if let t = moveTap { CGEvent.tapEnable(tap: t, enable: enabled) }
    }

    // ---- Mission Control click interception ----
    func installTap() {
        // Clicks on the HUD (its controls), plus the clicks that close Mission Control.
        // Enabled only while MC is open (see setTaps), so it isn't observing input the rest of
        // the time.
        let mask: CGEventMask =
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.leftMouseDragged.rawValue) |
            (1 << CGEventType.leftMouseUp.rawValue) |
            (1 << CGEventType.otherMouseDown.rawValue)
        guard let tap = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap,
                                          options: .defaultTap, eventsOfInterest: mask,
                                          callback: tapCallback, userInfo: nil) else {
            vlog("event tap NOT created — grant Accessibility, then relaunch"); return
        }
        eventTap = tap
        CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0), .commonModes)
        CGEvent.tapEnable(tap: tap, enable: mcActive)   // off until Mission Control opens
        vlog("hid (click) tap installed")

        // Session-level tap: moves pointer-move events that land on the HUD during Mission
        // Control elsewhere (see hoverRelocation). It sits after the pointer is drawn, so the
        // pointer still moves; this only stops the Dock highlighting the thumbnail behind the
        // HUD. Drags are left alone: moving them would yank a thumbnail being dragged.
        // It also watches for the keys that close Mission Control. They are read here, not at
        // the HID tap, because mouse utilities such as SteerMouse turn a button into a shortcut
        // by posting the keys at the session level: the HID tap never sees those, and the HUD
        // would linger until the end of Mission Control's close animation.
        let moveMask: CGEventMask = (1 << CGEventType.mouseMoved.rawValue) | (1 << CGEventType.keyDown.rawValue)
        if let mt = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                      options: .defaultTap, eventsOfInterest: moveMask,
                                      callback: moveTapCallback, userInfo: nil) {
            moveTap = mt
            CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(kCFAllocatorDefault, mt, 0), .commonModes)
            CGEvent.tapEnable(tap: mt, enable: mcActive)   // off until Mission Control opens
            vlog("session (hover) tap installed")
        } else { vlog("session (hover) tap NOT created") }

        // Always on, but listen-only, and it asks only for Dock control events (CGS type 30),
        // which carry the Mission Control and space-switching swipes; it sees no keys and no
        // clicks. The opening swipe starts before Mission Control exists, so it can't wait for
        // the MC-only taps.
        if let gt = CGEvent.tapCreate(tap: .cghidEventTap, place: .tailAppendEventTap,
                                      options: .listenOnly, eventsOfInterest: CGEventMask(1) << 30,
                                      callback: gestureTapCallback, userInfo: nil) {
            gestureTap = gt
            CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(kCFAllocatorDefault, gt, 0), .commonModes)
            CGEvent.tapEnable(tap: gt, enable: true)
            vlog("gesture tap installed")
        } else { vlog("gesture tap NOT created") }
        installDockObserver()
    }

    var hudOnScreen: Bool { presented && panel.isVisible }

    // Where the Dock should think the pointer is while it is over the HUD in Mission Control, or
    // nil to leave the event alone. The far right edge of the HUD's display, at the same height:
    // on screen (the Dock ignores off-screen points and would keep the highlight), in the margin
    // beside the thumbnail grid, and clear of the spaces bar (top) and the Dock (bottom). The
    // pointer itself is unaffected.
    func hoverRelocation(at point: CGPoint) -> CGPoint? {
        guard mcActive, hudOnScreen else { return nil }
        guard hudGlobalRect.contains(point) else {
            if view.hovered != .none { view.hovered = .none }
            return nil
        }
        view.hovered = Layout.region(at: NSPoint(x: point.x - hudGlobalRect.minX, y: hudGlobalRect.maxY - point.y))
        let cocoaY = primaryHeight - point.y
        for s in NSScreen.screens {
            let f = s.frame
            if point.x >= f.minX, point.x <= f.maxX, cocoaY >= f.minY, cocoaY <= f.maxY {
                return CGPoint(x: min(s.visibleFrame.maxX - 2, f.maxX - 2), y: point.y)
            }
        }
        return nil
    }

    // The top strip of a monitor in Mission Control is the spaces bar. A click on a desktop
    // there switches to it and closes Mission Control; a click on an empty spot doesn't.
    func isInTopStrip(_ point: CGPoint) -> Bool {
        let cocoaY = primaryHeight - point.y
        for s in NSScreen.screens {
            let f = s.frame
            if point.x >= f.minX, point.x <= f.maxX, cocoaY >= f.minY, cocoaY <= f.maxY {
                return (point.y - (primaryHeight - f.maxY)) < 170
            }
        }
        return point.y < 170
    }

    // Keys that close Mission Control. Others (Space, Tab, Ctrl-number, the arrows that switch
    // spaces) leave it open; a close not foreseen here is still caught by AXExposeExit, just at
    // the end of the animation instead of fading along with it.
    static func closesMissionControl(keyCode: Int64, flags: CGEventFlags) -> Bool {
        switch keyCode {
        case 53, 36, 76: return true                        // Escape, Return, keypad Enter
        case 99, 160:    return true                        // F3, the Mission Control key
        case 125, 126:   return flags.contains(.maskControl) // Ctrl-↓ (App Exposé), Ctrl-↑
        default:         return false
        }
    }

    // Called from the HID tap callback on the main run loop, only while Mission Control is open.
    // Returns true to swallow the event. `point` is global, top-left origin.
    func handleTap(type: CGEventType, point: CGPoint, button: Int64) -> Bool {
        let local = NSPoint(x: point.x - hudGlobalRect.minX, y: hudGlobalRect.maxY - point.y)

        // A press that began on the HUD owns the mouse until it is released, wherever the
        // pointer goes: its drags and its release are the HUD's (a scrub), and nobody else's.
        if hudOwnsPress {
            switch type {
            case .leftMouseDragged: drag(to: local); return true
            case .leftMouseUp: hudOwnsPress = false; release(); return true
            default: break
            }
        }
        guard mcActive else { return false }

        switch type {
        case .otherMouseDown:
            // Mouse utilities (SteerMouse, Logi Options) commonly map the middle button to
            // Mission Control, and post the shortcut in a way no event tap sees. The raw press
            // still reaches this HID tap, so it is the signal. If MC stays open after all, the
            // HUD comes back after a short grace.
            if Self.closesMissionControl(button: button) { triggerHide(because: .otherButton) }
            return false
        case .leftMouseDown:
            hudOwnsPress = false; clickOrigin = nil   // a new press: nothing carried over from a lost release
            if hudOnScreen, hudGlobalRect.contains(point) {
                press(at: local)
                hudOwnsPress = true
                return true    // Mission Control never sees it, so it never selects the window behind
            }
            // Outside the HUD it may be a click on a thumbnail or a desktop (which closes
            // Mission Control) or the start of a drag (which doesn't): decided on release.
            clickOrigin = point
            clickInSpacesBar = isInTopStrip(point)
            return false
        case .leftMouseUp:
            if let o = clickOrigin, hypot(point.x - o.x, point.y - o.y) < 5 {
                triggerHide(because: clickInSpacesBar ? .spacesBarClick : .input)
            }
            clickOrigin = nil
            return false
        default:
            return false   // drags the HUD didn't start belong to the Dock
        }
    }

    // The middle button only: back/forward buttons are often mapped to switching spaces, which
    // keeps Mission Control open.
    static func closesMissionControl(button: Int64) -> Bool { button == 2 }

    // Called from the session tap, only while Mission Control is open. Keys are never swallowed.
    func sessionKeyDown(keyCode: Int64, flags: CGEventFlags) {
        guard mcActive, Self.closesMissionControl(keyCode: keyCode, flags: flags) else { return }
        triggerHide(because: .input)
    }

    func requestAccessibility() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let trusted = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        vlog("Accessibility trusted: \(trusted)")
    }
}

// HID tap callback -> clicks. Routes to the singleton on the main run loop.
let tapCallback: CGEventTapCallBack = { _, type, event, _ in
    // NOTE: our own tapEnable(false) also lands here as tapDisabledByUserInput. Only ever
    // re-ENABLE (and only during MC); re-enabling unconditionally would keep the tap on all the
    // time, and disabling from in here re-triggers this callback in a tight loop.
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        let c = Controller.shared
        if c.mcActive, let t = c.eventTap { CGEvent.tapEnable(tap: t, enable: true) }
        return Unmanaged.passUnretained(event)
    }
    let button = event.getIntegerValueField(.mouseEventButtonNumber)
    let swallow = Controller.shared.handleTap(type: type, point: event.location, button: button)
    return swallow ? nil : Unmanaged.passUnretained(event)
}

// Session tap callback -> closing keys (real or posted by another app), and pointer moves.
// Pointer moves over the HUD are relocated, not deleted: deleting them
// would freeze the Dock's highlight state and leave a stale outline, while a point beside the
// thumbnail grid makes the Dock clear any highlight and never light up the thumbnail behind.
let moveTapCallback: CGEventTapCallBack = { _, type, event, _ in
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        let c = Controller.shared
        if c.mcActive, let t = c.moveTap { CGEvent.tapEnable(tap: t, enable: true) }   // see note above
        return Unmanaged.passUnretained(event)
    }
    if type == .keyDown {
        Controller.shared.sessionKeyDown(keyCode: event.getIntegerValueField(.keyboardEventKeycode), flags: event.flags)
        return Unmanaged.passUnretained(event)
    }
    if let safe = Controller.shared.hoverRelocation(at: event.location) { event.location = safe }
    return Unmanaged.passUnretained(event)
}

// Gesture tap callback -> Dock swipe progress (gesture type 23; other Dock control events are
// ignored). Listen-only; never alters the event.
let gestureTapCallback: CGEventTapCallBack = { _, type, event, _ in
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        // This tap is never disabled on purpose, so turning it back on can't fight us.
        if let t = Controller.shared.gestureTap { CGEvent.tapEnable(tap: t, enable: true) }
        return Unmanaged.passUnretained(event)
    }
    func int(_ f: UInt32) -> Int64 { event.getIntegerValueField(CGEventField(rawValue: f)!) }
    func dbl(_ f: UInt32) -> Double { event.getDoubleValueField(CGEventField(rawValue: f)!) }
    if type.rawValue == 30, int(110) == 23 {
        Controller.shared.dockSwipe(phase: int(132), axis: int(123), progress: dbl(124), velocity: dbl(129))
    }
    return Unmanaged.passUnretained(event)
}
