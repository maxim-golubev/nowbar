import Cocoa

// ---------------------------------------------------------------------------
// Mission Control detection
// ---------------------------------------------------------------------------
// Polled: the window list sees MC ~120 ms after it starts opening, whereas the Dock's
// AXExposeShowAllWindows notification arrives ~400 ms in — polling is the faster signal.
enum MissionControl {
    static var dockPID: pid_t = pid(for: "com.apple.dock")
    static var wmPID: pid_t = pid(for: "com.apple.WindowManager")
    static func pid(for bundleID: String) -> pid_t {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .first { !$0.isTerminated }?.processIdentifier ?? -1
    }

    // Mission Control stacks 2+ full-screen overlay windows (both owned by Dock on macOS 13–15;
    // split across Dock layer 20 and WindowManager layer 19 on macOS 26+). A revealed auto-hide
    // Dock, Launchpad, and Show Desktop each make at most ONE, so require at least two.
    // Matching on PID through NSDictionary avoids bridging every window to a Swift dict.
    static func isActive() -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as NSArray? else { return false }
        var count = 0
        for case let w as NSDictionary in list {
            guard let owner = (w[kCGWindowOwnerPID] as? NSNumber)?.int32Value,
                  owner == dockPID || owner == wmPID,
                  ((w[kCGWindowLayer] as? NSNumber)?.intValue ?? -1) >= 0,
                  let bd = w[kCGWindowBounds] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: bd as CFDictionary) else { continue }
            if r.width >= 600, r.height >= 500, r.width * r.height >= 400_000 {
                count += 1
                if count >= 2 { return true }
            }
        }
        return false
    }
}
