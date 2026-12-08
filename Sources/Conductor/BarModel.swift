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

    /// True on macOS 26 and earlier, where a wide separator status item pushes
    /// icons off screen. On macOS 27+, `MenuBarAgent` rejects wide separators,
    /// so Conductor hides icons natively via `MenuBarClientCore`.
    static let supportsSeparatorHiding: Bool =
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion < 27

    static let usesNativeHiding: Bool =
        !supportsSeparatorHiding && NativeMenuBarHider.isAvailable

    var supportsSeparatorHiding: Bool { Self.supportsSeparatorHiding }
    var usesNativeHiding: Bool { Self.usesNativeHiding }

    weak var controller: StatusBarController?
    var nativeHider: NativeMenuBarHider?

    private static let collapsedDefaultsKey = "conductor.collapsed"
    private static let hiddenRecordsDefaultsKey = "conductor.nativeHiddenItems"
    private static let legacyHiddenKeysDefaultsKey = "conductor.hiddenKeys"

    private var hiddenRecords: [HiddenItemRecord] = BarModel.loadHiddenRecords()
    private var hiddenTargets: Set<NativeHideTarget> {
        Set(hiddenRecords.map(\.target))
    }

    var visibleIcons: [MenuBarIcon] { icons.filter { !$0.isHidden } }
    var hiddenIcons: [MenuBarIcon] { icons.filter { $0.isHidden } }

    private static func loadHiddenRecords() -> [HiddenItemRecord] {
        // Clean up keys left by the retired overlay prototype.
        UserDefaults.standard.removeObject(forKey: legacyHiddenKeysDefaultsKey)
        guard let data = UserDefaults.standard.data(forKey: hiddenRecordsDefaultsKey),
              let decoded = try? JSONDecoder().decode([HiddenItemRecord].self, from: data)
        else { return [] }
        return decoded
    }

    private func saveHiddenRecords() {
        if let data = try? JSONEncoder().encode(hiddenRecords) {
            UserDefaults.standard.set(data, forKey: Self.hiddenRecordsDefaultsKey)
        }
    }

    func restoreCollapseState() {
        if Self.usesNativeHiding {
            let defaults = UserDefaults.standard
            let saved = defaults.object(forKey: Self.collapsedDefaultsKey) as? Bool ?? true
            setCollapsed(saved)
            Task { await refreshOffMain() }
        } else if Self.supportsSeparatorHiding {
            setCollapsed(UserDefaults.standard.bool(forKey: Self.collapsedDefaultsKey))
        } else {
            Task { await refreshOffMain() }
        }
    }

    func setCollapsed(_ collapsed: Bool) {
        isCollapsed = collapsed
        UserDefaults.standard.set(collapsed, forKey: Self.collapsedDefaultsKey)
        if Self.usesNativeHiding {
            applyNativeHiding()
            schedulePostHidingRefresh()
        } else if Self.supportsSeparatorHiding {
            controller?.applyCollapsed(collapsed)
        }
    }

    func refresh() {
        Task { await refreshOffMain() }
    }

    /// Runs the AX scan off the main thread so Conductor's own `AXExtrasMenuBar`
    /// can answer without deadlocking the main thread.
    func refreshOffMain() async {
        accessibilityGranted = Permissions.accessibilityGranted
        screenRecordingGranted = Permissions.screenRecordingGranted
        let scanned = await Task.detached(priority: .userInitiated) {
            MenuBarScanner.scan()
        }.value
        icons = classify(scanned).icons
        iconsFresh = true
        syncObservedBundles(from: scanned)
    }

    // MARK: - Show / hide

    func setHidden(_ icon: MenuBarIcon, hidden: Bool, variant: String? = nil) {
        if icon.isSelf {
            statusMessage = "Conductor always stays visible in the menu bar."
            return
        }

        if Self.usesNativeHiding {
            guard let target = icon.nativeHideTarget else {
                if icon.isUnlistedControlCenterExtra {
                    statusMessage = "macOS hides \(icon.appName) automatically while Hide is on — manage it in Menu Bar Settings."
                } else {
                    statusMessage = "macOS pins \(icon.appName) in place — it can't be hidden."
                }
                return
            }

            statusMessage = nil
            if hidden {
                let matchingCount = icons.filter { $0.nativeHideTarget == target }.count
                let record = HiddenItemRecord(
                    target: target,
                    appName: icon.appName,
                    detail: matchingCount > 1 ? nil : icon.detail,
                    axIdentifier: icon.axIdentifier,
                    bundleIdentifier: icon.ownerBundleIdentifier
                )
                hiddenRecords.removeAll { $0.target == target }
                hiddenRecords.append(record)
                if !isCollapsed {
                    isCollapsed = true
                    UserDefaults.standard.set(true, forKey: Self.collapsedDefaultsKey)
                }
            } else {
                hiddenRecords.removeAll { $0.target == target }
            }
            saveHiddenRecords()

            // Update UI immediately; a short delayed rescan then reconciles
            // live frames and restored system items.
            for i in icons.indices where icons[i].nativeHideTarget == target {
                icons[i].isHidden = hidden
            }
            if !hidden {
                icons.removeAll { $0.id == "hidden:\(target.storageKey)" }
            }

            applyNativeHiding()
            schedulePostHidingRefresh()
            dlog("BarModel: native \(hidden ? "hide" : "show") '\(icon.appName)' target='\(target.storageKey)' totalHidden=\(hiddenRecords.count)")
            return
        }

        guard Self.supportsSeparatorHiding else {
            statusMessage = "Native hiding is unavailable on this macOS version — use Menu Bar Settings."
            return
        }

        guard icon.isMovable else {
            statusMessage = "macOS pins \(icon.appName) in place — it can't be hidden."
            return
        }
        runBarOperation(movingID: icon.id, variant: variant) { _, separator in
            guard let separator else { return nil }
            return hidden ? separator.minX - 8 : separator.maxX + 8
        }
    }

    // MARK: - Reordering (List onMove)

    func reorderAll(from source: IndexSet, to destination: Int) {
        reorder(in: icons, from: source, to: destination)
    }

    func reorder(in section: BarSection, from source: IndexSet, to destination: Int) {
        let arr = section == .visible ? visibleIcons : hiddenIcons
        reorder(in: arr, from: source, to: destination)
    }

    private func reorder(in arr: [MenuBarIcon], from source: IndexSet, to destination: Int) {
        guard let src = source.first else { return }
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

    func openMenuBarSettings() {
        Permissions.openMenuBarSettings()
    }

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
    private var postHidingRefreshTask: Task<Void, Never>?

    private func observedBundleIDs(from scan: MenuBarScanResult? = nil) -> Set<String> {
        let source = scan?.icons ?? icons
        return Set(source.compactMap(\.ownerBundleIdentifier))
    }

    private func syncObservedBundles(from scan: MenuBarScanResult) {
        guard Self.usesNativeHiding else { return }
        nativeHider?.recordObservedBundles(observedBundleIDs(from: scan))
    }

    private func applyNativeHiding() {
        guard Self.usesNativeHiding else { return }
        nativeHider?.configure(
            enabled: isCollapsed,
            hiddenTargets: hiddenTargets,
            observedBundles: observedBundleIDs()
        )
    }

    private func schedulePostHidingRefresh() {
        postHidingRefreshTask?.cancel()
        postHidingRefreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled else { return }
            await self?.refreshOffMain()
        }
    }

    private func classify(_ result: MenuBarScanResult) -> (icons: [MenuBarIcon], separator: CGRect?) {
        var list = result.icons
        if Self.usesNativeHiding {
            let targets = hiddenTargets
            var matchedTargets: Set<NativeHideTarget> = []
            for i in list.indices {
                if let target = list[i].nativeHideTarget, targets.contains(target) {
                    list[i].isHidden = true
                    matchedTargets.insert(target)
                }
            }
            for record in hiddenRecords where !matchedTargets.contains(record.target) {
                list.append(MenuBarIcon.syntheticHidden(from: record))
            }
            lastSeparator = nil
            return (list, nil)
        }
        if !Self.supportsSeparatorHiding {
            lastSeparator = nil
            return (list, nil)
        }
        let separator = result.separatorFrame ?? controller?.separatorCGFrame()
        if let sep = separator {
            for i in list.indices {
                list[i].isHidden = list[i].frame.minX < sep.minX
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
        targetX: @escaping ([MenuBarIcon], CGRect?) -> CGFloat?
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
            // or target is missing from the snapshot.
            func attempt(_ list: [MenuBarIcon], _ separator: CGRect?)
                async -> (moved: Bool, frame: CGRect, endX: CGFloat)? {
                guard let moving = list.first(where: { $0.id == movingID }),
                      let endX = targetX(list, separator) else { return nil }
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
            let supportsTargetedMove = await Task.detached(priority: .userInitiated) {
                IconMover.hasStatusWindows()
            }.value

            var result: (moved: Bool, frame: CGRect, endX: CGFloat)?
            if supportsTargetedMove || variant != nil {
                if iconsFresh, !supportsSeparatorHiding || lastSeparator != nil {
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
            }

            var expectedHidden: Bool?
            var draggedFromX: CGFloat?
            if let r = result, r.moved {
                // Update the UI immediately; the background rescan below
                // reconciles exact frames and ordering.
                iconsFresh = false
                draggedFromX = r.frame.midX
                if let sep = lastSeparator {
                    expectedHidden = r.endX < sep.minX
                    if let i = icons.firstIndex(where: { $0.id == movingID }) {
                        icons[i].isHidden = expectedHidden!
                    }
                }
            } else if variant == nil {
                let fallback = await legacyDragFallback(
                    movingID: movingID,
                    supportsStatusWindows: supportsTargetedMove,
                    targetX: targetX
                )
                expectedHidden = fallback.expectedHidden
                draggedFromX = fallback.startX
                if let expectedHidden {
                    iconsFresh = false
                    if let i = icons.firstIndex(where: { $0.id == movingID }) {
                        icons[i].isHidden = expectedHidden
                    }
                } else if fallback.startX != nil {
                    iconsFresh = false
                } else if result == nil {
                    statusMessage = "Could not locate that icon anymore — refreshed the list."
                }
            } else if result == nil {
                statusMessage = "Could not locate that icon anymore — refreshed the list."
            }

            dlog("BarModel: op done in \(Int(Date().timeIntervalSince(opStart) * 1000))ms moved=\(result?.moved == true) fastPath=\(usedFastPath)")
            isBusy = false
            // Reconcile in the background, once the bar has settled.
            await pause(0.05)
            if expectedHidden != nil || draggedFromX != nil {
                await reconcileAfterMove(
                    movingID: movingID,
                    expectedHidden: expectedHidden,
                    fromX: draggedFromX
                )
            } else {
                await refreshOffMain()
            }
        }
    }

    /// The bar re-lays out asynchronously after a move: the moved icon's AX
    /// frame and the separator's frame update at different moments, so a
    /// single early rescan can catch an inconsistent snapshot. Wait for a scan
    /// that reflects the completed move; give up after ~1.2s and publish
    /// whatever the bar actually settled to.
    private func reconcileAfterMove(
        movingID: String,
        expectedHidden: Bool?,
        fromX: CGFloat?
    ) async {
        for attempt in 1...6 {
            let scanned = await Task.detached(priority: .userInitiated) {
                MenuBarScanner.scan()
            }.value
            let (list, _) = classify(scanned)
            if let moved = list.first(where: { $0.id == movingID }) {
                let hiddenMatches = expectedHidden.map { moved.isHidden == $0 } ?? true
                let positionChanged = fromX.map { abs(moved.frame.midX - $0) > 4 } ?? true
                if hiddenMatches && (expectedHidden != nil || positionChanged) {
                    icons = list
                    iconsFresh = true
                    return
                }
            }
            dlog("BarModel: reconcile attempt \(attempt) — '\(movingID)' has not settled yet")
            await pause(0.2)
        }
        dlog("BarModel: reconcile gave up — publishing the settled scan for '\(movingID)'")
        await refreshOffMain()
    }

    /// Last resort when targeted events fail (or on macOS 27+ where status
    /// items share MenuBarAgent's window): a real HID-level ⌘-drag.
    private func legacyDragFallback(
        movingID: String,
        supportsStatusWindows: Bool,
        targetX: ([MenuBarIcon], CGRect?) -> CGFloat?
    ) async -> (expectedHidden: Bool?, startX: CGFloat?) {
        dlog("BarModel: using commandDrag (statusWindows=\(supportsStatusWindows))")
        let wasCollapsed = Self.supportsSeparatorHiding && isCollapsed
        if wasCollapsed {
            controller?.applyCollapsed(false)
            if supportsStatusWindows {
                _ = await Task.detached(priority: .userInitiated) {
                    IconMover.waitForBarExpansion(timeoutMs: 300)
                }.value
            }
            await pause(0.25)
        }
        let scanned = await Task.detached(priority: .userInitiated) {
            MenuBarScanner.scan()
        }.value
        let (fresh, separator) = classify(scanned)
        var expectedHidden: Bool?
        var startX: CGFloat?
        if let moving = fresh.first(where: { $0.id == movingID }),
           let endX = targetX(fresh, separator) {
            let start = CGPoint(x: moving.frame.midX, y: moving.frame.midY)
            let end = CGPoint(x: endX, y: moving.frame.midY)
            startX = start.x
            dlog("BarModel: commandDrag '\(moving.appName)' from x=\(Int(start.x)) to x=\(Int(end.x))")
            await Task.detached(priority: .userInitiated) {
                IconMover.commandDrag(from: start, to: end)
            }.value
            if let sep = separator {
                expectedHidden = endX < sep.minX
            }
            await pause(0.05)
        }
        if wasCollapsed {
            controller?.applyCollapsed(true)
        }
        return (expectedHidden, startX)
    }

    private func pause(_ seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }
}
