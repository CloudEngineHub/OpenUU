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
        print("PASS ProxyMouseReleaseTests")
    }
}
