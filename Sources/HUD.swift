import Cocoa
import SwiftUI
import Observation

// ---------------------------------------------------------------------------
// HUD geometry — regions shared by native clicks and the Mission Control tap
// ---------------------------------------------------------------------------
enum Region: Equatable {
    case prev, playpause, next, seek(Double), none

    var isSeek: Bool {
        if case .seek = self { return true }
        return false
    }
}

struct Layout {
    // Rows, bottom to top: times, seek bar, transport droplets, artist, title.
    static let W: CGFloat = 284, H: CGFloat = 110, radius: CGFloat = 22
    static let art = NSRect(x: 13, y: (H - 76) / 2, width: 76, height: 76)
    static let contentX: CGFloat = 101
    static let rightPad: CGFloat = 14
    static var contentW: CGFloat { W - contentX - rightPad }
    static let titleY: CGFloat = 83, artistY: CGFloat = 67
    static let btnY: CGFloat = 41, btnSize: CGFloat = 24, heroBtnSize: CGFloat = 28, btnGap: CGFloat = 18
    static var btnCenterX: CGFloat { contentX + contentW / 2 }
    static let barRect = NSRect(x: contentX, y: 25, width: W - contentX - rightPad, height: 4)
    static let timesRect = NSRect(x: contentX, y: 6, width: W - contentX - rightPad, height: 13)

    static var prevRect: NSRect { NSRect(x: btnCenterX - btnGap - btnSize * 1.5, y: btnY - 2, width: btnSize, height: btnSize) }
    static var playRect: NSRect { NSRect(x: btnCenterX - btnSize / 2,            y: btnY - 2, width: btnSize, height: btnSize) }
    static var nextRect: NSRect { NSRect(x: btnCenterX + btnGap + btnSize * 0.5, y: btnY - 2, width: btnSize, height: btnSize) }

    static func barFraction(_ x: CGFloat) -> Double {
        Double(max(0, min(1, (x - barRect.minX) / barRect.width)))
    }

    // Expand horizontally and upward generously, and 5 pt downward (to y=34) so buttons are
    // forgiving above the bar while never stealing clicks from the seek knob (y ≤ 32.5).
    private static func btnHit(_ r: NSRect) -> NSRect {
        NSRect(x: r.minX - 6, y: r.minY - 5, width: r.width + 12, height: r.height + 11)
    }

    // hit-test a point in view-local (bottom-left) coords
    static func region(at p: NSPoint) -> Region {
        if btnHit(prevRect).contains(p) { return .prev }
        if btnHit(playRect).contains(p) { return .playpause }
        if btnHit(nextRect).contains(p) { return .next }
        if barRect.insetBy(dx: -5, dy: -11).contains(p) { return .seek(barFraction(p.x)) }
        return .none
    }
}

// ---------------------------------------------------------------------------
// macOS 26+ True Optical Liquid Glass Scene (SwiftUI SDFLayer + CABackdropLayer)
// ---------------------------------------------------------------------------
@available(macOS 26.0, *)
@Observable
final class GlassHUDModel {
    var np = NowPlaying()
    var art: NSImage?
    var notice: String?
    var scrub: Double?
    var hovered: Region = .none
    var pressed: Region = .none
    var now = Date()
}

@available(macOS 26.0, *)
struct GlassHUDScene: View {
    var model: GlassHUDModel

    private static func topY(_ cocoaMidY: CGFloat) -> CGFloat { Layout.H - cocoaMidY }

    var body: some View {
        let np = model.np
        let elapsed = model.scrub.map { $0 * np.duration } ?? np.liveElapsed(at: model.now)
        let frac = np.duration > 0 ? max(0, min(1, CGFloat(elapsed / np.duration))) : 0
        let titleText = model.notice ?? (np.isEmpty ? "Nothing playing" : np.title)
        let subText = model.notice != nil ? "brew install media-control" : np.artist
        let scrubbing = model.scrub != nil
        let seekActive = scrubbing || model.hovered.isSeek

        GlassEffectContainer(spacing: 10) {
            ZStack(alignment: .topLeading) {
                Color.clear

                // Localized album-cover chromatic caustic so the clear glass catches subtle
                // color around the artwork while keeping the panel optically transparent.
                if let art = model.art {
                    Image(nsImage: art)
                        .resizable()
                        .interpolation(.medium)
                        .scaledToFill()
                        .frame(width: Layout.art.width + 8, height: Layout.art.height + 8)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .blur(radius: 16)
                        .opacity(0.24)
                        .position(x: Layout.art.midX + 4, y: Self.topY(Layout.art.midY))
                }

                // Album cover jewel tile (concentric 11-pt continuous squircle)
                artworkTile(art: model.art)
                    .position(x: Layout.art.midX, y: Self.topY(Layout.art.midY))

                // Vibrant title & artist (rendered through SwiftUI's vibrantColorMatrix portal)
                Text(titleText)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(width: Layout.contentW, alignment: .leading)
                    .position(x: Layout.contentX + Layout.contentW / 2, y: 18.5)

                Text(subText)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(width: Layout.contentW, alignment: .leading)
                    .position(x: Layout.contentX + Layout.contentW / 2, y: 35)

                // Nested interactive Liquid Glass transport droplets
                glassTransportButton(symbol: "backward.fill", glyphSize: 10.5, diameter: Layout.btnSize,
                                     nudgeX: -0.5, region: .prev)
                    .position(x: Layout.prevRect.midX, y: Self.topY(Layout.prevRect.midY))

                glassTransportButton(symbol: np.playing ? "pause.fill" : "play.fill",
                                     glyphSize: 13.0, diameter: Layout.heroBtnSize,
                                     nudgeX: np.playing ? 0 : 0.8, region: .playpause)
                    .position(x: Layout.playRect.midX, y: Self.topY(Layout.playRect.midY))

                glassTransportButton(symbol: "forward.fill", glyphSize: 10.5, diameter: Layout.btnSize,
                                     nudgeX: 0.5, region: .next)
                    .position(x: Layout.nextRect.midX, y: Self.topY(Layout.nextRect.midY))

                // Recessed Liquid Glass scrubber groove + fill + refractive lens droplet
                scrubberBar(frac: frac, hasDuration: np.duration > 0, seekActive: seekActive, scrubbing: scrubbing)
                    .position(x: Layout.barRect.midX, y: Self.topY(Layout.barRect.midY))

                // Monospaced vibrant timestamps
                HStack(spacing: 0) {
                    Text(mmss(elapsed))
                    Spacer(minLength: 4)
                    Text(mmss(np.duration))
                }
                .font(.system(size: 9.2, weight: .medium).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: Layout.timesRect.width)
                .position(x: Layout.timesRect.midX, y: Self.topY(Layout.timesRect.midY))
            }
            .frame(width: Layout.W, height: Layout.H)
            .glassEffect(.clear, in: .rect(cornerRadius: Layout.radius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: Layout.radius, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [.white.opacity(0.42), .white.opacity(0.08), .white.opacity(0.24)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.65
                    )
            }
        }
        .frame(width: Layout.W, height: Layout.H)
    }

    @ViewBuilder
    private func artworkTile(art: NSImage?) -> some View {
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        if let art, art.size.width > 0, art.size.height > 0 {
            Image(nsImage: art)
                .resizable()
                .interpolation(.high)
                .scaledToFill()
                .frame(width: Layout.art.width, height: Layout.art.height)
                .clipShape(shape)
                .overlay {
                    shape.strokeBorder(
                        LinearGradient(
                            colors: [.white.opacity(0.48), .white.opacity(0.10)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.75
                    )
                }
                .shadow(color: .black.opacity(0.28), radius: 8, x: 0, y: 3)
        } else {
            ZStack {
                Color.clear
                Image(systemName: "music.note")
                    .font(.system(size: 23, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .frame(width: Layout.art.width, height: Layout.art.height)
            .glassEffect(.clear, in: .rect(cornerRadius: 11, style: .continuous))
        }
    }

    private func glassTransportButton(symbol: String, glyphSize: CGFloat, diameter: CGFloat,
                                      nudgeX: CGFloat, region: Region) -> some View {
        let isPressed = model.pressed == region
        let isHovered = model.hovered == region
        let scale: CGFloat = isPressed ? 0.90 : (isHovered ? 1.08 : 1.0)
        let tintOpacity: Double = isPressed ? 0.22 : (isHovered ? 0.12 : 0.0)

        return ZStack {
            Color.clear
            Image(systemName: symbol)
                .font(.system(size: glyphSize, weight: .bold))
                .foregroundStyle(.primary)
                .offset(x: nudgeX)
                .contentTransition(.symbolEffect(.replace.downUp.byLayer))
        }
        .frame(width: diameter, height: diameter)
        .glassEffect(.clear.tint(.white.opacity(tintOpacity)).interactive(), in: .circle)
        .scaleEffect(scale)
        .animation(.spring(response: 0.20, dampingFraction: 0.72), value: isPressed)
        .animation(.spring(response: 0.22, dampingFraction: 0.76), value: isHovered)
    }

    private func scrubberBar(frac: CGFloat, hasDuration: Bool, seekActive: Bool, scrubbing: Bool) -> some View {
        let trackH: CGFloat = seekActive ? 5.5 : 4.5
        let w = Layout.barRect.width
        let fillW = max(trackH, w * frac)
        let thumbW: CGFloat = scrubbing ? 16.5 : (seekActive ? 13.5 : 10.0)
        let thumbH: CGFloat = scrubbing ? 11.5 : (seekActive ? 10.5 : 10.0)

        return ZStack(alignment: .leading) {
            // Carved vibrant glass groove
            Capsule(style: .continuous)
                .fill(.primary.opacity(0.16))
                .frame(width: w, height: trackH)
                .overlay {
                    Capsule(style: .continuous)
                        .strokeBorder(.white.opacity(0.20), lineWidth: 0.5)
                }

            if hasDuration {
                if frac > 0.002 {
                    Capsule(style: .continuous)
                        .fill(.primary.opacity(0.88))
                        .frame(width: fillW, height: trackH)
                }

                // Tactile droplet: crisp luminous pearl at rest, blooming into a refractive
                // Liquid Glass capsule lens on hover / scrub.
                Group {
                    if seekActive {
                        Capsule(style: .continuous)
                            .fill(.white.opacity(0.18))
                            .frame(width: thumbW, height: thumbH)
                            .glassEffect(.clear.interactive(), in: .capsule)
                            .overlay {
                                Capsule(style: .continuous)
                                    .strokeBorder(.white.opacity(0.62), lineWidth: 0.75)
                            }
                            .shadow(color: .black.opacity(0.24), radius: 3, x: 0, y: 1)
                    } else {
                        Circle()
                            .fill(.white.opacity(0.95))
                            .frame(width: thumbW, height: thumbH)
                            .overlay {
                                Circle().strokeBorder(.black.opacity(0.10), lineWidth: 0.5)
                            }
                            .shadow(color: .black.opacity(0.28), radius: 2.5, x: 0, y: 1)
                    }
                }
                .animation(.spring(response: 0.20, dampingFraction: 0.75), value: seekActive)
                .animation(.spring(response: 0.18, dampingFraction: 0.78), value: scrubbing)
                .offset(x: w * frac - thumbW / 2)
            }
        }
        .frame(width: w, height: 16)
    }
}

// ---------------------------------------------------------------------------
// HUD view: top-level hit/hover capture + macOS 26+ SwiftUI Liquid Glass host
// (with macOS 13–15 NSVisualEffectView fallback on LegacyHUDCanvasView).
// Note: HUDView intentionally does NOT override `draw(_:)` so AppKit allocates
// zero backing-store bitmap above NSHostingView's SDFLayer/CABackdropLayer tree.
// ---------------------------------------------------------------------------
final class HUDView: NSView {
    var np = NowPlaying() { didSet { syncDisplay() } }
    var art: NSImage?     { didSet { syncDisplay() } }
    var notice: String?   { didSet { syncDisplay() } }
    var scrub: Double?    { didSet { syncDisplay() } }
    var hovered: Region = .none { didSet { if oldValue != hovered { syncInteraction() } } }
    var pressed: Region = .none { didSet { if oldValue != pressed { syncInteraction() } } }

    private var glassModelRef: AnyObject?
    private var legacyCanvas: LegacyHUDCanvasView?
    private var tracking: NSTrackingArea?

    override var isFlipped: Bool { false }
    override func acceptsFirstMouse(for e: NSEvent?) -> Bool { true }

    // Capture all pointer events directly on HUDView so NSHostingView never intercepts or delays
    // mouse-downs, drags, or zero-dead-zone seeks.
    override func hitTest(_ point: NSPoint) -> NSView? {
        frame.contains(point) ? self : nil
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let boundsRect = NSRect(origin: .zero, size: frameRect.size)
        if #available(macOS 26.0, *) {
            let model = GlassHUDModel()
            glassModelRef = model
            let host = NSHostingView(rootView: GlassHUDScene(model: model))
            host.sizingOptions = []
            host.frame = boundsRect
            host.autoresizingMask = [.width, .height]
            addSubview(host)
        } else {
            let vfx = NSVisualEffectView(frame: boundsRect)
            vfx.material = .hudWindow
            vfx.blendingMode = .behindWindow
            vfx.state = .active
            vfx.wantsLayer = true
            vfx.layer?.cornerRadius = Layout.radius
            vfx.layer?.cornerCurve = .continuous
            vfx.layer?.masksToBounds = true
            vfx.autoresizingMask = [.width, .height]
            let canvas = LegacyHUDCanvasView(frame: boundsRect)
            canvas.autoresizingMask = [.width, .height]
            vfx.addSubview(canvas)
            addSubview(vfx)
            legacyCanvas = canvas
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: bounds,
                               options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                               owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }

    func refreshLive() {
        if #available(macOS 26.0, *), let model = glassModelRef as? GlassHUDModel {
            model.now = Date()
        } else {
            legacyCanvas?.needsDisplay = true
        }
    }

    private func syncDisplay() {
        if #available(macOS 26.0, *), let model = glassModelRef as? GlassHUDModel {
            model.np = np
            model.art = art
            model.notice = notice
            model.scrub = scrub
            model.now = Date()
        } else if let c = legacyCanvas {
            c.np = np; c.art = art; c.notice = notice; c.scrub = scrub
            c.needsDisplay = true
        }
    }

    private func syncInteraction() {
        if #available(macOS 26.0, *), let model = glassModelRef as? GlassHUDModel {
            model.hovered = hovered
            model.pressed = pressed
        }
    }

    // Native interaction (when NOT in Mission Control)
    override func mouseMoved(with e: NSEvent) {
        hovered = Layout.region(at: convert(e.locationInWindow, from: nil))
    }
    override func mouseExited(with e: NSEvent) {
        hovered = .none
    }
    override func mouseDown(with e: NSEvent) {
        Controller.shared.press(at: convert(e.locationInWindow, from: nil))
    }
    override func mouseDragged(with e: NSEvent) {
        Controller.shared.drag(to: convert(e.locationInWindow, from: nil))
    }
    override func mouseUp(with e: NSEvent) {
        Controller.shared.release()
    }
}

// ---------------------------------------------------------------------------
// macOS 13–15 fallback canvas
// ---------------------------------------------------------------------------
final class LegacyHUDCanvasView: NSView {
    var np = NowPlaying()
    var art: NSImage?
    var notice: String?
    var scrub: Double?

    private static let titleAttrs = attrs(size: 12.5, weight: .semibold, alpha: 0.95)
    private static let artistAttrs = attrs(size: 10.5, weight: .regular, alpha: 0.60)
    private static let timeLAttrs = attrs(size: 9, weight: .medium, alpha: 0.48, mono: true)
    private static let timeRAttrs = attrs(size: 9, weight: .medium, alpha: 0.48, mono: true, right: true)

    private static func attrs(size: CGFloat, weight: NSFont.Weight, alpha: CGFloat,
                              mono: Bool = false, right: Bool = false) -> [NSAttributedString.Key: Any] {
        let style = NSMutableParagraphStyle(); style.lineBreakMode = .byTruncatingTail
        style.alignment = right ? .right : .left
        let font = mono ? NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
                        : NSFont.systemFont(ofSize: size, weight: weight)
        return [.font: font, .foregroundColor: NSColor(white: 1.0, alpha: alpha), .paragraphStyle: style]
    }

    private static func glyph(_ name: String, size: CGFloat, alpha: CGFloat = 0.95) -> NSImage? {
        let cfg = NSImage.SymbolConfiguration(pointSize: size, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [NSColor(white: 1.0, alpha: alpha)]))
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
    }

    override func draw(_ r: NSRect) {
        if window == nil {
            let bg = NSBezierPath(roundedRect: bounds, xRadius: Layout.radius, yRadius: Layout.radius)
            NSColor(white: 0.09, alpha: 0.88).setFill(); bg.fill()
            NSColor(white: 1.0, alpha: 0.16).setStroke()
            let rim = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
                                   xRadius: Layout.radius - 0.5, yRadius: Layout.radius - 0.5)
            rim.lineWidth = 1; rim.stroke()
        }
        let artPath = NSBezierPath(roundedRect: Layout.art, xRadius: 11, yRadius: 11)
        if let a = art, a.size.width > 0, a.size.height > 0 {
            NSGraphicsContext.saveGraphicsState()
            artPath.addClip()
            let s = a.size, side = min(s.width, s.height)
            let src = NSRect(x: (s.width - side) / 2, y: (s.height - side) / 2, width: side, height: side)
            a.draw(in: Layout.art, from: src, operation: .sourceOver, fraction: 1,
                   respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high])
            NSGraphicsContext.restoreGraphicsState()
        } else {
            NSColor(white: 1.0, alpha: 0.09).setFill(); artPath.fill()
            if let g = Self.glyph("music.note", size: 23, alpha: 0.38) { center(g, in: Layout.art) }
        }

        let cW = Layout.contentW
        let title = notice ?? (np.isEmpty ? "Nothing playing" : np.title)
        let sub = notice != nil ? "brew install media-control" : np.artist
        title.draw(with: NSRect(x: Layout.contentX, y: Layout.titleY, width: cW, height: 18),
                   options: [.usesLineFragmentOrigin], attributes: Self.titleAttrs)
        sub.draw(with: NSRect(x: Layout.contentX, y: Layout.artistY, width: cW, height: 16),
                 options: [.usesLineFragmentOrigin], attributes: Self.artistAttrs)

        if let g = Self.glyph("backward.fill", size: 11.5) { center(g, in: Layout.prevRect) }
        if let g = Self.glyph(np.playing ? "pause.fill" : "play.fill", size: 14) { center(g, in: Layout.playRect) }
        if let g = Self.glyph("forward.fill", size: 11.5) { center(g, in: Layout.nextRect) }

        let elapsed = scrub.map { $0 * np.duration } ?? np.liveElapsed()
        let frac = np.duration > 0 ? max(0, min(1, CGFloat(elapsed / np.duration))) : 0
        let bar = NSRect(x: Layout.barRect.minX, y: Layout.barRect.midY - 2.25, width: Layout.barRect.width, height: 4.5)
        NSColor(white: 1.0, alpha: 0.18).setFill()
        NSBezierPath(roundedRect: bar, xRadius: 2.25, yRadius: 2.25).fill()
        if np.duration > 0 {
            if frac > 0 {
                var fill = bar; fill.size.width *= frac
                NSColor(white: 1.0, alpha: 0.92).setFill()
                NSBezierPath(roundedRect: fill, xRadius: 2.25, yRadius: 2.25).fill()
            }
            let k: CGFloat = scrub != nil ? 11.5 : 9.5
            let knob = NSRect(x: bar.minX + bar.width * frac - k / 2, y: bar.midY - k / 2, width: k, height: k)
            NSColor.white.setFill()
            NSBezierPath(ovalIn: knob).fill()
        }
        mmss(elapsed).draw(with: Layout.timesRect, options: [.usesLineFragmentOrigin], attributes: Self.timeLAttrs)
        mmss(np.duration).draw(with: Layout.timesRect, options: [.usesLineFragmentOrigin], attributes: Self.timeRAttrs)
    }

    private func center(_ img: NSImage, in rect: NSRect) {
        let s = img.size
        img.draw(in: NSRect(x: rect.midX - s.width / 2, y: rect.midY - s.height / 2, width: s.width, height: s.height))
    }
}

final class HUDPanel: NSPanel { override var canBecomeKey: Bool { false } }
