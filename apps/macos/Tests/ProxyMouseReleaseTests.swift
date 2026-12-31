import AppKit

// Run ./scripts/test-proxy-mouse-release.sh after building the macOS app.
// Exercise the real proxy window and view without posting system input or contacting a host.
private final class RecordingSink: ProxyInputSink {
    struct Mouse {
        let id: UInt32
        let x, y: Float
        let type: UInt8
        let button, clicks, modifiers: UInt32
    }
    var events: [Mouse] = []
    func sendMouse(windowID: UInt32, x: Float, y: Float, type: UInt8, button: UInt32,
                   clickCount: UInt32, modifiers: UInt32) {
        events.append(Mouse(id: windowID, x: x, y: y, type: type, button: button,
                            clicks: clickCount, modifiers: modifiers))
    }
    func sendScroll(windowID: UInt32, x: Float, y: Float, deltaX: Float, deltaY: Float,
                    isContinuous: Bool, modifiers: UInt32) {}
    func sendKey(windowID: UInt32, keyCode: UInt32, isDown: Bool, isRepeat: Bool, modifiers: UInt32) {}
    func sendTextCommit(windowID: UInt32, text: String) {}
    func sendResizeWindow(windowID: UInt32, width: Float, height: Float) {}
    func sendFileBlob(windowID: UInt32, x: Float, y: Float, fileURL: URL) {}
    func requestKeyframe(windowID: UInt32) {}
}

@main
struct ProxyMouseReleaseTests {
    private static func check(_ ok: Bool, _ message: String = "Unexpected mouse output", line: Int = #line) {
        if !ok {
            print("FAIL ProxyMouseReleaseTests at line", line, message)
            exit(1)
        }
    }

    @MainActor
    static func main() {
        _ = NSApplication.shared
        let sink = RecordingSink()
        let controller = ProxyWindowController(bridge: sink)
        let window = controller.window!
        let view = window.contentView as! ProxyInteractiveView
        view.remoteWindowID = 77

        func event(_ type: NSEvent.EventType, x: CGFloat = 100, flags: NSEvent.ModifierFlags = [],
                   clicks: Int = 1) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 150), modifierFlags: flags,
                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                               context: nil, eventNumber: 1, clickCount: clicks, pressure: 0)!
        }

        // Down reached the view, but AppKit has no matching down for the up sent to the window.
        let up = event(.leftMouseUp)
        window.sendEvent(up)
        check(sink.events.isEmpty, "unmatched up")
        view.mouseDown(with: event(.leftMouseDown))
        window.sendEvent(up)
        check(sink.events.map(\.type) == [1, 2], "window missed release")
        view.mouseUp(with: up)
        check(sink.events.count == 2 && sink.events.allSatisfy { $0.button == 0 && $0.modifiers == 0 })

        sink.events.removeAll()
        view.rightMouseDown(with: event(.rightMouseDown))
        view.rightMouseUp(with: event(.rightMouseUp))
        window.sendEvent(event(.rightMouseUp))
        check(sink.events.map(\.type) == [1, 2] && sink.events.allSatisfy { $0.button == 1 })

        sink.events.removeAll()
        func middleEvent(_ type: CGEventType) -> NSEvent {
            let event = CGEvent(mouseEventSource: nil, mouseType: type,
                                mouseCursorPosition: CGPoint(x: 120, y: 160), mouseButton: .center)!
            event.flags = []
            return NSEvent(cgEvent: event)!
        }
        view.otherMouseDown(with: middleEvent(.otherMouseDown))
        window.sendEvent(middleEvent(.otherMouseUp))
        check(sink.events.map(\.type) == [1, 2] && sink.events.allSatisfy { $0.button == 2 })

        sink.events.removeAll()
        view.mouseDown(with: event(.leftMouseDown, flags: .control, clicks: 2))
        view.mouseUp(with: event(.leftMouseUp, flags: .control, clicks: 2))
        check(sink.events.map(\.type) == [1, 2] && sink.events.allSatisfy { $0.clicks == 2 && $0.modifiers == 2 })

        sink.events.removeAll()
        view.mouseDown(with: event(.leftMouseDown))
        view.mouseDragged(with: event(.leftMouseDragged, x: 300))
        controller.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: window))
        window.sendEvent(up)
        check(sink.events.map(\.type) == [1, 3, 2])
        check(sink.events[2].x == sink.events[1].x && sink.events[2].x != sink.events[0].x)

        sink.events.removeAll()
        view.rightMouseDown(with: event(.rightMouseDown))
        view.remoteWindowID = 88
        view.rightMouseUp(with: event(.rightMouseUp))
        check(sink.events.map(\.type) == [1, 2] && sink.events.allSatisfy { $0.id == 77 && $0.button == 1 })

        sink.events.removeAll()
        view.mouseDown(with: event(.leftMouseDown))
        view.mouseDown(with: event(.leftMouseDown))
        view.setReconnectingState(true, message: "Test")
        view.setReconnectingState(false, message: "")
        check(sink.events.map(\.type) == [1, 2, 1, 2] && sink.events.allSatisfy { $0.id == 88 })

        // Floating popover hover & topology regression checks (WeChat right-click avatar `@他` menu & `218x216` `@` picker):
        let mainTopo = WindowTopologyItem(
            window_id: 533, parent_window_id: 0, kind: 0,
            rel_x: 0, rel_y: 0, width: 1251, height: 835, title: "微信", icon_png_b64: nil
        )
        let misreportedAtPicker = WindowTopologyItem(
            window_id: 24849, parent_window_id: 533, kind: 1,
            rel_x: 340, rel_y: 440, width: 218, height: 216, title: "微信", icon_png_b64: nil
        )
        let settingsWin = WindowTopologyItem(
            window_id: 24883, parent_window_id: 533, kind: 1,
            rel_x: 200, rel_y: 120, width: 560, height: 720, title: "设置", icon_png_b64: nil
        )
        let normalized = RemotePeerSession.normalizedRemoteTopologyItems([mainTopo, misreportedAtPicker, settingsWin])
        check(normalized[1].kind == 2, "218x216 @ picker / avatar menu from older host must normalize to kind=2 popover")
        check(normalized[2].kind == 1, "560x720 settings window must remain kind=1")

        let stickerBar = WindowTopologyItem(
            window_id: 24801, parent_window_id: 533, kind: 2,
            rel_x: 310, rel_y: 540, width: 352, height: 136, title: "", icon_png_b64: nil
        )
        let avatarMenu = WindowTopologyItem(
            window_id: 24846, parent_window_id: 533, kind: 2,
            rel_x: 330, rel_y: 260, width: 162, height: 78, title: "", icon_png_b64: nil
        )
        let emojiPicker = WindowTopologyItem(
            window_id: 24900, parent_window_id: 533, kind: 2,
            rel_x: 300, rel_y: 300, width: 368, height: 420, title: "", icon_png_b64: nil
        )
        let stickerHoverPreview = WindowTopologyItem(
            window_id: 24901, parent_window_id: 533, kind: 2,
            rel_x: 360, rel_y: 340, width: 120, height: 120, title: "", icon_png_b64: nil
        )
        let parentMenu = WindowTopologyItem(
            window_id: 24910, parent_window_id: 533, kind: 2,
            rel_x: 400, rel_y: 200, width: 168, height: 477, title: "", icon_png_b64: nil
        )
        let subMenu = WindowTopologyItem(
            window_id: 24911, parent_window_id: 533, kind: 2,
            rel_x: 566, rel_y: 280, width: 148, height: 112, title: "", icon_png_b64: nil
        )
        check(!RemotePeerSession.isNonInteractiveHoverPreview(item: avatarMenu, among: [stickerBar, avatarMenu]),
              "avatar right-click menu must remain interactive even when sticker bar is open")
        check(!RemotePeerSession.isNonInteractiveHoverPreview(item: subMenu, among: [parentMenu, subMenu]),
              "adjacent context submenu must remain clickable")
        check(RemotePeerSession.isNonInteractiveHoverPreview(item: stickerHoverPreview, among: [emojiPicker, stickerHoverPreview]),
              "square sticker hover preview over emoji picker must be click-through")

        sink.events.removeAll()
        controller.configureFloatingPopover(isFloating: true, isOverlayPreview: false)
        view.remoteLogicalSize = CGSize(width: 162, height: 78)
        window.setFrame(NSRect(x: 200, y: 200, width: 162, height: 78), display: false)
        let enterEv = NSEvent.enterExitEvent(
            with: .mouseEntered,
            location: NSPoint(x: 44, y: 78 - 23),
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 2,
            trackingNumber: 0,
            userData: nil
        )!
        view.mouseEntered(with: enterEv)
        check(sink.events.count == 1 && sink.events[0].type == 0, "popover mouseEntered must immediately emit hover")
        check(abs(sink.events[0].x - 44) < 1 && abs(sink.events[0].y - 23) < 1, "popover hover coordinates must hit @ row")

        // In-window drag (WeChat Conversation A -> Conversation B) & Three-Finger Drag regression checks:
        check(ProxyInteractiveView.stuckMouseReleaseGraceSeconds >= 1.0,
              "watchdog grace must exceed macOS Three-Finger Drag ~0.8s clutch latch")

        controller.configureFloatingPopover(isFloating: false, isOverlayPreview: false)
        view.remoteWindowID = 533
        view.remoteLogicalSize = CGSize(width: 1251, height: 835)
        window.setFrame(NSRect(x: 160, y: 140, width: 1251, height: 835), display: false)
        view.frame = NSRect(x: 0, y: 0, width: 1251, height: 835)

        // Stay inside WeChat left conversation list (even 1.5pt inside window border when window is not screen-clamped):
        check(!view.shouldHandOffToLocalDragOut(at: NSPoint(x: 180, y: 500)),
              "Conversation B inside WeChat must never trigger local drag-out")
        check(!view.shouldHandOffToLocalDragOut(at: NSPoint(x: 1.5, y: 500)),
              "in-bounds left rail drag must not hijack internal drag when window is away from screen edge")
        check(view.shouldHandOffToLocalDragOut(at: NSPoint(x: -1.0, y: 500)),
              "crossing outside proxy window bounds must hand off to local drag-out")

        // Drag Lock / Three-Finger Drag resume: mouseDragged without active press must re-establish down + drag instead of dropping:
        sink.events.removeAll()
        view.releaseTrackedMouseButtons()
        view.mouseDragged(with: event(.leftMouseDragged, x: 220))
        view.mouseUp(with: event(.leftMouseUp, x: 220))
        check(sink.events.map(\.type) == [1, 3, 2],
              "resumed drag after clutch/lock pause must re-open press and forward drag + release")

        // Host drag-out edge gate: Conversation A (right pane, including right-aligned sent bubble at x=1205 moving left) -> Conversation B (x=185)
        let weChatSize = CGSize(width: 1251, height: 835)
        check(!InputInjector.isApproachingWindowEdgeForDragOut(relX: 1205, relY: 362, contentSize: weChatSize, deltaX: -8, deltaY: 0),
              "dragging inward from right-aligned sent image bubble must not trigger drag-out extraction")
        check(!InputInjector.isApproachingWindowEdgeForDragOut(relX: 640, relY: 320, contentSize: weChatSize, deltaX: -24, deltaY: -4),
              "mid-window drag must not trigger drag-out extraction")
        check(!InputInjector.isApproachingWindowEdgeForDragOut(relX: 185, relY: 260, contentSize: weChatSize, deltaX: -6, deltaY: 0),
              "dropping onto Conversation B in left conversation list must not trigger drag-out extraction")
        check(InputInjector.isApproachingWindowEdgeForDragOut(relX: 36, relY: 260, contentSize: weChatSize, deltaX: -6, deltaY: 0),
              "dragging outward into outer 56pt border zone must pre-arm drag-out extraction")
        check(InputInjector.isApproachingWindowEdgeForDragOut(relX: 1215, relY: 362, contentSize: weChatSize, deltaX: 8, deltaY: 0),
              "dragging outward toward right window border must pre-arm drag-out extraction")
        check(InputInjector.isApproachingWindowEdgeForDragOut(relX: 0, relY: 362, contentSize: weChatSize, deltaX: 0, deltaY: 0),
              "clamped border drag coordinate must always trigger drag-out extraction")

        // Double-click delivery regression checks (macOS -> macOS / Qt 6 WeChat 4px double-click slop & cursor restore):
        check(InputInjector.postClickCursorRestoreDelayMs >= 550,
              "post-click cursor restore delay must exceed macOS doubleClickInterval (~500ms) so cursor never warps mid-double-click")

        let tinyCroppedIdleBadge = WindowTopologyItem(
            window_id: 530, parent_window_id: 533, kind: 2,
            rel_x: 34, rel_y: 118, width: 30, height: 26, title: "", icon_png_b64: nil
        )
        check(!MultiWindowCaptureManager.isCapturablePopoverFrame(CGRect(x: 0, y: 0, width: 30, height: 26)),
              "30x26 shadow-cropped idle badge must be omitted from published popover topology")
        check(RemotePeerSession.isNonInteractiveHoverPreview(item: tinyCroppedIdleBadge, among: [mainTopo, tinyCroppedIdleBadge]),
              "30x26 badge from older host must be click-through so double-clicks reach parent window")

        // Trackpad Tap-to-Click / scaled proxy window double-click with 9pt pointer drift + 6pt inter-click hover jitter:
        sink.events.removeAll()
        view.mouseDown(with: event(.leftMouseDown, x: 34, clicks: 1))
        view.mouseUp(with: event(.leftMouseUp, x: 35, clicks: 1))
        // Small 6pt hover movement between Tap 1 and Tap 2 must be suppressed during doubleClickInterval:
        view.mouseMoved(with: event(.mouseMoved, x: 40, clicks: 0))
        // Tap 2 lands 9pt away (`x = 43`, > Qt 6's 4px limit) with `clickCount = 2` plus a 2pt Force Touch micro-drag:
        view.mouseDown(with: event(.leftMouseDown, x: 43, clicks: 2))
        view.mouseDragged(with: event(.leftMouseDragged, x: 44, clicks: 2))
        view.mouseUp(with: event(.leftMouseUp, x: 44, clicks: 2))
        check(sink.events.map(\.type) == [1, 2, 1, 2],
              "inter-click micro-hover and sub-4pt second-click micro-drag must not pollute double-click sequence")
        check(sink.events.map(\.clicks) == [1, 1, 2, 2],
              "double-click must preserve clickCount 1 -> 2 across down and up")
        let anchorX = sink.events[0].x
        let anchorY = sink.events[0].y
        check(sink.events.allSatisfy { abs($0.x - anchorX) < 0.01 && abs($0.y - anchorY) < 0.01 },
              "coalesced double-click must keep all 4 events at Click 1's exact coordinate for Qt 6 / WeChat")

        // Double-click-and-drag word selection (> 4pt drag on second press) must forward drag events with clickCount == 2:
        sink.events.removeAll()
        view.mouseDown(with: event(.leftMouseDown, x: 200, clicks: 1))
        view.mouseUp(with: event(.leftMouseUp, x: 200, clicks: 1))
        view.mouseDown(with: event(.leftMouseDown, x: 202, clicks: 2))
        view.mouseDragged(with: event(.leftMouseDragged, x: 260, clicks: 2))
        view.mouseUp(with: event(.leftMouseUp, x: 260, clicks: 2))
        check(sink.events.map(\.type) == [1, 2, 1, 3, 2],
              "genuine double-click-and-drag (>4pt) must emit drag event")
        check(sink.events[3].clicks == 2 && abs(sink.events[3].x - 260) < 1 && abs(sink.events[4].x - 260) < 1,
              "double-click-and-drag word selection must preserve clickCount=2 and track dragged endpoint")

        // Intentional pointer move (> 12pt away from click) immediately clears hover deadzone without delay:
        sink.events.removeAll()
        view.mouseDown(with: event(.leftMouseDown, x: 100, clicks: 1))
        view.mouseUp(with: event(.leftMouseUp, x: 100, clicks: 1))
        view.mouseMoved(with: event(.mouseMoved, x: 140, clicks: 0))
        check(sink.events.map(\.type) == [1, 2, 0] && abs(sink.events[2].x - 140) < 1,
              "moving >12pt away from click must immediately resume normal hover events")

        print("PASS ProxyMouseReleaseTests")
    }
}
