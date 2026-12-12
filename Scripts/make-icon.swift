#!/usr/bin/env swift
// SPDX-License-Identifier: Apache-2.0
//
// make-icon.swift — render Resources/AppIcon.icns.
//
// The mark is a descending bar chart: four bars of falling height, the taller
// two solid and the shorter two lighter. It reads as precision stepping down —
// which is what mlx-optiq does, mixed-precision quantization — so the icon is
// *about* the thing the app controls.
//
// Deliberately NOT OptiQ's own mark. Their favicon is an italic serif Q, and a
// letterform is the distinctive, protectable part of an identity; reusing it
// would imply this app is theirs. Neither MIT (mlx-optiq) nor Apache-2.0
// (oMLX) grants trademark rights, so the callback here is thematic and
// palette-level only. Colours are not a trademark in this context, and the
// warm-paper/emerald pairing is what makes it read as a companion to OptiQ
// without borrowing its identity.
//
// Deliberately a build-time script, not a checked-in binary: a 1024px .icns is
// an opaque blob in a diff, and this way the design is reviewable as code.
//
// Run:  swift Scripts/make-icon.swift
// (Called automatically by Scripts/build.sh when AppIcon.icns is missing.)

import AppKit
import Foundation

// MARK: - Brand

/// Warm paper — `#f6f2ea` in the favicon, with `#efeadf` from the Lab palette
/// as the gradient's lower stop so the tile isn't a flat fill.
let paperTop = NSColor(srgbRed: 0xF6 / 255, green: 0xF2 / 255, blue: 0xEA / 255, alpha: 1)
let paperBottom = NSColor(srgbRed: 0xEF / 255, green: 0xEA / 255, blue: 0xDF / 255, alpha: 1)
/// Deep emerald — the favicon's `#03684c`.
let emerald = NSColor(srgbRed: 0x03 / 255, green: 0x68 / 255, blue: 0x4C / 255, alpha: 1)
/// The lighter emerald from the Lab palette, used only for the hairline rim.
let emeraldSoft = NSColor(srgbRed: 0x04 / 255, green: 0x8A / 255, blue: 0x64 / 255, alpha: 1)

// MARK: - Shape

/// Superellipse approximating Apple's continuous-corner tile. A plain
/// `roundedRect` has circular corners and reads subtly wrong next to native
/// icons in the Dock; n≈5 lands close to the real squircle.
func squirclePath(in rect: NSRect, n: CGFloat = 5) -> NSBezierPath {
    let path = NSBezierPath()
    let a = rect.width / 2, b = rect.height / 2
    let cx = rect.midX, cy = rect.midY
    let steps = 720

    for i in 0...steps {
        let t = CGFloat(i) / CGFloat(steps) * 2 * .pi
        let ct = cos(t), st = sin(t)
        // |x/a|^n + |y/b|^n = 1, parameterised so the sign follows the angle.
        let x = cx + a * pow(abs(ct), 2 / n) * (ct < 0 ? -1 : 1)
        let y = cy + b * pow(abs(st), 2 / n) * (st < 0 ? -1 : 1)
        if i == 0 { path.move(to: NSPoint(x: x, y: y)) } else { path.line(to: NSPoint(x: x, y: y)) }
    }
    path.close()
    return path
}

/// The mark: four bars on a shared baseline, heights stepping down.
///
/// Shared with the menu bar glyph (see MenubarIcon.swift), which draws the
/// same proportions in a single tint — so the two read as one identity.
/// Heights are fractions of the mark box; the last two are drawn in the
/// lighter emerald to carry the "fewer bits" idea.
let barHeights: [CGFloat] = [1.00, 0.76, 0.54, 0.34]

func drawBars(in box: NSRect, solid: NSColor, soft: NSColor) {
    let count = CGFloat(barHeights.count)
    // Gap is a fraction of bar width rather than of the box, so the rhythm
    // holds at every size instead of collapsing at 16px.
    let gapRatio: CGFloat = 0.42
    let barWidth = box.width / (count + (count - 1) * gapRatio)
    let gap = barWidth * gapRatio
    // Fully rounded caps, but never more than half the bar's own height or
    // the shortest bar turns into a circle.
    let radius = barWidth / 2

    for (index, fraction) in barHeights.enumerated() {
        let height = box.height * fraction
        let rect = NSRect(
            x: box.minX + CGFloat(index) * (barWidth + gap),
            y: box.minY,
            width: barWidth,
            height: height
        )
        let capped = min(radius, height / 2)
        let path = NSBezierPath(roundedRect: rect, xRadius: capped, yRadius: capped)
        (index < 2 ? solid : soft).setFill()
        path.fill()
    }
}

// MARK: - Draw

func drawIcon(size: CGFloat) -> NSBitmapImageRep {
    let px = Int(size)
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: px, pixelsHigh: px,
        bitsPerSample: 8, samplesPerPixel: 4,
        hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0
    ) else { fatalError("could not allocate \(px)px bitmap") }

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high

    // macOS tiles don't fill their canvas: the art sits in ~80% of the box so
    // the system's shadow and the Dock's spacing have room.
    let inset = size * 0.098
    let tile = NSRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
    let shape = squirclePath(in: tile)

    // Drop shadow, scaled with the icon so small sizes don't turn to mud.
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -size * 0.012),
        blur: size * 0.026,
        color: NSColor.black.withAlphaComponent(0.22).cgColor
    )
    paperTop.setFill()
    shape.fill()
    ctx.restoreGState()

    // Paper gradient.
    shape.addClip()
    NSGradient(starting: paperTop, ending: paperBottom)?
        .draw(in: tile, angle: -90)

    // Hairline rim: keeps the tile from dissolving into a light background in
    // Finder's list view. Omitted below 64px, where it just muddies the edge.
    if size >= 64 {
        let rim = squirclePath(in: tile.insetBy(dx: size * 0.004, dy: size * 0.004))
        rim.lineWidth = max(1, size * 0.006)
        emeraldSoft.withAlphaComponent(0.30).setStroke()
        rim.stroke()
    }
    // The mark sits slightly below the true midline: a bottom-aligned chart
    // centred exactly reads as high, because the eye weights the tall bar.
    let markWidth = tile.width * 0.54
    let markHeight = tile.height * 0.44
    let mark = NSRect(
        x: tile.midX - markWidth / 2,
        y: tile.midY - markHeight / 2 - tile.height * 0.015,
        width: markWidth,
        height: markHeight
    )
    drawBars(in: mark, solid: emerald, soft: emeraldSoft)
    NSGraphicsContext.current?.cgContext.resetClip()

    NSGraphicsContext.restoreGraphicsState()
    return rep
}

// MARK: - Emit

let root = URL(fileURLWithPath: CommandLine.arguments.first.map {
    URL(fileURLWithPath: $0).deletingLastPathComponent().deletingLastPathComponent().path
} ?? FileManager.default.currentDirectoryPath)

let resources = root.appendingPathComponent("Resources")
let iconset = resources.appendingPathComponent("AppIcon.iconset")

try? FileManager.default.removeItem(at: iconset)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

// The exact set `iconutil` expects.
let variants: [(name: String, size: CGFloat)] = [
    ("icon_16x16.png", 16),      ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),      ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),   ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),   ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),   ("icon_512x512@2x.png", 1024),
]

for variant in variants {
    let rep = drawIcon(size: variant.size)
    guard let data = rep.representation(using: .png, properties: [:]) else {
        fatalError("PNG encode failed for \(variant.name)")
    }
    try data.write(to: iconset.appendingPathComponent(variant.name))
}

// iconutil is the only supported way to build a .icns.
let convert = Process()
convert.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
convert.arguments = [
    "-c", "icns",
    iconset.path,
    "-o", resources.appendingPathComponent("AppIcon.icns").path,
]
try convert.run()
convert.waitUntilExit()
guard convert.terminationStatus == 0 else {
    fatalError("iconutil failed with status \(convert.terminationStatus)")
}

// The .iconset is an intermediate; the .icns is the artifact.
try? FileManager.default.removeItem(at: iconset)

print("wrote \(resources.appendingPathComponent("AppIcon.icns").path)")
