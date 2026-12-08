import AppKit
import SwiftUI

/// Owns the status items and the manager popover.
///
/// On macOS 26 and earlier, hiding works Hidden Bar-style: icons the user marks
/// as hidden are ⌘-dragged to the left of a separator item, and collapsing
/// stretches that separator to 10000 pt to push them off screen.
/// On macOS 27+, `MenuBarAgent` rejects oversized separators, so Conductor
/// omits the separator and hides individual icons natively via
/// `NativeMenuBarHider` (`MenuBarClientCore`).
@MainActor
final class StatusBarController: NSObject, NSPopoverDelegate {
    static let expandedLength: CGFloat = 12
    static let collapsedLength: CGFloat = 10000

    private let mainItem: NSStatusItem
    private let separatorItem: NSStatusItem?
    private let nativeHider: NativeMenuBarHider?
    private let popover = NSPopover()
    let model = BarModel()
    private var clickMonitor: Any?

    override init() {
        // Created right-to-left: the main button first so it stays rightmost,
        // then the separator (on macOS <=26) lands on its left.
        mainItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        separatorItem = BarModel.supportsSeparatorHiding
            ? NSStatusBar.system.statusItem(withLength: Self.expandedLength)
            : nil
        nativeHider = BarModel.usesNativeHiding ? NativeMenuBarHider() : nil
        super.init()

        model.controller = self
        model.nativeHider = nativeHider
        mainItem.autosaveName = "conductor-main"
        separatorItem?.autosaveName = "conductor-separator"

        if let button = mainItem.button {
            button.image = Self.mainIcon()
            button.imagePosition = .imageOnly
            button.imageScaling = .scaleProportionallyDown
            button.target = self
            button.action = #selector(mainButtonClicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.toolTip = "Conductor — manage menu bar icons"
        }
        if let button = separatorItem?.button {
            button.image = Self.separatorImage()
            button.target = self
            button.action = #selector(separatorClicked)
            button.toolTip = "Conductor separator — click to collapse/expand hidden icons"
        }

        popover.behavior = .applicationDefined
        popover.animates = false
        popover.delegate = self
        popover.contentViewController = NSHostingController(rootView: ManagerView(model: model))

        // On macOS 26, wait briefly before collapsing so launch geometry
        // settles; on macOS 27+, apply saved native hiding right away.
        let delay: TimeInterval = BarModel.usesNativeHiding ? 0.3 : 2.0
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.model.restoreCollapseState()
        }
    }

    func shutdown() {
        nativeHider?.invalidateAll()
    }

    // MARK: - Status item actions

    @objc private func mainButtonClicked() {
        if NSApp.currentEvent?.type == .rightMouseUp {
            showContextMenu()
            return
        }
        togglePopover()
    }

    @objc private func separatorClicked() {
        model.setCollapsed(!model.isCollapsed)
    }

    private func togglePopover() {
        if popover.isShown {
            popover.performClose(nil)
        } else if let button = mainItem.button {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .maxY)
            NSApp.activate(ignoringOtherApps: true)
            // macOS 26 anchors popovers to the status item's proxy window at
            // the wrong height — pin the top edge just below the menu bar.
            if let window = popover.contentViewController?.view.window {
                let screen = window.screen ?? NSScreen.main
                if let top = screen?.visibleFrame.maxY {
                    window.setFrameOrigin(NSPoint(x: window.frame.origin.x,
                                                  y: top - window.frame.height))
                }
            }
            Task {
                await model.refreshOffMain()
                await model.loadPreviews()
            }
        }
    }

    private func showContextMenu() {
        let menu = NSMenu()
        if BarModel.usesNativeHiding {
            let title = model.isCollapsed ? "Show Hidden Icons" : "Hide Selected Icons"
            menu.addItem(withTitle: title,
                         action: #selector(separatorClicked), keyEquivalent: "").target = self
            menu.addItem(withTitle: "Menu Bar Settings…",
                         action: #selector(openMenuBarSettings), keyEquivalent: "").target = self
        } else if BarModel.supportsSeparatorHiding {
            let title = model.isCollapsed ? "Expand Hidden Icons" : "Collapse Hidden Icons"
            menu.addItem(withTitle: title,
                         action: #selector(separatorClicked), keyEquivalent: "").target = self
        } else {
            menu.addItem(withTitle: "Menu Bar Settings…",
                         action: #selector(openMenuBarSettings), keyEquivalent: "").target = self
        }
        let loginItem = menu.addItem(withTitle: "Launch at Login",
                                     action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        loginItem.target = self
        loginItem.state = LoginItem.isEnabled ? .on : .off
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Conductor",
                     action: #selector(quit), keyEquivalent: "q").target = self

        mainItem.menu = menu
        mainItem.button?.performClick(nil)
        mainItem.menu = nil
    }

    @objc private func openMenuBarSettings() {
        model.openMenuBarSettings()
    }

    @objc private func toggleLaunchAtLogin() {
        if let error = LoginItem.setEnabled(!LoginItem.isEnabled) {
            model.statusMessage = error
        }
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    // MARK: - Collapse & geometry

    func applyCollapsed(_ collapsed: Bool) {
        separatorItem?.length = collapsed ? Self.collapsedLength : Self.expandedLength
    }

    /// Separator frame in global CoreGraphics coordinates (origin top-left).
    func separatorCGFrame() -> CGRect? {
        guard let window = separatorItem?.button?.window else { return nil }
        let frame = window.frame
        let primaryHeight = NSScreen.screens.first { $0.frame.origin == .zero }?.frame.height
            ?? NSScreen.main?.frame.height ?? 0
        return CGRect(x: frame.minX,
                      y: primaryHeight - frame.maxY,
                      width: frame.width,
                      height: frame.height)
    }

    // MARK: - NSPopoverDelegate

    func popoverWillShow(_ notification: Notification) {
        clickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                if !self.model.isBusy, self.popover.isShown {
                    self.popover.performClose(nil)
                }
            }
        }
    }

    func popoverDidClose(_ notification: Notification) {
        if let monitor = clickMonitor {
            NSEvent.removeMonitor(monitor)
            clickMonitor = nil
        }
    }

    // MARK: - Assets

    private static func mainIcon() -> NSImage {
        let image = Bundle.module.url(forResource: "MenuBarIcon", withExtension: "png")
            .flatMap(NSImage.init(contentsOf:))
            ?? NSImage(systemSymbolName: "menubar.rectangle",
                       accessibilityDescription: "Conductor")!

        // Keep one point of breathing room above and below in the menu bar.
        // The source silhouette reaches the bottom edge of its canvas, so at
        // 18 pt it appears lower than neighboring system status-item icons.
        image.size = NSSize(width: 16, height: 16)
        image.isTemplate = true
        image.accessibilityDescription = "Conductor"
        return image
    }

    private static func separatorImage() -> NSImage {
        let image = NSImage(size: NSSize(width: 8, height: 16), flipped: false) { _ in
            let bar = NSBezierPath(
                roundedRect: NSRect(x: 3.25, y: 1, width: 1.5, height: 14),
                xRadius: 0.75, yRadius: 0.75
            )
            NSColor.black.setFill()
            bar.fill()
            return true
        }
        image.isTemplate = true
        // The scanner identifies our separator in the AX tree by this label.
        image.accessibilityDescription = MenuBarScanner.separatorAXDescription
        return image
    }
}
