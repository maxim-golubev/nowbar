// Draws the README's animation off-screen using NowBar's real Layout and menu-bar icon:
// the top-right corner of a screen as Mission Control opens, NowBar's optical Liquid Glass
// controller fading in with it, interactive glass droplets reacting on hover/click (pause,
// skip, and instant seek), and Mission Control closing with NowBar fading out. One set of
// frames per page colour (GitHub's light and dark). Tracks and covers are made up.
//
//   swiftc -O -framework Cocoa -framework CoreImage -framework ApplicationServices \
//       -framework ServiceManagement -o "$TMPDIR/nowbar-hero" \
//       docs/images/main.swift $(ls Sources/*.swift | grep -v /main.swift)
//   "$TMPDIR/nowbar-hero" "$TMPDIR/hero"
//   for t in light dark; do ffmpeg -y -f concat -i "$TMPDIR/hero/$t.txt" -filter_complex \
//       "split[a][b];[a]palettegen=max_colors=256:stats_mode=full[p];[b][p]paletteuse=dither=bayer:bayer_scale=4:diff_mode=rectangle" \
//       -loop 0 docs/images/hero-$t.gif; done
import Cocoa
import CoreImage

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "hero"
try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
_ = NSApplication.shared
let ciCtx = CIContext(options: [.useSoftwareRenderer: false])

// ---- scene geometry (points; origin bottom-left of the screen crop) ----
let scale: CGFloat = 2
let pad: CGFloat = 14
let crop = NSSize(width: 640, height: 352)
let canvas = NSSize(width: crop.width + pad * 2, height: crop.height + pad * 2)
let menuBarH: CGFloat = 26
let hudOrigin = NSPoint(x: crop.width - 12 - Layout.W, y: crop.height - menuBarH - 12 - Layout.H)

func ease(_ t: CGFloat) -> CGFloat { t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2 }
func mix(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat { a + (b - a) * t }
func mix(_ a: NSRect, _ b: NSRect, _ t: CGFloat) -> NSRect {
    NSRect(x: mix(a.minX, b.minX, t), y: mix(a.minY, b.minY, t), width: mix(a.width, b.width, t), height: mix(a.height, b.height, t))
}

// Two app windows: where they sit on the desktop, and their Mission Control thumbnails
// (windowB overlaps the lower half of the HUD so optical Liquid Glass refraction is unmistakable).
let windowA = (desk: NSRect(x: 26, y: -40, width: 456, height: 300), mc: NSRect(x: 36, y: 44, width: 264, height: 170))
let windowB = (desk: NSRect(x: 264, y: 8, width: 356, height: 288), mc: NSRect(x: 334, y: 66, width: 262, height: 186))

struct Theme { let name: String; let page: NSColor; let dark: Bool }
let themes = [Theme(name: "light", page: .white, dark: false),
              Theme(name: "dark", page: NSColor(srgbRed: 0x0d / 255, green: 0x11 / 255, blue: 0x17 / 255, alpha: 1), dark: true)]

// ---- made-up tracks with drawn covers ----
func cover(_ c1: NSColor, _ c2: NSColor, rings: Bool) -> NSImage {
    NSImage(size: NSSize(width: 300, height: 300), flipped: false) { r in
        NSGradient(starting: c1, ending: c2)!.draw(in: r, angle: -55)
        if rings {
            for i in 0..<5 {
                let d = CGFloat(70 + i * 46)
                NSColor(white: 1, alpha: 0.18).setStroke()
                let ring = NSBezierPath(ovalIn: NSRect(x: 210 - d / 2, y: 90 - d / 2, width: d, height: d))
                ring.lineWidth = 9; ring.stroke()
            }
        } else {
            NSColor(white: 1, alpha: 0.88).setFill()
            NSBezierPath(ovalIn: NSRect(x: 168, y: 160, width: 70, height: 70)).fill()
            NSColor(white: 0, alpha: 0.18).setFill()
            for i in 0..<4 { NSRect(x: 0, y: CGFloat(i) * 26 + 20, width: 300, height: 9).fill() }
        }
        return true
    }
}
struct Track { let title: String, artist: String, duration: Double, glow: NSColor, art: NSImage }
let tracks = [
    Track(title: "Glass Harbor", artist: "The Quiet Engines", duration: 247,
          glow: NSColor(srgbRed: 0.98, green: 0.45, blue: 0.38, alpha: 1),
          art: cover(NSColor(srgbRed: 0.98, green: 0.55, blue: 0.33, alpha: 1), NSColor(srgbRed: 0.80, green: 0.18, blue: 0.45, alpha: 1), rings: false)),
    Track(title: "Nightline", artist: "Mara Vell", duration: 214,
          glow: NSColor(srgbRed: 0.18, green: 0.72, blue: 0.85, alpha: 1),
          art: cover(NSColor(srgbRed: 0.16, green: 0.72, blue: 0.75, alpha: 1), NSColor(srgbRed: 0.13, green: 0.25, blue: 0.62, alpha: 1), rings: true)),
]

// ---- one frame's state ----
struct Frame {
    var mc: CGFloat = 0           // Mission Control open fraction, 0…1
    var hudAlpha: CGFloat = 0
    var track = 0
    var elapsed = 73.0
    var playing = true
    var cursor: NSPoint? = nil    // crop coordinates of the arrow's tip
    var pressed: Region = .none
    var ripple: NSPoint? = nil
    var duration: Double = 0.04
}

// Precompute a signed-distance edge-refraction displacement map (in pixel space) for the
// HUD's rounded rectangle so background edges visibly bend around the curved glass perimeter.
let lensW = Int(Layout.W * scale), lensH = Int(Layout.H * scale)
let displacementCI: CIImage = {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: lensW, pixelsHigh: lensH,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let rad = Layout.radius * scale
    let halfW = CGFloat(lensW) / 2, halfH = CGFloat(lensH) / 2
    let rimBand: CGFloat = 24 * scale
    for py in 0..<lensH {
        for px in 0..<lensW {
            let x = CGFloat(px) + 0.5 - halfW
            let y = CGFloat(lensH - 1 - py) + 0.5 - halfH
            let qx = abs(x) - (halfW - rad)
            let qy = abs(y) - (halfH - rad)
            let outDist = hypot(max(qx, 0), max(qy, 0))
            let inDist = min(max(qx, qy), 0)
            let sdf = outDist + inDist - rad   // negative inside, 0 at boundary
            var rCol: CGFloat = 0.5, gCol: CGFloat = 0.5
            if sdf < 0 && sdf > -rimBand {
                let u = (sdf + rimBand) / rimBand    // 0 inside -> 1 at rim
                let strength = u * u * u             // cubic optical edge curvature
                var nx = qx > 0 ? x - (x >= 0 ? halfW - rad : -(halfW - rad)) : 0
                var ny = qy > 0 ? y - (y >= 0 ? halfH - rad : -(halfH - rad)) : 0
                if nx == 0 && ny == 0 {
                    if qx > qy { nx = x >= 0 ? 1 : -1 } else { ny = y >= 0 ? 1 : -1 }
                }
                let len = max(0.001, hypot(nx, ny))
                nx /= len; ny /= len
                // CIDisplacementDistortion: R bends X, G bends Y around 0.5 neutral
                rCol = max(0, min(1, 0.5 - nx * strength * 0.45))
                gCol = max(0, min(1, 0.5 - ny * strength * 0.45))
            }
            var comps: [Int] = [Int((rCol * 255).rounded()), Int((gCol * 255).rounded()), 128, 255]
            rep.setPixel(&comps, atX: px, y: py)
        }
    }
    return CIImage(bitmapImageRep: rep)!
}()

// Renders a refracted, optically blurred Liquid Glass backdrop cropped from `baseRep`
// at `pixelRect` (Core Image bottom-left pixel coordinates).
func refractedBackdrop(from baseRep: NSBitmapImageRep, pixelRect: CGRect, darkScene: Bool) -> CGImage? {
    guard let src = CIImage(bitmapImageRep: baseRep) else { return nil }
    let clamped = src.clampedToExtent()
    let blurred = clamped
        .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 6.5 * scale])
        .applyingFilter("CIColorControls", parameters: [
            kCIInputSaturationKey: 1.28,
            kCIInputBrightnessKey: darkScene ? 0.03 : 0.05,
            kCIInputContrastKey: 1.04
        ])
        .cropped(to: pixelRect.insetBy(dx: -24 * scale, dy: -24 * scale))

    let shiftedMap = displacementCI.transformed(by: CGAffineTransform(translationX: pixelRect.minX, y: pixelRect.minY))
    let lensed = blurred.applyingFilter("CIDisplacementDistortion", parameters: [
        "inputDisplacementImage": shiftedMap,
        kCIInputScaleKey: 22.0 * scale
    ]).cropped(to: pixelRect)

    return ciCtx.createCGImage(lensed, from: pixelRect)
}

func drawWallpaper(_ r: NSRect, dark: Bool) {
    if dark {
        NSGradient(colors: [
            NSColor(srgbRed: 0.06, green: 0.16, blue: 0.22, alpha: 1),
            NSColor(srgbRed: 0.14, green: 0.25, blue: 0.36, alpha: 1),
            NSColor(srgbRed: 0.34, green: 0.22, blue: 0.42, alpha: 1)
        ])!.draw(in: r, angle: -34)
        for (c, x, y, d) in [
            (NSColor(srgbRed: 0.22, green: 0.78, blue: 0.76, alpha: 0.26), CGFloat(0.84), CGFloat(0.76), CGFloat(390)),
            (NSColor(srgbRed: 0.92, green: 0.48, blue: 0.42, alpha: 0.22), CGFloat(0.90), CGFloat(0.22), CGFloat(340)),
            (NSColor(srgbRed: 0.35, green: 0.52, blue: 0.96, alpha: 0.20), CGFloat(0.16), CGFloat(0.85), CGFloat(420))
        ] {
            let center = NSPoint(x: r.minX + r.width * x, y: r.minY + r.height * y)
            NSGradient(starting: c, ending: c.withAlphaComponent(0))!
                .draw(fromCenter: center, radius: 0, toCenter: center, radius: d / 2, options: [])
        }
    } else {
        NSGradient(colors: [
            NSColor(srgbRed: 0.74, green: 0.85, blue: 0.96, alpha: 1),
            NSColor(srgbRed: 0.84, green: 0.80, blue: 0.95, alpha: 1),
            NSColor(srgbRed: 0.97, green: 0.82, blue: 0.78, alpha: 1)
        ])!.draw(in: r, angle: -32)
        for (c, x, y, d) in [
            (NSColor(srgbRed: 0.25, green: 0.68, blue: 0.95, alpha: 0.32), CGFloat(0.82), CGFloat(0.78), CGFloat(380)),
            (NSColor(srgbRed: 0.98, green: 0.55, blue: 0.45, alpha: 0.26), CGFloat(0.88), CGFloat(0.20), CGFloat(340))
        ] {
            let center = NSPoint(x: r.minX + r.width * x, y: r.minY + r.height * y)
            NSGradient(starting: c, ending: c.withAlphaComponent(0))!
                .draw(fromCenter: center, radius: 0, toCenter: center, radius: d / 2, options: [])
        }
    }
}

func drawWindow(_ r: NSRect, dark: Bool, kind: Int) {
    let radius = max(6, 12 * r.width / 456)
    let u = r.width / 456
    let body = NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius)
    NSGraphicsContext.saveGraphicsState()
    let sh = NSShadow(); sh.shadowColor = NSColor.black.withAlphaComponent(dark ? 0.38 : 0.18)
    sh.shadowBlurRadius = 18 * u; sh.shadowOffset = NSSize(width: 0, height: -6 * u); sh.set()
    (dark ? NSColor(srgbRed: 0.13, green: 0.15, blue: 0.19, alpha: 1)
          : NSColor(srgbRed: 0.98, green: 0.99, blue: 1.0, alpha: 1)).setFill()
    body.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGraphicsContext.saveGraphicsState(); body.addClip()
    let bar = NSRect(x: r.minX, y: r.maxY - 30 * u, width: r.width, height: 30 * u)
    (dark ? NSColor(srgbRed: 0.18, green: 0.20, blue: 0.25, alpha: 1)
          : NSColor(srgbRed: 0.93, green: 0.95, blue: 0.97, alpha: 1)).setFill()
    bar.fill()
    for (i, c) in [NSColor.systemRed, .systemYellow, .systemGreen].enumerated() {
        c.setFill()
        NSBezierPath(ovalIn: NSRect(x: r.minX + (14 + CGFloat(i) * 19) * u, y: bar.midY - 6 * u, width: 12 * u, height: 12 * u)).fill()
    }
    let ink = dark ? NSColor(white: 1, alpha: 0.13) : NSColor(white: 0.1, alpha: 0.09)
    ink.setFill()
    if kind == 0 {
        NSRect(x: r.minX, y: r.minY, width: 118 * u, height: r.height - 30 * u).fill()
        for i in 0..<9 {
            let w = [290, 250, 305, 175, 280, 235, 295, 195, 260][i]
            NSBezierPath(roundedRect: NSRect(x: r.minX + 142 * u, y: bar.minY - CGFloat(28 + i * 24) * u,
                                             width: CGFloat(w) * u, height: 9 * u), xRadius: 4 * u, yRadius: 4 * u).fill()
        }
    } else {
        let accents: [NSColor] = [
            NSColor(srgbRed: 0.30, green: 0.62, blue: 0.92, alpha: dark ? 0.35 : 0.28),
            NSColor(srgbRed: 0.88, green: 0.44, blue: 0.56, alpha: dark ? 0.35 : 0.28),
            NSColor(srgbRed: 0.26, green: 0.74, blue: 0.66, alpha: dark ? 0.35 : 0.28),
            ink
        ]
        for row in 0..<3 {
            for col in 0..<3 {
                accents[(row + col) % accents.count].setFill()
                NSBezierPath(roundedRect: NSRect(x: r.minX + CGFloat(18 + col * 110) * u, y: bar.minY - CGFloat(88 + row * 78) * u,
                                                 width: 96 * u, height: 64 * u), xRadius: 8 * u, yRadius: 8 * u).fill()
            }
        }
    }
    NSGraphicsContext.restoreGraphicsState()
}

func text(_ s: String, at p: NSPoint, size: CGFloat, color: NSColor, weight: NSFont.Weight = .medium) {
    s.draw(at: p, withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color])
}

let menuIcon = Controller.makeMenuBarIcon()
func drawTinted(_ img: NSImage, in rect: NSRect, color: NSColor) {
    let saved = NSGraphicsContext.current
    let pxW = max(1, Int(rect.width * scale)), pxH = max(1, Int(rect.height * scale))
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pxW, pixelsHigh: pxH,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = rect.size
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = ctx
    ctx.imageInterpolation = .high
    let local = NSRect(origin: .zero, size: rect.size)
    img.draw(in: local)
    NSGraphicsContext.current = ctx
    color.setFill()
    local.fill(using: .sourceIn)
    ctx.flushGraphics()
    NSGraphicsContext.current = saved
    let outImg = NSImage(size: rect.size)
    outImg.addRepresentation(rep)
    outImg.draw(in: rect)
}

func renderGlassHUDImage(_ f: Frame, dark: Bool, baseRep: NSBitmapImageRep) -> NSImage {
    let saved = NSGraphicsContext.current
    saved?.flushGraphics()

    let pxRect = CGRect(x: (pad + hudOrigin.x) * scale, y: (pad + hudOrigin.y) * scale,
                        width: Layout.W * scale, height: Layout.H * scale)
    let cgBackdrop = refractedBackdrop(from: baseRep, pixelRect: pxRect, darkScene: dark)

    let hudSize = NSSize(width: Layout.W, height: Layout.H)
    let hudRep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(Layout.W * scale), pixelsHigh: Int(Layout.H * scale),
                                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                  colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    hudRep.size = hudSize
    let hudCtx = NSGraphicsContext(bitmapImageRep: hudRep)!
    NSGraphicsContext.current = hudCtx
    hudCtx.imageInterpolation = .high

    let t = tracks[f.track]
    let hudRect = NSRect(origin: .zero, size: hudSize)
    let hudPath = NSBezierPath(roundedRect: hudRect, xRadius: Layout.radius, yRadius: Layout.radius)

    let hovered: Region = {
        guard let c = f.cursor else { return .none }
        let local = NSPoint(x: c.x - hudOrigin.x, y: c.y - hudOrigin.y)
        guard hudRect.contains(local) else { return .none }
        return Layout.region(at: local)
    }()

    // 1. Optical Liquid Glass lens: refract + blur the live desktop pixels underneath hudRect
    NSGraphicsContext.saveGraphicsState()
    hudPath.addClip()
    if let cg = cgBackdrop {
        hudCtx.cgContext.draw(cg, in: hudRect)
    }

    // Subtle clear-glass sheen + localized album-cover chromatic caustic
    let glassWash = dark ? NSColor(white: 1.0, alpha: 0.06) : NSColor(white: 1.0, alpha: 0.24)
    glassWash.setFill(); hudRect.fill()

    let glowCenter = NSPoint(x: Layout.art.midX + 6, y: Layout.art.midY)
    let glowCol = t.glow.withAlphaComponent(dark ? 0.28 : 0.22)
    NSGradient(starting: glowCol, ending: glowCol.withAlphaComponent(0))!
        .draw(fromCenter: glowCenter, radius: 0, toCenter: glowCenter, radius: 68, options: [])

    NSGradient(colorsAndLocations:
        (NSColor(white: 1, alpha: dark ? 0.15 : 0.30), 0.0),
        (NSColor(white: 1, alpha: 0.0), 0.45),
        (NSColor(white: 1, alpha: dark ? 0.06 : 0.12), 1.0)
    )?.draw(in: hudRect, angle: -52)
    NSGraphicsContext.restoreGraphicsState()

    // 2. Asymmetric diagonal Liquid Glass specular rim
    NSGraphicsContext.saveGraphicsState()
    let innerRim = hudRect.insetBy(dx: 0.9, dy: 0.9)
    let rimRing = NSBezierPath(); rimRing.windingRule = .evenOdd
    rimRing.append(hudPath)
    rimRing.append(NSBezierPath(roundedRect: innerRim, xRadius: Layout.radius - 0.9, yRadius: Layout.radius - 0.9))
    rimRing.addClip()
    NSGradient(colorsAndLocations:
        (NSColor(white: 1, alpha: dark ? 0.56 : 0.80), 0.0),
        (NSColor(white: 1, alpha: dark ? 0.12 : 0.24), 0.50),
        (NSColor(white: 1, alpha: dark ? 0.32 : 0.52), 1.0)
    )?.draw(in: hudRect, angle: -42)
    NSGraphicsContext.restoreGraphicsState()

    // 3. Floating album cover jewel tile
    let artRect = Layout.art
    let artPath = NSBezierPath(roundedRect: artRect, xRadius: 11, yRadius: 11)
    NSGraphicsContext.saveGraphicsState()
    let ash = NSShadow()
    ash.shadowColor = NSColor.black.withAlphaComponent(dark ? 0.36 : 0.20)
    ash.shadowBlurRadius = 8; ash.shadowOffset = NSSize(width: 0, height: -2.5); ash.set()
    NSColor.black.setFill(); artPath.fill()
    NSGraphicsContext.restoreGraphicsState()

    NSGraphicsContext.saveGraphicsState()
    artPath.addClip()
    t.art.draw(in: artRect, from: .zero, operation: .sourceOver, fraction: 1.0)
    NSGraphicsContext.current = hudCtx
    NSGraphicsContext.restoreGraphicsState()

    NSColor(white: 1, alpha: dark ? 0.34 : 0.55).setStroke()
    let artRim = NSBezierPath(roundedRect: artRect.insetBy(dx: 0.5, dy: 0.5), xRadius: 10.5, yRadius: 10.5)
    artRim.lineWidth = 0.75; artRim.stroke()

    // 4. Vibrant typography
    let fgPri = dark ? NSColor(white: 1, alpha: 0.96) : NSColor(srgbRed: 0.06, green: 0.08, blue: 0.12, alpha: 0.92)
    let fgSec = dark ? NSColor(white: 1, alpha: 0.64) : NSColor(srgbRed: 0.08, green: 0.10, blue: 0.16, alpha: 0.58)
    let pStyle = NSMutableParagraphStyle(); pStyle.lineBreakMode = .byTruncatingTail
    t.title.draw(with: NSRect(x: Layout.contentX, y: Layout.titleY, width: Layout.contentW, height: 18),
                 options: [.usesLineFragmentOrigin],
                 attributes: [.font: NSFont.systemFont(ofSize: 12.5, weight: .semibold), .foregroundColor: fgPri, .paragraphStyle: pStyle])
    t.artist.draw(with: NSRect(x: Layout.contentX, y: Layout.artistY, width: Layout.contentW, height: 16),
                  options: [.usesLineFragmentOrigin],
                  attributes: [.font: NSFont.systemFont(ofSize: 10.5, weight: .medium), .foregroundColor: fgSec, .paragraphStyle: pStyle])

    // 5. Nested interactive Liquid Glass transport droplets
    func drawDroplet(rect: NSRect, diameter: CGFloat, symbol: String, ptSize: CGFloat, nudgeX: CGFloat, reg: Region) {
        let isPressed = f.pressed == reg
        let isHovered = hovered == reg
        let s: CGFloat = isPressed ? 0.90 : (isHovered ? 1.09 : 1.0)
        let d = diameter * s
        let cx = rect.midX, cy = rect.midY
        let orb = NSRect(x: cx - d / 2, y: cy - d / 2, width: d, height: d)
        let orbPath = NSBezierPath(ovalIn: orb)

        NSGraphicsContext.saveGraphicsState()
        let osh = NSShadow()
        osh.shadowColor = NSColor.black.withAlphaComponent(dark ? 0.26 : 0.12)
        osh.shadowBlurRadius = 4; osh.shadowOffset = NSSize(width: 0, height: -1); osh.set()
        let fillAlpha: CGFloat = isPressed ? 0.30 : (isHovered ? 0.22 : (dark ? 0.14 : 0.34))
        NSColor(white: 1, alpha: fillAlpha).setFill()
        orbPath.fill()
        NSGraphicsContext.restoreGraphicsState()

        NSColor(white: 1, alpha: isHovered || isPressed ? 0.64 : (dark ? 0.34 : 0.60)).setStroke()
        let rim = NSBezierPath(ovalIn: orb.insetBy(dx: 0.4, dy: 0.4))
        rim.lineWidth = 0.75; rim.stroke()

        let cfg = NSImage.SymbolConfiguration(pointSize: ptSize * s, weight: .bold)
            .applying(.init(paletteColors: [fgPri]))
        if let g = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(cfg) {
            let gs = g.size
            g.draw(in: NSRect(x: cx - gs.width / 2 + nudgeX, y: cy - gs.height / 2, width: gs.width, height: gs.height))
            NSGraphicsContext.current = hudCtx
        }
    }

    drawDroplet(rect: Layout.prevRect, diameter: Layout.btnSize, symbol: "backward.fill", ptSize: 10.5, nudgeX: -0.5, reg: .prev)
    drawDroplet(rect: Layout.playRect, diameter: Layout.heroBtnSize, symbol: f.playing ? "pause.fill" : "play.fill",
                ptSize: 13.0, nudgeX: f.playing ? 0 : 0.8, reg: .playpause)
    drawDroplet(rect: Layout.nextRect, diameter: Layout.btnSize, symbol: "forward.fill", ptSize: 10.5, nudgeX: 0.5, reg: .next)

    // 6. Scrubber groove + fill + pearl / refractive capsule lens
    let seekActive = hovered.isSeek || f.pressed.isSeek
    let trackH: CGFloat = seekActive ? 5.5 : 4.5
    let bar = NSRect(x: Layout.barRect.minX, y: Layout.barRect.midY - trackH / 2,
                     width: Layout.barRect.width, height: trackH)
    let grooveCol = dark ? NSColor(white: 1, alpha: 0.18) : NSColor(white: 0, alpha: 0.14)
    grooveCol.setFill()
    NSBezierPath(roundedRect: bar, xRadius: trackH / 2, yRadius: trackH / 2).fill()

    let frac = max(0, min(1, CGFloat(f.elapsed / t.duration)))
    if frac > 0.002 {
        var fill = bar; fill.size.width = max(trackH, bar.width * frac)
        fgPri.withAlphaComponent(dark ? 0.90 : 0.84).setFill()
        NSBezierPath(roundedRect: fill, xRadius: trackH / 2, yRadius: trackH / 2).fill()
    }
    let tw: CGFloat = f.pressed.isSeek ? 16.5 : (seekActive ? 14.0 : 10.0)
    let th: CGFloat = f.pressed.isSeek ? 11.5 : (seekActive ? 10.5 : 10.0)
    let thumbRect = NSRect(x: bar.minX + bar.width * frac - tw / 2, y: bar.midY - th / 2, width: tw, height: th)
    NSGraphicsContext.saveGraphicsState()
    let tsh = NSShadow()
    tsh.shadowColor = NSColor.black.withAlphaComponent(0.28)
    tsh.shadowBlurRadius = 2.5; tsh.shadowOffset = NSSize(width: 0, height: -1); tsh.set()
    NSColor(white: 1, alpha: seekActive ? 0.44 : 0.96).setFill()
    NSBezierPath(roundedRect: thumbRect, xRadius: th / 2, yRadius: th / 2).fill()
    NSGraphicsContext.restoreGraphicsState()
    if seekActive {
        NSColor(white: 1, alpha: 0.78).setStroke()
        let tr = NSBezierPath(roundedRect: thumbRect.insetBy(dx: 0.4, dy: 0.4), xRadius: (th - 0.8) / 2, yRadius: (th - 0.8) / 2)
        tr.lineWidth = 0.85; tr.stroke()
    }

    // 7. Monospaced timestamps
    let rStyle = NSMutableParagraphStyle(); rStyle.alignment = .right
    let timeFont = NSFont.monospacedDigitSystemFont(ofSize: 9.2, weight: .medium)
    let times = Layout.timesRect
    mmss(f.elapsed).draw(with: times, options: [.usesLineFragmentOrigin], attributes: [.font: timeFont, .foregroundColor: fgSec])
    mmss(t.duration).draw(with: times, options: [.usesLineFragmentOrigin], attributes: [.font: timeFont, .foregroundColor: fgSec, .paragraphStyle: rStyle])

    hudCtx.flushGraphics()
    NSGraphicsContext.current = saved

    let outImg = NSImage(size: hudSize)
    outImg.addRepresentation(hudRep)
    return outImg
}

func render(_ f: Frame, theme: Theme) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(canvas.width * scale), pixelsHigh: Int(canvas.height * scale),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = canvas
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSGraphicsContext.current?.imageInterpolation = .high
    theme.page.setFill(); NSRect(origin: .zero, size: canvas).fill()

    let screen = NSRect(x: pad, y: pad, width: crop.width, height: crop.height)
    let screenPath = NSBezierPath(roundedRect: screen, xRadius: 12, yRadius: 12)
    NSGraphicsContext.saveGraphicsState()
    screenPath.addClip()
    let xf = NSAffineTransform(); xf.translateX(by: pad, yBy: pad); xf.concat()
    let local = NSRect(origin: .zero, size: crop)
    let t = ease(f.mc)

    drawWallpaper(local, dark: theme.dark)
    NSColor(white: 0, alpha: (theme.dark ? 0.24 : 0.12) * t).setFill(); local.fill()

    // Spaces bar (Mission Control) and transparent macOS 27 menu bar (desktop) trade places
    let barInk = theme.dark ? NSColor(white: 1, alpha: 0.94) : NSColor(srgbRed: 0.06, green: 0.08, blue: 0.12, alpha: 0.90)
    text("Desktop 1", at: NSPoint(x: 150, y: crop.height - 30 + 10 * (1 - t)), size: 12,
         color: barInk.withAlphaComponent(0.95 * t), weight: .semibold)
    text("Desktop 2", at: NSPoint(x: 242, y: crop.height - 30 + 10 * (1 - t)), size: 12,
         color: barInk.withAlphaComponent(0.58 * t))

    let menuFade = 1 - t
    if menuFade > 0.01 {
        text("Sun 23:30", at: NSPoint(x: crop.width - 74, y: crop.height - 19), size: 12,
             color: barInk.withAlphaComponent(0.92 * menuFade))
        drawTinted(menuIcon, in: NSRect(x: crop.width - 104, y: crop.height - 21, width: 18, height: 18),
                   color: barInk.withAlphaComponent(0.94 * menuFade))
    }

    drawWindow(mix(windowA.desk, windowA.mc, t), dark: theme.dark, kind: 0)
    drawWindow(mix(windowB.desk, windowB.mc, t), dark: theme.dark, kind: 1)

    if f.hudAlpha > 0 {
        NSGraphicsContext.restoreGraphicsState()
        NSGraphicsContext.restoreGraphicsState()

        let hud = renderGlassHUDImage(f, dark: theme.dark, baseRep: rep)

        let outRep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(canvas.width * scale), pixelsHigh: Int(canvas.height * scale),
                                      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        outRep.size = canvas
        NSGraphicsContext.saveGraphicsState()
        let outCtx = NSGraphicsContext(bitmapImageRep: outRep)!
        NSGraphicsContext.current = outCtx
        outCtx.imageInterpolation = .high

        let bgImg = NSImage(size: canvas); bgImg.addRepresentation(rep)
        bgImg.draw(in: NSRect(origin: .zero, size: canvas))

        NSGraphicsContext.saveGraphicsState()
        screenPath.addClip()
        xf.concat()

        NSGraphicsContext.saveGraphicsState()
        let sh = NSShadow()
        sh.shadowColor = NSColor.black.withAlphaComponent((theme.dark ? 0.42 : 0.20) * f.hudAlpha)
        sh.shadowBlurRadius = 18; sh.shadowOffset = NSSize(width: 0, height: -5); sh.set()
        hud.draw(in: NSRect(origin: hudOrigin, size: hud.size), from: .zero, operation: .sourceOver, fraction: f.hudAlpha)
        NSGraphicsContext.restoreGraphicsState()

        if let r = f.ripple {
            NSColor(white: 1, alpha: 0.32).setFill()
            NSBezierPath(ovalIn: NSRect(x: r.x - 14, y: r.y - 14, width: 28, height: 28)).fill()
        }
        if let c = f.cursor {
            let arrow = NSCursor.arrow.image, hot = NSCursor.arrow.hotSpot
            arrow.draw(in: NSRect(x: c.x - hot.x, y: c.y - (arrow.size.height - hot.y), width: arrow.size.width, height: arrow.size.height))
            NSGraphicsContext.current = outCtx
        }
        NSGraphicsContext.restoreGraphicsState()

        NSColor(white: theme.dark ? 1 : 0, alpha: theme.dark ? 0.12 : 0.10).setStroke()
        let rim = NSBezierPath(roundedRect: screen.insetBy(dx: 0.5, dy: 0.5), xRadius: 12, yRadius: 12)
        rim.lineWidth = 1; rim.stroke()
        outCtx.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()
        return outRep.representation(using: .png, properties: [:])!
    }

    NSGraphicsContext.restoreGraphicsState()

    NSColor(white: theme.dark ? 1 : 0, alpha: theme.dark ? 0.12 : 0.10).setStroke()
    let rim = NSBezierPath(roundedRect: screen.insetBy(dx: 0.5, dy: 0.5), xRadius: 12, yRadius: 12)
    rim.lineWidth = 1; rim.stroke()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

// ---- the timeline ----
func onHUD(_ r: NSRect) -> NSPoint { NSPoint(x: hudOrigin.x + r.midX, y: hudOrigin.y + r.midY) }
var frames: [Frame] = []
var f = Frame()
f.duration = 0.95; frames.append(f)                                   // the desktop (showing new menu-bar glyph)
for i in 1...10 {                                                     // swipe up: Liquid Glass HUD fades in with MC
    f.mc = CGFloat(i) / 10; f.hudAlpha = f.mc; f.elapsed += 0.04; f.duration = 0.04; frames.append(f)
}
f.duration = 0.65; frames.append(f)
f.elapsed += 1; frames.append(f)
let start = NSPoint(x: 248, y: 122), play = onHUD(Layout.playRect), next = onHUD(Layout.nextRect)
let seekPt = NSPoint(x: hudOrigin.x + Layout.barRect.minX + Layout.barRect.width * 0.58, y: hudOrigin.y + Layout.barRect.midY)

for i in 1...8 {                                                      // pointer glides to pause droplet
    let k = ease(CGFloat(i) / 8)
    f.cursor = NSPoint(x: mix(start.x, play.x, k), y: mix(start.y, play.y, k)); f.duration = 0.035; frames.append(f)
}
f.pressed = .playpause; f.ripple = play; f.playing = false; f.duration = 0.12; frames.append(f)
f.pressed = .none; f.ripple = nil; f.duration = 0.75; frames.append(f)

for i in 1...5 {                                                      // then to next droplet
    let k = ease(CGFloat(i) / 5)
    f.cursor = NSPoint(x: mix(play.x, next.x, k), y: mix(play.y, next.y, k)); f.duration = 0.035; frames.append(f)
}
f.pressed = .next; f.ripple = next; f.track = 1; f.elapsed = 4; f.playing = true; f.duration = 0.12; frames.append(f)
f.pressed = .none; f.ripple = nil; f.duration = 0.55; frames.append(f)

for i in 1...6 {                                                      // then seeks on the bar (capsule lens blooms!)
    let k = ease(CGFloat(i) / 6)
    f.cursor = NSPoint(x: mix(next.x, seekPt.x, k), y: mix(next.y, seekPt.y, k)); f.duration = 0.035; frames.append(f)
}
f.pressed = .seek(0.58); f.ripple = seekPt; f.elapsed = 214 * 0.58; f.duration = 0.14; frames.append(f)
f.pressed = .none; f.ripple = nil; f.duration = 0.75; frames.append(f)
f.elapsed += 1; frames.append(f)
f.cursor = nil; f.duration = 0.25; frames.append(f)

for i in stride(from: 9, through: 0, by: -1) {                        // swipe down: fades out with Mission Control
    f.mc = CGFloat(i) / 10; f.hudAlpha = f.mc; f.elapsed += 0.04; f.duration = 0.04; frames.append(f)
}
f.duration = 0.85; frames.append(f)

for theme in themes {
    var list = ""
    for (i, frame) in frames.enumerated() {
        let name = String(format: "%@-%02d.png", theme.name, i)
        try! render(frame, theme: theme).write(to: URL(fileURLWithPath: out).appendingPathComponent(name))
        list += "file '\(name)'\nduration \(frame.duration)\n"
    }
    list += "file '\(String(format: "%@-%02d.png", theme.name, frames.count - 1))'\n"
    try! list.write(toFile: (out as NSString).appendingPathComponent("\(theme.name).txt"), atomically: true, encoding: .utf8)
}
print("wrote \(frames.count) frames per theme to \(out)")
