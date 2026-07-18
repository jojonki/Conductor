import AppKit
import ApplicationServices

/// One third-party icon (status item) living in the menu bar.
struct MenuBarIcon: Identifiable, Equatable {
    let id: String
    let pid: pid_t
    let appName: String
    /// Accessibility identifier of the status item. Unlike its displayed
    /// name, this remains stable when the system language changes.
    let axIdentifier: String?
    /// Bundle identifier of the process exposing the status item.
    let ownerBundleIdentifier: String?
    /// Frame in global CoreGraphics coordinates (origin top-left).
    let frame: CGRect
    /// False for items the window server pins in place (Control Center,
    /// Clock) — even a real ⌘-drag cannot move them, so hiding is impossible.
    let isMovable: Bool
    /// True when the item sits left of Conductor's separator (the hidden zone).
    var isHidden: Bool

    static func == (lhs: MenuBarIcon, rhs: MenuBarIcon) -> Bool {
        lhs.id == rhs.id && lhs.frame == rhs.frame && lhs.isHidden == rhs.isHidden
    }

    var appIcon: NSImage? {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return nil }

        // Menu bar helpers are often bare executables or nested Helper.app
        // bundles. Their NSRunningApplication icon is commonly the generic
        // executable icon, so prefer the outer containing application.
        if let applicationURL = Self.containingApplicationURL(
            from: app.executableURL ?? app.bundleURL
        ) {
            return NSWorkspace.shared.icon(forFile: applicationURL.path)
        }
        return app.icon
    }

    /// A functional icon for Apple's built-in menu extras. Most of these are
    /// exposed by the same Control Center process, whose application icon is
    /// not representative of the individual Wi-Fi, Battery, Focus, etc. item.
    var systemItemIcon: NSImage? {
        guard Self.systemMenuExtraBundleIdentifiers.contains(ownerBundleIdentifier ?? "")
                || (axIdentifier?.hasPrefix("com.apple.menuextra.") == true),
              let image = Self.systemItemIcon(
                identifier: axIdentifier?.lowercased() ?? "",
                name: appName.lowercased()
              )
        else { return nil }

        // Work on a copy because named AppKit images may be shared globally.
        let copy = image.copy() as? NSImage ?? image
        copy.isTemplate = true
        return copy
    }

    private static let systemMenuExtraBundleIdentifiers: Set<String> = [
        "com.apple.controlcenter",
        "com.apple.systemuiserver",
        "com.apple.textinputmenuagent",
    ]

    private static func containingApplicationURL(from url: URL?) -> URL? {
        guard var candidate = url?.standardizedFileURL else { return nil }
        var applicationURL: URL?

        while candidate.path != "/" {
            if candidate.pathExtension.lowercased() == "app" {
                // Keep walking so nested Electron-style Helper.app bundles
                // resolve to the user-facing outer application.
                applicationURL = candidate
            }
            candidate.deleteLastPathComponent()
        }
        return applicationURL
    }

    private static func systemItemIcon(identifier: String, name: String) -> NSImage? {
        let key = identifier + " " + name

        // Bluetooth has an AppKit template image but no Bluetooth SF Symbol.
        if key.contains("bluetooth") {
            return NSImage(named: NSImage.Name("NSBluetoothTemplate"))
        }

        let symbolName: String?
        switch key {
        case let value where value.contains("airport") || value.contains("wi-fi")
            || value.contains("wifi") || value.contains("wi‑fi"):
            symbolName = "wifi"
        case let value where value.contains("focus") || value.contains("do not disturb")
            || value.contains("集中モード") || value.contains("おやすみモード"):
            symbolName = "moon.fill"
        case let value where value.contains("battery") || value.contains("バッテリー"):
            symbolName = "battery.100"
        case let value where value.contains("controlcenter") || value.contains("control center")
            || value.contains("コントロールセンター"):
            symbolName = "switch.2"
        case let value where value.contains("volume") || value.contains("sound")
            || value.contains("サウンド") || value.contains("音量"):
            symbolName = "speaker.wave.2.fill"
        case let value where value.contains("nowplaying") || value.contains("now playing")
            || value.contains("再生中"):
            symbolName = "play.fill"
        case let value where value.contains("screenmirroring") || value.contains("screen mirroring")
            || value.contains("display") || value.contains("画面ミラーリング"):
            symbolName = "rectangle.on.rectangle"
        case let value where value.contains("vpn"):
            symbolName = "lock.shield"
        case let value where value.contains("user") || value.contains("ユーザ"):
            symbolName = "person.crop.circle"
        case let value where value.contains("clock") || value.contains("時計"):
            symbolName = "clock"
        case let value where value.contains("siri"):
            symbolName = "siri"
        case let value where value.contains("timemachine") || value.contains("time machine"):
            symbolName = "clock.arrow.circlepath"
        case let value where value.contains("eject") || value.contains("取り出"):
            symbolName = "eject.fill"
        case let value where value.contains("keyboard") || value.contains("inputmenu")
            || value.contains("textinput") || value.contains("キーボード")
            || value.contains("入力メニュー") || name == "abc":
            symbolName = name == "abc" ? "textformat.abc" : "keyboard"
        case let value where value.contains("accessibility") || value.contains("アクセシビリティ"):
            symbolName = "accessibility"
        default:
            symbolName = nil
        }

        guard let symbolName else { return nil }
        return NSImage(systemSymbolName: symbolName, accessibilityDescription: name)
    }
}

struct MenuBarScanResult {
    var icons: [MenuBarIcon] = []
    /// Conductor's separator item frame (CG coordinates), from the same AX
    /// snapshot as the icons — the in-process window frame is unreliable on
    /// macOS 26, where the menu bar is laid out by Control Center.
    var separatorFrame: CGRect?
    var mainButtonFrame: CGRect?
}

/// Enumerates menu bar status items through the Accessibility API: every app
/// exposes its items via the `AXExtrasMenuBar` attribute with real names and
/// positions. (On macOS 26 the CG window list attributes every status item to
/// Control Center, so it can't be used for app attribution.)
enum MenuBarScanner {
    static let separatorAXDescription = "Conductor Separator"
    static let mainButtonAXDescription = "Conductor"

    /// System items macOS pins in place; identified by AXIdentifier so the
    /// check is locale-independent.
    private static let pinnedIdentifiers: Set<String> = [
        "com.apple.menuextra.controlcenter",
        "com.apple.menuextra.clock",
    ]

    /// `axTimeout` bounds how long unresponsive processes can stall the scan;
    /// pre-move scans use a tighter value than full refreshes.
    static func scan(axTimeout: Float = 0.1) -> MenuBarScanResult {
        var result = MenuBarScanResult()
        guard AXIsProcessTrusted() else { return result }

        let myPid = NSRunningApplication.current.processIdentifier
        let apps = NSWorkspace.shared.runningApplications
        let lock = NSLock()

        // Most processes don't respond to AX and only fail after the
        // messaging timeout. concurrentPerform only runs core-count wide, so
        // unresponsive apps serialize into whole seconds — fan out on a
        // concurrent queue instead so the timeouts overlap.
        let group = DispatchGroup()
        let queue = DispatchQueue(label: "conductor.scan", attributes: .concurrent)
        for app in apps {
            queue.async(group: group) {
                let partial = scanApp(app, myPid: myPid, axTimeout: axTimeout)
                guard partial.icons.isEmpty == false
                    || partial.separatorFrame != nil
                    || partial.mainButtonFrame != nil
                else { return }
                lock.lock()
                result.icons.append(contentsOf: partial.icons)
                result.separatorFrame = result.separatorFrame ?? partial.separatorFrame
                result.mainButtonFrame = result.mainButtonFrame ?? partial.mainButtonFrame
                lock.unlock()
            }
        }
        group.wait()

        result.icons.sort { $0.frame.minX < $1.frame.minX }
        return result
    }

    private static func scanApp(_ app: NSRunningApplication, myPid: pid_t,
                                axTimeout: Float) -> MenuBarScanResult {
        var result = MenuBarScanResult()
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, axTimeout)

        var extrasRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            appElement, "AXExtrasMenuBar" as CFString, &extrasRef
        ) == .success, let extras = extrasRef, CFGetTypeID(extras) == AXUIElementGetTypeID()
        else { return result }

        var childrenRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            extras as! AXUIElement, kAXChildrenAttribute as CFString, &childrenRef
        ) == .success, let children = childrenRef as? [AXUIElement]
        else { return result }

        var seenNames: [String: Int] = [:]
        for item in children {
            guard let frame = frame(of: item), frame.width > 0, frame.height > 0,
                  frame.minY < 60
            else { continue }

            let title = string(of: item, kAXTitleAttribute)
            let description = string(of: item, kAXDescriptionAttribute)

            if app.processIdentifier == myPid {
                if description == Self.separatorAXDescription {
                    result.separatorFrame = frame
                } else {
                    result.mainButtonFrame = frame
                }
                continue
            }

            // Prefer the AX description (Control Center modules put their
            // real name there), then the app name; drop dynamic state
            // suffixes like "Wi‑Fi, connected, 3 bars".
            let rawName = [description, app.localizedName, title]
                .compactMap { $0 }
                .first { !$0.isEmpty } ?? "Unknown"
            let name = rawName.components(separatedBy: ",")[0]
                .trimmingCharacters(in: .whitespaces)
            let dupIndex = seenNames[name, default: 0]
            seenNames[name] = dupIndex + 1

            let identifier = string(of: item, "AXIdentifier")
            result.icons.append(MenuBarIcon(
                id: "\(app.processIdentifier):\(name):\(dupIndex)",
                pid: app.processIdentifier,
                appName: name,
                axIdentifier: identifier,
                ownerBundleIdentifier: app.bundleIdentifier?.lowercased(),
                frame: frame,
                isMovable: !Self.pinnedIdentifiers.contains(identifier ?? ""),
                isHidden: false
            ))
        }
        return result
    }

    // MARK: - AX helpers

    private static func frame(of element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posValue = posRef, CFGetTypeID(posValue) == AXValueGetTypeID(),
              let sizeValue = sizeRef, CFGetTypeID(sizeValue) == AXValueGetTypeID()
        else { return nil }
        var position = CGPoint.zero
        var size = CGSize.zero
        AXValueGetValue(posValue as! AXValue, .cgPoint, &position)
        AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
        return CGRect(origin: position, size: size)
    }

    private static func string(of element: AXUIElement, _ attribute: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success else {
            return nil
        }
        return ref as? String
    }
}
