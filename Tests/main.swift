import Cocoa

// NowBar's tests: the stream parser, the position maths, time formatting, the HUD's hit
// regions, and the swipe rule. No app, no screen, no media-control, no Mission Control.
//
//   ./test.sh

var failures = 0, passes = 0
func check(_ ok: Bool, _ what: String, file: String = #fileID, line: Int = #line) {
    if ok { passes += 1 } else { failures += 1; print("FAIL \(what)  (\(file):\(line))") }
}
func near(_ a: Double, _ b: Double, _ eps: Double = 0.01) -> Bool { abs(a - b) < eps }
func settle(_ t: Double = 0.05) { RunLoop.main.run(until: Date().addingTimeInterval(t)) }
func nowMicros(minus seconds: Double = 0) -> Int64 { Int64((Date().timeIntervalSince1970 - seconds) * 1e6) }

// ---- mmss ----
check(mmss(0) == "0:00", "zero")
check(mmss(-3) == "0:00", "negative")
check(mmss(.nan) == "0:00", "NaN")
check(mmss(.infinity) == "0:00", "infinity")
check(mmss(59.4) == "0:59", "rounds down")
check(mmss(59.6) == "1:00", "rounds up")
check(mmss(266.866) == "4:27", "song length")
check(mmss(3725) == "1:02:05", "hours")

// ---- NowPlaying ----
do {
    var n = NowPlaying(); n.duration = 200; n.elapsed = 50
    n.stamp = Date(timeIntervalSinceNow: -10)
    check(near(n.liveElapsed(), 50), "paused position does not advance")
    n.playing = true
    check(near(n.liveElapsed(), 60, 0.05), "playing advances with wall time")
    n.rate = 2
    check(near(n.liveElapsed(), 70, 0.05), "advances at the playback rate")
    n.stamp = Date(timeIntervalSinceNow: -3600)
    check(n.liveElapsed() == 200, "clamped to the duration")
    let s: [String: Any] = ["title": "T", "durationMicros": 182_600_000, "elapsedTimeMicros": 6000,
                            "timestampEpochMicros": 1_795_210_243_773_314, "playing": true, "playbackRate": 1]
    let p = NowPlaying(s)
    check(near(p.duration, 182.6) && near(p.elapsed, 0.006, 1e-6), "micros keys")
    check(near(p.stamp.timeIntervalSince1970, 1_795_210_243.773314, 1e-5), "microsecond timestamp")
    let flat = NowPlaying(["title": "T", "duration": 266.866, "elapsedTime": 205.529,
                           "timestamp": "2026-11-20T18:45:00Z", "playing": false])
    check(near(flat.duration, 266.866) && near(flat.elapsed, 205.529), "plain `get` keys")
    check(near(flat.stamp.timeIntervalSince1970, 1_795_200_300), "ISO timestamp")
    check(NowPlaying(["title": "T"]).rate == 1, "no playbackRate means 1")
}

// ---- Engine: the stream protocol ----
do {
    let e = Engine()
    e.sendCommands = false
    var published: [NowPlaying] = []
    e.onUpdate = { published.append($0) }
    var gen = 1                         // the stream instance the bytes come from
    func push(_ line: String) { e.feed(Data((line + "\n").utf8), gen: gen); e.waitUntilIdle() }

    // A full state, split inside the two-byte "Ø" across two chunks.
    let full = "{\"type\":\"data\",\"diff\":false,\"payload\":{\"title\":\"Øneheart – Café\",\"artist\":\"Ø\",\"album\":\"A\",\"bundleIdentifier\":\"com.spotify.client\",\"durationMicros\":200000000,\"elapsedTimeMicros\":50000000,\"timestampEpochMicros\":\(nowMicros(minus: 3600)),\"playing\":false}}\n"
    let bytes = Data(full.utf8)
    let cut = bytes.firstIndex(of: 0xC3)! + 1
    e.feed(bytes.prefix(upTo: cut), gen: 1); e.feed(bytes.suffix(from: cut), gen: 1); e.waitUntilIdle(); settle()
    check(e.np.title == "Øneheart – Café", "UTF-8 split across chunks: \(e.np.title)")
    check(!e.np.playing && near(e.np.liveElapsed(), 50), "paused at 50 s")

    // Resuming after an hour with a bare {"playing":true}: re-anchored, not slammed to the end.
    push("{\"type\":\"data\",\"diff\":true,\"payload\":{\"playing\":true}}"); settle()
    check(e.np.playing, "resume reflected")
    check(e.np.liveElapsed() < 51, "resume re-anchored (at \(e.np.liveElapsed()))")

    // Paused elsewhere (AirPods, keyboard, another app), and a key removed with null.
    push("{\"type\":\"data\",\"diff\":true,\"payload\":{\"playbackRate\":2}}")
    push("{\"type\":\"data\",\"diff\":true,\"payload\":{\"playing\":false}}")
    push("{\"type\":\"data\",\"diff\":true,\"payload\":{\"playbackRate\":null}}"); settle()
    check(!e.np.playing, "external pause reflected")
    check(e.np.rate == 1, "null removes playbackRate")
    let frozen = e.np.liveElapsed(); settle(0.2)
    check(near(e.np.liveElapsed(), frozen, 0.001), "position frozen while paused")

    // Two lines in one chunk, and a line split across three chunks.
    e.feed(Data("{\"type\":\"data\",\"diff\":true,\"payload\":{\"artist\":\"X\"}}\n{\"type\":\"data\",\"diff\":true,\"payload\":{\"album\":\"Y\"}}\n".utf8), gen: 1)
    e.feed(Data("{\"type\":\"data\",".utf8), gen: 1); e.feed(Data("\"diff\":true,\"payload\":".utf8), gen: 1)
    e.feed(Data("{\"title\":\"Z\"}}\n".utf8), gen: 1); e.waitUntilIdle(); settle()
    check(e.np.artist == "X" && e.np.album == "Y" && e.np.title == "Z", "several lines per chunk, one line over several")

    // A dead stream's leftover bytes never prefix the next stream's first line.
    e.feed(Data("{\"type\":\"data\",\"diff\":true,\"payl".utf8), gen: 1)
    e.feed(Data("{\"type\":\"data\",\"diff\":true,\"payload\":{\"title\":\"Fresh\"}}\n".utf8), gen: 2)
    e.feed(Data("oad\":{\"title\":\"Stale\"}}\n".utf8), gen: 1); e.waitUntilIdle(); settle()
    check(e.np.title == "Fresh", "stale stream bytes dropped (\(e.np.title))")
    gen = 2

    // Malformed and foreign lines are ignored.
    push("not json"); push("{\"type\":\"error\",\"message\":\"x\"}"); settle()
    check(e.np.title == "Fresh", "garbage ignored")

    // Artwork: from a diff; kept across a track change for a moment, then cleared.
    let img = NSImage(size: NSSize(width: 4, height: 4), flipped: false) { r in NSColor.red.setFill(); r.fill(); return true }
    let b64 = NSBitmapImageRep(data: img.tiffRepresentation!)!.representation(using: .png, properties: [:])!.base64EncodedString()
    push("{\"type\":\"data\",\"diff\":true,\"payload\":{\"artworkData\":\"\(b64)\"}}"); settle()
    check(e.artwork != nil, "artwork from a diff")
    push("{\"type\":\"data\",\"diff\":true,\"payload\":{\"playing\":true,\"elapsedTimeMicros\":1000,\"timestampEpochMicros\":\(nowMicros())}}"); settle()
    check(e.artwork != nil, "play/seek diffs keep the artwork")
    push("{\"type\":\"data\",\"diff\":false,\"payload\":{\"title\":\"Next\",\"artist\":\"B\",\"bundleIdentifier\":\"x\",\"playing\":true,\"durationMicros\":1000000,\"elapsedTimeMicros\":0,\"timestampEpochMicros\":\(nowMicros())}}"); settle()
    check(e.np.title == "Next" && e.artwork != nil, "previous cover held while the new one is on its way")
    settle(1.2)
    check(e.artwork == nil, "cleared when no cover arrives")

    // Nothing playing — but a restart's {} followed at once by the real state never flashes.
    published.removeAll()
    push("{\"type\":\"data\",\"diff\":false,\"payload\":{}}")
    push("{\"type\":\"data\",\"diff\":false,\"payload\":{\"title\":\"Keep\",\"bundleIdentifier\":\"x\"}}"); settle(0.4)
    check(!published.contains { $0.isEmpty } && e.np.title == "Keep", "restart does not flash 'Nothing playing'")
    push("{\"type\":\"data\",\"diff\":false,\"payload\":{}}"); settle(0.4)
    check(e.np.isEmpty && !e.np.playing, "a lasting {} means nothing playing")

    // A diff right after {} applies to the empty state: no ghost of the old track survives.
    push("{\"type\":\"data\",\"diff\":false,\"payload\":{\"title\":\"Ghost\",\"bundleIdentifier\":\"x\"}}")
    push("{\"type\":\"data\",\"diff\":false,\"payload\":{}}")
    push("{\"type\":\"data\",\"diff\":true,\"payload\":{\"playing\":false}}"); settle(0.4)
    check(e.np.title.isEmpty, "a diff after {} doesn't resurrect the old track (\(e.np.title))")

    // A flat `get` dump parses like a full state.
    push("{\"title\":\"Flat\",\"playing\":true,\"bundleIdentifier\":\"x\"}"); settle()
    check(e.np.title == "Flat" && e.np.playing, "flat get output")

    // Fractional-second ISO timestamps and Chromium's transient playbackRate=0 while playing.
    let fracISO = NowPlaying(["title": "T", "timestamp": "2026-11-20T18:45:00.500Z", "playing": true, "playbackRate": 0])
    check(near(fracISO.stamp.timeIntervalSince1970, 1_795_200_300.5, 1e-4), "fractional ISO timestamp")
    check(fracISO.rate == 1, "playing with playbackRate=0 defaults to 1")

    // A track without a timestamp is anchored once: a later non-time diff never resets its clock.
    push("{\"type\":\"data\",\"diff\":false,\"payload\":{\"title\":\"NoStamp\",\"bundleIdentifier\":\"x\",\"durationMicros\":200000000,\"playing\":true}}"); settle(0.25)
    push("{\"type\":\"data\",\"diff\":true,\"payload\":{\"album\":\"Later\"}}"); settle()
    check(e.np.liveElapsed() >= 0.2, "missing timestamp does not float back to 0 on later diffs (\(e.np.liveElapsed()))")

    // Mid-song null time keys and Chromium/Spotify un-occlusion 0:00 resets keep the live position.
    push("{\"type\":\"data\",\"diff\":false,\"payload\":{\"title\":\"Song\",\"artist\":\"A\",\"album\":\"B\",\"bundleIdentifier\":\"com.spotify.client\",\"durationMicros\":180000000,\"elapsedTimeMicros\":84000000,\"timestampEpochMicros\":\(nowMicros()),\"playing\":true}}"); settle()
    push("{\"type\":\"data\",\"diff\":true,\"payload\":{\"elapsedTimeMicros\":null,\"timestampEpochMicros\":null}}"); settle()
    check(near(e.np.liveElapsed(), 84, 0.5), "null time keys mid-song preserve position (\(e.np.liveElapsed()))")
    push("{\"type\":\"data\",\"diff\":true,\"payload\":{\"elapsedTimeMicros\":0,\"timestampEpochMicros\":\(nowMicros()),\"playbackRate\":0}}"); settle()
    check(near(e.np.liveElapsed(), 84, 0.5), "spurious mid-song 0:00 reset ignored (\(e.np.liveElapsed()))")
    push("{\"type\":\"data\",\"diff\":true,\"payload\":{\"playing\":false,\"elapsedTimeMicros\":null}}"); settle()
    check(!e.np.playing && near(e.np.liveElapsed(), 84, 0.5), "pause with null elapsedTime re-anchors (\(e.np.liveElapsed()))")

    // Repeat-One wrap at the end of the track legitimately resets to 0:00.
    push("{\"type\":\"data\",\"diff\":false,\"payload\":{\"title\":\"Loop\",\"artist\":\"A\",\"album\":\"B\",\"bundleIdentifier\":\"com.spotify.client\",\"durationMicros\":180000000,\"elapsedTimeMicros\":178000000,\"timestampEpochMicros\":\(nowMicros()),\"playing\":true}}"); settle()
    push("{\"type\":\"data\",\"diff\":true,\"payload\":{\"elapsedTimeMicros\":0,\"timestampEpochMicros\":\(nowMicros())}}"); settle()
    check(e.np.liveElapsed() < 1, "end-of-track repeat loop wraps to 0:00 (\(e.np.liveElapsed()))")

    // Seeking backward or forward ignores stale pre-seek echoes from the player until the real
    // post-seek position lands (no split-second rubber-band flash back to the old spot).
    push("{\"type\":\"data\",\"diff\":false,\"payload\":{\"title\":\"SeekTest\",\"artist\":\"A\",\"album\":\"B\",\"bundleIdentifier\":\"com.spotify.client\",\"durationMicros\":200000000,\"elapsedTimeMicros\":90000000,\"timestampEpochMicros\":\(nowMicros()),\"playing\":true}}"); settle()
    e.seek(45); e.waitUntilIdle(); settle()
    check(near(e.np.liveElapsed(), 45, 0.3), "optimistic backward seek immediately at 45s")
    push("{\"type\":\"data\",\"diff\":true,\"payload\":{\"elapsedTimeMicros\":90200000,\"timestampEpochMicros\":\(nowMicros())}}"); settle()
    check(near(e.np.liveElapsed(), 45, 0.5), "stale pre-seek echo at 90.2s does not flash bar forward (\(e.np.liveElapsed()))")
    push("{\"type\":\"data\",\"diff\":true,\"payload\":{\"elapsedTimeMicros\":45300000,\"timestampEpochMicros\":\(nowMicros())}}"); settle()
    check(near(e.np.liveElapsed(), 45.3, 0.5), "real post-seek update at 45.3s takes over cleanly (\(e.np.liveElapsed()))")

    e.seek(120); e.waitUntilIdle(); settle()
    push("{\"type\":\"data\",\"diff\":true,\"payload\":{\"elapsedTimeMicros\":45500000,\"timestampEpochMicros\":\(nowMicros())}}"); settle()
    check(near(e.np.liveElapsed(), 120, 0.5), "stale pre-seek echo at 45.5s does not flash bar backward (\(e.np.liveElapsed()))")

    // A post-seek stream update whose timestamp is slightly in the past resolves against liveElapsed(at: now), not raw elapsed.
    e.seek(100); e.waitUntilIdle(); settle()
    push("{\"type\":\"data\",\"diff\":true,\"payload\":{\"elapsedTimeMicros\":99000000,\"timestampEpochMicros\":\(nowMicros(minus: 1.0))}}"); settle()
    check(near(e.np.liveElapsed(), 100.0, 0.5), "post-seek update with 1s-old timestamp matches liveElapsed (\(e.np.liveElapsed()))")
    push("{\"type\":\"data\",\"diff\":true,\"payload\":{\"elapsedTimeMicros\":99500000,\"timestampEpochMicros\":\(nowMicros())}}"); settle()
    check(near(e.np.liveElapsed(), 99.5, 0.5), "subsequent stream update reflects confirmed truth (\(e.np.liveElapsed()))")

    // Mid-song non-zero stale NPIC jump (e.g. 30s -> 4.5s from an occluded Chromium frame)
    // stays anchored at 30s and confirms against the player's real clock.
    var mockClock: Double? = 30.2
    e.clockProvider = { _, _ in mockClock }
    push("{\"type\":\"data\",\"diff\":false,\"payload\":{\"title\":\"Это любовь\",\"artist\":\"Скриптонит\",\"album\":\"A\",\"bundleIdentifier\":\"com.spotify.client\",\"durationMicros\":260000000,\"elapsedTimeMicros\":30000000,\"timestampEpochMicros\":\(nowMicros()),\"playing\":true}}"); settle()
    push("{\"type\":\"data\",\"diff\":true,\"payload\":{\"elapsedTimeMicros\":4500000,\"timestampEpochMicros\":\(nowMicros())}}"); settle()
    check(near(e.np.liveElapsed(), 30.1, 0.6), "stale mid-song 4.5s NPIC reset ignored (\(e.np.liveElapsed()))")
    settle(0.15); e.waitUntilIdle(); settle()
    check(near(e.np.liveElapsed(), 30.3, 0.6), "real clock confirms ~30.2s (\(e.np.liveElapsed()))")

    // Genuine external backward seek inside the player app (clock confirms 8.1s) snaps cleanly.
    mockClock = 8.1
    push("{\"type\":\"data\",\"diff\":true,\"payload\":{\"elapsedTimeMicros\":8000000,\"timestampEpochMicros\":\(nowMicros())}}"); settle(0.15)
    e.waitUntilIdle(); settle()
    check(near(e.np.liveElapsed(), 8.2, 0.6), "genuine external backward seek confirmed by clock (\(e.np.liveElapsed()))")

    // Opening NowBar (syncNow) when NPIC had a stale 11s snapshot snaps immediately to real 31.4s,
    // while an in-flight user seek is never clobbered by syncNow.
    mockClock = 11.0
    push("{\"type\":\"data\",\"diff\":false,\"payload\":{\"title\":\"DriftSong\",\"artist\":\"A\",\"album\":\"B\",\"bundleIdentifier\":\"com.spotify.client\",\"durationMicros\":200000000,\"elapsedTimeMicros\":11000000,\"timestampEpochMicros\":\(nowMicros()),\"playing\":true}}"); settle(0.18)
    mockClock = 31.4
    e.syncNow(); e.waitUntilIdle(); settle()
    check(near(e.np.liveElapsed(), 31.4, 0.5), "syncNow on HUD open corrects 11s drift to 31.4s (\(e.np.liveElapsed()))")
    e.seek(95); e.waitUntilIdle()
    e.syncNow(); e.waitUntilIdle(); settle()
    check(near(e.np.liveElapsed(), 95, 0.5), "syncNow never clobbers an active optimistic seek (\(e.np.liveElapsed()))")
    e.clockProvider = nil

    // Clicking Previous after a seek clears pendingSeek and optimistically resets to 0:00.
    e.previous(); e.waitUntilIdle(); settle()
    check(e.np.liveElapsed() < 0.6, "previous() mid-song optimistically resets to 0:00 (\(e.np.liveElapsed()))")
    push("{\"type\":\"data\",\"diff\":true,\"payload\":{\"elapsedTimeMicros\":0,\"timestampEpochMicros\":\(nowMicros())}}"); settle()
    check(e.np.liveElapsed() < 0.6, "stream 0:00 after previous() accepted cleanly (\(e.np.liveElapsed()))")

    // Consecutive tracks on the same album arriving as a diff without artworkData keep the cover.
    push("{\"type\":\"data\",\"diff\":false,\"payload\":{\"title\":\"Track 1\",\"artist\":\"Art\",\"album\":\"SameAlbum\",\"bundleIdentifier\":\"com.spotify.client\",\"durationMicros\":180000000,\"elapsedTimeMicros\":0,\"timestampEpochMicros\":\(nowMicros()),\"playing\":true,\"artworkData\":\"\(b64)\"}}"); settle()
    check(e.artwork != nil, "album cover set on Track 1")
    push("{\"type\":\"data\",\"diff\":true,\"payload\":{\"title\":\"Track 2\",\"elapsedTimeMicros\":0,\"timestampEpochMicros\":\(nowMicros())}}"); settle(1.15)
    check(e.artwork != nil, "same-album diff to Track 2 preserves cover past 1s timeout")
    push("{\"type\":\"data\",\"diff\":true,\"payload\":{\"title\":\"Track 3\",\"album\":\"OtherAlbum\",\"elapsedTimeMicros\":0,\"timestampEpochMicros\":\(nowMicros())}}"); settle(1.15)
    check(e.artwork == nil, "different album without cover clears after timeout")
}

// ---- SpotifyBridge, menu-bar icon & toggle guard, and headless HUDView ----
do {
    let spec = SpotifyBridge.propertySpecifier(SpotifyBridge.fourCC("pPos"))
    check(spec != nil, "SpotifyBridge pPos object specifier builds cleanly")
    let icon = Controller.makeMenuBarIcon()
    check(icon.isTemplate && icon.size == NSSize(width: 18, height: 18) && icon.tiffRepresentation != nil,
          "Option A frameless menu-bar template icon renders cleanly")

    check(Controller.nextMenuShowing(currentlyShowing: false, outsideDismissedAgo: 0.02) == nil,
          "status click right after macOS 27 outsideMonitor menu-bar dismiss stays closed")
    check(Controller.nextMenuShowing(currentlyShowing: false, outsideDismissedAgo: 0.02, dismissDistance: 2) == nil,
          "same-icon menu-bar dismiss within 32pt stays closed")
    check(Controller.nextMenuShowing(currentlyShowing: false, outsideDismissedAgo: 0.02, dismissDistance: 120) == true,
          "dismissing via another menu-bar icon then clicking NowBar opens on first click")
    check(Controller.nextMenuShowing(currentlyShowing: false, outsideDismissedAgo: 10.0) == true,
          "normal status click when closed opens the HUD")
    check(Controller.nextMenuShowing(currentlyShowing: true, outsideDismissedAgo: 0.01) == false,
          "status click while open closes the HUD")
    check(Controller.shouldIgnoreOutsideClick(isRightClick: true, hasControl: false, inMenuBar: true),
          "right-click in menu bar keeps menu popover logic intact")
    check(Controller.shouldIgnoreOutsideClick(isRightClick: false, hasControl: true, inMenuBar: true),
          "Control-left-click in menu bar does not dismiss popover prematurely")
    check(!Controller.shouldIgnoreOutsideClick(isRightClick: false, hasControl: false, inMenuBar: true),
          "plain left-click in menu bar still dismisses popover")
    check(!Controller.shouldIgnoreOutsideClick(isRightClick: true, hasControl: true, inMenuBar: false),
          "right/Control-click outside menu bar dismisses popover")

    let hv = HUDView(frame: NSRect(x: 0, y: 0, width: Layout.W, height: Layout.H))
    hv.layoutSubtreeIfNeeded()
    check(hv.hitTest(NSPoint(x: Layout.playRect.midX, y: Layout.playRect.midY)) === hv, "HUDView captures interior hits directly")
    check(hv.hitTest(NSPoint(x: -10, y: -10)) == nil, "HUDView ignores exterior points")
    var sample = NowPlaying(["title": "Glass", "artist": "NowBar", "duration": 180, "elapsedTime": 42, "playing": true])
    sample.stamp = Date()
    hv.np = sample; hv.hovered = .playpause; hv.pressed = .playpause; hv.scrub = 0.5; hv.refreshLive()
    check(hv.scrub == 0.5 && hv.pressed == .playpause, "HUDView syncs Liquid Glass model state cleanly")
}

// ---- Layout: what a click at each point does ----
do {
    func center(_ r: NSRect) -> NSPoint { NSPoint(x: r.midX, y: r.midY) }
    if case .prev = Layout.region(at: center(Layout.prevRect)) { check(true, "") } else { check(false, "previous button") }
    if case .playpause = Layout.region(at: center(Layout.playRect)) { check(true, "") } else { check(false, "play button") }
    if case .next = Layout.region(at: center(Layout.nextRect)) { check(true, "") } else { check(false, "next button") }
    if case .seek(let f) = Layout.region(at: NSPoint(x: Layout.barRect.minX, y: Layout.barRect.midY)) {
        check(near(f, 0), "bar start = 0") } else { check(false, "bar start") }
    if case .seek(let f) = Layout.region(at: NSPoint(x: Layout.barRect.midX, y: Layout.barRect.midY - 8)) {
        check(near(f, 0.5), "bar is forgiving below") } else { check(false, "bar middle") }
    if case .seek = Layout.region(at: NSPoint(x: Layout.prevRect.midX, y: Layout.barRect.midY + 4.5)) {
        check(true, "") } else { check(false, "top edge of knob under prev button still seeks") }
    if case .playpause = Layout.region(at: NSPoint(x: Layout.barRect.midX, y: Layout.barRect.midY + 8)) {
        check(true, "") } else { check(false, "just above the bar, the play button wins") }
    if case .none = Layout.region(at: center(Layout.art)) { check(true, "") } else { check(false, "artwork is inert") }
    check(Layout.barFraction(-100) == 0 && Layout.barFraction(10_000) == 1, "drag fraction clamps")
    for r in [Layout.prevRect, Layout.playRect, Layout.nextRect, Layout.barRect, Layout.art] {
        check(NSRect(x: 0, y: 0, width: Layout.W, height: Layout.H).contains(r), "\(r) inside the HUD")
    }
}

// ---- Keys that close Mission Control ----
check(Controller.closesMissionControl(keyCode: 53, flags: []), "Escape closes")
check(Controller.closesMissionControl(keyCode: 36, flags: []), "Return closes")
check(Controller.closesMissionControl(keyCode: 160, flags: []), "the Mission Control key closes")
check(Controller.closesMissionControl(keyCode: 126, flags: .maskControl), "Ctrl-↑ closes")
check(!Controller.closesMissionControl(keyCode: 126, flags: []), "a plain ↑ doesn't")
check(!Controller.closesMissionControl(keyCode: 123, flags: .maskControl), "Ctrl-← switches spaces")
check(!Controller.closesMissionControl(keyCode: 49, flags: []), "Space doesn't")
check(!Controller.closesMissionControl(keyCode: 18, flags: .maskControl), "Ctrl-1 doesn't")

check(Controller.closesMissionControl(button: 2), "the middle button may close it (mouse utilities)")
check(!Controller.closesMissionControl(button: 3) && !Controller.closesMissionControl(button: 4), "back/forward don't")

// ---- Swipe release rule & direction filtering ----
check(Controller.swipeCommits(progress: 0.43, velocity: 1.09), "flick on while opening commits")
check(Controller.swipeCommits(progress: -0.80, velocity: -1.02), "flick on while closing commits")
check(!Controller.swipeCommits(progress: 0.60, velocity: -0.8), "flick back cancels an open")
check(!Controller.swipeCommits(progress: -0.70, velocity: 0.9), "flick back cancels a close")
check(Controller.swipeCommits(progress: 0.55, velocity: 0), "released at rest past halfway commits")
check(!Controller.swipeCommits(progress: 0.30, velocity: 0.05), "released at rest before halfway cancels")
check(!Controller.swipeCommits(progress: -0.05, velocity: -0.8, direction: 1),
      "opening upward then pulling back past zero cancels instead of committing")
check(Controller.swipeCommits(progress: -0.60, velocity: -0.9, direction: -1),
      "opening downward commits")
check(!Controller.swipeCommits(progress: 0.05, velocity: 0.8, direction: -1),
      "opening downward then pulling back past zero cancels")
check(Controller.swipeCommits(progress: -0.55, velocity: 0, direction: -1),
      "downward swipe released past halfway commits")
check(!Controller.swipeCommits(progress: -0.30, velocity: 0, direction: -1),
      "downward swipe released before halfway cancels")

check(Controller.shouldTrackSwipe(opening: true, direction: 1, missionControlGestureEnabled: true, appExposeGestureEnabled: false, exposeMode: .unknown),
      "opening upward tracks when Mission Control gesture is enabled")
check(!Controller.shouldTrackSwipe(opening: true, direction: 1, missionControlGestureEnabled: false, appExposeGestureEnabled: true, exposeMode: .unknown),
      "opening upward ignored when Mission Control gesture is disabled")
check(!Controller.shouldTrackSwipe(opening: true, direction: -1, missionControlGestureEnabled: true, appExposeGestureEnabled: false, exposeMode: .unknown),
      "opening downward ignored when App Expose gesture is disabled")
check(Controller.shouldTrackSwipe(opening: true, direction: -1, missionControlGestureEnabled: true, appExposeGestureEnabled: true, exposeMode: .unknown),
      "opening downward tracks when App Expose gesture is enabled")
check(Controller.shouldTrackSwipe(opening: false, direction: -1, missionControlGestureEnabled: true, appExposeGestureEnabled: true, exposeMode: .missionControl),
      "closing Mission Control tracks downward swipe")
check(!Controller.shouldTrackSwipe(opening: false, direction: 1, missionControlGestureEnabled: true, appExposeGestureEnabled: true, exposeMode: .missionControl),
      "upward swipe while Mission Control is open is ignored")
check(Controller.shouldTrackSwipe(opening: false, direction: 1, missionControlGestureEnabled: true, appExposeGestureEnabled: true, exposeMode: .appExpose),
      "closing App Expose tracks upward swipe")
check(!Controller.shouldTrackSwipe(opening: false, direction: -1, missionControlGestureEnabled: true, appExposeGestureEnabled: true, exposeMode: .appExpose),
      "downward swipe while App Expose is open is ignored")
check(Controller.shouldTrackSwipe(opening: false, direction: -1, missionControlGestureEnabled: true, appExposeGestureEnabled: true, exposeMode: .unknown)
      && Controller.shouldTrackSwipe(opening: false, direction: 1, missionControlGestureEnabled: true, appExposeGestureEnabled: true, exposeMode: .unknown),
      "closing in unknown exposeMode accepts either direction")
check(!Controller.shouldTrackSwipe(opening: true, direction: 0, missionControlGestureEnabled: true, appExposeGestureEnabled: true, exposeMode: .unknown),
      "undecided swipe direction is never tracked")

// ---- Spaces: telling a pinned HUD from a healthy one ----
check(Spaces.missing(membership: [], desktops: [1, 3, 5]) == [], "no Spaces listed is a healthy sticky window")
check(Spaces.missing(membership: [1, 3, 5], desktops: [1, 3, 5]) == [], "on every desktop")
check(Spaces.missing(membership: [3], desktops: [1, 3, 5]) == [1, 5], "pinned to one desktop: the others are missing")
check(Spaces.missing(membership: [5, 1], desktops: [1, 3, 5]) == [3], "order doesn't matter")
check(Spaces.missing(membership: [1, 3, 5, 9], desktops: [1, 3, 5]) == [], "an extra (full-screen) Space is fine")

print(failures == 0 ? "\(passes) passed" : "\(failures) FAILED, \(passes) passed")
exit(failures == 0 ? 0 : 1)
