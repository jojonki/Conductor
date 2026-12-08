import AppKit
import ObjectiveC

/// Identifies how macOS 27's `MenuBarAgent` filters a status item when an
/// `MBAssessmentModeAssertion` is active.
enum NativeHideTarget: Hashable, Codable {
    /// One of the 11 `MBSystemItemIdentifier` enum cases recognized by
    /// `MenuBarAgent` (0=battery, 1=bluetooth, 2=clock, 3=displays,
    /// 4=keyboard, 5=volume, 6=wifi, 7=addNewBentoBoxButton,
    /// 8=primaryBentoBox, 9=bentoBox, 10=screenMirroring).
    case systemItem(Int)
    /// Exact-case bundle identifier matched against `allowedBundleIdentifiers`.
    case bundleIdentifier(String)

    var storageKey: String {
        switch self {
        case .systemItem(let raw):
            return "sys:\(raw)"
        case .bundleIdentifier(let bundleID):
            return "bundle:\(bundleID)"
        }
    }

    init?(storageKey: String) {
        if storageKey.hasPrefix("sys:"),
           let raw = Int(storageKey.dropFirst(4)) {
            self = .systemItem(raw)
        } else if storageKey.hasPrefix("bundle:") {
            let id = String(storageKey.dropFirst(7))
            guard !id.isEmpty else { return nil }
            self = .bundleIdentifier(id)
        } else {
            return nil
        }
    }
}

/// Metadata persisted for a natively hidden item so it stays listed in
/// Conductor's "Hidden" section (and remains restorable with one click) even
/// after `MenuBarAgent` removes it from `AXExtrasMenuBar`.
struct HiddenItemRecord: Codable, Equatable {
    let target: NativeHideTarget
    let appName: String
    let detail: String?
    let axIdentifier: String?
    let bundleIdentifier: String?
}

/// Natively hides menu bar items on macOS 27+ through `MenuBarClientCore`'s
/// `MBAssessmentModeAssertion` / `MBAssessmentModeConfiguration`.
///
/// Unlike overlay covers or oversized spacer items, `MenuBarAgent` removes
/// disallowed items directly from the menu bar layout and reflows the remaining
/// icons natively — so resolution changes, notch displays, and dynamic privacy
/// indicators (mic/camera) stay crisp and aligned.
///
/// Loaded dynamically at runtime (`dlopen` + `NSClassFromString`) so Conductor
/// fails soft if Apple renames or removes these private classes in a future OS.
@MainActor
final class NativeMenuBarHider {
    /// All 11 `MBSystemItemIdentifier` raw values recognized by `MenuBarAgent`.
    nonisolated static let allSystemItemIDs: [Int] = Array(0...10)

    /// System items that must remain allowed so the user can always reach
    /// Control Center and the Clock.
    nonisolated static let alwaysAllowedSystemItemIDs: Set<Int> = [2, 7, 8, 9]

    /// Essential Apple background menu-bar agents that may not appear in
    /// `NSWorkspace.shared.runningApplications` (or may launch on demand).
    private static let builtInAlwaysKnownBundles: Set<String> = [
        "com.apple.TextInputMenuAgent",
        "com.apple.weather",
        "com.apple.weather.menu",
        "com.apple.campo",
        "com.apple.Spotlight",
        "com.apple.Siri",
        "com.apple.controlcenter",
        "com.apple.MenuBarAgent",
        "com.apple.SystemUIServer",
        "com.apple.AirPlayUIAgent",
        "com.apple.WiFiAgent",
        "com.apple.BluetoothUIServer",
        "com.apple.ScriptMonitor",
        "com.apple.screensharing.agent",
        "com.apple.universalcontrol",
        "com.apple.ContinuityCaptureAgent",
        "com.apple.accessibility.universalAccessAuthWarn",
    ]

    private struct RuntimeBridge {
        typealias InitConfigIMP = @convention(c) (AnyObject, Selector, NSArray, NSArray) -> AnyObject
        typealias ActivateIMP = @convention(c) (AnyObject, Selector, AnyObject, @escaping @convention(block) (NSError?) -> Void) -> Void

        let configClass: NSObject.Type
        let assertionClass: NSObject.Type
        let initConfigSelector: Selector
        let activateSelector: Selector
        let invalidateSelector: Selector
        let initConfigIMP: InitConfigIMP
        let activateIMP: ActivateIMP

        static let shared: RuntimeBridge? = {
            let path = "/System/Library/PrivateFrameworks/MenuBarClientCore.framework/Versions/A/MenuBarClientCore"
            guard dlopen(path, RTLD_NOW) != nil else {
                dlog("NativeMenuBarHider: failed to dlopen MenuBarClientCore")
                return nil
            }
            guard let configClass = NSClassFromString("MBAssessmentModeConfiguration") as? NSObject.Type,
                  let assertionClass = NSClassFromString("MBAssessmentModeAssertion") as? NSObject.Type
            else {
                dlog("NativeMenuBarHider: MBAssessmentMode classes unavailable")
                return nil
            }

            let initConfigSel = NSSelectorFromString("initWithAllowedSystemItems:allowedBundleIdentifiers:")
            let activateSel = NSSelectorFromString("activateWithConfiguration:completionHandler:")
            let invalidateSel = NSSelectorFromString("invalidate")

            guard configClass.instancesRespond(to: initConfigSel),
                  assertionClass.instancesRespond(to: activateSel),
                  assertionClass.instancesRespond(to: invalidateSel),
                  let initRaw = class_getMethodImplementation(configClass, initConfigSel),
                  let actRaw = class_getMethodImplementation(assertionClass, activateSel)
            else {
                dlog("NativeMenuBarHider: expected MBAssessmentMode selectors missing")
                return nil
            }

            return RuntimeBridge(
                configClass: configClass,
                assertionClass: assertionClass,
                initConfigSelector: initConfigSel,
                activateSelector: activateSel,
                invalidateSelector: invalidateSel,
                initConfigIMP: unsafeBitCast(initRaw, to: InitConfigIMP.self),
                activateIMP: unsafeBitCast(actRaw, to: ActivateIMP.self)
            )
        }()

        func makeConfiguration(allowedSystemItems: [Int], allowedBundleIdentifiers: [String]) -> AnyObject {
            let allocObj = configClass.perform(NSSelectorFromString("alloc")).takeUnretainedValue()
            let sysArray = allowedSystemItems.map { NSNumber(value: $0) } as NSArray
            let bundleArray = allowedBundleIdentifiers as NSArray
            return initConfigIMP(allocObj, initConfigSelector, sysArray, bundleArray)
        }

        func makeAssertion() -> AnyObject {
            assertionClass.init()
        }

        func activate(_ assertion: AnyObject, configuration: AnyObject, completion: @escaping (NSError?) -> Void) {
            activateIMP(assertion, activateSelector, configuration) { error in
                completion(error)
            }
        }

        func invalidate(_ assertion: AnyObject) {
            _ = (assertion as AnyObject).perform(invalidateSelector)
        }
    }

    static var isAvailable: Bool {
        RuntimeBridge.shared != nil
    }

    /// True while an assertion is currently held with `MenuBarAgent`.
    private(set) var isAssertionActive = false

    private var activeAssertion: AnyObject?
    private var lastAppliedSystemItems: [Int]?
    private var lastAppliedBundles: Set<String>?
    private var generation: UInt64 = 0

    private var isEnabled = false
    private var isTemporarilySuspended = false
    private var hiddenTargets: Set<NativeHideTarget> = []
    private var observedBundleIDs: Set<String> = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var debounceTask: Task<Void, Never>?

    init() {
        installWorkspaceObservers()
    }

    deinit {
        for observer in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
    }

    /// Updates the desired hiding policy and applies/invalidates the native
    /// `MenuBarAgent` assertion accordingly.
    func configure(
        enabled: Bool,
        hiddenTargets: Set<NativeHideTarget>,
        observedBundles: Set<String> = []
    ) {
        self.isEnabled = enabled
        self.hiddenTargets = hiddenTargets
        if !observedBundles.isEmpty {
            self.observedBundleIDs.formUnion(observedBundles)
        }
        applyNow()
    }

    /// Updates the set of bundle identifiers seen in a fresh AX scan so any
    /// newly discovered menu bar agent is kept in the allow-list.
    func recordObservedBundles(_ bundles: Set<String>) {
        let added = bundles.subtracting(observedBundleIDs)
        guard !added.isEmpty else { return }
        observedBundleIDs.formUnion(added)
        if isAssertionActive {
            scheduleApply()
        }
    }

    /// Temporarily suspends the assertion (e.g. while performing a ⌘-drag
    /// reorder) and restores it when resumed.
    func setTemporarilySuspended(_ suspended: Bool) {
        guard isTemporarilySuspended != suspended else { return }
        isTemporarilySuspended = suspended
        applyNow()
    }

    /// Releases any active assertion immediately (e.g. on app termination).
    func invalidateAll() {
        debounceTask?.cancel()
        debounceTask = nil
        generation &+= 1
        if let bridge = RuntimeBridge.shared, let current = activeAssertion {
            bridge.invalidate(current)
            dlog("NativeMenuBarHider: invalidated assertion")
        }
        activeAssertion = nil
        lastAppliedSystemItems = nil
        lastAppliedBundles = nil
        isAssertionActive = false
    }

    // MARK: - Internals

    private func installWorkspaceObservers() {
        let center = NSWorkspace.shared.notificationCenter
        let launchObserver = center.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let bundleID = app?.bundleIdentifier
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let bundleID {
                    self.observedBundleIDs.insert(bundleID)
                }
                if self.shouldHoldAssertion {
                    self.scheduleApply()
                }
            }
        }
        let terminateObserver = center.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.shouldHoldAssertion else { return }
                self.scheduleApply()
            }
        }
        workspaceObservers = [launchObserver, terminateObserver]
    }

    private var shouldHoldAssertion: Bool {
        isEnabled && !isTemporarilySuspended && !hiddenTargets.isEmpty
    }

    private func scheduleApply() {
        debounceTask?.cancel()
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled else { return }
            self?.applyNow()
        }
    }

    private func applyNow() {
        debounceTask?.cancel()
        debounceTask = nil

        guard shouldHoldAssertion else {
            invalidateAll()
            return
        }

        guard let bridge = RuntimeBridge.shared else {
            dlog("NativeMenuBarHider: unavailable, cannot hide")
            return
        }

        let hiddenSysIDs = Set(hiddenTargets.compactMap { target -> Int? in
            if case .systemItem(let raw) = target { return raw }
            return nil
        }).subtracting(Self.alwaysAllowedSystemItemIDs)

        let hiddenBundleIDs = Set(hiddenTargets.compactMap { target -> String? in
            if case .bundleIdentifier(let id) = target { return id }
            return nil
        })

        let allowedSystemItems = Self.allSystemItemIDs.filter { !hiddenSysIDs.contains($0) }

        var allowedBundles = Self.builtInAlwaysKnownBundles
        allowedBundles.formUnion(observedBundleIDs)
        for app in NSWorkspace.shared.runningApplications {
            if let bid = app.bundleIdentifier, !bid.isEmpty {
                allowedBundles.insert(bid)
            }
        }
        // Remove hidden bundle IDs (case-insensitive check for safety, while
        // preserving exact-case entries for everything allowed).
        let hiddenLower = Set(hiddenBundleIDs.map { $0.lowercased() })
        allowedBundles = allowedBundles.filter { !hiddenLower.contains($0.lowercased()) }

        // Always keep Conductor itself visible so the user can never lose the
        // control icon.
        if let selfBundleID = Bundle.main.bundleIdentifier {
            allowedBundles.insert(selfBundleID)
        }

        // Skip redundant XPC updates when the allow-list hasn't changed.
        if isAssertionActive,
           lastAppliedSystemItems == allowedSystemItems,
           lastAppliedBundles == allowedBundles {
            return
        }

        generation &+= 1
        let myGen = generation
        let previousAssertion = activeAssertion

        let config = bridge.makeConfiguration(
            allowedSystemItems: allowedSystemItems,
            allowedBundleIdentifiers: Array(allowedBundles).sorted()
        )
        let newAssertion = bridge.makeAssertion()

        // Activate the replacement assertion before invalidating the previous
        // one so transitions happen with zero flicker.
        bridge.activate(newAssertion, configuration: config) { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self else {
                    bridge.invalidate(newAssertion)
                    return
                }
                guard self.generation == myGen else {
                    bridge.invalidate(newAssertion)
                    return
                }
                if let error {
                    dlog("NativeMenuBarHider: activation error: \(error)")
                    bridge.invalidate(newAssertion)
                    return
                }
                self.activeAssertion = newAssertion
                self.lastAppliedSystemItems = allowedSystemItems
                self.lastAppliedBundles = allowedBundles
                self.isAssertionActive = true
                if let previousAssertion {
                    bridge.invalidate(previousAssertion)
                }
                dlog("NativeMenuBarHider: active hiddenSys=\(hiddenSysIDs.sorted()) hiddenBundles=\(hiddenBundleIDs.sorted()) allowedBundles=\(allowedBundles.count)")
            }
        }
    }
}
