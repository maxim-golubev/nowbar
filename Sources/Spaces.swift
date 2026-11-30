import Cocoa

// ---------------------------------------------------------------------------
// Spaces — keeping the HUD on every desktop
// ---------------------------------------------------------------------------
// `.canJoinAllSpaces` alone isn't enough. The Dock, which manages Spaces, can move a window to
// one Space, and a sticky window counts as being on every Space, so it can be swept along. A
// window moved to the Space that is active at that moment stays pinned there for good: its
// sticky flag is still set, but the window server lists it on that one Space, and Mission
// Control opened on any other desktop shows nothing. Re-setting the collection behavior doesn't
// undo it; adding the window back to the Spaces it is missing from does. So the HUD checks its
// Spaces each time it is about to appear, and repairs them if it has to.
@_silgen_name("CGSMainConnectionID") private func CGSMainConnectionID() -> Int32
@_silgen_name("CGSCopySpacesForWindows") private func CGSCopySpacesForWindows(_ cid: Int32, _ mask: Int32, _ wids: CFArray) -> Unmanaged<CFArray>?
@_silgen_name("CGSCopyManagedDisplaySpaces") private func CGSCopyManagedDisplaySpaces(_ cid: Int32) -> Unmanaged<CFArray>?
@_silgen_name("CGSAddWindowsToSpaces") private func CGSAddWindowsToSpaces(_ cid: Int32, _ wids: CFArray, _ spaces: CFArray)

enum Spaces {
    // Pure decision: which desktops a sticky window is missing from. A healthy sticky window
    // lists no Spaces at all (it hasn't been placed anywhere) or every one; one that lists some
    // but not all has been pinned.
    static func missing(membership: [Int], desktops: [Int]) -> [Int] {
        guard !membership.isEmpty else { return [] }
        let has = Set(membership)
        return desktops.filter { !has.contains($0) }
    }

    // Every ordinary desktop on every display (type 0; full-screen apps' Spaces are left alone).
    static func desktops(_ cid: Int32) -> [Int] {
        guard let displays = CGSCopyManagedDisplaySpaces(cid)?.takeRetainedValue() as? [NSDictionary] else { return [] }
        return displays.flatMap { d -> [Int] in
            (d["Spaces"] as? [NSDictionary] ?? []).compactMap { s in
                guard (s["type"] as? NSNumber)?.intValue == 0 else { return nil }
                return (s["ManagedSpaceID"] as? NSNumber)?.intValue
            }
        }
    }

    // Puts the window back on any desktop it has been taken off. Returns the Spaces it added.
    @discardableResult
    static func ensureOnAll(_ window: NSWindow) -> [Int] {
        let wid = window.windowNumber
        guard wid > 0 else { return [] }
        let cid = CGSMainConnectionID()
        let ids = [NSNumber(value: wid)] as CFArray
        let membership = (CGSCopySpacesForWindows(cid, 7, ids)?.takeRetainedValue() as? [NSNumber])?.map(\.intValue) ?? []
        let lost = missing(membership: membership, desktops: desktops(cid))
        guard !lost.isEmpty else { return [] }
        CGSAddWindowsToSpaces(cid, ids, lost.map { NSNumber(value: $0) } as CFArray)
        vlog("HUD was pinned to Space(s) \(membership); added it back to \(lost)")
        return lost
    }
}
