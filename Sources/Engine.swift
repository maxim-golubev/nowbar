import Cocoa
import Carbon.HIToolbox

// Homebrew's location on Apple Silicon, then on Intel. Looked up each time it's needed, so
// installing media-control while NowBar runs is picked up without a relaunch.
func mediaControlPath() -> String? {
    ["/opt/homebrew/bin/media-control", "/usr/local/bin/media-control"]
        .first { FileManager.default.isExecutableFile(atPath: $0) }
}

// ---------------------------------------------------------------------------
// Direct in-process AppleEvent bridge for Spotify (~0.5 ms Mach IPC vs ~140 ms
// spawning Perl via media-control). Strictly guarded so it NEVER launches Spotify
// if quit and NEVER touches Spotify unless Spotify is the active Now Playing app.
// ---------------------------------------------------------------------------
enum SpotifyBridge {
    static let bundleID = "com.spotify.client"

    static func fourCC(_ s: StaticString) -> FourCharCode {
        s.withUTF8Buffer { b in
            FourCharCode(b[0]) << 24 | FourCharCode(b[1]) << 16 | FourCharCode(b[2]) << 8 | FourCharCode(b[3])
        }
    }

    static var isRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
    }

    // Object specifier for a top-level application property (e.g. 'pPos' = player position).
    static func propertySpecifier(_ prop: FourCharCode) -> NSAppleEventDescriptor? {
        let rec = NSAppleEventDescriptor.record()
        rec.setDescriptor(NSAppleEventDescriptor(typeCode: fourCC("prop")), forKeyword: AEKeyword(keyAEDesiredClass))
        rec.setDescriptor(NSAppleEventDescriptor.null(), forKeyword: AEKeyword(keyAEContainer))
        rec.setDescriptor(NSAppleEventDescriptor(enumCode: fourCC("prop")), forKeyword: AEKeyword(keyAEKeyForm))
        rec.setDescriptor(NSAppleEventDescriptor(typeCode: prop), forKeyword: AEKeyword(keyAEKeyData))
        return rec.coerce(toDescriptorType: DescType(typeObjectSpecifier))
    }

    private static func send(_ event: NSAppleEventDescriptor, timeout: TimeInterval = 0.8) -> NSAppleEventDescriptor? {
        guard isRunning else { return nil }
        guard let reply = try? event.sendEvent(options: [.waitForReply, .neverInteract], timeout: timeout) else {
            return nil
        }
        if let err = reply.forKeyword(AEKeyword(keyErrorNumber))?.int32Value, err != 0 { return nil }
        return reply
    }

    static func position() -> Double? {
        guard isRunning else { return nil }
        let target = NSAppleEventDescriptor(bundleIdentifier: bundleID)
        let ev = NSAppleEventDescriptor(eventClass: AEEventClass(kAECoreSuite),
                                        eventID: AEEventID(kAEGetData),
                                        targetDescriptor: target,
                                        returnID: AEReturnID(kAutoGenerateReturnID),
                                        transactionID: AETransactionID(kAnyTransactionID))
        if let spec = propertySpecifier(fourCC("pPos")) {
            ev.setDescriptor(spec, forKeyword: AEKeyword(keyDirectObject))
            if let reply = send(ev),
               let val = reply.forKeyword(AEKeyword(keyDirectObject))?
                   .coerce(toDescriptorType: DescType(typeIEEE64BitFloatingPoint))?.doubleValue,
               val.isFinite, val >= 0 {
                return val
            }
        }
        let script = "if application \"Spotify\" is running then tell application \"Spotify\" to return player position"
        let raw = run("/usr/bin/osascript", ["-e", script], timeout: 1.5)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".")
        return Double(raw)
    }

    @discardableResult
    static func setPosition(_ seconds: Double) -> Bool {
        guard isRunning, let spec = propertySpecifier(fourCC("pPos")) else { return false }
        let target = NSAppleEventDescriptor(bundleIdentifier: bundleID)
        let ev = NSAppleEventDescriptor(eventClass: AEEventClass(kAECoreSuite),
                                        eventID: AEEventID(kAESetData),
                                        targetDescriptor: target,
                                        returnID: AEReturnID(kAutoGenerateReturnID),
                                        transactionID: AETransactionID(kAnyTransactionID))
        ev.setDescriptor(spec, forKeyword: AEKeyword(keyDirectObject))
        ev.setDescriptor(NSAppleEventDescriptor(double: seconds), forKeyword: AEKeyword(keyAEData))
        return send(ev) != nil
    }

    @discardableResult
    static func command(_ id: StaticString) -> Bool {
        guard isRunning else { return false }
        let target = NSAppleEventDescriptor(bundleIdentifier: bundleID)
        let ev = NSAppleEventDescriptor(eventClass: fourCC("spfy"),
                                        eventID: fourCC(id),
                                        targetDescriptor: target,
                                        returnID: AEReturnID(kAutoGenerateReturnID),
                                        transactionID: AETransactionID(kAnyTransactionID))
        return send(ev) != nil
    }
}

// ---------------------------------------------------------------------------
// media-control engine: one long-lived `stream` plus serialized commands.
//
// Stream protocol (one JSON object per line):
//   {"type":"data","diff":false,"payload":{…full state…}}   new track / initial / nothing playing ({})
//   {"type":"data","diff":true, "payload":{…changed keys…}} null value = key removed
// Artwork rides along in the stream, but only when it changes (it arrives ~30 ms after a
// track change as its own diff), so it costs nothing on play/pause/seek updates.
//
// All parsing state lives on `q`; results are published to the main thread.
// ---------------------------------------------------------------------------
final class Engine {
    var onUpdate: ((NowPlaying) -> Void)?   // main thread
    private(set) var np = NowPlaying()      // main thread
    private(set) var artwork: NSImage?      // main thread
    var available: Bool { mediaControlPath() != nil }
    var sendCommands = true                 // false in unit tests so seek/play never touch live players
    var clockProvider: ((_ bundleID: String, _ title: String) -> Double?)?   // injectable for unit tests

    private let q = DispatchQueue(label: "nowbar.engine")
    private let cmdQ = DispatchQueue(label: "nowbar.commands")   // serial: commands run in click order
    private let syncQ = DispatchQueue(label: "nowbar.clocksync", qos: .userInitiated)

    // --- q-only state ---
    private var truth: [String: Any] = [:]     // what the stream last told us
    private var overlay: [String: Any] = [:]   // optimistic values from our own commands
    private var overlayExpiry = Date.distantPast
    private var buf = Data()
    private var trackKey = ""
    private var artKey = ""                    // track the current artwork belongs to
    private var artAlbumKey = ""               // album the current artwork belongs to (kept across same-album diffs)
    private var art: NSImage?
    private var emptyGen = 0                   // cancels a pending deferred "nothing playing"
    private var bufGen = 0                     // which stream instance `buf` holds bytes from
    private var pendingEmpty = false           // an empty full state is being held back
    private var lastResetCmd = Date.distantPast // when NowBar itself asked for prev / seek-to-start
    private var pendingSeek: (target: Double, sentAt: Date, expiry: Date)?  // guards against pre-seek stream echoes
    private var pendingPlay: (want: Bool, expiry: Date)?                    // guards against pre-toggle stream echoes
    private var isStreaming = false            // true when connected to a live stream (false in tests)
    private var syncInFlightCount = 0          // coalesces overlapping real-clock queries

    // --- main-only state ---
    private var stream: Process?
    private var restartDelay = 1.0
    private var streamStarted = Date()
    private var stopping = false
    private var streamGen = 0

    func start() {
        guard available else {
            vlog("media-control not found; looking again in 5 s")
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.start() }
            return
        }
        launchStream()
    }

    func stop() {
        stopping = true
        q.async { self.isStreaming = false }
        stream?.terminate()
    }

    private func launchStream() {
        guard !stopping else { return }
        guard let exe = mediaControlPath() else { streamEnded(-1); return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = ["stream", "--micros"]
        streamGen += 1
        let gen = streamGen
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice   // an unread stderr pipe would eventually block the child
        pipe.fileHandleForReading.readabilityHandler = { [weak self] fh in
            let d = fh.availableData
            if d.isEmpty { fh.readabilityHandler = nil; return }   // EOF: unhook, or this spins forever
            self?.q.async { self?.feed(d, gen: gen) }
        }
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async { self?.streamEnded(proc.terminationStatus) }
        }
        streamStarted = Date()   // set before trying, so failed launches back off too
        do {
            try p.run(); stream = p; q.async { self.isStreaming = true }
            vlog("stream started (pid \(p.processIdentifier))")
        } catch {
            vlog("stream failed: \(error)"); streamEnded(-1)
        }
    }

    // The stream should live forever; if it dies (brew upgrade, crash) bring it back with backoff.
    private func streamEnded(_ status: Int32) {
        stream = nil
        q.async { [weak self] in self?.isStreaming = false }
        guard !stopping else { return }
        if Date().timeIntervalSince(streamStarted) > 30 { restartDelay = 1 }
        vlog("stream exited (\(status)); restarting in \(restartDelay)s")
        DispatchQueue.main.asyncAfter(deadline: .now() + restartDelay) { [weak self] in self?.launchStream() }
        restartDelay = min(restartDelay * 2, 30)
    }

    // Split on raw newline bytes *before* decoding: a chunk boundary can fall inside a
    // multi-byte UTF-8 character (accented titles), which would make the chunk undecodable.
    // Bytes are tagged per stream instance so a dead stream's tail can't corrupt the new one.
    // Internal (not private) so the tests can drive the parser with recorded stream bytes.
    func feed(_ d: Data, gen: Int) {
        if gen < bufGen { return }
        if gen > bufGen { buf.removeAll(); bufGen = gen }
        buf.append(d)
        while let nl = buf.firstIndex(of: 0x0A) {
            let line = buf.subdata(in: buf.startIndex..<nl)
            buf.removeSubrange(buf.startIndex...nl)
            if !line.isEmpty { ingest(line) }
        }
    }

    private static let elapsedKeys = ["elapsedTimeMicros", "elapsedTime"]
    private static let stampKeys   = ["timestampEpochMicros", "timestamp"]
    private static let timeKeys    = elapsedKeys + stampKeys

    private static func hasElapsed(_ d: [String: Any]) -> Bool {
        elapsedKeys.contains { (d[$0] as? NSNumber) != nil }
    }
    private static func hasStamp(_ d: [String: Any]) -> Bool {
        if let us = (d["timestampEpochMicros"] as? NSNumber)?.doubleValue, us > 0 { return true }
        if let iso = d["timestamp"] as? String, NowPlaying.parseISO(iso) != nil { return true }
        return false
    }

    private func ingest(_ line: Data) {
        guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return }
        let payload: [String: Any], isDiff: Bool
        if let p = obj["payload"] as? [String: Any] {
            payload = p; isDiff = (obj["diff"] as? Bool) ?? false
        } else if obj["type"] == nil {
            payload = obj; isDiff = false             // flat `get` output
        } else { return }

        // Every (re)started stream opens with an empty full state and sends the real one right
        // after; switching player apps does the same. Hold an empty state back briefly so these
        // don't flash "Nothing playing" and drop the artwork. Only a full state replaces it; a
        // diff applies on top of it, so it goes in first.
        emptyGen &+= 1
        if !isDiff, payload.isEmpty, !truth.isEmpty {
            pendingEmpty = true
            let g = emptyGen
            q.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self, self.emptyGen == g, self.pendingEmpty else { return }
                self.pendingEmpty = false
                self.apply([:], isDiff: false)
            }
            return
        }
        if pendingEmpty {
            pendingEmpty = false
            if isDiff { apply([:], isDiff: false) }
        }
        apply(payload, isDiff: isDiff)
    }

    private func apply(_ payload: [String: Any], isDiff: Bool) {
        let now = Date()
        let before = NowPlaying(truth)
        let beforePos = before.liveElapsed(at: now)
        let payloadHasElapsed = Self.hasElapsed(payload)
        let payloadHasStamp   = Self.hasStamp(payload)
        let hadPendingSeek    = isDiff && pendingSeek != nil

        if !isDiff { truth.removeAll(); overlay.removeAll(); pendingSeek = nil; pendingPlay = nil }
        for (k, v) in payload where k != "artworkData" {
            if v is NSNull {
                truth.removeValue(forKey: k)
                if !Self.timeKeys.contains(k), k != "playing" { overlay.removeValue(forKey: k) }
            } else {
                truth[k] = v
                if !Self.timeKeys.contains(k), k != "playing" { overlay.removeValue(forKey: k) }
            }
        }

        var after = NowPlaying(truth)
        let sameTrack = !before.isEmpty && after.trackKey == before.trackKey
        if !sameTrack { pendingSeek = nil; pendingPlay = nil }

        // While a play/pause toggle is in flight, ignore stale echoes carrying the old state;
        // clear the overlay as soon as the expected state lands.
        if let pp = pendingPlay {
            if now >= pp.expiry {
                pendingPlay = nil
                if payload["playing"] != nil { overlay.removeValue(forKey: "playing") }
            } else if let p = (payload["playing"] as? NSNumber)?.boolValue, p == pp.want {
                pendingPlay = nil
                overlay.removeValue(forKey: "playing")
            }
        } else if let v = payload["playing"], !(v is NSNull) {
            overlay.removeValue(forKey: "playing")
        }

        // While a seek is in flight, an in-flight stream diff can still carry the OLD pre-seek
        // position; wiping `overlay` on that echo would flash the bar back to the old spot.
        // Only retire the optimistic seek once a stream update arrives near the sought position.
        if let ps = pendingSeek {
            if now >= ps.expiry {
                pendingSeek = nil
                if payloadHasElapsed || payloadHasStamp {
                    for k in Self.timeKeys { overlay.removeValue(forKey: k) }
                }
            } else if payloadHasElapsed {
                let playingNow = (overlay["playing"] as? NSNumber)?.boolValue ?? after.playing
                let expected = ps.target + (playingNow ? now.timeIntervalSince(ps.sentAt) * after.rate : 0)
                if abs(after.liveElapsed(at: now) - expected) < 2.5 {
                    pendingSeek = nil
                    for k in Self.timeKeys { overlay.removeValue(forKey: k) }
                }
            }
        } else if payloadHasElapsed || payloadHasStamp {
            for k in Self.timeKeys { overlay.removeValue(forKey: k) }
        }

        if sameTrack {
            let nearEnd = before.duration > 0 && beforePos >= before.duration - 5
            let userReset = now.timeIntervalSince(lastResetCmd) < 3.0
            // Chromium/CEF players (Spotify) push stale render-frame positions (0:00 or the last
            // painted timestamp before occlusion, e.g. 4.5 s when the song is 30 s in) to
            // MPNowPlayingInfoCenter when waking or re-rendering while audio plays on.
            let spuriousJumpBack = before.playing && after.playing && beforePos >= 2.5 && !nearEnd
                && !userReset && !hadPendingSeek && pendingSeek == nil && payloadHasElapsed
                && (beforePos - after.elapsed) > 2.0

            // A bare {"playing":…} diff, a diff that nulls out elapsedTime, or an unexpected
            // mid-song backward jump keeps the live position anchored and verifies with the
            // player's real audio clock.
            if !Self.hasElapsed(truth) || (isDiff && before.playing != after.playing && !payloadHasElapsed) || spuriousJumpBack {
                anchor(&truth, at: beforePos, now: now)
                after = NowPlaying(truth)
                if spuriousJumpBack {
                    scheduleClockSync(for: after.trackKey, bundleID: after.bundleID, title: after.title,
                                      delay: 0.08, forceSnap: true)
                }
            } else if payloadHasElapsed && !payloadHasStamp {
                anchor(&truth, at: after.elapsed, now: now)
                after = NowPlaying(truth)
            }
        } else if !after.isEmpty {
            // New track or active-player switch (e.g. Firefox <-> Spotify): MPNowPlayingInfoCenter
            // may carry a stale snapshot from when the player was backgrounded; verify against the
            // real clock right away.
            scheduleClockSync(for: after.trackKey, bundleID: after.bundleID, title: after.title,
                              delay: 0.12, forceSnap: false)
        }

        // Any non-empty state still missing a valid timestamp gets anchored once here; otherwise
        // every later NowPlaying(truth) reconstruction would float `stamp` to Date() and reset
        // liveElapsed() back to `elapsed`.
        if !after.isEmpty && !Self.hasStamp(truth) {
            anchor(&truth, at: after.elapsed, now: now)
            after = NowPlaying(truth)
        }

        let key = after.trackKey
        let albumID = after.album.isEmpty ? "" : [after.bundleID, after.artist, after.album].joined(separator: "\u{1F}")
        if let a = payload["artworkData"] {
            art = (a as? String).flatMap { Data(base64Encoded: $0) }.flatMap { NSImage(data: $0) }
            artKey = art != nil ? key : ""
            artAlbumKey = art != nil ? albumID : ""
            if art == nil, !after.isEmpty {
                q.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.artworkTimedOut(key) }
            }
        } else if after.isEmpty {
            art = nil; artKey = key; artAlbumKey = ""
        } else if isDiff, art != nil, !albumID.isEmpty, albumID == artAlbumKey {
            // In `media-control stream`, consecutive tracks on the same album arrive as a diff
            // without `artworkData` because the cover bytes did not change — keep the album art.
            artKey = key
        } else if key != trackKey {
            // New track/album without artwork yet: keep the previous cover briefly (the new one
            // normally lands within ~30 ms) instead of flashing the placeholder.
            q.asyncAfter(deadline: .now() + 1.0) { [weak self] in self?.artworkTimedOut(key) }
        }
        trackKey = key
        publish()
    }

    private func anchor(_ s: inout [String: Any], at position: Double, now: Date = Date()) {
        s["elapsedTimeMicros"] = position * 1e6
        s["timestampEpochMicros"] = now.timeIntervalSince1970 * 1e6
        s.removeValue(forKey: "elapsedTime"); s.removeValue(forKey: "timestamp")
    }

    // Syncs `truth` against the active player's real audio clock when NowBar opens (menu-bar
    // click or Mission Control) and periodically while visible, eliminating any drift from
    // stale MPNowPlayingInfoCenter updates.
    func syncNow() {
        q.async { [weak self] in
            guard let self, self.syncInFlightCount == 0, !self.truth.isEmpty,
                  self.pendingSeek == nil, self.pendingPlay == nil else { return }
            guard self.clockProvider != nil || (self.isStreaming && self.sendCommands) else { return }
            let cur = NowPlaying(self.truth)
            guard !cur.isEmpty else { return }
            self.syncInFlightCount += 1
            self.performClockQuery(expectedKey: cur.trackKey, bundleID: cur.bundleID,
                                   title: cur.title, forceSnap: false)
        }
    }

    private func scheduleClockSync(for key: String, bundleID: String, title: String,
                                   delay: TimeInterval, forceSnap: Bool) {
        guard clockProvider != nil || (isStreaming && sendCommands) else { return }
        q.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.trackKey == key, !self.truth.isEmpty,
                  self.pendingSeek == nil, self.pendingPlay == nil else { return }
            if self.syncInFlightCount > 0 && !forceSnap { return }
            self.syncInFlightCount += 1
            self.performClockQuery(expectedKey: key, bundleID: bundleID, title: title, forceSnap: forceSnap)
        }
    }

    private func performClockQuery(expectedKey: String, bundleID: String, title: String, forceSnap: Bool) {
        let provider = clockProvider
        syncQ.async { [weak self] in
            let realPos: Double?
            if let provider {
                realPos = provider(bundleID, title)
            } else if bundleID == SpotifyBridge.bundleID {
                realPos = SpotifyBridge.position()
            } else if let exe = mediaControlPath(),
                      let data = run(exe, ["get", "--now", "--micros", "--no-artwork"], timeout: 1.5).data(using: .utf8),
                      let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      (obj["title"] as? String ?? title) == title {
                if let us = (obj["elapsedTimeNowMicros"] as? NSNumber)?.doubleValue {
                    realPos = us / 1e6
                } else if let us = (obj["elapsedTimeMicros"] as? NSNumber)?.doubleValue {
                    realPos = us / 1e6
                } else {
                    realPos = nil
                }
            } else {
                realPos = nil
            }
            let measuredAt = Date()
            self?.q.async {
                guard let self else { return }
                self.syncInFlightCount = max(0, self.syncInFlightCount - 1)
                guard let pos = realPos, pos.isFinite, pos >= 0,
                      self.trackKey == expectedKey, !self.truth.isEmpty,
                      self.pendingSeek == nil, self.pendingPlay == nil else { return }
                let curPos = NowPlaying(self.truth).liveElapsed(at: measuredAt)
                if forceSnap || abs(curPos - pos) > 0.30 {
                    self.anchor(&self.truth, at: pos, now: measuredAt)
                    self.publish()
                }
            }
        }
    }

    private func current() -> NowPlaying {
        guard overlayExpiry > Date() else { return NowPlaying(truth) }
        return NowPlaying(truth.merging(overlay) { _, o in o })
    }

    private func publish() {
        if overlayExpiry <= Date() { overlay.removeAll() }
        let n = current(), a = art
        DispatchQueue.main.async {
            self.np = n; self.artwork = a
            self.onUpdate?(n)
        }
    }

    private func artworkTimedOut(_ key: String) {
        guard trackKey == key, artKey != key else { return }
        art = nil; artKey = key; artAlbumKey = ""
        publish()
        if sendCommands, NowPlaying(truth).bundleID == SpotifyBridge.bundleID {
            fetchSpotifyArtwork(for: key)
        }
    }

    // Fallback when MediaRemote carries no artwork: Spotify exposes a cover URL via AppleScript.
    private func fetchSpotifyArtwork(for key: String) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard SpotifyBridge.isRunning else { return }
            let script = "if application \"Spotify\" is running then tell application \"Spotify\" to return artwork url of current track"
            let url = run("/usr/bin/osascript", ["-e", script], timeout: 2.0)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard url.hasPrefix("http"), let u = URL(string: url) else { return }
            URLSession.shared.dataTask(with: u) { [weak self] data, _, _ in
                guard let self, let data, let img = NSImage(data: data) else { return }
                self.q.async {
                    guard self.trackKey == key, self.art == nil else { return }
                    let cur = NowPlaying(self.truth)
                    let albumID = cur.album.isEmpty ? "" : [cur.bundleID, cur.artist, cur.album].joined(separator: "\u{1F}")
                    self.art = img
                    self.artKey = key
                    self.artAlbumKey = albumID
                    self.publish()
                }
            }.resume()
        }
    }

    // Optimistic local state for our own commands, so the HUD reacts on click instead of
    // after the stream round-trip. Real stream values replace it key by key; if the command
    // had no effect, it lapses after 2 s and the HUD falls back to the truth.
    private func optimistic(_ mutate: @escaping (inout [String: Any], NowPlaying) -> Void) {
        q.async { [weak self] in
            guard let self else { return }
            let cur = self.current()
            guard !cur.isEmpty else { return }
            if self.overlayExpiry <= Date() { self.overlay.removeAll() }
            mutate(&self.overlay, cur)
            self.overlayExpiry = Date().addingTimeInterval(2)
            self.publish()
            self.q.asyncAfter(deadline: .now() + 2.05) { [weak self] in self?.publish() }
        }
    }

    func setPlaying(_ play: Bool) {
        optimistic { o, cur in
            let now = Date()
            self.pendingPlay = (want: play, expiry: now.addingTimeInterval(1.2))
            o["playing"] = play
            self.anchor(&o, at: cur.liveElapsed(at: now), now: now)
            self.dispatchCommand(bundleID: cur.bundleID, fallback: [play ? "play" : "pause"]) {
                play ? SpotifyBridge.command("Play") : SpotifyBridge.command("Paus")
            }
        }
    }

    func seek(_ seconds: Double) {
        let t = max(0, seconds)
        optimistic { o, cur in
            let now = Date()
            if t < 1.0 { self.lastResetCmd = now }
            self.pendingSeek = (target: t, sentAt: now, expiry: now.addingTimeInterval(1.5))
            self.anchor(&o, at: t, now: now)
            self.dispatchCommand(bundleID: cur.bundleID, fallback: ["seek", String(format: "%.2f", t)]) {
                SpotifyBridge.setPosition(t)
            }
        }
    }

    // Tests: block until everything queued on the parsing queue (and any test clock sync) has run.
    func waitUntilIdle() {
        q.sync {}
        syncQ.sync {}
        q.sync {}
    }

    func next() {
        q.async { [weak self] in
            guard let self else { return }
            self.pendingSeek = nil
            for k in Self.timeKeys { self.overlay.removeValue(forKey: k) }
            let bid = self.current().bundleID
            self.dispatchCommand(bundleID: bid, fallback: ["next-track"]) { SpotifyBridge.command("Next") }
        }
    }

    func previous() {
        q.async { [weak self] in
            guard let self else { return }
            let now = Date()
            self.lastResetCmd = now
            self.pendingSeek = nil
            let cur = self.current()
            if !cur.isEmpty, cur.liveElapsed(at: now) > 3.0 {
                if self.overlayExpiry <= now { self.overlay.removeAll() }
                self.anchor(&self.overlay, at: 0, now: now)
                self.overlayExpiry = now.addingTimeInterval(2)
                self.publish()
                self.q.asyncAfter(deadline: .now() + 2.05) { [weak self] in self?.publish() }
            } else {
                for k in Self.timeKeys { self.overlay.removeValue(forKey: k) }
            }
            self.dispatchCommand(bundleID: cur.bundleID, fallback: ["previous-track"]) { SpotifyBridge.command("Prev") }
        }
    }

    private func dispatchCommand(bundleID: String, fallback: [String], spotifyFastPath: @escaping () -> Bool) {
        guard sendCommands else { return }
        cmdQ.async {
            if bundleID == SpotifyBridge.bundleID, spotifyFastPath() { return }
            if let exe = mediaControlPath() { run(exe, fallback) }
        }
    }
}
