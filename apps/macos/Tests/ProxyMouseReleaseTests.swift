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

        // Sub-pixel drag delta preservation (< 0.5pt/tick on 120Hz trackpads / scaled proxy windows must not round to 0):
        var dragAnchor: CGPoint? = CGPoint(x: 487, y: 398)
        var totalDX: Int64 = 0
        var totalDY: Int64 = 0
        for step in 1...100 {
            let pt = CGPoint(x: 487.0 + CGFloat(step) * 0.35, y: 398.0 - CGFloat(step) * 0.25)
            let d = InputInjector.computeSubpixelPreservingDragDelta(to: pt, anchor: &dragAnchor)
            totalDX += d.dx
            totalDY += d.dy
        }
        check(totalDX == 35 && totalDY == -25,
              "100 sub-0.5pt 120Hz drag ticks must accumulate exact integer deltas (got \(totalDX), \(totalDY))")

        // File-reference URL (`file:///.file/id=...`) and 0-byte file extraction from drag pasteboard:
        let tmpDragDir = FileManager.default.temporaryDirectory.appendingPathComponent("openuu-test-drag-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmpDragDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDragDir) }
        let mdFile = tmpDragDir.appendingPathComponent("repo_serverf.md")
        let emptyFile = tmpDragDir.appendingPathComponent("empty.txt")
        FileManager.default.createFile(atPath: mdFile.path, contents: Data("# hello\n".utf8))
        FileManager.default.createFile(atPath: emptyFile.path, contents: Data())

        let testPB = NSPasteboard.withUniqueName()
        testPB.clearContents()
        let pbItem1 = NSPasteboardItem()
        let refString = ((mdFile as NSURL).fileReferenceURL()?.absoluteString) ?? mdFile.absoluteString
        pbItem1.setString(refString, forType: .fileURL)
        let pbItem2 = NSPasteboardItem()
        pbItem2.setString(emptyFile.absoluteString, forType: .fileURL)
        testPB.writeObjects([pbItem1, pbItem2])
        let extractedURLs = InputInjector.extractRegularFileURLs(from: testPB)
        check(extractedURLs.map(\.lastPathComponent) == ["repo_serverf.md", "empty.txt"],
              "extractRegularFileURLs must resolve file:///.file/id=... reference URLs and accept 0-byte files")
        testPB.releaseGlobally()

        // In-window visual drag follower ("跟着走") + non-hijacking internal drop (Conversation A -> Conversation B):
        sink.events.removeAll()
        view.mouseDown(with: event(.leftMouseDown, x: 540))
        view.mouseDragged(with: event(.leftMouseDragged, x: 420))
        check(!view.isShowingInWindowDragPreview, "drag preview must remain hidden before drag-out items arrive")
        let previewBlobID = "test-inwin-drag-\(UUID().uuidString)"
        let desc = DragOutTransferCoordinator.shared.registerTransferStarted(
            blobID: previewBlobID,
            filename: "repo_serverf.md",
            totalBytes: 10_484
        )
        check(view.deliverDragOutItems([desc]), "active left-drag inside window must accept drag-out descriptor")
        check(view.isShowingInWindowDragPreview, "in-window drag preview must appear immediately once descriptor arrives")
        let centerAt420 = view.inWindowDragPreviewCenter
        view.mouseDragged(with: event(.leftMouseDragged, x: 210))
        let centerAt210 = view.inWindowDragPreviewCenter
        check(view.isShowingInWindowDragPreview && abs((centerAt420.x - centerAt210.x) - 210) <= 2,
              "in-window drag preview must follow cursor smoothly across remote window without hijacking internal drag")
        view.mouseUp(with: event(.leftMouseUp, x: 210))
        check(!view.isShowingInWindowDragPreview, "releasing inside remote window must hide in-window drag preview cleanly")
        check(sink.events.map(\.type) == [1, 3, 3, 2],
              "internal Conversation A -> Conversation B drag must still forward all down/drag/up events to remote window")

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

        // Host mouse CGEvent source & eventNumber regression checks (required by macOS WindowServer titlebar drag
        // `SLSDragWindowRelativeToMouse` and `NSThemeFrame` titlebar double-click zoom `NSClickGestureRecognizer`):
        let injector = InputInjector()
        let evNum1 = injector.allocateNextMouseEventNumber()
        let cgDown1 = injector.makeInjectedMouseCGEvent(
            type: .leftMouseDown,
            point: CGPoint(x: 640, y: 48),
            button: .left,
            clickCount: 1,
            eventNumber: evNum1,
            flags: []
        )!
        let cgDrag1 = injector.makeInjectedMouseCGEvent(
            type: .leftMouseDragged,
            point: CGPoint(x: 668, y: 62),
            button: .left,
            clickCount: 1,
            eventNumber: evNum1,
            deltaX: 28,
            deltaY: 14,
            flags: []
        )!
        let cgUp1 = injector.makeInjectedMouseCGEvent(
            type: .leftMouseUp,
            point: CGPoint(x: 668, y: 62),
            button: .left,
            clickCount: 1,
            eventNumber: evNum1,
            flags: []
        )!
        let hidStateRaw = Int64(CGEventSourceStateID.hidSystemState.rawValue)
        check(cgDown1.getIntegerValueField(.eventSourceStateID) == hidStateRaw &&
              cgDrag1.getIntegerValueField(.eventSourceStateID) == hidStateRaw &&
              cgUp1.getIntegerValueField(.eventSourceStateID) == hidStateRaw,
              "injected mouse events must use .hidSystemState so NSEvent.pressedMouseButtons reflects remote presses")
        let nsDown1 = NSEvent(cgEvent: cgDown1)!
        let nsDrag1 = NSEvent(cgEvent: cgDrag1)!
        let nsUp1 = NSEvent(cgEvent: cgUp1)!
        check(nsDown1.eventNumber == Int(evNum1) &&
              nsDrag1.eventNumber == Int(evNum1) &&
              nsUp1.eventNumber == Int(evNum1),
              "matching down/drag/up sequence must share the same non-zero mouseEventNumber")
        check(cgDrag1.getIntegerValueField(.mouseEventDeltaX) == 28 &&
              cgDrag1.getIntegerValueField(.mouseEventDeltaY) == 14,
              "injected drag CGEvent must preserve integer deltaX/deltaY")
        check(cgDown1.timestamp > 0 && cgDrag1.timestamp >= cgDown1.timestamp && cgUp1.timestamp >= cgDrag1.timestamp,
              "injected mouse CGEvents must populate monotonic system-uptime timestamps")
        check(cgDown1.getDoubleValueField(.mouseEventPressure) == 1.0 &&
              cgDrag1.getDoubleValueField(.mouseEventPressure) == 1.0 &&
              cgUp1.getDoubleValueField(.mouseEventPressure) == 0.0,
              "injected press/drag events must populate mouseEventPressure")
        let evNum2 = injector.allocateNextMouseEventNumber()
        let cgDown2 = injector.makeInjectedMouseCGEvent(
            type: .leftMouseDown,
            point: CGPoint(x: 640, y: 48),
            button: .left,
            clickCount: 2,
            eventNumber: evNum2,
            flags: []
        )!
        let cgDrag2 = injector.makeInjectedMouseCGEvent(
            type: .leftMouseDragged,
            point: CGPoint(x: 700, y: 80),
            button: .left,
            clickCount: 2,
            eventNumber: evNum2,
            deltaX: 60,
            deltaY: 32,
            flags: []
        )!
        check(evNum2 == evNum1 + 1 &&
              NSEvent(cgEvent: cgDown2)?.clickCount == 2 &&
              NSEvent(cgEvent: cgDown2)?.eventNumber == Int(evNum2) &&
              NSEvent(cgEvent: cgDrag2)?.clickCount == 2,
              "second press of a double-click must advance mouseEventNumber while preserving clickCount=2 for word-select drags")

        // Localized macOS system click-through overlay filtering ("程序坞", "通知中心", "控制中心"):
        let fullScreenRect = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        check(InputInjector.isClickThroughSystemOverlayWindow(
            owner: "程序坞", bundleID: "com.apple.dock", layer: 20, bounds: fullScreenRect
        ), "full-screen localized Dock ('程序坞') layer-20 backdrop must be treated as click-through")
        check(InputInjector.isClickThroughSystemOverlayWindow(
            owner: "通知中心", bundleID: nil, layer: 23, bounds: fullScreenRect
        ), "localized Notification Center ('通知中心') overlay must be treated as click-through")
        check(!InputInjector.isClickThroughSystemOverlayWindow(
            owner: "ChatGPT", bundleID: "com.openai.chat", layer: 0, bounds: fullScreenRect
        ), "normal layer-0 application windows must never be filtered out as system overlays")

        // Full Desktop proxy view must NOT render duplicate synthetic InWindowDragPreviewView:
        view.remoteWindowID = MultiWindowCaptureManager.fullDesktopWindowID
        sink.events.removeAll()
        view.mouseDown(with: event(.leftMouseDown, x: 400))
        view.mouseDragged(with: event(.leftMouseDragged, x: 350))
        let fsPreviewDesc = DragOutTransferCoordinator.shared.registerTransferStarted(
            blobID: "test-fs-drag-\(UUID().uuidString)",
            filename: "notes.txt",
            totalBytes: 512
        )
        check(view.deliverDragOutItems([fsPreviewDesc]), "full desktop drag still accepts drag-out descriptors for border handoff")
        check(!view.isShowingInWindowDragPreview, "full desktop stream already shows OS drag image and must not draw duplicate preview")
        view.mouseUp(with: event(.leftMouseUp, x: 350))

        // Full Desktop mode defaults the control bar to detached (above the remote desktop viewport) and,
        // even when docked inside, only reveals HoverTitlebarView on a <= 4pt top-edge peek so remote
        // maximized window titlebars (topDist ~ 16..30pt) are never covered or hijacked:
        let fullDesktopPrefKey = "openuu.fullDesktopTitlebarDetached"
        let savedFDPref = UserDefaults.standard.object(forKey: fullDesktopPrefKey)
        defer {
            if let savedFDPref {
                UserDefaults.standard.set(savedFDPref, forKey: fullDesktopPrefKey)
            } else {
                UserDefaults.standard.removeObject(forKey: fullDesktopPrefKey)
            }
        }
        UserDefaults.standard.removeObject(forKey: fullDesktopPrefKey)
        check(ProxyWindowController.resolvedTitlebarDetachedPreference(isFullDesktop: true) == true,
              "Full Desktop mode must default its control bar to detached so top remote titlebars remain unobstructed")
        controller.syncRemoteFrameSize(
            windowID: MultiWindowCaptureManager.fullDesktopWindowID,
            width: 2560,
            height: 1440
        )
        check(view.isHoverBarSuppressed, "Full Desktop syncRemoteFrameSize must suppress in-canvas hoverBar by default")

        // Even if the user manually docks the hover bar inside Full Desktop mode, hovering a remote maximized
        // window titlebar (~20pt below top edge) must NOT reveal hoverBar; only a <= 4pt top-edge peek reveals it.
        view.isHoverBarSuppressed = false
        window.setFrame(NSRect(x: 80, y: 80, width: 1280, height: 720), display: true)
        view.layoutSubtreeIfNeeded()
        func eventAt(_ type: NSEvent.EventType, x: CGFloat, yFromTop: CGFloat) -> NSEvent {
            NSEvent.mouseEvent(
                with: type,
                location: NSPoint(x: x, y: view.bounds.height - yFromTop),
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 9,
                clickCount: 1,
                pressure: 0
            )!
        }
        view.mouseMoved(with: eventAt(.mouseMoved, x: 640, yFromTop: 22))
        check(!view.isShowingHoverBar,
              "hovering remote window titlebar (22pt from top) in Full Desktop mode must not pop up HoverTitlebarView")
        view.mouseMoved(with: eventAt(.mouseMoved, x: 640, yFromTop: 2))
        check(view.isShowingHoverBar,
              "pushing cursor to top 2pt edge in docked Full Desktop mode must still reveal HoverTitlebarView")
        view.mouseMoved(with: eventAt(.mouseMoved, x: 640, yFromTop: 48))
        check(!view.isShowingHoverBar,
              "moving cursor down away from HoverTitlebarView must hide it again")

        print("PASS ProxyMouseReleaseTests")
    }
}
