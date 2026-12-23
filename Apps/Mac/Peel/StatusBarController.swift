import AppKit
import SwiftUI

/// Peel's macOS menu bar status item (top-right, next to the system icons):
/// a small monochrome Peel spiral that adapts to dark and light menu bars,
/// with a blue dot (`Theme.accent`) in the bottom-right when unread messages
/// await (badge > 0). Clicking it activates Peel and brings the main window to
/// the front.
@MainActor
final class StatusBarController: NSObject {
    static let shared = StatusBarController()

    private static let iconSize = NSSize(width: 18, height: 18)
    private static let strokeWidth: CGFloat = 1.6
    private static let dotDiameter: CGFloat = 6
    private static let dotInset: CGFloat = 0.5

    private var statusItem: NSStatusItem?
    private var hasUnread = false

    /// Opens or focuses the main window (`MainWindow`), wired from `RootView`.
    var openMainWindow: (@MainActor () -> Void)?

    /// Installs the menu bar item once; no-op in offscreen check mode.
    func start() {
        guard !Offscreen.isOn, statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.target = self
            button.action = #selector(clicked)
            button.toolTip = "Peel"
            button.setAccessibilityLabel("Peel")
        }
        statusItem = item
        updateIcon()
    }

    /// Shows or hides the unread dot on the menu bar icon.
    func setUnread(_ unread: Bool) {
        guard unread != hasUnread else { return }
        hasUnread = unread
        updateIcon()
    }

    private func updateIcon() {
        guard let button = statusItem?.button else { return }
        button.image = Self.makeIcon(hasUnread: hasUnread)
        button.setAccessibilityValue(hasUnread ? String(localized: "Unread messages") : nil)
    }

    @objc private func clicked() {
        NSApp.activate(ignoringOtherApps: true)
        if let openMainWindow {
            openMainWindow()
        } else if let window = NSApp.windows.first(where: { !($0 is NSPanel) && $0.canBecomeMain }) {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        }
    }

    /// Monochrome Peel spiral (`PeelGlyph`), optionally overlaid with a blue
    /// unread dot (`Theme.accent`) in the bottom-right corner. Uses a template
    /// image when there is no dot so macOS handles tinting natively; when the
    /// dot is shown, resolves dark vs light menu bar appearance dynamically in
    /// the drawing handler so the spiral stays white on dark menu bars and
    /// black on light.
    private static func makeIcon(hasUnread: Bool) -> NSImage {
        let size = iconSize
        let glyphPath = PeelGlyph().path(in: CGRect(origin: .zero, size: size)).cgPath
        let strokeWidth = self.strokeWidth
        let dotDiameter = self.dotDiameter
        let dotInset = self.dotInset
        let dotColor = NSColor(Theme.accent)

        let image = NSImage(size: size, flipped: true) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }

            let strokeColor: CGColor
            if hasUnread {
                let match = NSAppearance.currentDrawing().bestMatch(
                    from: [.darkAqua, .vibrantDark, .aqua, .vibrantLight]
                )
                let isDark = match == .darkAqua || match == .vibrantDark
                strokeColor = (isDark ? NSColor.white : NSColor.black).cgColor
            } else {
                strokeColor = NSColor.black.cgColor
            }

            ctx.saveGState()
            ctx.addPath(glyphPath)
            ctx.setStrokeColor(strokeColor)
            ctx.setLineWidth(strokeWidth)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.strokePath()
            ctx.restoreGState()

            if hasUnread {
                let dotRect = CGRect(
                    x: rect.maxX - dotDiameter - dotInset,
                    y: rect.maxY - dotDiameter - dotInset,
                    width: dotDiameter,
                    height: dotDiameter
                )
                ctx.saveGState()
                ctx.setFillColor(dotColor.cgColor)
                ctx.fillEllipse(in: dotRect)
                ctx.restoreGState()
            }

            return true
        }
        image.isTemplate = !hasUnread
        return image
    }
}
