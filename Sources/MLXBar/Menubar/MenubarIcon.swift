// SPDX-License-Identifier: Apache-2.0
//
// The menu bar glyph: the same descending-bar mark as the app icon.
//
// Drawn at runtime rather than shipped as a PNG so it is resolution
// independent — NSImage's drawing handler is re-invoked per backing scale, so
// this is crisp on Retina and non-Retina without a @2x asset, and there is no
// asset catalog to compile (which is what lets the bundle stay a plain
// SwiftPM build with no .xcodeproj).
//
// `isTemplate = true` means macOS ignores the colour we draw and tints by the
// menu bar's own foreground, honouring alpha. That is what carries both the
// stepped mark (shorter bars at lower alpha) and the stopped state (the whole
// mark dimmed) correctly in light *and* dark menu bars, where a hand-picked
// grey would be wrong in one of them.
//
// Proportions are kept in sync with Scripts/make-icon.swift by hand — the
// script is a standalone `swift` file with no access to this module, and
// duplicating four numbers is cheaper than building a shared target for them.

import AppKit

/// `@MainActor` for the cache: it is only ever touched from
/// `MenubarController`, and without the annotation it is nonisolated mutable
/// global state that strict concurrency correctly rejects.
@MainActor
enum MenubarIcon {
    /// Standard macOS menu bar icon size.
    private static let size = NSSize(width: 18, height: 18)

    /// Same falling heights as the app icon.
    private static let barHeights: [CGFloat] = [1.00, 0.76, 0.54, 0.34]

    /// Cached — `refreshMenuState()` runs on every menu open and on a 5s
    /// timer, and re-rasterising on each pass would be wasteful for an image
    /// that only has two states.
    private static var cache: [Bool: NSImage] = [:]

    static func image(running: Bool) -> NSImage {
        if let cached = cache[running] { return cached }

        let image = NSImage(size: size, flipped: false) { rect in
            // Stopped is the same mark at reduced opacity, so the menu bar
            // reads "present but idle" rather than showing a different shape.
            let baseAlpha: CGFloat = running ? 1.0 : 0.50

            let markWidth = rect.width * 0.80
            let markHeight = rect.height * 0.66
            let box = NSRect(
                x: rect.midX - markWidth / 2,
                y: rect.midY - markHeight / 2,
                width: markWidth,
                height: markHeight
            )

            let count = CGFloat(barHeights.count)
            let gapRatio: CGFloat = 0.42
            let barWidth = box.width / (count + (count - 1) * gapRatio)
            let gap = barWidth * gapRatio

            for (index, fraction) in barHeights.enumerated() {
                let height = box.height * fraction
                let bar = NSRect(
                    x: box.minX + CGFloat(index) * (barWidth + gap),
                    y: box.minY,
                    width: barWidth,
                    height: height
                )
                // Cap radius never exceeds half the bar's own height, or the
                // shortest bar collapses into a circle.
                let radius = min(barWidth / 2, height / 2)
                // The two shorter bars are lighter, standing in for the app
                // icon's second emerald — the only way to express a two-tone
                // mark inside a single-tint template image.
                let alpha = baseAlpha * (index < 2 ? 1.0 : 0.55)
                NSColor.black.withAlphaComponent(alpha).setFill()
                NSBezierPath(roundedRect: bar, xRadius: radius, yRadius: radius).fill()
            }
            return true
        }

        image.isTemplate = true
        image.accessibilityDescription = running
            ? "mlx-bar — serving"
            : "mlx-bar — not serving"
        cache[running] = image
        return image
    }
}
