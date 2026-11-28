import AppKit
import SwiftUI

/// The menu bar item, drawn as one template image.
///
/// `MenuBarExtra` renders its label with the system menu-bar font and flattens any custom
/// layout to a single line, so two stacked rate lines cannot be expressed there. An
/// `NSStatusItem` lets the item paint the icon and both lines itself, and the panel moves into a
/// popover anchored to it.
@MainActor
final class MenuBarController: NSObject, NSPopoverDelegate {
    private let model: AppModel
    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    /// Inputs of the image currently on the status item, used to skip redundant redraws.
    private var lastImageKey: String?
    /// SF Symbols are expensive to resolve; the symbol changes only when the user picks another.
    private static var symbolImages: [String: NSImage] = [:]

    init(model: AppModel) {
        self.model = model
        super.init()
    }

    func start() {
        sync()
    }

    /// Follows the insertion toggle and repaints the rate lines when a drawn value changes.
    ///
    /// This used to run from a one-second timer. When the icon was hidden, the rates were off, or
    /// nothing was transferred, that timer woke the app every second to redraw an identical
    /// image. Observing the inputs replaces the poll with work that only happens on a change.
    private func sync() {
        observeInputs()
        // The kernel sampling only runs while something reads it; this is one of the consumers.
        model.vpn.runtime.setTrafficConsumer(
            .menuBarRates,
            active: model.showInMenuBar && model.menuBarTrafficEnabled
        )
        if model.showInMenuBar {
            if statusItem == nil { install() }
            updateButton()
        } else if let item = statusItem {
            popover?.performClose(nil)
            popover = nil
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
            lastImageKey = nil
        }
    }

    /// Re-arms after every change: `withObservationTracking` reports one change per registration.
    ///
    /// The reads are the subscription. `menuBarRates` and `isLowBattery` are computed, so the
    /// stored properties behind them (the kernel rates, the battery level) are what get watched.
    private func observeInputs() {
        withObservationTracking {
            _ = model.showInMenuBar
            _ = model.menuBarTrafficEnabled
            _ = model.menuBarHideWhenIdle
            _ = model.menuBarRates
            _ = model.isLowBattery
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.sync()
            }
        }
    }

    private func install() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(togglePopover)
        item.button?.imagePosition = .imageOnly
        item.button?.toolTip = "MacTools"
        statusItem = item
        // A freshly installed item has no image, so the key cache must not suppress the first draw.
        lastImageKey = nil
    }

    private func updateButton() {
        guard let button = statusItem?.button else { return }
        let rates = model.menuBarRates
        let batteryPercent = model.isLowBattery ? model.device.batteryPercent : nil
        // Rebuilding the image with unchanged content made AppKit re-layout the menu bar every
        // second, so skip the work unless one of the drawn values actually changed.
        let key = [
            model.menuBarSymbol,
            rates?.up ?? "",
            rates?.down ?? "",
            batteryPercent.map(String.init) ?? "-",
        ].joined(separator: "|")
        guard key != lastImageKey else { return }
        lastImageKey = key
        button.image = Self.makeImage(
            symbol: model.menuBarSymbol,
            up: rates?.up,
            down: rates?.down,
            batteryPercent: batteryPercent
        )
    }

    @objc private func togglePopover() {
        guard let button = statusItem?.button else { return }
        if popover?.isShown == true {
            popover?.performClose(nil)
            return
        }

        let controller = NSHostingController(
            rootView: MenuBarPanel(model: model)
        )
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = false
        popover.delegate = self
        popover.contentViewController = controller
        self.popover = popover

        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        NSApp.activate(ignoringOtherApps: true)
        model.vpn.runtime.setTrafficConsumer(.menuBarPanel, active: true)
    }

    /// Drops the panel once it closes so its SwiftUI body stops re-evaluating the live rates
    /// every second; the next open builds a fresh hosting controller.
    func popoverDidClose(_ notification: Notification) {
        popover = nil
        model.vpn.runtime.setTrafficConsumer(.menuBarPanel, active: false)
    }

    private static func symbolImage(_ name: String) -> NSImage? {
        if let cached = symbolImages[name] {
            return cached
        }
        let image = NSImage(systemSymbolName: name, accessibilityDescription: "MacTools")
        symbolImages[name] = image
        return image
    }

    /// Icon, two rate lines and the low-battery badge, drawn as one template image.
    private static func makeImage(
        symbol: String,
        up: String?,
        down: String?,
        batteryPercent: Int?
    ) -> NSImage? {
        let height: CGFloat = 18
        let iconSize: CGFloat = 14
        let gap: CGFloat = 3
        let font = NSFont.monospacedDigitSystemFont(ofSize: 8, weight: .medium)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.black,
        ]

        let upLine: NSString? = up.map { "\($0)↑" as NSString }
        let downLine: NSString? = down.map { "\($0)↓" as NSString }
        let textWidth = max(
            upLine?.size(withAttributes: attributes).width ?? 0,
            downLine?.size(withAttributes: attributes).width ?? 0
        )
        let showsText = upLine != nil && downLine != nil

        // A battery symbol is roughly twice as wide as it is tall. Drawing it into the square icon
        // slot stretched it into a blob that read as a full battery, so keep its own aspect ratio.
        // The badge only appears below 10%, where the level rounds to an empty cell.
        let battery: NSImage? = batteryPercent.flatMap {
            NSImage(systemSymbolName: "battery.0", accessibilityDescription: "电量低，剩余 \($0)%")
        }
        let batteryHeight: CGFloat = 11
        let batteryWidth: CGFloat = battery.map {
            batteryHeight * $0.size.width / max($0.size.height, 1)
        } ?? 0

        let width = iconSize
            + (showsText ? gap + textWidth : 0)
            + (battery != nil ? gap + batteryWidth : 0)
        guard width > 0 else { return nil }

        let icon = Self.symbolImage(symbol)
        let lineHeight = ceil(font.ascender - font.descender + font.leading)

        let image = NSImage(
            size: NSSize(width: ceil(width), height: height),
            flipped: false
        ) { _ in
            icon?.draw(in: NSRect(x: 0, y: (height - iconSize) / 2, width: iconSize, height: iconSize))

            if let upLine, let downLine {
                let top = (height - lineHeight * 2) / 2 + lineHeight
                upLine.draw(at: NSPoint(x: iconSize + gap, y: top), withAttributes: attributes)
                downLine.draw(
                    at: NSPoint(x: iconSize + gap, y: top - lineHeight),
                    withAttributes: attributes
                )
            }

            if let battery {
                battery.draw(
                    in: NSRect(
                        x: ceil(width) - batteryWidth,
                        y: (height - batteryHeight) / 2,
                        width: batteryWidth,
                        height: batteryHeight
                    )
                )
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}