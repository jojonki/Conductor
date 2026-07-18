import AppKit
import Combine
import ScreenCaptureKit
import SwiftUI

@MainActor
final class BarModel: ObservableObject {
    enum BarSection {
        case visible, hidden
    }

    @Published private(set) var icons: [MenuBarIcon] = []
    @Published private(set) var isCollapsed = false
    @Published private(set) var isBusy = false
    @Published private(set) var accessibilityGranted = false
    @Published private(set) var screenRecordingGranted = false
    @Published private(set) var previews: [String: NSImage] = [:]
    @Published var statusMessage: String?

    weak var controller: StatusBarController?

    private static let collapsedDefaultsKey = "conductor.collapsed"

    var visibleIcons: [MenuBarIcon] { icons.filter { !$0.isHidden } }
    var hiddenIcons: [MenuBarIcon] { icons.filter { $0.isHidden } }

    func restoreCollapseState() {
        setCollapsed(UserDefaults.standard.bool(forKey: Self.collapsedDefaultsKey))
    }

    func setCollapsed(_ collapsed: Bool) {
        isCollapsed = collapsed
        UserDefaults.standard.set(collapsed, forKey: Self.collapsedDefaultsKey)
        controller?.applyCollapsed(collapsed)
    }

    func refresh() {
        accessibilityGranted = Permissions.accessibilityGranted
        screenRecordingGranted = Permissions.screenRecordingGranted
        icons = classify(MenuBarScanner.scan()).icons
        iconsFresh = true
    }

    /// Same as `refresh()` but runs the AX scan off the main thread.
    func refreshOffMain() async {
        accessibilityGranted = Permissions.accessibilityGranted
        screenRecordingGranted = Permissions.screenRecordingGranted
        let scanned = await Task.detached(priority: .userInitiated) {
            MenuBarScanner.scan()
        }.value
        icons = classify(scanned).icons
        iconsFresh = true
    }

    // MARK: - Show / hide

    func setHidden(_ icon: MenuBarIcon, hidden: Bool, variant: String? = nil) {
        guard icon.isMovable else {
            statusMessage = "macOS pins \(icon.appName) in place — it can't be hidden."
            return
        }
        runBarOperation(movingID: icon.id, variant: variant) { _, separator in
            hidden ? separator.minX - 8 : separator.maxX + 8
        }
    }

    // MARK: - Reordering (List onMove)

    func reorder(in section: BarSection, from source: IndexSet, to destination: Int) {
        guard let src = source.first else { return }
        let arr = section == .visible ? visibleIcons : hiddenIcons
        guard arr.indices.contains(src) else { return }
        let moving = arr[src]
        guard moving.isMovable else {
            statusMessage = "macOS pins \(moving.appName) in place — it can't be moved."
            return
        }

        var rest = arr
        rest.remove(at: src)
        let insertAt = min(max(0, destination > src ? destination - 1 : destination), rest.count)
        if insertAt == src { return }
        let leftID = insertAt > 0 ? rest[insertAt - 1].id : nil
        let rightID = insertAt < rest.count ? rest[insertAt].id : nil
        guard leftID != nil || rightID != nil else { return }

        runBarOperation(movingID: moving.id) { fresh, _ in
            let left = leftID.flatMap { id in fresh.first { $0.id == id } }
            let right = rightID.flatMap { id in fresh.first { $0.id == id } }
            if let l = left, let r = right { return (l.frame.maxX + r.frame.minX) / 2 }
            if let r = right { return r.frame.minX - 14 }
            if let l = left { return l.frame.maxX + 14 }
            return nil
        }
    }

    // MARK: - Permissions & previews

    func requestAccessibility() {
        if !Permissions.promptForAccessibilityIfNeeded() {
            Permissions.openAccessibilitySettings()
        }
        refresh()
    }

    func requestPreviews() {
        Permissions.requestScreenRecording()
        Permissions.openScreenRecordingSettings()
        statusMessage = "After granting Screen Recording, relaunch Conductor."
    }

    /// Captures live thumbnails of the actual menu bar items. AX gives no
    /// window IDs, so status item windows (all owned by Control Center on
    /// macOS 26) are matched to icons by x-position.
    func loadPreviews() async {
        guard Permissions.screenRecordingGranted else { return }
        guard let content = try? await SCShareableContent.excludingDesktopWindows(
            false, onScreenWindowsOnly: false
        ) else { return }

        let candidates = content.windows.filter { window in
            window.frame.height <= 60 && window.frame.minY < 60 && window.frame.width < 600
        }

        for icon in icons {
            guard previews[icon.id] == nil else { continue }
            guard let window = candidates.min(by: {
                abs($0.frame.midX - icon.frame.midX) < abs($1.frame.midX - icon.frame.midX)
            }), abs(window.frame.midX - icon.frame.midX) < 6 else { continue }

            let filter = SCContentFilter(desktopIndependentWindow: window)
            let config = SCStreamConfiguration()
            config.width = max(Int(window.frame.width) * 2, 2)
            config.height = max(Int(window.frame.height) * 2, 2)
            config.showsCursor = false
            guard let cgImage = try? await SCScreenshotManager.captureImage(
                contentFilter: filter, configuration: config
            ) else { continue }
            previews[icon.id] = NSImage(
                cgImage: cgImage,
                size: NSSize(width: window.frame.width, height: window.frame.height)
            )
        }
    }

    func quit() {
        NSApp.terminate(nil)
    }

    // MARK: - Internals

    /// Separator frame from the most recent scan, and whether `icons` still
    /// reflects the actual bar layout — both feed the fast path that skips
    /// the pre-move rescan.
    private var lastSeparator: CGRect?
    private var iconsFresh = false

    private func classify(_ result: MenuBarScanResult) -> (icons: [MenuBarIcon], separator: CGRect?) {
        var list = result.icons
        let separator = result.separatorFrame ?? controller?.separatorCGFrame()
        if let sep = separator {
            for i in list.indices {
                list[i].isHidden = list[i].frame.midX < sep.minX
            }
        }
        lastSeparator = separator
        return (list, separator)
    }

    /// Shared flow for every bar mutation: make sure the hidden zone is on
    /// screen, rescan, compute the drop point, ⌘-drag, then restore state.
    private func runBarOperation(
        movingID: String,
        variant: String? = nil,
        targetX: @escaping ([MenuBarIcon], CGRect) -> CGFloat?
    ) {
        guard Permissions.accessibilityGranted else {
            statusMessage = "Accessibility permission is required to move icons."
            requestAccessibility()
            return
        }
        guard !isBusy else { return }
        isBusy = true
        statusMessage = nil

        Task {
            defer { isBusy = false }
            let opStart = Date()
            var usedFastPath = false

            // One attempt against a given snapshot of the bar. nil = the icon
            // or separator is missing from the snapshot.
            func attempt(_ list: [MenuBarIcon], _ separator: CGRect?)
                async -> (moved: Bool, frame: CGRect, endX: CGFloat)? {
                guard let moving = list.first(where: { $0.id == movingID }),
                      let sep = separator,
                      let endX = targetX(list, sep) else { return nil }
                let frame = moving.frame
                let sourcePID = moving.pid
                let moved = await Task.detached(priority: .userInitiated) {
                    IconMover.moveItem(matching: frame, toX: endX, sourcePID: sourcePID,
                                       variant: variant ?? "sp")
                }.value
                return (moved, frame, endX)
            }

            // Targeted moves never expand the bar: items are grabbed by
            // window ID (visible on- or off-screen via the full window list)
            // and off-screen drop points are accepted, so collapsed and
            // expanded states behave identically.
            //
            // Fast path: reuse the last scan instead of a fresh one — the
            // mover verifies the frame against the live window list, so stale
            // positions just fall through to the rescan below.
            var result: (moved: Bool, frame: CGRect, endX: CGFloat)?
            if iconsFresh, lastSeparator != nil {
                usedFastPath = true
                result = await attempt(icons, lastSeparator)
            }
            if result?.moved != true {
                let scanned = await Task.detached(priority: .userInitiated) {
                    MenuBarScanner.scan(axTimeout: 0.05)
                }.value
                let (fresh, separator) = classify(scanned)
                result = await attempt(fresh, separator)
            }

            var expectedHidden: Bool?
            if let r = result {
                if r.moved {
                    // Update the UI immediately; the background rescan below
                    // reconciles exact frames and ordering.
                    iconsFresh = false
                    if let sep = lastSeparator {
                        expectedHidden = r.endX < sep.minX
                        if let i = icons.firstIndex(where: { $0.id == movingID }) {
                            icons[i].isHidden = expectedHidden!
                        }
                    }
                } else if variant == nil {
                    await legacyDragFallback(movingID: movingID, targetX: targetX)
                }
            } else {
                statusMessage = "Could not locate that icon anymore — refreshed the list."
            }

            dlog("BarModel: op done in \(Int(Date().timeIntervalSince(opStart) * 1000))ms moved=\(result?.moved == true) fastPath=\(usedFastPath)")
            isBusy = false
            // Reconcile in the background, once the bar has settled.
            await pause(0.05)
            if let expectedHidden {
                await reconcileAfterMove(movingID: movingID, expectedHidden: expectedHidden)
            } else {
                await refreshOffMain()
            }
        }
    }

    /// The bar re-lays out asynchronously after a move: the moved icon's AX
    /// frame and the separator's frame update at different moments, so a
    /// single early rescan can catch an inconsistent snapshot and classify
    /// the icon on the wrong side — which then sticks until a manual refresh.
    /// Keep the optimistic state published and only accept a scan that agrees
    /// with where the move put the icon; give up after ~1.2s and publish
    /// whatever the bar actually settled to.
    private func reconcileAfterMove(movingID: String, expectedHidden: Bool) async {
        for attempt in 1...6 {
            let scanned = await Task.detached(priority: .userInitiated) {
                MenuBarScanner.scan()
            }.value
            let (list, _) = classify(scanned)
            if let moved = list.first(where: { $0.id == movingID }),
               moved.isHidden == expectedHidden {
                icons = list
                iconsFresh = true
                return
            }
            dlog("BarModel: reconcile attempt \(attempt) — '\(movingID)' not on the \(expectedHidden ? "hidden" : "visible") side yet")
            await pause(0.2)
        }
        dlog("BarModel: reconcile gave up — publishing the settled scan for '\(movingID)'")
        await refreshOffMain()
    }

    /// Last resort when targeted events fail: a real HID-level ⌘-drag. Drags
    /// need on-screen coordinates, so the hidden zone is expanded around it.
    private func legacyDragFallback(
        movingID: String,
        targetX: ([MenuBarIcon], CGRect) -> CGFloat?
    ) async {
        dlog("BarModel: targeted move failed, falling back to commandDrag")
        let wasCollapsed = isCollapsed
        if wasCollapsed {
            controller?.applyCollapsed(false)
            _ = await Task.detached(priority: .userInitiated) {
                IconMover.waitForBarExpansion(timeoutMs: 300)
            }.value
            // Control Center's AX tree lags the real layout after expanding.
            await pause(0.25)
        }
        let scanned = await Task.detached(priority: .userInitiated) {
            MenuBarScanner.scan()
        }.value
        let (fresh, separator) = classify(scanned)
        if let moving = fresh.first(where: { $0.id == movingID }),
           let sep = separator,
           let endX = targetX(fresh, sep) {
            let start = CGPoint(x: moving.frame.midX, y: moving.frame.midY)
            let end = CGPoint(x: endX, y: moving.frame.midY)
            await Task.detached(priority: .userInitiated) {
                IconMover.commandDrag(from: start, to: end)
            }.value
            await pause(0.05)
        }
        if wasCollapsed {
            controller?.applyCollapsed(true)
        }
    }

    private func pause(_ seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }
}
