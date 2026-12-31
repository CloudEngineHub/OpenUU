import AppKit
import Foundation

// Regression test for Issue #57 pre-paste clipboard catch-up, multi-session isolation,
// local invitation-code exclusion, FileDrop pre-paste exclusion, and re-copy after remote overwrite.
//
// Compile & run:
//   swiftc -swift-version 6 -parse-as-library \
//     apps/macos/Sources/OpenUUApp/Shared/ClipboardSyncManager.swift \
//     apps/macos/Tests/InputAndClipboardPasteTests.swift \
//     -o target/test-clipboard-prepaste && target/test-clipboard-prepaste

enum L10n {
    static func t(_ key: String) -> String { key }
    static func f(_ key: String, _ args: CVarArg...) -> String { key }
}

final class OpenUUBridge: @unchecked Sendable {
    var sentTexts: [(hash: String, text: String)] = []
    var sentImages: [(hash: String, mime: String, bytes: Int)] = []

    func sendClipboardText(hash: String, text: String) {
        sentTexts.append((hash, text))
    }

    func sendClipboardImage(hash: String, mimeType: String, data: Data) {
        sentImages.append((hash, mimeType, data.count))
    }
}

private func check(_ condition: @autoclosure () -> Bool, _ message: String, file: StaticString = #file, line: UInt = #line) {
    if !condition() {
        fputs("FAIL [\(file):\(line)]: \(message)\n", stderr)
        exit(1)
    }
}

@main
struct InputAndClipboardPasteTests {
    @MainActor
    static func main() {
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        let mgr = ClipboardSyncManager(pasteboard: pb)
        var broadcasts: [String] = []
        mgr.onSendText = { _, text in broadcasts.append(text) }

        // 1. Copy text BEFORE connecting (`start()`), then connect two peers A and B.
        pb.clearContents()
        pb.setString("before-connect-B", forType: .string)

        let peerA = OpenUUBridge()
        let peerB = OpenUUBridge()
        mgr.start()
        mgr.resetPeerState(peerA)
        mgr.resetPeerState(peerB)

        // Normal poll must NOT broadcast pre-connection clipboard automatically.
        check(!mgr.syncNowIfChanged(), "poll without target must ignore pre-connection clipboard")
        check(broadcasts.isEmpty && peerA.sentTexts.isEmpty && peerB.sentTexts.isEmpty, "nothing sent on background poll")

        // Pressing Paste in peerA pushes ONLY to peerA (unicast), not peerB or broadcast.
        check(mgr.syncNowIfChanged(target: peerA), "first paste in peerA pushes pre-connection text")
        check(peerA.sentTexts.map(\.text) == ["before-connect-B"], "peerA received pre-connection text")
        check(peerB.sentTexts.isEmpty && broadcasts.isEmpty, "peerB untouched by paste in peerA")

        // Second Paste in peerA does NOT redundantly push again (also protects remote right-click copy!).
        check(!mgr.syncNowIfChanged(target: peerA), "second paste in peerA does not re-push")
        check(peerA.sentTexts.count == 1, "peerA count stays 1")

        // Switching to peerB and pressing Paste pushes to peerB independently.
        check(mgr.syncNowIfChanged(target: peerB), "first paste in peerB pushes pre-connection text")
        check(peerB.sentTexts.map(\.text) == ["before-connect-B"], "peerB received pre-connection text")

        // 2. PeerA sends remote text "from-mac", then user re-copies "before-connect-B" and pastes in peerA.
        // Issue #99 fix: background poll immediately broadcasts the re-copied text (no longer trapped by 64-hash history),
        // and subsequent explicit paste into peerA sees peerA already holds it without double-sending.
        mgr.applyRemoteClipboard(
            hash: "remote-hash-1",
            clipKind: 0,
            text: "from-mac",
            mimeType: "text/plain",
            imageBase64: nil,
            sourceBridge: peerA
        )
        check(pb.string(forType: .string) == "from-mac", "remote text applied to pasteboard")
        check(!mgr.syncNowIfChanged(target: peerA), "pasting back into peerA right after peerA sent it does not echo")

        pb.clearContents()
        pb.setString("before-connect-B", forType: .string)
        check(mgr.syncNowIfChanged(), "background poll immediately broadcasts re-copied text after remote overwrite (#99)")
        check(broadcasts == ["before-connect-B"], "broadcast received re-copied text")
        check(!mgr.syncNowIfChanged(target: peerA), "explicit paste after broadcast does not redundantly re-push")

        // 3. Local invitation / device code (`ignoreCurrentPasteboardChange`) must NEVER be pushed on paste.
        let peerC = OpenUUBridge()
        pb.clearContents()
        pb.setString("SECRET-INVITE-CODE", forType: .string)
        mgr.ignoreCurrentPasteboardChange()
        mgr.resetPeerState(peerC)
        check(!mgr.syncNowIfChanged(target: peerC), "ignored local invite code must not leak on paste")
        check(peerC.sentTexts.isEmpty, "peerC received nothing for ignored invite code")

        // 4. Pre-connection FileDrop must NOT trigger file transfer on paste.
        mgr.stop()
        let tmpFile = FileManager.default.temporaryDirectory.appendingPathComponent("openuu-test-\(UUID().uuidString).txt")
        FileManager.default.createFile(atPath: tmpFile.path, contents: Data("file-body".utf8))
        defer { try? FileManager.default.removeItem(at: tmpFile) }

        var sentFilesCount = 0
        mgr.onSendFiles = { _ in sentFilesCount += 1 }
        pb.clearContents()
        pb.writeObjects([tmpFile as NSURL])

        let peerD = OpenUUBridge()
        mgr.start()
        mgr.resetPeerState(peerD)
        check(!mgr.syncNowIfChanged(target: peerD), "pre-connection FileDrop must not push on paste shortcut")
        check(sentFilesCount == 0, "no file transfer triggered by paste shortcut")
        mgr.stop()

        // 5. Issue #99 end-to-end bidirectional A -> B -> A sync + third-party clipboard manager echo guard.
        let pb1 = NSPasteboard.withUniqueName()
        let pb2 = NSPasteboard.withUniqueName()
        defer {
            pb1.releaseGlobally()
            pb2.releaseGlobally()
        }
        let host1 = ClipboardSyncManager(pasteboard: pb1)
        let host2 = ClipboardSyncManager(pasteboard: pb2)
        var wire1To2 = 0
        var wire2To1 = 0
        host1.onSendText = { hash, text in
            wire1To2 += 1
            host2.applyRemoteClipboard(hash: hash, clipKind: 0, text: text, mimeType: "text/plain", imageBase64: nil)
        }
        host2.onSendText = { hash, text in
            wire2To1 += 1
            host1.applyRemoteClipboard(hash: hash, clipKind: 0, text: text, mimeType: "text/plain", imageBase64: nil)
        }
        host1.start()
        host2.start()

        // Step A: Copy A on host1 -> syncs to host2
        let textA = "OpenUU-Test-A-82946173"
        let textB = "OpenUU-Test-B-37619582"
        pb1.clearContents()
        pb1.setString(textA, forType: .string)
        check(host1.syncNowIfChanged(), "first copy A broadcasts")
        check(pb2.string(forType: .string) == textA, "host2 received first A")
        check(wire1To2 == 1 && wire2To1 == 0, "no echo on first A")

        // Simulate a third-party clipboard manager on host2 rewriting host2's pasteboard with the exact same text A:
        pb2.clearContents()
        pb2.setString(textA, forType: .string)
        check(!host2.syncNowIfChanged(), "clipboard-manager rewrite of remote A on host2 must NEVER bounce back")
        check(wire2To1 == 0, "zero echo packets from host2")

        // Step B: Copy B on host1 -> syncs to host2
        pb1.clearContents()
        pb1.setString(textB, forType: .string)
        check(host1.syncNowIfChanged(), "second copy B broadcasts")
        check(pb2.string(forType: .string) == textB, "host2 received B")
        check(wire1To2 == 2 && wire2To1 == 0, "counts after B")

        // Step A again: Re-copy A on host1 -> MUST sync to host2 and overwrite B!
        pb1.clearContents()
        pb1.setString(textA, forType: .string)
        check(host1.syncNowIfChanged(), "third copy A (A -> B -> A) MUST broadcast (#99)")
        check(pb2.string(forType: .string) == textA, "host2 pasteboard updated back to A (#99)")
        check(wire1To2 == 3 && wire2To1 == 0, "clean 3-step A -> B -> A without echo")

        // 6. Programmatic Copy-icon marker (`org.nspasteboard.AutoGeneratedType`, e.g. Codex content blocks) MUST sync,
        // while `org.nspasteboard.ConcealedType` (password managers) MUST remain blocked.
        pb1.clearContents()
        let autoGenType = NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType")
        pb1.declareTypes([.string, autoGenType], owner: nil)
        pb1.setString("codex-block-snippet-123", forType: .string)
        pb1.setData(Data(), forType: autoGenType)
        check(host1.syncNowIfChanged(), "AutoGeneratedType programmatic Copy-button text must sync")
        check(pb2.string(forType: .string) == "codex-block-snippet-123", "host2 received Codex block copy")

        pb1.clearContents()
        let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
        pb1.declareTypes([.string, concealedType], owner: nil)
        pb1.setString("super-secret-password", forType: .string)
        pb1.setData(Data(), forType: concealedType)
        check(!host1.syncNowIfChanged(), "ConcealedType password must be blocked")
        check(pb2.string(forType: .string) == "codex-block-snippet-123", "host2 pasteboard untouched by password copy")

        host1.stop()
        host2.stop()
        print("PASS InputAndClipboardPasteTests")
    }
}
