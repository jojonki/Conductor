import CoreGraphics
import Foundation

/// Moves third-party menu bar icons by synthesizing targeted mouse events.
/// Requires Accessibility permission.
///
/// Primary path (Ice-style, near-instant, no visible cursor movement): post a
/// ⌘-mouseDown + mouseUp pair directly to the process owning the status item,
/// with the item's window ID stuffed into the event's window fields. The
/// window server treats down-on-item + up-at-destination as a completed drag —
/// no intermediate drag events and no real cursor needed.
///
/// Fallback path: the original synthesized HID-level ⌘-drag.
enum IconMover {
    // MARK: - Instant move (targeted events)

    private struct StatusWindow {
        let windowID: CGWindowID
        let ownerPID: pid_t
        /// Global CG coordinates, origin top-left.
        let frame: CGRect
    }

    /// Undocumented field carrying the event's target window ID (same value
    /// Ice uses; there is no public constant for it).
    private static let windowIDField = CGEventField(rawValue: 0x33)!

    /// Moves the status item whose window sits at `itemFrame` so it is dropped
    /// at `endX`. Returns false when the move could not be verified — the
    /// caller should fall back to `commandDrag`.
    ///
    /// `sourcePID` must be the pid of the app that created the status item
    /// (from the AX scan), NOT the window's owner: on macOS 26 every status
    /// item window is owned by Control Center, but the move events only work
    /// when targeted at the source app — the same reason Ice's macos-26
    /// branch resolves source pids through an XPC service.
    ///
    /// Blocks the calling (background) thread briefly (~50 ms on success).
    ///
    /// `variant` is a debug knob (command "tm:<name>,<flags>"): s=session tap,
    /// p=pid, w=30ms wait between posts, i=down at the item's own position,
    /// d=insert a dragged event, 1=single mouse up. Production default "sp".
    /// Returns true when individual status items are exposed as layer-25
    /// windows (macOS 26 and earlier). macOS 27+ renders the trailing menu bar
    /// inside MenuBarAgent's single menu bar window, so targeted window-ID
    /// events are unavailable.
    static func hasStatusWindows() -> Bool {
        !statusWindows().isEmpty
    }

    static func moveItem(matching itemFrame: CGRect, toX endX: CGFloat, sourcePID: pid_t,
                         variant: String = "sp") -> Bool {
        // The bar may still be settling from a collapse/expand — give the
        // expected window a brief chance to arrive at the scanned position.
        var windows: [StatusWindow] = []
        var matched: StatusWindow?
        for attempt in 0..<10 {
            windows = statusWindows()
            if windows.isEmpty && attempt == 0 {
                dlog("IconMover: no layer-25 status windows present")
                return false
            }
            if let candidate = windows.min(by: {
                abs($0.frame.midX - itemFrame.midX) < abs($1.frame.midX - itemFrame.midX)
            }), abs(candidate.frame.midX - itemFrame.midX) < 6 {
                matched = candidate
                break
            }
            usleep(10_000)
        }
        guard let moving = matched else {
            dlog("IconMover: no status window matches x=\(Int(itemFrame.midX)) (candidates=\(windows.count))")
            return false
        }
        guard let source = CGEventSource(stateID: .hidSystemState) else { return false }
        let useSession = variant.contains("s")
        let usePid = variant.contains("p")
        let gap: UInt32 = variant.contains("w") ? 30_000 : 0
        let downAtItem = variant.contains("i")
        let insertDrag = variant.contains("d")
        let upCount = variant.contains("1") ? 1 : 2

        // Keep real user input flowing while synthetic events are in flight.
        let permitAll: CGEventFilterMask = [
            .permitLocalMouseEvents, .permitLocalKeyboardEvents, .permitSystemDefinedEvents,
        ]
        source.setLocalEventsFilterDuringSuppressionState(
            permitAll, state: .eventSuppressionStateRemoteMouseDrag)
        source.setLocalEventsFilterDuringSuppressionState(
            permitAll, state: .eventSuppressionStateSuppressionInterval)
        source.localEventsSuppressionInterval = 0

        // The mouseUp carries the window ID of the item nearest the drop
        // point (the neighbor we are dropping beside), mirroring Ice. Only
        // consider windows of the same owner (Control Center hosts every real
        // status item on macOS 26) so stray status-level windows from other
        // processes can't be picked.
        let target = windows
            .filter { $0.ownerPID == moving.ownerPID }
            .min(by: { abs($0.frame.midX - endX) < abs($1.frame.midX - endX) })
            ?? moving

        // Both events land on the drop point: the ⌘-down grabs the item (its
        // window ID rides in the event fields) and teleports it there, the up
        // releases it. The up carries the window ID of the item nearest the
        // drop point (the neighbor we drop beside), mirroring Ice.
        let dropPoint = CGPoint(x: endX, y: moving.frame.midY)
        let downPoint = downAtItem ? CGPoint(x: moving.frame.midX, y: moving.frame.midY)
                                   : dropPoint
        guard
            let down = itemEvent(.leftMouseDown,
                                 at: downPoint,
                                 windowID: moving.windowID,
                                 pid: sourcePID,
                                 flags: .maskCommand,
                                 source: source),
            let drag = itemEvent(.leftMouseDragged,
                                 at: dropPoint,
                                 windowID: moving.windowID,
                                 pid: sourcePID,
                                 flags: .maskCommand,
                                 source: source),
            let up = itemEvent(.leftMouseUp,
                               at: dropPoint,
                               windowID: target.windowID,
                               pid: sourcePID,
                               flags: [],
                               source: source)
        else { return false }

        let startX = moving.frame.midX

        // The events travel through the session tap with menu-bar coordinates,
        // so hide the cursor and put it back where it was before showing it
        // again — the user never sees it move (same trick Ice uses).
        let savedCursor = CGEvent(source: nil)?.location
        CGDisplayHideCursor(CGMainDisplayID())
        defer {
            restoreCursor(to: savedCursor, source: source)
            CGDisplayShowCursor(CGMainDisplayID())
        }

        // Ice's ordering: the event visits the session tap first, then the
        // source app's event queue.
        func send(_ event: CGEvent) {
            if useSession { event.post(tap: .cgSessionEventTap) }
            if gap > 0 { usleep(gap) }
            if usePid { event.postToPid(sourcePID) }
        }

        for attempt in 1...3 {
            send(down)

            // The grab teleports the item to the drop point — wait for it.
            let grabbed = pollFrameChange(of: moving.windowID, from: startX, tries: 14)

            if insertDrag {
                send(drag)
                usleep(20_000)
            }

            // Double mouse up prevents invalid item state (per Ice).
            for _ in 0..<upCount {
                send(up)
            }

            if grabbed || pollFrameChange(of: moving.windowID, from: startX, tries: 5) {
                return true
            }
            dlog("IconMover: attempt \(attempt) had no effect (wid=\(moving.windowID) sourcePID=\(sourcePID) variant=\(variant))")
        }
        return false
    }

    /// Puts the cursor back where the user left it. A bare warp races with our
    /// still-queued synthetic events — a later mouseUp would re-place the
    /// cursor at the drop point — so first push a mouseMoved through the same
    /// session queue (ordered behind the ups), give it a beat, then warp.
    private static func restoreCursor(to point: CGPoint?, source: CGEventSource) {
        guard let point else { return }
        if let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved,
                              mouseCursorPosition: point, mouseButton: .left) {
            move.post(tap: .cgSessionEventTap)
        }
        usleep(15_000)
        CGWarpMouseCursorPosition(point)
    }

    /// Polls until the bar has finished re-laying out after an expand: the
    /// 10000 pt collapsed separator must be gone AND every status window must
    /// hold still across two consecutive samples — items slide back on screen
    /// noticeably later than the separator shrinks. Returns false on timeout.
    static func waitForBarExpansion(timeoutMs: Int) -> Bool {
        var previous: [CGFloat] = []
        for _ in 0..<max(1, timeoutMs / 8) {
            let frames = statusLevelFrames()
            let stillCollapsed = frames.contains { $0.width > 1000 }
            let xs = frames.map(\.minX).sorted()
            if !stillCollapsed, !xs.isEmpty, xs == previous {
                return true
            }
            previous = xs
            usleep(8_000)
        }
        return false
    }

    /// Bounds of every status-level window, without the width filter that
    /// `statusWindows()` applies (the collapsed separator must be visible).
    private static func statusLevelFrames() -> [CGRect] {
        let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID)
            as? [[String: Any]] ?? []
        return list.compactMap { info in
            guard info[kCGWindowLayer as String] as? Int == 25,
                  let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary)
            else { return nil }
            return bounds
        }
    }

    private static func pollFrameChange(of windowID: CGWindowID, from startX: CGFloat, tries: Int) -> Bool {
        for _ in 0..<tries {
            if let frame = currentFrame(of: windowID), abs(frame.midX - startX) > 2 {
                return true
            }
            usleep(8_000)
        }
        return false
    }

    /// Status-item windows from the CG window list — including off-screen
    /// ones, so items pushed out by the collapsed separator can be grabbed
    /// without expanding first. Window IDs, frames, and owner pids are
    /// available without Screen Recording permission.
    private static func statusWindows() -> [StatusWindow] {
        guard let list = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID)
            as? [[String: Any]]
        else { return [] }

        return list.compactMap { info in
            guard info[kCGWindowLayer as String] as? Int == 25, // status item level
                  let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  bounds.height <= 60, bounds.minY < 60, bounds.width < 600, bounds.width > 0,
                  let windowID = info[kCGWindowNumber as String] as? Int,
                  let pid = info[kCGWindowOwnerPID as String] as? Int
            else { return nil }
            return StatusWindow(windowID: CGWindowID(windowID),
                                ownerPID: pid_t(pid),
                                frame: bounds)
        }
    }

    private static func currentFrame(of windowID: CGWindowID) -> CGRect? {
        // The window IDs must be stored in the CFArray as raw values, not
        // CFNumbers — NSNumber bridging silently yields an empty result.
        guard let pointer = UnsafeRawPointer(bitPattern: UInt(windowID)),
              let array = CFArrayCreateMutable(nil, 1, nil)
        else { return nil }
        CFArrayAppendValue(array, pointer)
        guard let list = CGWindowListCreateDescriptionFromArray(array) as? [[String: Any]],
              let boundsDict = list.first?[kCGWindowBounds as String] as? [String: Any]
        else { return nil }
        return CGRect(dictionaryRepresentation: boundsDict as CFDictionary)
    }

    private static func itemEvent(
        _ type: CGEventType,
        at location: CGPoint,
        windowID: CGWindowID,
        pid: pid_t,
        flags: CGEventFlags,
        source: CGEventSource
    ) -> CGEvent? {
        guard let event = CGEvent(mouseEventSource: source,
                                  mouseType: type,
                                  mouseCursorPosition: location,
                                  mouseButton: .left) else { return nil }
        event.flags = flags
        let wid = Int64(windowID)
        event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(pid))
        event.setIntegerValueField(
            .eventSourceUserData,
            value: Int64(truncatingIfNeeded: Int(bitPattern: ObjectIdentifier(event))))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: wid)
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent,
                                   value: wid)
        event.setIntegerValueField(windowIDField, value: wid)
        return event
    }

    // MARK: - Fallback: HID-level ⌘-drag

    /// Performs a command-drag from `start` to `end` (global CG coordinates,
    /// origin top-left). Blocks the calling (background) thread for ~0.15 s.
    /// Moves the real cursor — only used when `moveItem` fails.
    static func commandDrag(from start: CGPoint, to end: CGPoint) {
        guard let source = CGEventSource(stateID: .hidSystemState) else { return }
        let savedCursor = CGEvent(source: nil)?.location

        func post(_ type: CGEventType, _ point: CGPoint) {
            guard let event = CGEvent(mouseEventSource: source,
                                      mouseType: type,
                                      mouseCursorPosition: point,
                                      mouseButton: .left) else { return }
            event.flags = .maskCommand
            event.post(tap: .cghidEventTap)
        }

        // Hold ⌘ down around the whole gesture — menu bar items only drag with it.
        let cmdDown = CGEvent(keyboardEventSource: source, virtualKey: 0x37, keyDown: true)
        cmdDown?.flags = .maskCommand
        cmdDown?.post(tap: .cghidEventTap)
        usleep(20_000)

        post(.mouseMoved, start)
        usleep(20_000)
        post(.leftMouseDown, start)
        usleep(30_000)

        // macOS 27's MenuBarAgent starts the drag session asynchronously when
        // it receives the first dragged event (~35–50 ms before performDrag is
        // ready) and drops dragged events posted in the meantime. Nudge off
        // `start` to kick off the session, wait for performDrag to engage, then
        // sweep smoothly to `end`.
        let dx = end.x - start.x
        let nudgeOffset: CGFloat
        if dx > 0 {
            nudgeOffset = min(10, dx)
        } else if dx < 0 {
            nudgeOffset = max(-10, dx)
        } else {
            nudgeOffset = 0
        }
        let nudgePoint = CGPoint(x: start.x + nudgeOffset, y: start.y)
        post(.leftMouseDragged, nudgePoint)
        usleep(100_000)

        let steps = 8
        for i in 1...steps {
            let t = CGFloat(i) / CGFloat(steps)
            let p = CGPoint(x: nudgePoint.x + (end.x - nudgePoint.x) * t,
                            y: start.y + (end.y - start.y) * t)
            post(.leftMouseDragged, p)
            usleep(12_000)
        }
        usleep(40_000)
        post(.leftMouseUp, end)
        usleep(20_000)

        let cmdUp = CGEvent(keyboardEventSource: source, virtualKey: 0x37, keyDown: false)
        cmdUp?.post(tap: .cghidEventTap)
        usleep(20_000)

        // Put the cursor back where the user left it. The queue has settled
        // behind the sleeps above, so a plain warp is enough here.
        if let cursor = savedCursor { CGWarpMouseCursorPosition(cursor) }
    }
}
