import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusBarController: StatusBarController?
    private var toggleSignalSource: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusBarController = StatusBarController()
        installToggleSignalHandler()
        installCommandListener()
        // Ask for Accessibility on first launch so icon moving works.
        Permissions.promptForAccessibilityIfNeeded()
    }

    func applicationWillTerminate(_ notification: Notification) {
        statusBarController?.shutdown()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// `kill -USR1 <pid>` toggles collapse — handy for scripting and debugging.
    private func installToggleSignalHandler() {
        signal(SIGUSR1, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        source.setEventHandler { [weak self] in
            Task { @MainActor in
                guard let model = self?.statusBarController?.model else { return }
                model.setCollapsed(!model.isCollapsed)
            }
        }
        source.resume()
        toggleSignalSource = source
    }

    /// Scriptable control channel, e.g.:
    ///   notifyutil-style: post "com.jonki.conductor.command" with object
    ///   "hide:<app name>", "show:<app name>", "collapse", "expand", "dump".
    private func installCommandListener() {
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.jonki.conductor.command"),
            object: nil,
            queue: .main
        ) { [weak self] note in
            let command = note.object as? String ?? ""
            Task { @MainActor in
                await self?.handleCommand(command)
            }
        }
    }

    @MainActor
    private func handleCommand(_ command: String) async {
        guard let model = statusBarController?.model else { return }
        dlog("Conductor: command '\(command)'")
        if command == "dumpraw" {
            // The model state as the UI currently shows it — no rescan.
            for icon in model.icons {
                let detail = icon.detail.map { " (\($0))" } ?? ""
                dlog("Conductor: raw icon '\(icon.appName)\(detail)' x=\(icon.frame.minX) hidden=\(icon.isHidden) movable=\(icon.isMovable)")
            }
            return
        }
        await model.refreshOffMain()
        switch command {
        case "collapse":
            model.setCollapsed(true)
        case "expand":
            model.setCollapsed(false)
        case "dump":
            for icon in model.icons {
                let detail = icon.detail.map { " (\($0))" } ?? ""
                dlog("Conductor: icon '\(icon.appName)\(detail)' x=\(icon.frame.minX) hidden=\(icon.isHidden) movable=\(icon.isMovable) sysIcon=\(icon.systemItemIcon != nil)")
            }
        default:
            let parts = command.split(separator: ":", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { return }
            switch parts[0] {
            case "hide", "show":
                guard let icon = model.icons.first(where: { $0.appName == parts[1] }) else {
                    dlog("Conductor: no icon named '\(parts[1])'")
                    return
                }
                model.setHidden(icon, hidden: parts[0] == "hide")
            case "tm":
                // "tm:<name>,<variant>" — toggle hidden state using an
                // IconMover debug variant, without commandDrag fallback.
                let sub = parts[1].split(separator: ",").map(String.init)
                guard sub.count == 2,
                      let icon = model.icons.first(where: { $0.appName == sub[0] }) else {
                    dlog("Conductor: bad tm command '\(parts[1])'")
                    return
                }
                model.setHidden(icon, hidden: !icon.isHidden, variant: sub[1])
            case "reorder":
                // "reorder:<name>,<destIndex>" — same path as UI drag-to-reorder.
                let sub = parts[1].split(separator: ",").map(String.init)
                guard sub.count == 2, let dest = Int(sub[1]),
                      let target = model.icons.first(where: { $0.appName == sub[0] }),
                      let src = (target.isHidden ? model.hiddenIcons : model.visibleIcons)
                          .firstIndex(where: { $0.id == target.id })
                else {
                    dlog("Conductor: bad reorder command '\(parts[1])'")
                    return
                }
                model.reorder(in: target.isHidden ? .hidden : .visible,
                              from: IndexSet(integer: src), to: dest)
            default: break
            }
        }
    }
}
