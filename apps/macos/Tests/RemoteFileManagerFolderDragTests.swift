import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

private final class MockRemoteToolsSink: RemoteToolsTransportSink {
    struct DownloadCall {
        let reqID: UInt64
        let transferID: String
        let remotePath: String
        let localDestPath: String
        let offset: UInt64
    }

    struct UploadCall {
        let transferID: String
        let localPath: String
        let remotePath: String
        let offset: UInt64
    }

    var fsRequests: [[String: Any]] = []
    var downloads: [DownloadCall] = []
    var uploads: [UploadCall] = []
    var cancelledTransferIDs: [String] = []

    func sendFsRequestJSON(_ json: String) -> Bool {
        if let data = json.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            fsRequests.append(obj)
        }
        return true
    }

    func uploadFile(transferID: String, localPath: String, remotePath: String, offset: UInt64) -> Bool {
        uploads.append(UploadCall(transferID: transferID, localPath: localPath, remotePath: remotePath, offset: offset))
        return true
    }

    func downloadFile(reqID: UInt64, transferID: String, remotePath: String, localDestPath: String, offset: UInt64) -> Bool {
        downloads.append(DownloadCall(
            reqID: reqID,
            transferID: transferID,
            remotePath: remotePath,
            localDestPath: localDestPath,
            offset: offset
        ))
        return true
    }

    func cancelFileTransfer(_ transferID: String) {
        cancelledTransferIDs.append(transferID)
    }

    func openTerminal(termID: UInt32, cols: UInt32, rows: UInt32, shell: String, cwd: String) {}
    func writeTerminal(termID: UInt32, data: Data) {}
    func resizeTerminal(termID: UInt32, cols: UInt32, rows: UInt32) {}
    func closeTerminal(termID: UInt32) {}
    func sendTerminalCredit(termID: UInt32, bytes: UInt32) {}
}

@main
struct RemoteFileManagerFolderDragTests {
    private static func check(_ ok: Bool, _ message: String = "Assertion failed", line: Int = #line) {
        if !ok {
            print("FAIL RemoteFileManagerFolderDragTests at line \(line): \(message)")
            exit(1)
        }
    }

    private static func decodeEvent(_ dict: [String: Any]) -> ControlEventMessage {
        let data = try! JSONSerialization.data(withJSONObject: dict)
        return try! JSONDecoder().decode(ControlEventMessage.self, from: data)
    }

    private static func drainMainRunLoop(seconds: TimeInterval = 0.08) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    @MainActor
    static func main() {
        _ = NSApplication.shared
        let fm = FileManager.default
        let workspaceTmp = fm.temporaryDirectory
            .appendingPathComponent("openuu-fm-folder-drag-tests-\(UUID().uuidString)", isDirectory: true)
        try! fm.createDirectory(at: workspaceTmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: workspaceTmp) }

        let sink = MockRemoteToolsSink()
        let store = RemoteToolsStore(deviceName: "TestMacHost", bridge: sink, getLinkLabel: { "局域网 1ms" })
        store.updateConnectionState(connected: true, statusMessage: "Connected")
        store.currentPath = "/Users/remote/Work"

        let folderEntry = FsEntryModel(
            name: "Project.v0.13.1",
            path: "/Users/remote/Work/Project.v0.13.1",
            is_dir: true,
            is_symlink: false,
            size: 0,
            modified_ms: 1_735_000_000_000,
            readonly: false
        )
        let fileEntry = FsEntryModel(
            name: "notes.txt",
            path: "/Users/remote/Work/notes.txt",
            is_dir: false,
            is_symlink: false,
            size: 12,
            modified_ms: 1_735_000_000_000,
            readonly: false
        )
        store.entries = [folderEntry, fileEntry]

        // 1. Verify NSTableView `pasteboardWriterForRow` produces native folder & file NSFilePromiseProviders
        var sel = Set<FsEntryModel.ID>()
        var sortField = RemoteFileSortField.name
        var sortAsc = true
        let tableRep = RemoteFileTableView(
            store: store,
            entries: [folderEntry, fileEntry],
            selection: Binding(get: { sel }, set: { sel = $0 }),
            sortField: Binding(get: { sortField }, set: { sortField = $0 }),
            sortAscending: Binding(get: { sortAsc }, set: { sortAsc = $0 }),
            onRequestNewFolder: {},
            onRequestUploadPicker: {},
            onRequestRename: { _ in },
            onRequestDelete: { _ in }
        )
        let coord = tableRep.makeCoordinator()
        let scroll = NSScrollView()
        let tv = DraggableRemoteTableView()
        coord.tableView = tv
        scroll.documentView = tv

        guard let folderWriter = coord.tableView(tv, pasteboardWriterForRow: 0) as? NSFilePromiseProvider else {
            check(false, "Expected NSFilePromiseProvider for folder row")
            return
        }
        check(folderWriter.fileType == UTType.folder.identifier, "Folder row must promise UTType.folder")
        check(folderWriter.delegate != nil, "Promise delegate must be strongly retained by store")

        guard let fileWriter = coord.tableView(tv, pasteboardWriterForRow: 1) as? NSFilePromiseProvider else {
            check(false, "Expected NSFilePromiseProvider for file row")
            return
        }
        check(UTType(fileWriter.fileType)?.conforms(to: .data) == true, "File row must promise data UTI")

        // 2. Simulate Finder dropping the folder onto local Desktop where `Project.v0.13.1` ALREADY exists
        let dropDir = workspaceTmp.appendingPathComponent("Desktop", isDirectory: true)
        try! fm.createDirectory(at: dropDir, withIntermediateDirectories: true)
        let existingDir = dropDir.appendingPathComponent("Project.v0.13.1", isDirectory: true)
        try! fm.createDirectory(at: existingDir, withIntermediateDirectories: true)
        try! "untouched".write(to: existingDir.appendingPathComponent("keep.txt"), atomically: true, encoding: .utf8)

        let delegate = folderWriter.delegate!
        let promisedPlaceholderName = delegate.filePromiseProvider(folderWriter, fileNameForType: folderWriter.fileType)
        check(promisedPlaceholderName == "Project.v0.13.1.downloading", "Unexpected placeholder name: \(promisedPlaceholderName)")

        let placeholderURL = dropDir.appendingPathComponent(promisedPlaceholderName, isDirectory: true)
        final class ErrorBox: @unchecked Sendable { var error: Error? }
        let errBox = ErrorBox()
        let sem = DispatchSemaphore(value: 0)
        delegate.filePromiseProvider(folderWriter, writePromiseTo: placeholderURL) { err in
            errBox.error = err
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 2.0)
        check(errBox.error == nil, "writePromiseTo returned error: \(String(describing: errBox.error))")
        var isDirPlaceholder: ObjCBool = false
        check(
            fm.fileExists(atPath: placeholderURL.path, isDirectory: &isDirPlaceholder) && isDirPlaceholder.boolValue,
            "Placeholder directory should exist immediately after drop"
        )

        drainMainRunLoop()

        // Store should have issued recursive list_dir with show_hidden = true
        check(sink.fsRequests.count == 1, "Expected 1 initial list_dir request, got \(sink.fsRequests.count)")
        let rootReqID = (sink.fsRequests[0]["req_id"] as? NSNumber)?.uint64Value ?? 0
        check(sink.fsRequests[0]["op"] as? String == "list_dir", "Expected list_dir op")
        check(sink.fsRequests[0]["show_hidden"] as? Bool == true, "Folder download must include hidden files")

        // Respond with nested dir, empty dir, symlink dir (must be skipped!), dotfile, and 5 files (>4 concurrency cap)
        store.handleControlEvent(decodeEvent([
            "type": "fs_response",
            "req_id": rootReqID,
            "ok": true,
            "result_kind": "list_dir",
            "result_json": [
                "path": "/Users/remote/Work/Project.v0.13.1",
                "parent_path": "/Users/remote/Work",
                "entries": [
                    ["name": ".gitignore", "path": "/Users/remote/Work/Project.v0.13.1/.gitignore", "is_dir": false, "is_symlink": false, "size": 10, "modified_ms": 1, "readonly": false],
                    ["name": "src", "path": "/Users/remote/Work/Project.v0.13.1/src", "is_dir": true, "is_symlink": false, "size": 0, "modified_ms": 1, "readonly": false],
                    ["name": "empty_sub", "path": "/Users/remote/Work/Project.v0.13.1/empty_sub", "is_dir": true, "is_symlink": false, "size": 0, "modified_ms": 1, "readonly": false],
                    ["name": "loop_link", "path": "/Users/remote/Work/Project.v0.13.1/loop_link", "is_dir": true, "is_symlink": true, "size": 0, "modified_ms": 1, "readonly": false],
                    ["name": "f1.txt", "path": "/Users/remote/Work/Project.v0.13.1/f1.txt", "is_dir": false, "is_symlink": false, "size": 4, "modified_ms": 1, "readonly": false],
                    ["name": "f2.txt", "path": "/Users/remote/Work/Project.v0.13.1/f2.txt", "is_dir": false, "is_symlink": false, "size": 4, "modified_ms": 1, "readonly": false],
                    ["name": "f3.txt", "path": "/Users/remote/Work/Project.v0.13.1/f3.txt", "is_dir": false, "is_symlink": false, "size": 4, "modified_ms": 1, "readonly": false],
                    ["name": "f4.txt", "path": "/Users/remote/Work/Project.v0.13.1/f4.txt", "is_dir": false, "is_symlink": false, "size": 4, "modified_ms": 1, "readonly": false]
                ]
            ]
        ]))

        // Verify directory symlink `loop_link` was NOT traversed, while `src` and `empty_sub` were queried
        let subReqs = Array(sink.fsRequests.dropFirst())
        check(subReqs.count == 2, "Expected 2 subdir list_dir requests (src + empty_sub), got \(subReqs.count)")
        check(sink.downloads.count == 4, "Bounded concurrency should cap active downloads at 4, got \(sink.downloads.count)")

        // Respond to `src` (1 nested file) and `empty_sub` (0 files)
        for req in subReqs {
            let rid = (req["req_id"] as? NSNumber)?.uint64Value ?? 0
            let p = req["path"] as? String ?? ""
            if p.hasSuffix("/src") {
                store.handleControlEvent(decodeEvent([
                    "type": "fs_response",
                    "req_id": rid,
                    "ok": true,
                    "result_kind": "list_dir",
                    "result_json": [
                        "path": p,
                        "parent_path": "/Users/remote/Work/Project.v0.13.1",
                        "entries": [
                            ["name": "main.swift", "path": "\(p)/main.swift", "is_dir": false, "is_symlink": false, "size": 15, "modified_ms": 1, "readonly": false]
                        ]
                    ]
                ]))
            } else {
                store.handleControlEvent(decodeEvent([
                    "type": "fs_response",
                    "req_id": rid,
                    "ok": true,
                    "result_kind": "list_dir",
                    "result_json": [
                        "path": p,
                        "parent_path": "/Users/remote/Work/Project.v0.13.1",
                        "entries": []
                    ]
                ]))
            }
        }

        // Complete all queued downloads as they pump through the 4-stream pool
        var processedDownloadCount = 0
        while processedDownloadCount < sink.downloads.count {
            let call = sink.downloads[processedDownloadCount]
            processedDownloadCount += 1
            let destURL = URL(fileURLWithPath: call.localDestPath)
            try! fm.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let payload = "data:\(call.remotePath)"
            try! payload.write(to: destURL, atomically: true, encoding: .utf8)
            let byteLen = payload.utf8.count
            store.handleControlEvent(decodeEvent([
                "type": "fs_transfer_progress",
                "transfer_id": call.transferID,
                "direction": 1,
                "remote_path": call.localDestPath,
                "filename": destURL.lastPathComponent,
                "total_bytes": byteLen,
                "transferred_bytes": byteLen,
                "state": 0
            ]))
        }

        check(processedDownloadCount == 6, "Expected all 6 files (.gitignore, f1..f4, src/main.swift) downloaded, got \(processedDownloadCount)")
        check(!fm.fileExists(atPath: placeholderURL.path), ".downloading placeholder must be removed on completion")

        // Dotted folder collision must produce `Project.v0.13.1 (2)` rather than `Project.v0.13 (2).1`
        let expectedFinalDir = dropDir.appendingPathComponent("Project.v0.13.1 (2)", isDirectory: true)
        check(fm.fileExists(atPath: expectedFinalDir.path), "Expected final directory at \(expectedFinalDir.path)")
        check(
            (try? String(contentsOf: existingDir.appendingPathComponent("keep.txt"), encoding: .utf8)) == "untouched",
            "Existing folder on Desktop must not be overwritten"
        )
        check(
            fm.fileExists(atPath: expectedFinalDir.appendingPathComponent("empty_sub").path),
            "Empty subdirectory must be preserved"
        )
        check(
            (try? String(contentsOf: expectedFinalDir.appendingPathComponent(".gitignore"), encoding: .utf8)) == "data:/Users/remote/Work/Project.v0.13.1/.gitignore",
            "Hidden .gitignore inside folder must be preserved"
        )
        check(
            (try? String(contentsOf: expectedFinalDir.appendingPathComponent("src/main.swift"), encoding: .utf8)) == "data:/Users/remote/Work/Project.v0.13.1/src/main.swift",
            "Nested file src/main.swift must be downloaded into matching subdirectory"
        )
        check(store.transfers.first?.state == 0, "Folder transfer item must be marked completed")
        let recordedPath = URL(fileURLWithPath: store.transfers.first?.localDestPath ?? "").resolvingSymlinksInPath().path
        let expectedPath = expectedFinalDir.resolvingSymlinksInPath().path
        check(recordedPath == expectedPath, "Transfer queue must record final resolved directory path (got \(recordedPath), expected \(expectedPath))")

        // 2b. Empty folder drag-out test: 0 files inside folder resolves immediately to real directory
        sink.fsRequests.removeAll()
        sink.downloads.removeAll()
        let emptyFolderEntry = FsEntryModel(
            name: "EmptyFolder",
            path: "/Users/remote/Work/EmptyFolder",
            is_dir: true,
            is_symlink: false,
            size: 0,
            modified_ms: 1,
            readonly: false
        )
        let emptyPlaceholder = dropDir.appendingPathComponent("EmptyFolder.downloading", isDirectory: true)
        try! fm.createDirectory(at: emptyPlaceholder, withIntermediateDirectories: true)
        let emptyBmk = try? emptyPlaceholder.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        store.handlePromiseDropped(entry: emptyFolderEntry, placeholderURL: emptyPlaceholder, bookmark: emptyBmk)
        let emptyReqID = (sink.fsRequests[0]["req_id"] as? NSNumber)?.uint64Value ?? 0
        store.handleControlEvent(decodeEvent([
            "type": "fs_response",
            "req_id": emptyReqID,
            "ok": true,
            "result_kind": "list_dir",
            "result_json": [
                "path": "/Users/remote/Work/EmptyFolder",
                "parent_path": "/Users/remote/Work",
                "entries": []
            ]
        ]))
        var isFinalEmptyDir: ObjCBool = false
        check(!fm.fileExists(atPath: emptyPlaceholder.path), "Empty folder .downloading placeholder must be removed")
        check(
            fm.fileExists(atPath: dropDir.appendingPathComponent("EmptyFolder").path, isDirectory: &isFinalEmptyDir) && isFinalEmptyDir.boolValue,
            "Empty folder must materialize as a real directory on local machine"
        )

        // 3. Cancellation test: cancelling an in-flight promised folder cleans up placeholder & cancels active streams
        sink.fsRequests.removeAll()
        sink.downloads.removeAll()
        sink.cancelledTransferIDs.removeAll()

        let cancelFolderEntry = FsEntryModel(
            name: "HugeFolder",
            path: "/Users/remote/Work/HugeFolder",
            is_dir: true,
            is_symlink: false,
            size: 0,
            modified_ms: 1,
            readonly: false
        )
        let cancelPlaceholder = dropDir.appendingPathComponent("HugeFolder.downloading", isDirectory: true)
        try! fm.createDirectory(at: cancelPlaceholder, withIntermediateDirectories: true)
        let cancelBmk = try? cancelPlaceholder.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        store.handlePromiseDropped(entry: cancelFolderEntry, placeholderURL: cancelPlaceholder, bookmark: cancelBmk)

        let cancelListReqID = (sink.fsRequests[0]["req_id"] as? NSNumber)?.uint64Value ?? 0
        store.handleControlEvent(decodeEvent([
            "type": "fs_response",
            "req_id": cancelListReqID,
            "ok": true,
            "result_kind": "list_dir",
            "result_json": [
                "path": "/Users/remote/Work/HugeFolder",
                "parent_path": "/Users/remote/Work",
                "entries": [
                    ["name": "big.bin", "path": "/Users/remote/Work/HugeFolder/big.bin", "is_dir": false, "is_symlink": false, "size": 99_999_999, "modified_ms": 1, "readonly": false]
                ]
            ]
        ]))
        check(sink.downloads.count == 1, "Expected active child download before cancel")
        let activeFolderJobID = store.transfers.first!.id
        store.cancelTransfer(activeFolderJobID)
        check(sink.cancelledTransferIDs.count == 1, "Expected active child stream to be cancelled")
        check(!fm.fileExists(atPath: cancelPlaceholder.path), "Cancelled folder drag-out must delete .downloading placeholder")
        check(store.transfers.first?.state == 4, "Cancelled folder transfer must have state 4")

        // 4. Bidirectional check: recursive local folder upload (`uploadLocalURLs`)
        sink.fsRequests.removeAll()
        sink.uploads.removeAll()
        let localUploadRoot = workspaceTmp.appendingPathComponent("LocalFolderToUpload", isDirectory: true)
        try! fm.createDirectory(at: localUploadRoot.appendingPathComponent("nested_empty"), withIntermediateDirectories: true)
        try! fm.createDirectory(at: localUploadRoot.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try! "hello upload".write(to: localUploadRoot.appendingPathComponent("sub/readme.md"), atomically: true, encoding: .utf8)

        store.uploadLocalURLs([localUploadRoot], destDir: "/Users/remote/Work")
        let mkdirPaths = sink.fsRequests.compactMap { $0["op"] as? String == "mkdir" ? ($0["path"] as? String) : nil }
        check(mkdirPaths.contains("/Users/remote/Work/LocalFolderToUpload"), "Must mkdir uploaded root folder")
        check(mkdirPaths.contains("/Users/remote/Work/LocalFolderToUpload/nested_empty"), "Must mkdir empty subfolder")
        check(sink.uploads.count == 1, "Expected 1 uploaded file inside local folder")
        check(sink.uploads[0].remotePath == "/Users/remote/Work/LocalFolderToUpload/sub/readme.md", "Unexpected remote upload path: \(sink.uploads[0].remotePath)")

        for req in sink.fsRequests {
            if let rid = (req["req_id"] as? NSNumber)?.uint64Value {
                store.handleControlEvent(decodeEvent(["type": "fs_response", "req_id": rid, "ok": true]))
            }
        }
        store.handleControlEvent(decodeEvent([
            "type": "fs_transfer_progress",
            "transfer_id": sink.uploads[0].transferID,
            "direction": 0,
            "remote_path": sink.uploads[0].remotePath,
            "filename": "readme.md",
            "total_bytes": 12,
            "transferred_bytes": 12,
            "state": 0
        ]))
        check(store.transfers.first?.state == 0, "Recursive folder upload must complete cleanly")

        print("PASS RemoteFileManagerFolderDragTests")
    }
}
