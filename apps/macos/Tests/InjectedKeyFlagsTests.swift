import AppKit
import CoreGraphics
import Foundation

// Regression test for Issue #67 & key-hold cursor repeat:
// 1. Injected text and letter keys must never inherit Fn (🌐) from the shared event source,
//    otherwise macOS / Chromium / Electron treat `d`, `e`, `f` as 🌐D / 🌐E / 🌐F menu shortcuts.
// 2. Injected `postToPid` key-repeat events (`useHIDTap == false`, Silent Mode) and navigation/delete repeats
//    must keep `.keyboardEventAutorepeat == 0` so AppKit never drops held Arrow / Backspace repeats.
//
// Run: ./scripts/test-injected-key-flags.sh

private func check(_ condition: @autoclosure () -> Bool, _ message: String, file: StaticString = #file, line: UInt = #line) {
    if !condition() {
        fputs("FAIL [\(file):\(line)]: \(message)\n", stderr)
        exit(1)
    }
}

private final class KeyRepeatTestWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

private final class KeyRepeatTestApplication: NSApplication {
    var testWindow: NSWindow?
    override var keyWindow: NSWindow? { testWindow }
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown || event.type == .keyUp {
            let sel = event.type == .keyDown ? #selector(NSResponder.keyDown(with:)) : #selector(NSResponder.keyUp(with:))
            testWindow?.firstResponder?.tryToPerform(sel, with: event)
            return
        }
        super.sendEvent(event)
    }
}

@main
struct InjectedKeyFlagsTests {
    private static let functionKeyCode: CGKeyCode = 63
    private static let keyClassFlags: CGEventFlags = [.maskSecondaryFn, .maskNumericPad, .maskHelp]

    private static func freshFlags(_ keyCode: CGKeyCode, isDown: Bool) -> CGEventFlags {
        let source = CGEventSource(stateID: .privateState)
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: isDown) else {
            fputs("FAIL: cannot create event for keyCode \(keyCode)\n", stderr)
            exit(1)
        }
        return event.flags
    }

    static func main() {
        let latched: CGEventFlags = [
            .maskSecondaryFn, .maskNumericPad, .maskHelp, .maskCommand, .maskShift, .maskAlphaShift, .maskNonCoalesced
        ]

        // 1. Text, mouse and modifier events (no keyCode) drop everything inherited from the source.
        let text = InjectedKeyFlags.resolve(current: latched, modifiers: [])
        check(text == .maskNonCoalesced, "text must drop inherited Fn / NumPad / Help / modifiers, got \(text.rawValue)")

        // 2. Requested modifiers are applied; Fn is never accepted as a requested modifier.
        let paste = InjectedKeyFlags.resolve(current: latched, modifiers: [.maskCommand, .maskSecondaryFn])
        check(paste == [.maskNonCoalesced, .maskCommand], "paste must carry Command only, got \(paste.rawValue)")

        // 3. Every key keeps exactly the Fn / NumPad / Help flags macOS itself assigns, even from a latched source.
        for keyCode in CGKeyCode(0)..<128 where keyCode != functionKeyCode {
            for isDown in [true, false] {
                let fresh = freshFlags(keyCode, isDown: isDown)
                let expected = fresh.intersection(keyClassFlags)
                for current in [fresh, fresh.union(latched)] {
                    let resolved = InjectedKeyFlags.resolve(current: current, modifiers: [.maskShift], keyCode: keyCode)
                    check(
                        resolved.intersection(keyClassFlags) == expected,
                        "keyCode \(keyCode) down=\(isDown): expected \(expected.rawValue), got \(resolved.rawValue)"
                    )
                    check(
                        resolved.intersection(InjectedKeyFlags.commandModifiers) == .maskShift,
                        "keyCode \(keyCode) must carry the requested modifiers only"
                    )
                }
            }
        }

        // 4. The Fn key itself must not be able to latch Fn.
        let fn = InjectedKeyFlags.resolve(current: latched, modifiers: [], keyCode: functionKeyCode)
        check(!fn.contains(.maskSecondaryFn), "Fn key must not carry Fn")

        // 5. Autorepeat field policy: `postToPid` (`useHIDTap == false`) and navigation/delete keys never set `1`.
        for arrow in [CGKeyCode(123), 124, 125, 126, 51, 117, 115, 119, 116, 121] {
            check(
                InjectedKeyFlags.autorepeatFieldValue(isDown: true, isRepeat: true, useHIDTap: false, keyCode: arrow) == 0,
                "postToPid repeat for keyCode \(arrow) must keep autorepeat=0"
            )
            check(
                InjectedKeyFlags.autorepeatFieldValue(isDown: true, isRepeat: true, useHIDTap: true, keyCode: arrow) == 0,
                "HID navigation/delete repeat for keyCode \(arrow) must keep autorepeat=0"
            )
        }
        check(
            InjectedKeyFlags.autorepeatFieldValue(isDown: true, isRepeat: true, useHIDTap: false, keyCode: 0 /* A */) == 0,
            "postToPid character repeat must keep autorepeat=0 so background AppKit does not drop it"
        )
        check(
            InjectedKeyFlags.autorepeatFieldValue(isDown: true, isRepeat: true, useHIDTap: true, keyCode: 0 /* A */) == 1,
            "HID character repeat should set autorepeat=1"
        )
        check(
            InjectedKeyFlags.autorepeatFieldValue(isDown: false, isRepeat: true, useHIDTap: true, keyCode: 0 /* A */) == 0,
            "keyUp must never set autorepeat=1"
        )

        // 6. Live self-PID `postToPid` test: holding Left Arrow (1 initial + 4 repeats) and Shift+Right Arrow (3 repeats)
        //    must continuously scroll & select the NSTextView cursor rather than stopping after 1 character.
        verifyPostToPidArrowHoldScrollsCursor()
    }

    @MainActor
    private static func verifyPostToPidArrowHoldScrollsCursor() {
        let app = KeyRepeatTestApplication.shared as! KeyRepeatTestApplication
        app.setActivationPolicy(.prohibited)

        let win = KeyRepeatTestWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 100),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        app.testWindow = win
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 100))
        textView.string = "abcdefghij"
        textView.setSelectedRange(NSRange(location: 10, length: 0))
        win.contentView?.addSubview(textView)
        win.makeFirstResponder(textView)

        let pid = ProcessInfo.processInfo.processIdentifier

        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
            let src = CGEventSource(stateID: .privateState)
            // Hold Left Arrow (`123`): 1 initial + 4 repeats + 1 keyUp -> cursor moves 10 -> 5
            for i in 0..<5 {
                let isRepeat = i > 0
                let ev = CGEvent(keyboardEventSource: src, virtualKey: 123, keyDown: true)!
                ev.flags = InjectedKeyFlags.resolve(current: ev.flags, modifiers: [], keyCode: 123)
                let autorepeat = InjectedKeyFlags.autorepeatFieldValue(
                    isDown: true,
                    isRepeat: isRepeat,
                    useHIDTap: false,
                    keyCode: 123
                )
                if autorepeat != 0 {
                    ev.setIntegerValueField(.keyboardEventAutorepeat, value: autorepeat)
                }
                ev.postToPid(pid)
                usleep(12_000)
            }
            let upLeft = CGEvent(keyboardEventSource: src, virtualKey: 123, keyDown: false)!
            upLeft.flags = InjectedKeyFlags.resolve(current: upLeft.flags, modifiers: [], keyCode: 123)
            upLeft.postToPid(pid)
            usleep(35_000)

            // Hold Shift + Right Arrow (`124`): 1 initial + 2 repeats + 1 keyUp -> selects {5, 3}
            for i in 0..<3 {
                let isRepeat = i > 0
                let ev = CGEvent(keyboardEventSource: src, virtualKey: 124, keyDown: true)!
                ev.flags = InjectedKeyFlags.resolve(current: ev.flags, modifiers: [.maskShift], keyCode: 124)
                let autorepeat = InjectedKeyFlags.autorepeatFieldValue(
                    isDown: true,
                    isRepeat: isRepeat,
                    useHIDTap: false,
                    keyCode: 124
                )
                if autorepeat != 0 {
                    ev.setIntegerValueField(.keyboardEventAutorepeat, value: autorepeat)
                }
                ev.postToPid(pid)
                usleep(12_000)
            }
            let upRight = CGEvent(keyboardEventSource: src, virtualKey: 124, keyDown: false)!
            upRight.flags = InjectedKeyFlags.resolve(current: upRight.flags, modifiers: [.maskShift], keyCode: 124)
            upRight.postToPid(pid)

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                let sel = textView.selectedRange()
                check(sel == NSRange(location: 5, length: 3), "expected cursor selection {5, 3} after held Left x5 + Shift+Right x3, got \(sel)")
                print("PASS InjectedKeyFlagsTests")
                exit(0)
            }
        }
        app.run()
    }
}
