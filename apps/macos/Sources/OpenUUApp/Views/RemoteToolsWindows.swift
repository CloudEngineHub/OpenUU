import AppKit
import SwiftTerm
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Transport Protocol

protocol RemoteToolsTransportSink: AnyObject {
    @discardableResult
    func sendFsRequestJSON(_ json: String) -> Bool
    @discardableResult
    func uploadFile(transferID: String, localPath: String, remotePath: String, offset: UInt64) -> Bool
    @discardableResult
    func downloadFile(reqID: UInt64, transferID: String, remotePath: String, localDestPath: String, offset: UInt64) -> Bool
    func cancelFileTransfer(_ transferID: String)
    func openTerminal(termID: UInt32, cols: UInt32, rows: UInt32, shell: String, cwd: String)
    func writeTerminal(termID: UInt32, data: Data)
    func resizeTerminal(termID: UInt32, cols: UInt32, rows: UInt32)
    func closeTerminal(termID: UInt32)
    func sendTerminalCredit(termID: UInt32, bytes: UInt32)
}

extension OpenUUBridge: RemoteToolsTransportSink {}

// MARK: - Models

struct FsTransferItem: Identifiable, Sendable {
    let id: String
    let direction: UInt32 // 0 = upload, 1 = download
    var filename: String
    var remotePath: String
    var localDestPath: String
    var totalBytes: UInt64
    var transferredBytes: UInt64
    var state: UInt32 // 0=completed, 1=started, 2=progress, 3=failed, 4=cancelled
    var error: String
    var linkMode: String
    var isDirectory: Bool = false
    var subtitle: String = ""
}

struct FsPreviewContent: Identifiable {
    let id = UUID()
    let title: String
    let mimeType: String
    let data: Data
    let truncated: Bool
    let totalSize: UInt64
}

// MARK: - Native Finder File/Folder Promise Delegate

/// Retained by `RemoteToolsStore` across drag-out sessions because `NSFilePromiseProvider.delegate` is weak.
final class RemoteFsPromiseDelegate: NSObject, NSFilePromiseProviderDelegate, @unchecked Sendable {
    private static let promiseQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "ren.onekb.openuu.remotefs.promise"
        q.maxConcurrentOperationCount = 4
        q.qualityOfService = .userInitiated
        return q
    }()

    let id = UUID()
    let entry: FsEntryModel
    private let onPromiseDropped: @Sendable (FsEntryModel, URL, Data?, UUID) -> Void

    init(
        entry: FsEntryModel,
        onPromiseDropped: @escaping @Sendable (FsEntryModel, URL, Data?, UUID) -> Void
    ) {
        self.entry = entry
        self.onPromiseDropped = onPromiseDropped
        super.init()
    }

    func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
        Self.promiseQueue
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        let safe = RemoteToolsStore.sanitizeLocalComponent(entry.name, fallback: entry.is_dir ? "Folder" : "file.bin")
        return "\(safe).downloading"
    }

    func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider,
        writePromiseTo url: URL,
        completionHandler: @escaping (Error?) -> Void
    ) {
        let fm = FileManager.default
        do {
            if entry.is_dir {
                try fm.createDirectory(at: url, withIntermediateDirectories: true)
            } else {
                let parent = url.deletingLastPathComponent()
                if !fm.fileExists(atPath: parent.path) {
                    try fm.createDirectory(at: parent, withIntermediateDirectories: true)
                }
                guard fm.createFile(atPath: url.path, contents: Data()) else {
                    throw NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError)
                }
            }
        } catch {
            completionHandler(error)
            return
        }

        let bookmark = try? url.bookmarkData(
            options: .minimalBookmark,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        completionHandler(nil)
        onPromiseDropped(entry, url, bookmark, id)
    }
}

// MARK: - Remote Terminal Tab

@MainActor
final class RemoteTerminalTab: Identifiable, ObservableObject {
    let id: UInt32
    @Published var shellName: String
    @Published var cwd: String
    @Published var cols: Int = 100
    @Published var rows: Int = 30
    @Published var closed: Bool = false
    @Published var errorMessage: String? = nil

    let terminalView: TerminalView
    private var resizeWorkItem: DispatchWorkItem?
    private weak var store: RemoteToolsStore?

    init(id: UInt32, shellName: String, cwd: String, fontSize: CGFloat, store: RemoteToolsStore) {
        self.id = id
        self.shellName = shellName
        self.cwd = cwd
        self.store = store

        let tv = TerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
        tv.font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        tv.nativeForegroundColor = NSColor(white: 0.93, alpha: 1.0)
        tv.nativeBackgroundColor = NSColor(red: 0.08, green: 0.08, blue: 0.10, alpha: 1.0)
        tv.caretColor = NSColor(red: 0.35, green: 0.68, blue: 1.0, alpha: 1.0)
        tv.optionAsMetaKey = false
        self.terminalView = tv
        tv.terminalDelegate = self
    }

    func feedRawBytes(_ data: Data) {
        let bytes = [UInt8](data)
        terminalView.feed(byteArray: bytes[...])
    }

    func updateFontSize(_ size: CGFloat) {
        terminalView.font = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }

    func clearBuffer() {
        let seq = Array("\u{1B}[2J\u{1B}[3J\u{1B}[H".utf8)
        terminalView.feed(byteArray: seq[...])
        terminalView.needsDisplay = true
    }
}

extension RemoteTerminalTab: TerminalViewDelegate {
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        let clampedCols = max(20, min(500, newCols))
        let clampedRows = max(5, min(200, newRows))
        if clampedCols == cols && clampedRows == rows { return }
        cols = clampedCols
        rows = clampedRows
        resizeWorkItem?.cancel()
        let tid = id
        let work = DispatchWorkItem { [weak self] in
            self?.store?.sendTerminalResize(termID: tid, cols: UInt32(clampedCols), rows: UInt32(clampedRows))
        }
        resizeWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
    }

    func setTerminalTitle(source: TerminalView, title: String) {
        // Ignore empty or noise titles; keep clean tab label
    }

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        guard let dir = directory, !dir.isEmpty else { return }
        if let url = URL(string: dir), url.isFileURL {
            cwd = url.path
        } else {
            cwd = dir
        }
    }

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        store?.sendTerminalRawBytes(termID: id, data: Data(data))
    }

    func scrolled(source: TerminalView, position: Double) {}
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        if let url = URL(string: link) {
            NSWorkspace.shared.open(url)
        }
    }
    func bell(source: TerminalView) {
        NSSound.beep()
    }
    func clipboardCopy(source: TerminalView, content: Data) {
        if let str = String(data: content, encoding: .utf8) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(str, forType: .string)
        }
    }
    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}

// MARK: - SwiftTerm NSViewRepresentable Wrapper

private struct SwiftTermHostView: NSViewRepresentable {
    let tab: RemoteTerminalTab

    func makeNSView(context: Context) -> NSView {
        let container = NSView(frame: .zero)
        attach(tab.terminalView, to: container)
        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if nsView.subviews.first !== tab.terminalView {
            nsView.subviews.forEach { $0.removeFromSuperview() }
            attach(tab.terminalView, to: nsView)
        }
        DispatchQueue.main.async {
            nsView.window?.makeFirstResponder(tab.terminalView)
        }
    }

    private func attach(_ tv: TerminalView, to container: NSView) {
        tv.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(tv)
        NSLayoutConstraint.activate([
            tv.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            tv.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            tv.topAnchor.constraint(equalTo: container.topAnchor),
            tv.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
    }
}

// MARK: - Remote Tools Store

@MainActor
final class RemoteToolsStore: ObservableObject {
    private static let maxConcurrentFolderStreams = 4

    enum FolderDownloadMode {
        case directDestination(parentDir: URL, preferredName: String)
        case promisedDragOut(placeholderURL: URL, bookmark: Data?)
    }

    private struct QueuedDownloadFile {
        let remotePath: String
        let localURL: URL
        let size: UInt64
    }

    private struct FolderDownloadJob {
        let jobID: String
        let folderName: String
        let remoteRootPath: String
        let stageContainerDir: URL
        let stagingRootDir: URL
        let mode: FolderDownloadMode
        var pendingListReqIDs: Set<UInt64> = []
        var visitedRemoteDirs: Set<String> = []
        var queuedFiles: [QueuedDownloadFile] = []
        var activeChildTransfers: [String: (size: UInt64, transferred: UInt64)] = [:]
        var nextChildSeq: Int = 1
        var totalDiscoveredFiles: Int = 0
        var completedFiles: Int = 0
        var totalDiscoveredBytes: UInt64 = 0
        var completedBytes: UInt64 = 0
        var isCancelled: Bool = false
        var failedError: String? = nil
    }

    private struct QueuedUploadFile {
        let localURL: URL
        let remotePath: String
        let size: UInt64
    }

    private struct FolderUploadJob {
        let jobID: String
        let folderName: String
        let localRootPath: String
        let remoteRootPath: String
        var pendingMkdirReqIDs: Set<UInt64> = []
        var queuedFiles: [QueuedUploadFile] = []
        var activeChildTransfers: [String: (size: UInt64, transferred: UInt64)] = [:]
        var nextChildSeq: Int = 1
        let totalFiles: Int
        var completedFiles: Int = 0
        let totalBytes: UInt64
        var completedBytes: UInt64 = 0
        var isCancelled: Bool = false
        var failedError: String? = nil
    }

    let deviceName: String
    private weak var bridge: (any RemoteToolsTransportSink)?
    private let getLinkLabel: () -> String

    @Published var isSessionConnected: Bool = false
    @Published var connectionStatusText: String = ""

    @Published var roots: [FsRootEntryModel] = []
    @Published var entries: [FsEntryModel] = []
    @Published var currentPath: String = ""
    @Published var parentPath: String = ""
    @Published var pathSeparator: String = "/"
    @Published var showHidden: Bool = false
    @Published var searchQuery: String = ""
    @Published var fsError: String? = nil
    @Published var isLoadingDir: Bool = false
    @Published var transfers: [FsTransferItem] = []
    @Published var previewItem: FsPreviewContent? = nil
    @Published var isInternalRowDragActive: Bool = false

    @Published var terminalTabs: [RemoteTerminalTab] = []
    @Published var activeTermID: UInt32? = nil
    @Published var termFontSize: CGFloat = 13

    private var pendingOpenFilesPath: String? = nil
    private var pendingOpenTermCwd: String? = nil

    private var nextReqID: UInt64 = 1
    private var nextTermID: UInt32 = 1
    private var history: [String] = []
    private var historyIdx: Int = -1
    private var pendingOps: [UInt64: String] = [:]
    private var downloadDestByID: [String: String] = [:]
    private var singleDownloadTIDByReqID: [UInt64: String] = [:]
    private var promisedFileStagingByID: [String: URL] = [:]

    private var folderDownloads: [String: FolderDownloadJob] = [:]
    private var folderListTargetByReqID: [UInt64: (jobID: String, localDir: URL)] = [:]
    private var folderDownloadChildByReqID: [UInt64: String] = [:]
    private var folderJobByChildDownloadTID: [String: String] = [:]

    private var folderUploads: [String: FolderUploadJob] = [:]
    private var folderUploadByMkdirReqID: [UInt64: String] = [:]
    private var folderUploadByChildTID: [String: String] = [:]

    private var retainedPromiseDelegates: [UUID: RemoteFsPromiseDelegate] = [:]
    private var delegateCleanupTasks: [UUID: Task<Void, Never>] = [:]

    private var fileWindow: NSWindow?
    private var termWindow: NSWindow?

    init(deviceName: String, bridge: any RemoteToolsTransportSink, getLinkLabel: @escaping () -> String) {
        self.deviceName = deviceName
        self.bridge = bridge
        self.getLinkLabel = getLinkLabel
    }

    var linkBadgeText: String {
        getLinkLabel()
    }

    var canGoBack: Bool { historyIdx > 0 }
    var canGoForward: Bool { historyIdx >= 0 && historyIdx + 1 < history.count }

    var activeTransferCount: Int {
        transfers.filter { $0.state == 1 || $0.state == 2 }.count
    }

    var overallTransferProgress: Double {
        let active = transfers.filter { $0.state == 1 || $0.state == 2 }
        let total = active.reduce(UInt64(0)) { $0 + $1.totalBytes }
        guard total > 0 else { return 0 }
        let done = active.reduce(UInt64(0)) { $0 + $1.transferredBytes }
        return min(1.0, Double(done) / Double(total))
    }

    var filteredEntries: [FsEntryModel] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty { return entries }
        return entries.filter { $0.name.lowercased().contains(q) }
    }

    var breadcrumbSegments: [(label: String, path: String)] {
        guard !currentPath.isEmpty else { return [] }
        let sep = pathSeparator
        if sep == "\\" {
            let parts = currentPath.split(separator: "\\", omittingEmptySubsequences: true).map(String.init)
            var out: [(String, String)] = []
            var acc = ""
            for (i, part) in parts.enumerated() {
                acc = i == 0 ? "\(part)\\" : (acc.hasSuffix("\\") ? "\(acc)\(part)" : "\(acc)\\\(part)")
                out.append((part, acc))
            }
            return out
        } else {
            var out: [(String, String)] = [("/", "/")]
            let parts = currentPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            var acc = ""
            for part in parts {
                acc += "/\(part)"
                out.append((part, acc))
            }
            return out
        }
    }

    func updateConnectionState(connected: Bool, statusMessage: String) {
        let becameConnected = connected && !isSessionConnected
        let becameDisconnected = !connected && isSessionConnected
        isSessionConnected = connected
        connectionStatusText = statusMessage
        if becameDisconnected {
            failAllActiveTransfersOnDisconnect()
        }
        if becameConnected {
            if let path = pendingOpenFilesPath {
                pendingOpenFilesPath = nil
                if roots.isEmpty { requestRoots() }
                if !path.isEmpty { navigate(to: path) }
            }
            if let cwd = pendingOpenTermCwd {
                pendingOpenTermCwd = nil
                if terminalTabs.isEmpty || !cwd.isEmpty {
                    openNewTerminalTab(cwd: cwd)
                }
            }
        }
    }

    // MARK: - Window Presenters

    func presentFileManager(initialPath: String = "") {
        if let win = fileWindow {
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            if isSessionConnected {
                if roots.isEmpty { requestRoots() }
                if !initialPath.isEmpty && initialPath != currentPath {
                    navigate(to: initialPath)
                }
            } else {
                pendingOpenFilesPath = initialPath
            }
            return
        }
        let view = RemoteFileManagerView(store: self)
        let host = NSHostingController(rootView: view)
        let win = NSWindow(contentViewController: host)
        win.title = "文件管理 · \(deviceName)"
        win.setContentSize(NSSize(width: 960, height: 640))
        win.minSize = NSSize(width: 680, height: 440)
        win.center()
        win.isReleasedWhenClosed = false
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.fileWindow = win
        if isSessionConnected {
            if roots.isEmpty { requestRoots() }
            if !initialPath.isEmpty { navigate(to: initialPath) }
        } else {
            pendingOpenFilesPath = initialPath
        }
    }

    func presentTerminal(cwd: String = "") {
        if let win = termWindow {
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            if isSessionConnected {
                if terminalTabs.isEmpty || !cwd.isEmpty {
                    openNewTerminalTab(cwd: cwd)
                }
            } else {
                pendingOpenTermCwd = cwd
            }
            return
        }
        let view = RemoteTerminalView(store: self)
        let host = NSHostingController(rootView: view)
        let win = NSWindow(contentViewController: host)
        win.title = "远程终端 · \(deviceName)"
        win.setContentSize(NSSize(width: 860, height: 560))
        win.minSize = NSSize(width: 540, height: 360)
        win.center()
        win.isReleasedWhenClosed = false
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.termWindow = win
        if isSessionConnected {
            if terminalTabs.isEmpty || !cwd.isEmpty {
                openNewTerminalTab(cwd: cwd)
            }
        } else {
            pendingOpenTermCwd = cwd
        }
    }

    func closeWindows() {
        fileWindow?.close()
        termWindow?.close()
        fileWindow = nil
        termWindow = nil
    }

    // MARK: - File Manager Navigation & CRUD

    func requestRoots() {
        guard isSessionConnected else { return }
        _ = sendFsDict(["op": "get_roots"], tag: "get_roots")
    }

    func navigate(to path: String) {
        listDir(path, recordHistory: true)
    }

    func goBack() {
        guard canGoBack else { return }
        historyIdx -= 1
        listDir(history[historyIdx], recordHistory: false)
    }

    func goForward() {
        guard canGoForward else { return }
        historyIdx += 1
        listDir(history[historyIdx], recordHistory: false)
    }

    func goUp() {
        guard !parentPath.isEmpty else { return }
        navigate(to: parentPath)
    }

    func listDir(_ path: String, recordHistory: Bool = true) {
        guard isSessionConnected else { return }
        isLoadingDir = true
        fsError = nil
        _ = sendFsDict(
            ["op": "list_dir", "path": path, "show_hidden": showHidden],
            tag: recordHistory ? "list_dir_record" : "list_dir"
        )
    }

    func createFolder(named name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        _ = sendFsDict(["op": "mkdir", "path": joinPath(currentPath, trimmed)], tag: "mutate")
    }

    func renameEntry(_ entry: FsEntryModel, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != entry.name else { return }
        let parent = parentOfRemotePath(entry.path)
        _ = sendFsDict(["op": "rename", "from_path": entry.path, "to_path": joinPath(parent, trimmed)], tag: "mutate")
    }

    func deleteEntries(_ targets: [FsEntryModel]) {
        for entry in targets {
            _ = sendFsDict(["op": "delete", "path": entry.path, "recursive": entry.is_dir], tag: "mutate")
        }
    }

    func previewEntry(_ entry: FsEntryModel) {
        guard !entry.is_dir else { return }
        _ = sendFsDict(["op": "preview", "path": entry.path, "max_bytes": 262_144], tag: "preview")
    }

    // MARK: - Drag-Out Promise Creation (Files & Folders -> Controller Machine)

    func makeFilePromiseProvider(for entry: FsEntryModel) -> NSFilePromiseProvider {
        let delegate = RemoteFsPromiseDelegate(entry: entry) { [weak self] droppedEntry, placeholderURL, bookmark, delegateID in
            Task { @MainActor [weak self] in
                self?.handlePromiseDropped(
                    entry: droppedEntry,
                    placeholderURL: placeholderURL,
                    bookmark: bookmark,
                    delegateID: delegateID
                )
            }
        }
        let delegateID = delegate.id
        retainedPromiseDelegates[delegateID] = delegate
        delegateCleanupTasks[delegateID] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(120))
            guard !Task.isCancelled, let self else { return }
            self.retainedPromiseDelegates.removeValue(forKey: delegateID)
            self.delegateCleanupTasks.removeValue(forKey: delegateID)
        }

        let fileType: String
        if entry.is_dir {
            fileType = UTType.folder.identifier
        } else {
            let ext = (entry.name as NSString).pathExtension
            let utType = (!ext.isEmpty ? UTType(filenameExtension: ext) : nil)
                .flatMap { $0.conforms(to: .data) ? $0 : nil } ?? .data
            fileType = utType.identifier
        }
        return NSFilePromiseProvider(fileType: fileType, delegate: delegate)
    }

    func noteTableDragSessionBegan() {
        isInternalRowDragActive = true
    }

    func noteTableDragSessionEnded() {
        isInternalRowDragActive = false
        let remainingIDs = Array(retainedPromiseDelegates.keys)
        for id in remainingIDs {
            delegateCleanupTasks[id]?.cancel()
            delegateCleanupTasks[id] = Task { @MainActor [weak self] in
                // Keep delegates alive briefly after drag end so Finder's async `writePromiseTo` always resolves.
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled, let self else { return }
                self.retainedPromiseDelegates.removeValue(forKey: id)
                self.delegateCleanupTasks.removeValue(forKey: id)
            }
        }
    }

    func handlePromiseDropped(
        entry: FsEntryModel,
        placeholderURL: URL,
        bookmark: Data?,
        delegateID: UUID? = nil
    ) {
        if let delegateID {
            delegateCleanupTasks[delegateID]?.cancel()
            delegateCleanupTasks.removeValue(forKey: delegateID)
            retainedPromiseDelegates.removeValue(forKey: delegateID)
        }

        guard bridge != nil, isSessionConnected else {
            try? FileManager.default.removeItem(at: placeholderURL)
            return
        }

        if entry.is_dir {
            startFolderDownload(
                entry,
                mode: .promisedDragOut(placeholderURL: placeholderURL, bookmark: bookmark)
            )
        } else {
            startPromisedFileDownload(entry, placeholderURL: placeholderURL, bookmark: bookmark)
        }
    }

    // MARK: - Uploads (Files & Recursive Folders)

    func uploadLocalURLs(_ urls: [URL], destDir: String? = nil) {
        guard let bridge, isSessionConnected else { return }
        let targetDir = destDir ?? currentPath
        let fm = FileManager.default

        for rawURL in urls {
            let url = rawURL.standardizedFileURL
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }

            if isDir.boolValue {
                startFolderUpload(localFolderURL: url, remoteParentDir: targetDir)
            } else {
                let tid = "mac-up-\(UUID().uuidString.prefix(8))"
                let remotePath = joinPath(targetDir, url.lastPathComponent)
                let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? 0
                upsertTransfer(FsTransferItem(
                    id: tid,
                    direction: 0,
                    filename: url.lastPathComponent,
                    remotePath: remotePath,
                    localDestPath: url.path,
                    totalBytes: size,
                    transferredBytes: 0,
                    state: 1,
                    error: "",
                    linkMode: linkBadgeText
                ))
                _ = bridge.uploadFile(transferID: tid, localPath: url.path, remotePath: remotePath, offset: 0)
            }
        }
    }

    private func startFolderUpload(localFolderURL: URL, remoteParentDir: String) {
        guard isSessionConnected else { return }
        let fm = FileManager.default
        let folderName = localFolderURL.lastPathComponent
        let remoteRoot = joinPath(remoteParentDir, folderName)
        let jobID = "mac-fup-\(UUID().uuidString.prefix(8))"

        var remoteDirsToCreate: [String] = [remoteRoot]
        var filesToUpload: [QueuedUploadFile] = []
        var totalBytes: UInt64 = 0
        let resolvedRootURL = localFolderURL.resolvingSymlinksInPath().standardizedFileURL
        let rootPath = resolvedRootURL.path
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : (rootPath + "/")

        if let enumerator = fm.enumerator(
            at: resolvedRootURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey],
            options: []
        ) {
            for case let itemURL as URL in enumerator {
                let values = try? itemURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey])
                if values?.isSymbolicLink == true {
                    if values?.isDirectory == true {
                        enumerator.skipDescendants()
                    }
                    continue
                }
                let itemPath = itemURL.resolvingSymlinksInPath().standardizedFileURL.path
                guard itemPath.hasPrefix(rootPrefix) else { continue }
                let relSubpath = String(itemPath.dropFirst(rootPrefix.count))
                let relParts = relSubpath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
                guard !relParts.isEmpty else { continue }
                var remoteItemPath = remoteRoot
                for part in relParts {
                    remoteItemPath = joinPath(remoteItemPath, part)
                }

                if values?.isDirectory == true {
                    remoteDirsToCreate.append(remoteItemPath)
                } else {
                    let fSize = UInt64(max(0, values?.fileSize ?? 0))
                    totalBytes += fSize
                    filesToUpload.append(QueuedUploadFile(
                        localURL: itemURL,
                        remotePath: remoteItemPath,
                        size: fSize
                    ))
                }
            }
        }

        var job = FolderUploadJob(
            jobID: jobID,
            folderName: folderName,
            localRootPath: localFolderURL.path,
            remoteRootPath: remoteRoot,
            queuedFiles: filesToUpload,
            totalFiles: filesToUpload.count,
            totalBytes: totalBytes
        )

        for dirPath in remoteDirsToCreate {
            if let reqID = sendFsDict(["op": "mkdir", "path": dirPath], tag: "folder_upload_mkdir") {
                job.pendingMkdirReqIDs.insert(reqID)
                folderUploadByMkdirReqID[reqID] = jobID
            }
        }

        folderUploads[jobID] = job
        upsertTransfer(FsTransferItem(
            id: jobID,
            direction: 0,
            filename: folderName,
            remotePath: remoteRoot,
            localDestPath: localFolderURL.path,
            totalBytes: totalBytes,
            transferredBytes: 0,
            state: 1,
            error: "",
            linkMode: linkBadgeText,
            isDirectory: true,
            subtitle: filesToUpload.isEmpty ? "正在创建目录…" : "0 / \(filesToUpload.count) 个文件"
        ))

        pumpFolderUploadQueue(jobID)
        checkFolderUploadCompletion(jobID)
    }

    private func pumpFolderUploadQueue(_ jobID: String) {
        guard let bridge, isSessionConnected, var job = folderUploads[jobID] else { return }
        guard !job.isCancelled, job.failedError == nil else { return }

        while job.activeChildTransfers.count < Self.maxConcurrentFolderStreams && !job.queuedFiles.isEmpty {
            let next = job.queuedFiles.removeFirst()
            let childTID = "\(jobID)-u\(job.nextChildSeq)"
            job.nextChildSeq += 1
            job.activeChildTransfers[childTID] = (size: next.size, transferred: 0)
            folderUploadByChildTID[childTID] = jobID
            _ = bridge.uploadFile(
                transferID: childTID,
                localPath: next.localURL.path,
                remotePath: next.remotePath,
                offset: 0
            )
        }
        folderUploads[jobID] = job
    }

    private func updateFolderUploadProgressUI(_ jobID: String) {
        guard let job = folderUploads[jobID] else { return }
        let inFlight = job.activeChildTransfers.values.reduce(UInt64(0)) { $0 + $1.transferred }
        let transferred = min(job.totalBytes, job.completedBytes + inFlight)
        upsertTransfer(FsTransferItem(
            id: jobID,
            direction: 0,
            filename: job.folderName,
            remotePath: job.remoteRootPath,
            localDestPath: job.localRootPath,
            totalBytes: job.totalBytes,
            transferredBytes: transferred,
            state: 2,
            error: "",
            linkMode: linkBadgeText,
            isDirectory: true,
            subtitle: "\(job.completedFiles) / \(job.totalFiles) 个文件"
        ))
    }

    private func checkFolderUploadCompletion(_ jobID: String) {
        guard let job = folderUploads[jobID] else { return }
        guard !job.isCancelled,
              job.failedError == nil,
              job.pendingMkdirReqIDs.isEmpty,
              job.queuedFiles.isEmpty,
              job.activeChildTransfers.isEmpty else {
            return
        }
        folderUploads.removeValue(forKey: jobID)
        upsertTransfer(FsTransferItem(
            id: jobID,
            direction: 0,
            filename: job.folderName,
            remotePath: job.remoteRootPath,
            localDestPath: job.localRootPath,
            totalBytes: job.totalBytes,
            transferredBytes: job.totalBytes,
            state: 0,
            error: "",
            linkMode: linkBadgeText,
            isDirectory: true,
            subtitle: job.totalFiles == 0 ? "空文件夹" : "共 \(job.totalFiles) 个文件"
        ))
        if fileWindow?.isVisible == true {
            listDir(currentPath, recordHistory: false)
        }
    }

    private func failFolderUploadJob(_ jobID: String, error: String) {
        guard var job = folderUploads[jobID], !job.isCancelled else { return }
        job.failedError = error
        let activeIDs = Array(job.activeChildTransfers.keys)
        job.activeChildTransfers.removeAll()
        job.queuedFiles.removeAll()
        folderUploads.removeValue(forKey: jobID)
        for childTID in activeIDs {
            folderUploadByChildTID.removeValue(forKey: childTID)
            bridge?.cancelFileTransfer(childTID)
        }
        upsertTransfer(FsTransferItem(
            id: jobID,
            direction: 0,
            filename: job.folderName,
            remotePath: job.remoteRootPath,
            localDestPath: job.localRootPath,
            totalBytes: job.totalBytes,
            transferredBytes: job.completedBytes,
            state: 3,
            error: error,
            linkMode: linkBadgeText,
            isDirectory: true
        ))
    }

    // MARK: - Downloads (Single File & Recursive Folder)

    func downloadEntryWithSavePanel(_ entry: FsEntryModel) {
        if entry.is_dir {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = false
            panel.canCreateDirectories = true
            panel.message = "选择保存文件夹「\(entry.name)」的本地目录"
            panel.prompt = "下载到此目录"
            guard panel.runModal() == .OK, let parentDir = panel.url else { return }
            startFolderDownload(
                entry,
                mode: .directDestination(
                    parentDir: parentDir,
                    preferredName: Self.sanitizeLocalComponent(entry.name, fallback: "Folder")
                )
            )
        } else {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = entry.name
            panel.canCreateDirectories = true
            guard panel.runModal() == .OK, let dest = panel.url else { return }
            startDownload(entry, to: dest.path)
        }
    }

    func downloadEntriesWithFolderPicker(_ targets: [FsEntryModel]) {
        guard !targets.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.message = "选择保存所选 \(targets.count) 项的本地目录"
        panel.prompt = "下载到此目录"
        guard panel.runModal() == .OK, let destDir = panel.url else { return }
        downloadEntries(targets, toDirectory: destDir)
    }

    func downloadEntriesToDownloadsFolder(_ targets: [FsEntryModel]) {
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
        downloadEntries(targets, toDirectory: downloads)
    }

    func downloadEntries(_ targets: [FsEntryModel], toDirectory parentDir: URL) {
        try? FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        for entry in targets {
            let cleanName = Self.sanitizeLocalComponent(entry.name, fallback: entry.is_dir ? "Folder" : "file.bin")
            if entry.is_dir {
                startFolderDownload(
                    entry,
                    mode: .directDestination(parentDir: parentDir, preferredName: cleanName)
                )
            } else {
                let destURL = DragOutTransferCoordinator.uniqueDestinationURL(
                    in: parentDir,
                    preferredName: cleanName,
                    isDirectory: false
                )
                startDownload(entry, to: destURL.path)
            }
        }
    }

    private func startPromisedFileDownload(_ entry: FsEntryModel, placeholderURL: URL, bookmark: Data?) {
        guard bridge != nil, isSessionConnected else {
            try? FileManager.default.removeItem(at: placeholderURL)
            return
        }
        let tid = "mac-pdl-\(UUID().uuidString.prefix(8))"
        let cleanName = Self.sanitizeLocalComponent(entry.name, fallback: "file.bin")
        let stageDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("openuu-fs-dragdl-\(tid)", isDirectory: true)
        try? FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true)
        let stagedFileURL = stageDir.appendingPathComponent(cleanName)
        promisedFileStagingByID[tid] = stagedFileURL

        DragOutTransferCoordinator.shared.registerExternalPromisedTransfer(
            blobID: tid,
            filename: cleanName,
            totalBytes: entry.size,
            isDirectory: false,
            placeholderURL: placeholderURL,
            bookmark: bookmark,
            onCancel: { [weak self] in
                self?.cancelTransfer(tid, initiatedByCoordinator: true)
            },
            onFinalizedURL: { [weak self] finalURL in
                self?.updateCompletedLocalDest(tid: tid, finalPath: finalURL.path)
            }
        )

        startDownload(entry, to: stagedFileURL.path, customTransferID: tid)
    }

    private func startDownload(_ entry: FsEntryModel, to localDestPath: String, customTransferID: String? = nil) {
        guard let bridge, isSessionConnected else { return }
        let tid = customTransferID ?? "mac-dl-\(UUID().uuidString.prefix(8))"
        let reqID = nextReqID
        nextReqID += 1
        downloadDestByID[tid] = localDestPath
        singleDownloadTIDByReqID[reqID] = tid
        upsertTransfer(FsTransferItem(
            id: tid,
            direction: 1,
            filename: entry.name,
            remotePath: entry.path,
            localDestPath: localDestPath,
            totalBytes: entry.size,
            transferredBytes: 0,
            state: 1,
            error: "",
            linkMode: linkBadgeText
        ))
        _ = bridge.downloadFile(reqID: reqID, transferID: tid, remotePath: entry.path, localDestPath: localDestPath, offset: 0)
    }

    func startFolderDownload(_ entry: FsEntryModel, mode: FolderDownloadMode) {
        guard isSessionConnected else {
            if case .promisedDragOut(let placeholderURL, _) = mode {
                try? FileManager.default.removeItem(at: placeholderURL)
            }
            return
        }

        let jobID = "mac-fdl-\(UUID().uuidString.prefix(8))"
        let cleanFolderName = Self.sanitizeLocalComponent(entry.name, fallback: "Folder")
        let stageContainer = FileManager.default.temporaryDirectory
            .appendingPathComponent("openuu-folder-dl-\(jobID)", isDirectory: true)
        let stagingRoot = stageContainer.appendingPathComponent(cleanFolderName, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
        } catch {
            if case .promisedDragOut(let placeholderURL, _) = mode {
                try? FileManager.default.removeItem(at: placeholderURL)
            }
            fsError = "无法创建本地临时目录：\(error.localizedDescription)"
            return
        }

        var initialDestDisplay = ""
        switch mode {
        case .directDestination(let parentDir, let preferredName):
            initialDestDisplay = parentDir.appendingPathComponent(preferredName).path
        case .promisedDragOut(let placeholderURL, let bookmark):
            initialDestDisplay = placeholderURL.deletingLastPathComponent().appendingPathComponent(cleanFolderName).path
            DragOutTransferCoordinator.shared.registerExternalPromisedTransfer(
                blobID: jobID,
                filename: cleanFolderName,
                totalBytes: 0,
                isDirectory: true,
                placeholderURL: placeholderURL,
                bookmark: bookmark,
                onCancel: { [weak self] in
                    self?.cancelTransfer(jobID, initiatedByCoordinator: true)
                },
                onFinalizedURL: { [weak self] finalURL in
                    self?.updateCompletedLocalDest(tid: jobID, finalPath: finalURL.path)
                }
            )
        }

        var job = FolderDownloadJob(
            jobID: jobID,
            folderName: cleanFolderName,
            remoteRootPath: entry.path,
            stageContainerDir: stageContainer,
            stagingRootDir: stagingRoot,
            mode: mode
        )
        job.visitedRemoteDirs.insert(entry.path)

        guard let reqID = sendFsDict(
            ["op": "list_dir", "path": entry.path, "show_hidden": true],
            tag: "folder_dl_list"
        ) else {
            try? FileManager.default.removeItem(at: stageContainer)
            if case .promisedDragOut = mode {
                DragOutTransferCoordinator.shared.markTransferFailed(blobID: jobID)
            }
            return
        }

        job.pendingListReqIDs.insert(reqID)
        folderDownloads[jobID] = job
        folderListTargetByReqID[reqID] = (jobID: jobID, localDir: stagingRoot)

        upsertTransfer(FsTransferItem(
            id: jobID,
            direction: 1,
            filename: cleanFolderName,
            remotePath: entry.path,
            localDestPath: initialDestDisplay,
            totalBytes: 0,
            transferredBytes: 0,
            state: 1,
            error: "",
            linkMode: linkBadgeText,
            isDirectory: true,
            subtitle: "正在扫描目录…"
        ))
    }

    private func handleFolderDownloadListResponse(
        reqID: UInt64,
        jobID: String,
        localDir: URL,
        evt: ControlEventMessage
    ) {
        guard var job = folderDownloads[jobID], !job.isCancelled, job.failedError == nil else {
            return
        }
        job.pendingListReqIDs.remove(reqID)

        guard evt.ok == true, let listPayload = evt.result_json else {
            folderDownloads[jobID] = job
            failFolderDownloadJob(jobID, error: evt.error ?? "读取远程文件夹失败")
            return
        }

        if let canonicalDirPath = listPayload.path, !canonicalDirPath.isEmpty {
            job.visitedRemoteDirs.insert(canonicalDirPath)
        }

        let fm = FileManager.default
        for child in listPayload.entries ?? [] {
            if child.name == "." || child.name == ".." || child.name.isEmpty {
                continue
            }
            let cleanChildName = Self.sanitizeLocalComponent(child.name, fallback: child.is_dir ? "Folder" : "file.bin")
            let childLocalURL = localDir.appendingPathComponent(cleanChildName, isDirectory: child.is_dir)

            if child.is_dir {
                // Skip directory symlinks to prevent cycle recursion or escaping outside the folder.
                if child.is_symlink {
                    continue
                }
                guard job.visitedRemoteDirs.insert(child.path).inserted else {
                    continue
                }
                try? fm.createDirectory(at: childLocalURL, withIntermediateDirectories: true)
                if let subReqID = sendFsDict(
                    ["op": "list_dir", "path": child.path, "show_hidden": true],
                    tag: "folder_dl_list"
                ) {
                    job.pendingListReqIDs.insert(subReqID)
                    folderListTargetByReqID[subReqID] = (jobID: jobID, localDir: childLocalURL)
                }
            } else {
                job.totalDiscoveredFiles += 1
                job.totalDiscoveredBytes += child.size
                job.queuedFiles.append(QueuedDownloadFile(
                    remotePath: child.path,
                    localURL: childLocalURL,
                    size: child.size
                ))
            }
        }

        folderDownloads[jobID] = job
        pumpFolderDownloadQueue(jobID)
        updateFolderDownloadProgressUI(jobID)
        checkFolderDownloadCompletion(jobID)
    }

    private func pumpFolderDownloadQueue(_ jobID: String) {
        guard let bridge, isSessionConnected, var job = folderDownloads[jobID] else { return }
        guard !job.isCancelled, job.failedError == nil else { return }

        while job.activeChildTransfers.count < Self.maxConcurrentFolderStreams && !job.queuedFiles.isEmpty {
            let next = job.queuedFiles.removeFirst()
            let childTID = "\(jobID)-f\(job.nextChildSeq)"
            job.nextChildSeq += 1
            let reqID = nextReqID
            nextReqID += 1

            job.activeChildTransfers[childTID] = (size: next.size, transferred: 0)
            folderJobByChildDownloadTID[childTID] = jobID
            folderDownloadChildByReqID[reqID] = childTID

            _ = bridge.downloadFile(
                reqID: reqID,
                transferID: childTID,
                remotePath: next.remotePath,
                localDestPath: next.localURL.path,
                offset: 0
            )
        }
        folderDownloads[jobID] = job
    }

    private func updateFolderDownloadProgressUI(_ jobID: String) {
        guard let job = folderDownloads[jobID], !job.isCancelled, job.failedError == nil else { return }
        let inFlight = job.activeChildTransfers.values.reduce(UInt64(0)) { $0 + $1.transferred }
        let currentBytes = job.completedBytes + inFlight
        let totalBytes = max(job.totalDiscoveredBytes, currentBytes)
        let existingDest = transfers.first(where: { $0.id == jobID })?.localDestPath ?? ""
        let scanSuffix = job.pendingListReqIDs.isEmpty ? "" : "+"
        let subtitle = job.totalDiscoveredFiles == 0 && !job.pendingListReqIDs.isEmpty
            ? "正在扫描目录…"
            : "\(job.completedFiles) / \(job.totalDiscoveredFiles)\(scanSuffix) 个文件"

        upsertTransfer(FsTransferItem(
            id: jobID,
            direction: 1,
            filename: job.folderName,
            remotePath: job.remoteRootPath,
            localDestPath: existingDest,
            totalBytes: totalBytes,
            transferredBytes: currentBytes,
            state: 2,
            error: "",
            linkMode: linkBadgeText,
            isDirectory: true,
            subtitle: subtitle
        ))

        if case .promisedDragOut = job.mode {
            DragOutTransferCoordinator.shared.updateTransferProgress(
                blobID: jobID,
                filename: job.folderName,
                receivedBytes: currentBytes,
                totalBytes: totalBytes
            )
        }
    }

    private func checkFolderDownloadCompletion(_ jobID: String) {
        guard let job = folderDownloads[jobID] else { return }
        guard !job.isCancelled,
              job.failedError == nil,
              job.pendingListReqIDs.isEmpty,
              job.queuedFiles.isEmpty,
              job.activeChildTransfers.isEmpty else {
            return
        }

        folderDownloads.removeValue(forKey: jobID)
        let summaryText = job.completedFiles == 0 ? "空文件夹" : "共 \(job.completedFiles) 个文件"

        switch job.mode {
        case .directDestination(let parentDir, let preferredName):
            let fm = FileManager.default
            try? fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
            let finalURL = DragOutTransferCoordinator.uniqueDestinationURL(
                in: parentDir,
                preferredName: preferredName,
                isDirectory: true
            )
            do {
                try fm.moveItem(at: job.stagingRootDir, to: finalURL)
            } catch {
                try? fm.copyItem(at: job.stagingRootDir, to: finalURL)
                try? fm.removeItem(at: job.stagingRootDir)
            }
            try? fm.removeItem(at: job.stageContainerDir)

            upsertTransfer(FsTransferItem(
                id: jobID,
                direction: 1,
                filename: job.folderName,
                remotePath: job.remoteRootPath,
                localDestPath: finalURL.path,
                totalBytes: job.completedBytes,
                transferredBytes: job.completedBytes,
                state: 0,
                error: "",
                linkMode: linkBadgeText,
                isDirectory: true,
                subtitle: summaryText
            ))

        case .promisedDragOut:
            let existingDest = transfers.first(where: { $0.id == jobID })?.localDestPath ?? ""
            upsertTransfer(FsTransferItem(
                id: jobID,
                direction: 1,
                filename: job.folderName,
                remotePath: job.remoteRootPath,
                localDestPath: existingDest,
                totalBytes: job.completedBytes,
                transferredBytes: job.completedBytes,
                state: 0,
                error: "",
                linkMode: linkBadgeText,
                isDirectory: true,
                subtitle: summaryText
            ))
            _ = DragOutTransferCoordinator.shared.markTransferCompleted(
                blobID: jobID,
                inboxURL: job.stagingRootDir,
                totalBytes: job.completedBytes
            )
            try? FileManager.default.removeItem(at: job.stageContainerDir)
        }
    }

    private func failFolderDownloadJob(_ jobID: String, error: String) {
        guard var job = folderDownloads[jobID], !job.isCancelled else { return }
        job.failedError = error
        let activeChildren = Array(job.activeChildTransfers.keys)
        folderDownloads.removeValue(forKey: jobID)

        for childTID in activeChildren {
            folderJobByChildDownloadTID.removeValue(forKey: childTID)
            bridge?.cancelFileTransfer(childTID)
        }
        try? FileManager.default.removeItem(at: job.stageContainerDir)

        if case .promisedDragOut = job.mode {
            DragOutTransferCoordinator.shared.markTransferFailed(blobID: jobID)
        }

        let existingDest = transfers.first(where: { $0.id == jobID })?.localDestPath ?? ""
        upsertTransfer(FsTransferItem(
            id: jobID,
            direction: 1,
            filename: job.folderName,
            remotePath: job.remoteRootPath,
            localDestPath: existingDest,
            totalBytes: max(job.totalDiscoveredBytes, job.completedBytes),
            transferredBytes: job.completedBytes,
            state: 3,
            error: error,
            linkMode: linkBadgeText,
            isDirectory: true
        ))
    }

    private func updateCompletedLocalDest(tid: String, finalPath: String) {
        downloadDestByID[tid] = finalPath
        if let idx = transfers.firstIndex(where: { $0.id == tid }) {
            transfers[idx].localDestPath = finalPath
        }
    }

    func cancelTransfer(_ tid: String, initiatedByCoordinator: Bool = false) {
        if var folderDL = folderDownloads.removeValue(forKey: tid) {
            folderDL.isCancelled = true
            for childTID in folderDL.activeChildTransfers.keys {
                folderJobByChildDownloadTID.removeValue(forKey: childTID)
                bridge?.cancelFileTransfer(childTID)
            }
            try? FileManager.default.removeItem(at: folderDL.stageContainerDir)
            if case .promisedDragOut = folderDL.mode, !initiatedByCoordinator {
                DragOutTransferCoordinator.shared.cancelExternalTransferSilently(blobID: tid)
            }
            if let idx = transfers.firstIndex(where: { $0.id == tid }) {
                transfers[idx].state = 4
                transfers[idx].subtitle = ""
            }
            return
        }

        if var folderUP = folderUploads.removeValue(forKey: tid) {
            folderUP.isCancelled = true
            for childTID in folderUP.activeChildTransfers.keys {
                folderUploadByChildTID.removeValue(forKey: childTID)
                bridge?.cancelFileTransfer(childTID)
            }
            if let idx = transfers.firstIndex(where: { $0.id == tid }) {
                transfers[idx].state = 4
                transfers[idx].subtitle = ""
            }
            return
        }

        if let stagedFile = promisedFileStagingByID.removeValue(forKey: tid) {
            try? FileManager.default.removeItem(at: stagedFile.deletingLastPathComponent())
            if !initiatedByCoordinator {
                DragOutTransferCoordinator.shared.cancelExternalTransferSilently(blobID: tid)
            }
        }

        bridge?.cancelFileTransfer(tid)
        if let idx = transfers.firstIndex(where: { $0.id == tid }),
           transfers[idx].state == 1 || transfers[idx].state == 2 {
            transfers[idx].state = 4
        }
    }

    private func failAllActiveTransfersOnDisconnect() {
        let activeFolderDLIDs = Array(folderDownloads.keys)
        for jobID in activeFolderDLIDs {
            failFolderDownloadJob(jobID, error: "连接已断开")
        }
        let activeFolderUPIDs = Array(folderUploads.keys)
        for jobID in activeFolderUPIDs {
            failFolderUploadJob(jobID, error: "连接已断开")
        }
        let promisedFiles = promisedFileStagingByID
        promisedFileStagingByID.removeAll()
        for (tid, stagedURL) in promisedFiles {
            try? FileManager.default.removeItem(at: stagedURL.deletingLastPathComponent())
            DragOutTransferCoordinator.shared.markTransferFailed(blobID: tid)
            if let idx = transfers.firstIndex(where: { $0.id == tid }) {
                transfers[idx].state = 3
                transfers[idx].error = "连接已断开"
            }
        }
    }

    // MARK: - Terminal Actions

    func openNewTerminalTab(cwd: String = "") {
        guard let bridge, isSessionConnected else { return }
        let tid = nextTermID
        nextTermID += 1
        let tab = RemoteTerminalTab(id: tid, shellName: "shell", cwd: cwd, fontSize: termFontSize, store: self)
        terminalTabs.append(tab)
        activeTermID = tid
        bridge.openTerminal(termID: tid, cols: UInt32(tab.cols), rows: UInt32(tab.rows), shell: "", cwd: cwd)
    }

    func closeTerminalTab(_ tid: UInt32) {
        bridge?.closeTerminal(termID: tid)
        terminalTabs.removeAll { $0.id == tid }
        if activeTermID == tid {
            activeTermID = terminalTabs.first?.id
        }
    }

    func sendTerminalRawBytes(termID: UInt32, data: Data) {
        guard let bridge, isSessionConnected else { return }
        bridge.writeTerminal(termID: termID, data: data)
    }

    func sendTerminalResize(termID: UInt32, cols: UInt32, rows: UInt32) {
        guard let bridge, isSessionConnected else { return }
        bridge.resizeTerminal(termID: termID, cols: cols, rows: rows)
    }

    func adjustTerminalFont(delta: CGFloat) {
        termFontSize = max(10, min(24, termFontSize + delta))
        for tab in terminalTabs {
            tab.updateFontSize(termFontSize)
        }
    }

    func resetTerminalFont() {
        termFontSize = 13
        for tab in terminalTabs {
            tab.updateFontSize(termFontSize)
        }
    }

    func clearActiveTerminal() {
        guard let tid = activeTermID, let tab = terminalTabs.first(where: { $0.id == tid }) else { return }
        tab.clearBuffer()
    }

    // MARK: - Event Dispatch

    func handleControlEvent(_ evt: ControlEventMessage) {
        switch evt.type {
        case "fs_response":
            let reqID = evt.req_id ?? 0
            let tag = pendingOps.removeValue(forKey: reqID)

            // 1. Recursive folder download `list_dir` response
            if let folderTarget = folderListTargetByReqID.removeValue(forKey: reqID) {
                handleFolderDownloadListResponse(
                    reqID: reqID,
                    jobID: folderTarget.jobID,
                    localDir: folderTarget.localDir,
                    evt: evt
                )
                return
            }

            // 2. Recursive folder download child `download` ack / error response
            if let childTID = folderDownloadChildByReqID.removeValue(forKey: reqID) {
                if evt.ok != true, let jobID = folderJobByChildDownloadTID[childTID] {
                    let errMsg = evt.error ?? "文件下载失败"
                    if errMsg.contains("not a regular file"), var job = folderDownloads[jobID] {
                        // Skip special non-regular entries (FIFOs / sockets / broken symlinks) inside folders cleanly.
                        let skippedSize = job.activeChildTransfers.removeValue(forKey: childTID)?.size ?? 0
                        folderJobByChildDownloadTID.removeValue(forKey: childTID)
                        job.totalDiscoveredFiles = max(0, job.totalDiscoveredFiles - 1)
                        job.totalDiscoveredBytes = job.totalDiscoveredBytes >= skippedSize
                            ? (job.totalDiscoveredBytes - skippedSize)
                            : 0
                        folderDownloads[jobID] = job
                        pumpFolderDownloadQueue(jobID)
                        updateFolderDownloadProgressUI(jobID)
                        checkFolderDownloadCompletion(jobID)
                    } else {
                        failFolderDownloadJob(jobID, error: errMsg)
                    }
                }
                return
            }

            // 3. Recursive folder upload `mkdir` response
            if let uploadJobID = folderUploadByMkdirReqID.removeValue(forKey: reqID) {
                if var job = folderUploads[uploadJobID] {
                    job.pendingMkdirReqIDs.remove(reqID)
                    folderUploads[uploadJobID] = job
                    if evt.ok != true {
                        failFolderUploadJob(uploadJobID, error: evt.error ?? "创建远程文件夹失败")
                    } else {
                        checkFolderUploadCompletion(uploadJobID)
                    }
                }
                return
            }

            // 4. Single-file `download` ack / error response
            if let singleTID = singleDownloadTIDByReqID.removeValue(forKey: reqID) {
                if evt.ok != true {
                    let errMsg = evt.error ?? "下载请求失败"
                    if let stagedURL = promisedFileStagingByID.removeValue(forKey: singleTID) {
                        try? FileManager.default.removeItem(at: stagedURL.deletingLastPathComponent())
                        DragOutTransferCoordinator.shared.markTransferFailed(blobID: singleTID)
                    }
                    if let idx = transfers.firstIndex(where: { $0.id == singleTID }) {
                        transfers[idx].state = 3
                        transfers[idx].error = errMsg
                    }
                }
                return
            }

            if tag == "list_dir" || tag == "list_dir_record" {
                isLoadingDir = false
            }
            if evt.ok != true {
                fsError = evt.error ?? "操作失败"
                return
            }
            switch evt.result_kind {
            case "roots":
                if let r = evt.result_json {
                    pathSeparator = r.path_separator ?? "/"
                    roots = r.roots ?? []
                    if currentPath.isEmpty, let home = r.home_path {
                        navigate(to: home)
                    }
                }
            case "list_dir":
                if let l = evt.result_json {
                    let newPath = l.path ?? currentPath
                    currentPath = newPath
                    parentPath = l.parent_path ?? ""
                    entries = l.entries ?? []
                    if tag == "list_dir_record" {
                        if historyIdx < 0 || history[historyIdx] != newPath {
                            if historyIdx + 1 < history.count {
                                history.removeSubrange((historyIdx + 1)...)
                            }
                            history.append(newPath)
                            historyIdx = history.count - 1
                        }
                    }
                }
            case "preview":
                if let p = evt.result_json, let b64 = p.data_b64, let data = Data(base64Encoded: b64) {
                    let name = ((p.path ?? "") as NSString).lastPathComponent
                    previewItem = FsPreviewContent(
                        title: name,
                        mimeType: p.mime_type ?? "application/octet-stream",
                        data: data,
                        truncated: p.truncated ?? false,
                        totalSize: p.total_size ?? UInt64(data.count)
                    )
                }
            default:
                if tag == "mutate" {
                    listDir(currentPath, recordHistory: false)
                }
            }

        case "fs_transfer_progress":
            guard let tid = evt.transfer_id else { return }

            // 1. Child download stream belonging to a recursive folder download
            if let jobID = folderJobByChildDownloadTID[tid] {
                handleFolderDownloadChildProgress(jobID: jobID, childTID: tid, evt: evt)
                return
            }

            // 2. Child upload stream belonging to a recursive folder upload
            if let jobID = folderUploadByChildTID[tid] {
                handleFolderUploadChildProgress(jobID: jobID, childTID: tid, evt: evt)
                return
            }

            let state = evt.state ?? 2
            let total = evt.total_bytes ?? 0
            let transferred = evt.transferred_bytes ?? 0
            let existingDest = downloadDestByID[tid] ?? transfers.first(where: { $0.id == tid })?.localDestPath ?? ""
            let isPromisedSingle = promisedFileStagingByID[tid] != nil
            let finalDest: String
            if isPromisedSingle {
                finalDest = existingDest
            } else if evt.direction == 1 && state == 0 && !(evt.remote_path ?? "").isEmpty {
                finalDest = evt.remote_path ?? existingDest
            } else {
                finalDest = existingDest
            }

            upsertTransfer(FsTransferItem(
                id: tid,
                direction: evt.direction ?? 0,
                filename: evt.filename ?? "file",
                remotePath: evt.remote_path ?? "",
                localDestPath: finalDest,
                totalBytes: total,
                transferredBytes: transferred,
                state: state,
                error: evt.error ?? "",
                linkMode: evt.link_mode ?? linkBadgeText
            ))

            if let stagedURL = promisedFileStagingByID[tid] {
                switch state {
                case 1, 2:
                    DragOutTransferCoordinator.shared.updateTransferProgress(
                        blobID: tid,
                        filename: evt.filename ?? stagedURL.lastPathComponent,
                        receivedBytes: transferred,
                        totalBytes: total
                    )
                case 0:
                    promisedFileStagingByID.removeValue(forKey: tid)
                    let inboxURL: URL
                    if let reported = evt.remote_path, !reported.isEmpty,
                       FileManager.default.fileExists(atPath: reported) {
                        inboxURL = URL(fileURLWithPath: reported)
                    } else {
                        inboxURL = stagedURL
                    }
                    _ = DragOutTransferCoordinator.shared.markTransferCompleted(
                        blobID: tid,
                        inboxURL: inboxURL,
                        totalBytes: max(total, transferred)
                    )
                case 3:
                    promisedFileStagingByID.removeValue(forKey: tid)
                    try? FileManager.default.removeItem(at: stagedURL.deletingLastPathComponent())
                    DragOutTransferCoordinator.shared.markTransferFailed(blobID: tid)
                case 4:
                    promisedFileStagingByID.removeValue(forKey: tid)
                    try? FileManager.default.removeItem(at: stagedURL.deletingLastPathComponent())
                    DragOutTransferCoordinator.shared.cancelExternalTransferSilently(blobID: tid)
                default:
                    break
                }
            }

            if state == 0 && evt.direction == 0 && fileWindow?.isVisible == true {
                listDir(currentPath, recordHistory: false)
            }

        case "term_open_resp":
            guard let tid = evt.term_id, let tab = terminalTabs.first(where: { $0.id == tid }) else { return }
            if evt.ok == true {
                tab.shellName = (evt.shell_name?.isEmpty == false) ? evt.shell_name! : "shell"
                tab.cwd = evt.cwd ?? tab.cwd
                tab.errorMessage = nil
            } else {
                tab.closed = true
                tab.errorMessage = evt.error ?? "远程终端启动失败"
            }

        case "term_data":
            guard let tid = evt.term_id,
                  let b64 = evt.data_b64,
                  let data = Data(base64Encoded: b64),
                  let tab = terminalTabs.first(where: { $0.id == tid }) else { return }
            tab.feedRawBytes(data)
            bridge?.sendTerminalCredit(termID: tid, bytes: UInt32(data.count))

        case "term_close":
            guard let tid = evt.term_id, let tab = terminalTabs.first(where: { $0.id == tid }) else { return }
            tab.closed = true
            if let notice = "\r\n\u{1B}[90m[进程已退出, exit=\(evt.exit_code ?? 0)]\u{1B}[0m\r\n".data(using: .utf8) {
                tab.feedRawBytes(notice)
            }

        default:
            break
        }
    }

    private func handleFolderDownloadChildProgress(jobID: String, childTID: String, evt: ControlEventMessage) {
        guard var job = folderDownloads[jobID], !job.isCancelled, job.failedError == nil else {
            folderJobByChildDownloadTID.removeValue(forKey: childTID)
            return
        }
        let state = evt.state ?? 2
        let transferred = evt.transferred_bytes ?? 0
        let total = evt.total_bytes ?? (job.activeChildTransfers[childTID]?.size ?? 0)

        switch state {
        case 1, 2:
            let prevSize = job.activeChildTransfers[childTID]?.size ?? total
            if total > prevSize {
                job.totalDiscoveredBytes += (total - prevSize)
            }
            job.activeChildTransfers[childTID] = (size: max(prevSize, total), transferred: transferred)
            folderDownloads[jobID] = job
            updateFolderDownloadProgressUI(jobID)

        case 0:
            let recordedSize = job.activeChildTransfers.removeValue(forKey: childTID)?.size ?? total
            folderJobByChildDownloadTID.removeValue(forKey: childTID)
            let finalFileBytes = max(total, transferred)
            if finalFileBytes > recordedSize {
                job.totalDiscoveredBytes += (finalFileBytes - recordedSize)
            }
            job.completedFiles += 1
            job.completedBytes += finalFileBytes
            folderDownloads[jobID] = job
            pumpFolderDownloadQueue(jobID)
            updateFolderDownloadProgressUI(jobID)
            checkFolderDownloadCompletion(jobID)

        case 3:
            folderJobByChildDownloadTID.removeValue(forKey: childTID)
            failFolderDownloadJob(jobID, error: evt.error ?? "文件夹内文件下载失败")

        case 4:
            folderJobByChildDownloadTID.removeValue(forKey: childTID)

        default:
            break
        }
    }

    private func handleFolderUploadChildProgress(jobID: String, childTID: String, evt: ControlEventMessage) {
        guard var job = folderUploads[jobID], !job.isCancelled, job.failedError == nil else {
            folderUploadByChildTID.removeValue(forKey: childTID)
            return
        }
        let state = evt.state ?? 2
        let transferred = evt.transferred_bytes ?? 0
        let total = evt.total_bytes ?? (job.activeChildTransfers[childTID]?.size ?? 0)

        switch state {
        case 1, 2:
            let prevSize = job.activeChildTransfers[childTID]?.size ?? total
            job.activeChildTransfers[childTID] = (size: max(prevSize, total), transferred: transferred)
            folderUploads[jobID] = job
            updateFolderUploadProgressUI(jobID)

        case 0:
            _ = job.activeChildTransfers.removeValue(forKey: childTID)
            folderUploadByChildTID.removeValue(forKey: childTID)
            job.completedFiles += 1
            job.completedBytes += max(total, transferred)
            folderUploads[jobID] = job
            pumpFolderUploadQueue(jobID)
            updateFolderUploadProgressUI(jobID)
            checkFolderUploadCompletion(jobID)

        case 3:
            folderUploadByChildTID.removeValue(forKey: childTID)
            failFolderUploadJob(jobID, error: evt.error ?? "文件夹内文件上传失败")

        case 4:
            folderUploadByChildTID.removeValue(forKey: childTID)

        default:
            break
        }
    }

    @discardableResult
    private func sendFsDict(_ dict: [String: Any], tag: String) -> UInt64? {
        guard let bridge else { return nil }
        let reqID = nextReqID
        nextReqID += 1
        var payload = dict
        payload["req_id"] = reqID
        pendingOps[reqID] = tag
        if let data = try? JSONSerialization.data(withJSONObject: payload),
           let json = String(data: data, encoding: .utf8),
           bridge.sendFsRequestJSON(json) {
            return reqID
        }
        pendingOps.removeValue(forKey: reqID)
        return nil
    }

    private func upsertTransfer(_ item: FsTransferItem) {
        if let idx = transfers.firstIndex(where: { $0.id == item.id }) {
            transfers[idx] = item
        } else {
            transfers.insert(item, at: 0)
            if transfers.count > 40 {
                transfers.removeLast(transfers.count - 40)
            }
        }
    }

    func joinPath(_ dir: String, _ name: String) -> String {
        if dir.isEmpty { return name }
        if dir.hasSuffix(pathSeparator) { return dir + name }
        return dir + pathSeparator + name
    }

    private func parentOfRemotePath(_ fullPath: String) -> String {
        if pathSeparator == "\\" {
            let trimmed = fullPath.trimmingCharacters(in: CharacterSet(charactersIn: "\\"))
            if let range = trimmed.range(of: "\\", options: .backwards) {
                let prefix = String(trimmed[..<range.lowerBound])
                return prefix.hasSuffix(":") ? "\(prefix)\\" : prefix
            }
            return currentPath
        }
        return (fullPath as NSString).deletingLastPathComponent
    }

    nonisolated static func sanitizeLocalComponent(_ raw: String, fallback: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != ".", trimmed != ".." else { return fallback }
        var cleaned = trimmed
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "\0", with: "")
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            cleaned = fallback
        }
        return cleaned
    }
}

// MARK: - Finder-Grade Remote File Manager Window

enum RemoteFileSortField: String {
    case name
    case size
    case modified
}

struct RemoteFileManagerView: View {
    @ObservedObject var store: RemoteToolsStore
    @State private var selection = Set<FsEntryModel.ID>()
    @State private var sortField: RemoteFileSortField = .name
    @State private var sortAscending: Bool = true
    @State private var isEditingPath = false
    @State private var pathDraft = ""
    @State private var showNewFolderAlert = false
    @State private var newFolderName = ""
    @State private var renameTarget: FsEntryModel? = nil
    @State private var renameText = ""
    @State private var deleteTargets: [FsEntryModel] = []
    @State private var showTransfersPopover = false
    @State private var isDropTargeted = false

    private var sortedEntries: [FsEntryModel] {
        let base = store.filteredEntries
        let cmp: (FsEntryModel, FsEntryModel) -> Bool = { a, b in
            let asc: Bool
            switch sortField {
            case .name:
                let res = a.name.localizedStandardCompare(b.name)
                if res == .orderedSame { return a.path < b.path }
                asc = (res == .orderedAscending)
            case .size:
                if a.size == b.size {
                    asc = a.name.localizedStandardCompare(b.name) == .orderedAscending
                } else {
                    asc = a.size < b.size
                }
            case .modified:
                if a.modified_ms == b.modified_ms {
                    asc = a.name.localizedStandardCompare(b.name) == .orderedAscending
                } else {
                    asc = a.modified_ms < b.modified_ms
                }
            }
            return sortAscending ? asc : !asc
        }
        let dirs = base.filter(\.is_dir).sorted(by: cmp)
        let files = base.filter { !$0.is_dir }.sorted(by: cmp)
        return dirs + files
    }

    var body: some View {
        Group {
            if !store.isSessionConnected {
                VStack(spacing: 14) {
                    ProgressView().controlSize(.large)
                    Text("正在连接 \(store.deviceName)…")
                        .font(.headline)
                    if !store.connectionStatusText.isEmpty {
                        Text(store.connectionStatusText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                NavigationSplitView {
                    List(store.roots) { root in
                        Button {
                            store.navigate(to: root.path)
                        } label: {
                            Label(root.label, systemImage: iconForRootKind(root.kind))
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                        .padding(.vertical, 2)
                    }
                    .listStyle(.sidebar)
                    .navigationSplitViewColumnWidth(min: 150, ideal: 175, max: 230)
                } detail: {
                    fileDetailColumn
                }
                .searchable(text: $store.searchQuery, prompt: "筛选当前目录")
            }
        }
        .alert("新建文件夹", isPresented: $showNewFolderAlert) {
            TextField("文件夹名称", text: $newFolderName)
            Button("取消", role: .cancel) {}
            Button("创建") { store.createFolder(named: newFolderName) }
        }
        .alert("重命名", isPresented: Binding(get: { renameTarget != nil }, set: { if !$0 { renameTarget = nil } })) {
            TextField("新名称", text: $renameText)
            Button("取消", role: .cancel) { renameTarget = nil }
            Button("确定") {
                if let target = renameTarget { store.renameEntry(target, to: renameText) }
                renameTarget = nil
            }
        }
        .alert("确认永久删除？", isPresented: Binding(get: { !deleteTargets.isEmpty }, set: { if !$0 { deleteTargets = [] } })) {
            Button("取消", role: .cancel) { deleteTargets = [] }
            Button("永久删除", role: .destructive) {
                store.deleteEntries(deleteTargets)
                deleteTargets = []
            }
        } message: {
            Text("将永久删除所选 \(deleteTargets.count) 项（远端没有废纸篓，此操作不可恢复）。")
        }
        .sheet(item: $store.previewItem) { item in
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("\(item.title) (\(ByteCountFormatter.string(fromByteCount: Int64(item.totalSize), countStyle: .file))\(item.truncated ? " · 仅预览前 256 KB" : ""))")
                        .font(.headline)
                    Spacer()
                    Button("关闭") { store.previewItem = nil }
                }
                Divider()
                if item.mimeType.hasPrefix("image/"), let img = NSImage(data: item.data) {
                    Image(nsImage: img)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        Text(String(decoding: item.data, as: UTF8.self))
                            .font(.system(size: 12, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .padding(16)
            .frame(minWidth: 540, minHeight: 400)
        }
    }

    private var fileDetailColumn: some View {
        VStack(spacing: 0) {
            fileToolbarView
            Divider()
            if let err = store.fsError {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(err)
                        .font(.system(size: 12))
                    Spacer()
                    if !store.parentPath.isEmpty {
                        Button("返回上级") { store.goUp() }
                            .controlSize(.small)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.1))
            }
            ZStack {
                if sortedEntries.isEmpty && !store.isLoadingDir {
                    ContentUnavailableView {
                        Label("此文件夹为空", systemImage: "folder")
                    } description: {
                        Text("拖拽本地文件或文件夹到此处即可上传，或点击下方按钮选择。")
                    } actions: {
                        Button("上传文件 / 文件夹") { pickAndUploadFiles() }
                            .buttonStyle(.borderedProminent)
                    }
                } else {
                    RemoteFileTableView(
                        store: store,
                        entries: sortedEntries,
                        selection: $selection,
                        sortField: $sortField,
                        sortAscending: $sortAscending,
                        onRequestNewFolder: {
                            newFolderName = ""
                            showNewFolderAlert = true
                        },
                        onRequestUploadPicker: {
                            pickAndUploadFiles()
                        },
                        onRequestRename: { target in
                            renameTarget = target
                            renameText = target.name
                        },
                        onRequestDelete: { targets in
                            deleteTargets = targets
                        }
                    )
                    .opacity(store.isLoadingDir ? 0.55 : 1.0)
                }
            }
            .overlay {
                if isDropTargeted && !store.isInternalRowDragActive {
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6]))
                        .padding(6)
                }
            }
            .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                guard !store.isInternalRowDragActive else { return false }
                handleDroppedProviders(providers, destDir: store.currentPath)
                return true
            }
            Divider()
            HStack(spacing: 10) {
                Text("● \(store.linkBadgeText)")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Text("共 \(sortedEntries.count) 项\(selection.isEmpty ? "" : " · 已选 \(selection.count) 项")")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("支持双向拖拽文件与文件夹 · 右键更多操作")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
    }

    private var fileToolbarView: some View {
        HStack(spacing: 6) {
            Button { store.goBack() } label: { Image(systemName: "chevron.left") }
                .disabled(!store.canGoBack)
            Button { store.goForward() } label: { Image(systemName: "chevron.right") }
                .disabled(!store.canGoForward)
            Button { store.goUp() } label: { Image(systemName: "arrow.up") }
                .disabled(store.parentPath.isEmpty)
            Button { store.listDir(store.currentPath, recordHistory: false) } label: { Image(systemName: "arrow.clockwise") }

            if isEditingPath {
                TextField("输入远端路径按回车跳转", text: $pathDraft)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
                    .onSubmit {
                        isEditingPath = false
                        store.navigate(to: pathDraft)
                    }
                Button("取消") { isEditingPath = false }
                    .controlSize(.small)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 2) {
                        ForEach(Array(store.breadcrumbSegments.enumerated()), id: \.offset) { idx, seg in
                            if idx > 0 {
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 9))
                                    .foregroundStyle(.tertiary)
                            }
                            Button(seg.label) {
                                store.navigate(to: seg.path)
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 12, weight: idx == store.breadcrumbSegments.count - 1 ? .semibold : .regular))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 2)
                            .background(Color.primary.opacity(0.05))
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    pathDraft = store.currentPath
                    isEditingPath = true
                }
                Button {
                    pathDraft = store.currentPath
                    isEditingPath = true
                } label: {
                    Image(systemName: "pencil")
                }
                .buttonStyle(.borderless)
                .help("编辑路径 (⌘L)")
                .keyboardShortcut("l", modifiers: .command)
            }

            Toggle("隐藏", isOn: $store.showHidden)
                .toggleStyle(.checkbox)
                .controlSize(.small)
                .onChange(of: store.showHidden) { _, _ in
                    store.listDir(store.currentPath, recordHistory: false)
                }

            Button { pickAndUploadFiles() } label: { Label("上传", systemImage: "square.and.arrow.up") }
                .controlSize(.small)
            Button {
                newFolderName = ""
                showNewFolderAlert = true
            } label: {
                Image(systemName: "folder.badge.plus")
            }
            .controlSize(.small)
            .help("新建文件夹")
            Button {
                store.presentTerminal(cwd: store.currentPath)
            } label: {
                Label("终端", systemImage: "terminal")
            }
            .controlSize(.small)
            .help("在当前目录打开终端 (⌥⌘T)")
            .keyboardShortcut("t", modifiers: [.command, .option])

            Button {
                showTransfersPopover.toggle()
            } label: {
                HStack(spacing: 4) {
                    if store.activeTransferCount > 0 {
                        ProgressView(value: store.overallTransferProgress)
                            .progressViewStyle(.circular)
                            .controlSize(.mini)
                        Text("\(store.activeTransferCount)")
                            .font(.system(size: 11, design: .monospaced))
                    } else {
                        Image(systemName: "arrow.up.arrow.down.circle")
                    }
                }
            }
            .controlSize(.small)
            .popover(isPresented: $showTransfersPopover, arrowEdge: .bottom) {
                TransferQueuePopover(store: store)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func pickAndUploadFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        if panel.runModal() == .OK {
            store.uploadLocalURLs(panel.urls)
        }
    }

    private func handleDroppedProviders(_ providers: [NSItemProvider], destDir: String) {
        for provider in providers {
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let resolvedURL: URL?
                if let url = item as? URL {
                    resolvedURL = url
                } else if let nsURL = item as? NSURL {
                    resolvedURL = nsURL as URL
                } else if let data = item as? Data {
                    resolvedURL = URL(dataRepresentation: data, relativeTo: nil)
                } else {
                    resolvedURL = nil
                }
                if let url = resolvedURL {
                    Task { @MainActor in
                        store.uploadLocalURLs([url], destDir: destDir)
                    }
                }
            }
        }
    }

    private func iconForRootKind(_ kind: String) -> String {
        switch kind {
        case "home": return "house"
        case "desktop": return "menubar.dock.rectangle"
        case "downloads": return "arrow.down.circle"
        case "documents": return "doc"
        case "drive": return "externaldrive"
        default: return "folder"
        }
    }
}

// MARK: - AppKit NSTableView with Native File & Folder Drag-Out / Drop-In

final class DraggableRemoteTableView: NSTableView {
    var menuProvider: ((Int) -> NSMenu?)?
    var keyActionHandler: ((NSEvent) -> Bool)?

    override func canDragRows(with rowIndexes: IndexSet, at mouseDownPoint: NSPoint) -> Bool {
        !rowIndexes.isEmpty
    }

    override func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        context == .outsideApplication ? .copy : []
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let pt = convert(event.locationInWindow, from: nil)
        let r = row(at: pt)
        if r >= 0 && !selectedRowIndexes.contains(r) {
            selectRowIndexes(IndexSet(integer: r), byExtendingSelection: false)
        }
        return menuProvider?(r)
    }

    override func keyDown(with event: NSEvent) {
        if keyActionHandler?(event) == true {
            return
        }
        super.keyDown(with: event)
    }
}

struct RemoteFileTableView: NSViewRepresentable {
    private static let colName = NSUserInterfaceItemIdentifier("name")
    private static let colSize = NSUserInterfaceItemIdentifier("size")
    private static let colModified = NSUserInterfaceItemIdentifier("modified")

    @ObservedObject var store: RemoteToolsStore
    let entries: [FsEntryModel]
    @Binding var selection: Set<FsEntryModel.ID>
    @Binding var sortField: RemoteFileSortField
    @Binding var sortAscending: Bool
    var onRequestNewFolder: () -> Void
    var onRequestUploadPicker: () -> Void
    var onRequestRename: (FsEntryModel) -> Void
    var onRequestDelete: ([FsEntryModel]) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false

        let tv = DraggableRemoteTableView()
        tv.style = .inset
        tv.usesAlternatingRowBackgroundColors = true
        tv.rowHeight = 26
        tv.allowsMultipleSelection = true
        tv.allowsEmptySelection = true
        tv.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        tv.verticalMotionCanBeginDrag = true
        tv.setDraggingSourceOperationMask(.copy, forLocal: false)
        tv.setDraggingSourceOperationMask([], forLocal: true)
        tv.registerForDraggedTypes([.fileURL])

        let nameCol = NSTableColumn(identifier: Self.colName)
        nameCol.title = "名称"
        nameCol.minWidth = 220
        nameCol.width = 430
        nameCol.resizingMask = .autoresizingMask
        nameCol.sortDescriptorPrototype = NSSortDescriptor(key: RemoteFileSortField.name.rawValue, ascending: true)

        let sizeCol = NSTableColumn(identifier: Self.colSize)
        sizeCol.title = "大小"
        sizeCol.minWidth = 75
        sizeCol.width = 100
        sizeCol.maxWidth = 140
        sizeCol.resizingMask = .userResizingMask
        sizeCol.sortDescriptorPrototype = NSSortDescriptor(key: RemoteFileSortField.size.rawValue, ascending: true)

        let modCol = NSTableColumn(identifier: Self.colModified)
        modCol.title = "修改时间"
        modCol.minWidth = 130
        modCol.width = 165
        modCol.maxWidth = 210
        modCol.resizingMask = .userResizingMask
        modCol.sortDescriptorPrototype = NSSortDescriptor(key: RemoteFileSortField.modified.rawValue, ascending: true)

        tv.addTableColumn(nameCol)
        tv.addTableColumn(sizeCol)
        tv.addTableColumn(modCol)
        tv.sortDescriptors = [NSSortDescriptor(key: sortField.rawValue, ascending: sortAscending)]

        let coord = context.coordinator
        coord.tableView = tv
        tv.delegate = coord
        tv.dataSource = coord
        tv.target = coord
        tv.doubleAction = #selector(Coordinator.handleDoubleClick(_:))
        tv.menuProvider = { [weak coord] row in
            coord?.buildContextMenu(clickedRow: row)
        }
        tv.keyActionHandler = { [weak coord] event in
            coord?.handleKeyDown(event) ?? false
        }

        scroll.documentView = tv
        return scroll
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let coord = context.coordinator
        let oldEntries = coord.entries
        coord.parent = self
        coord.entries = entries

        guard let tv = coord.tableView else { return }

        if oldEntries != entries {
            coord.isProgrammaticSelectionUpdate = true
            tv.reloadData()
            coord.restoreSelection(on: tv, selectedIDs: selection)
            coord.isProgrammaticSelectionUpdate = false
        } else {
            let currentIDs = coord.selectedIDs(in: tv)
            if currentIDs != selection {
                coord.isProgrammaticSelectionUpdate = true
                coord.restoreSelection(on: tv, selectedIDs: selection)
                coord.isProgrammaticSelectionUpdate = false
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var parent: RemoteFileTableView
        var entries: [FsEntryModel]
        weak var tableView: DraggableRemoteTableView?
        var isProgrammaticSelectionUpdate = false
        private var activeMenuTargets: [FsEntryModel] = []

        init(parent: RemoteFileTableView) {
            self.parent = parent
            self.entries = parent.entries
            super.init()
        }

        func numberOfRows(in tableView: NSTableView) -> Int {
            entries.count
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard row >= 0, row < entries.count, let colID = tableColumn?.identifier else { return nil }
            let entry = entries[row]

            if colID == RemoteFileTableView.colName {
                let id = NSUserInterfaceItemIdentifier("NameCell")
                let cell: NSTableCellView
                if let reused = tableView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView {
                    cell = reused
                } else {
                    cell = NSTableCellView()
                    cell.identifier = id
                    let iv = NSImageView()
                    iv.translatesAutoresizingMaskIntoConstraints = false
                    iv.imageScaling = .scaleProportionallyUpOrDown
                    let tf = NSTextField(labelWithString: "")
                    tf.translatesAutoresizingMaskIntoConstraints = false
                    tf.lineBreakMode = .byTruncatingMiddle
                    tf.font = NSFont.systemFont(ofSize: 13)
                    cell.addSubview(iv)
                    cell.addSubview(tf)
                    cell.imageView = iv
                    cell.textField = tf
                    NSLayoutConstraint.activate([
                        iv.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
                        iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                        iv.widthAnchor.constraint(equalToConstant: 16),
                        iv.heightAnchor.constraint(equalToConstant: 16),
                        tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 7),
                        tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                        tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    ])
                }
                cell.imageView?.image = NSImage(
                    systemSymbolName: entry.is_dir ? "folder.fill" : "doc.fill",
                    accessibilityDescription: nil
                )
                cell.imageView?.contentTintColor = entry.is_dir ? .systemBlue : .secondaryLabelColor
                cell.textField?.stringValue = entry.name
                return cell
            }

            if colID == RemoteFileTableView.colSize {
                let id = NSUserInterfaceItemIdentifier("SizeCell")
                let cell = makeTextCell(in: tableView, identifier: id, monospaced: true)
                cell.textField?.stringValue = entry.is_dir
                    ? "--"
                    : ByteCountFormatter.string(fromByteCount: Int64(entry.size), countStyle: .file)
                return cell
            }

            let id = NSUserInterfaceItemIdentifier("ModifiedCell")
            let cell = makeTextCell(in: tableView, identifier: id, monospaced: false)
            cell.textField?.stringValue = Self.formatModifiedDate(entry.modified_ms)
            return cell
        }

        private func makeTextCell(
            in tableView: NSTableView,
            identifier: NSUserInterfaceItemIdentifier,
            monospaced: Bool
        ) -> NSTableCellView {
            if let reused = tableView.makeView(withIdentifier: identifier, owner: nil) as? NSTableCellView {
                return reused
            }
            let cell = NSTableCellView()
            cell.identifier = identifier
            let tf = NSTextField(labelWithString: "")
            tf.translatesAutoresizingMaskIntoConstraints = false
            tf.lineBreakMode = .byTruncatingTail
            tf.textColor = .secondaryLabelColor
            tf.font = monospaced
                ? NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
                : NSFont.systemFont(ofSize: 11.5)
            cell.addSubview(tf)
            cell.textField = tf
            NSLayoutConstraint.activate([
                tf.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
                tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            return cell
        }

        // MARK: Sorting & Selection

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard let primary = tableView.sortDescriptors.first,
                  let key = primary.key,
                  let field = RemoteFileSortField(rawValue: key) else { return }
            let asc = primary.ascending
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.parent.sortField = field
                self.parent.sortAscending = asc
            }
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isProgrammaticSelectionUpdate, let tv = tableView else { return }
            let newIDs = selectedIDs(in: tv)
            if parent.selection != newIDs {
                parent.selection = newIDs
            }
        }

        func selectedIDs(in tv: NSTableView) -> Set<FsEntryModel.ID> {
            var out = Set<FsEntryModel.ID>()
            for idx in tv.selectedRowIndexes where idx >= 0 && idx < entries.count {
                out.insert(entries[idx].id)
            }
            return out
        }

        func restoreSelection(on tv: NSTableView, selectedIDs: Set<FsEntryModel.ID>) {
            var indexSet = IndexSet()
            for (i, entry) in entries.enumerated() where selectedIDs.contains(entry.id) {
                indexSet.insert(i)
            }
            if tv.selectedRowIndexes != indexSet {
                tv.selectRowIndexes(indexSet, byExtendingSelection: false)
            }
        }

        // MARK: Native Drag-Out (Files & Folders -> Finder / Desktop)

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
            guard row >= 0, row < entries.count else { return nil }
            return parent.store.makeFilePromiseProvider(for: entries[row])
        }

        func tableView(
            _ tableView: NSTableView,
            draggingSession session: NSDraggingSession,
            willBeginAt screenPoint: NSPoint,
            forRowIndexes rowIndexes: IndexSet
        ) {
            parent.store.noteTableDragSessionBegan()
        }

        func tableView(
            _ tableView: NSTableView,
            draggingSession session: NSDraggingSession,
            endedAt screenPoint: NSPoint,
            operation: NSDragOperation
        ) {
            parent.store.noteTableDragSessionEnded()
        }

        // MARK: Native Drop-In (Local Files & Folders -> Current Dir or Folder Row)

        func tableView(
            _ tableView: NSTableView,
            validateDrop info: any NSDraggingInfo,
            proposedRow row: Int,
            proposedDropOperation dropOperation: NSTableView.DropOperation
        ) -> NSDragOperation {
            if (info.draggingSource as? NSTableView) === tableView || parent.store.isInternalRowDragActive {
                return []
            }
            guard let urls = info.draggingPasteboard.readObjects(
                forClasses: [NSURL.self],
                options: [.urlReadingFileURLsOnly: true]
            ) as? [URL], !urls.isEmpty else {
                return []
            }
            if row >= 0 && row < entries.count && entries[row].is_dir {
                tableView.setDropRow(row, dropOperation: .on)
            } else {
                tableView.setDropRow(-1, dropOperation: .on)
            }
            return .copy
        }

        func tableView(
            _ tableView: NSTableView,
            acceptDrop info: any NSDraggingInfo,
            row: Int,
            dropOperation: NSTableView.DropOperation
        ) -> Bool {
            if (info.draggingSource as? NSTableView) === tableView || parent.store.isInternalRowDragActive {
                return false
            }
            guard let urls = info.draggingPasteboard.readObjects(
                forClasses: [NSURL.self],
                options: [.urlReadingFileURLsOnly: true]
            ) as? [URL], !urls.isEmpty else {
                return false
            }
            let targetDir = (row >= 0 && row < entries.count && entries[row].is_dir)
                ? entries[row].path
                : parent.store.currentPath
            parent.store.uploadLocalURLs(urls, destDir: targetDir)
            return true
        }

        // MARK: Actions, Keyboard & Context Menu

        @objc func handleDoubleClick(_ sender: Any?) {
            guard let tv = tableView else { return }
            let r = tv.clickedRow
            guard r >= 0, r < entries.count else { return }
            openOrPreview(entries[r])
        }

        func handleKeyDown(_ event: NSEvent) -> Bool {
            guard let tv = tableView else { return false }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let selected = tv.selectedRowIndexes.compactMap { $0 >= 0 && $0 < entries.count ? entries[$0] : nil }

            // Space -> Quick Look preview
            if event.keyCode == 49 && flags.isEmpty {
                if let first = selected.first, !first.is_dir {
                    parent.store.previewEntry(first)
                    return true
                }
            }
            // Return / Enter or Cmd+Down -> Open folder or preview file
            if ((event.keyCode == 36 || event.keyCode == 76) && flags.isEmpty)
                || (event.keyCode == 125 && flags == .command) {
                if let first = selected.first {
                    openOrPreview(first)
                    return true
                }
            }
            // Cmd+Up -> Go to parent folder
            if event.keyCode == 126 && flags == .command {
                parent.store.goUp()
                return true
            }
            // Cmd+Backspace or Forward Delete -> Delete selected
            if (event.keyCode == 51 && flags == .command) || event.keyCode == 117 {
                if !selected.isEmpty {
                    parent.onRequestDelete(selected)
                    return true
                }
            }
            return false
        }

        private func openOrPreview(_ entry: FsEntryModel) {
            if entry.is_dir {
                parent.store.navigate(to: entry.path)
            } else {
                parent.store.previewEntry(entry)
            }
        }

        func buildContextMenu(clickedRow: Int) -> NSMenu {
            let menu = NSMenu()
            guard let tv = tableView else { return menu }

            let targets: [FsEntryModel]
            if clickedRow >= 0 && clickedRow < entries.count {
                targets = tv.selectedRowIndexes.compactMap { $0 >= 0 && $0 < entries.count ? entries[$0] : nil }
            } else {
                targets = []
            }
            activeMenuTargets = targets

            if targets.count == 1, let single = targets.first {
                if single.is_dir {
                    addMenuItem(to: menu, title: "打开文件夹", action: #selector(ctxOpenFolder))
                    addMenuItem(to: menu, title: "下载文件夹到…", action: #selector(ctxDownloadSingleSaveAs))
                    addMenuItem(to: menu, title: "下载到「下载」文件夹", action: #selector(ctxDownloadToDownloads))
                    addMenuItem(to: menu, title: "在此打开终端", action: #selector(ctxOpenTerminalAtTarget))
                } else {
                    addMenuItem(to: menu, title: "快速预览", action: #selector(ctxPreviewSingle))
                    addMenuItem(to: menu, title: "下载到…", action: #selector(ctxDownloadSingleSaveAs))
                    addMenuItem(to: menu, title: "下载到「下载」文件夹", action: #selector(ctxDownloadToDownloads))
                }
                menu.addItem(.separator())
                addMenuItem(to: menu, title: "重命名", action: #selector(ctxRenameSingle))
                addMenuItem(to: menu, title: "复制远端路径", action: #selector(ctxCopyRemotePath))
                menu.addItem(.separator())
                addMenuItem(to: menu, title: "永久删除", action: #selector(ctxDeleteTargets))
            } else if targets.count > 1 {
                addMenuItem(to: menu, title: "批量下载 \(targets.count) 项到「下载」文件夹", action: #selector(ctxDownloadToDownloads))
                addMenuItem(to: menu, title: "批量下载 \(targets.count) 项到…", action: #selector(ctxDownloadMultipleToFolder))
                menu.addItem(.separator())
                addMenuItem(to: menu, title: "永久删除所选 \(targets.count) 项", action: #selector(ctxDeleteTargets))
            } else {
                addMenuItem(to: menu, title: "上传文件或文件夹到此目录", action: #selector(ctxUploadToCurrent))
                addMenuItem(to: menu, title: "新建文件夹", action: #selector(ctxNewFolder))
                addMenuItem(to: menu, title: "在此打开终端", action: #selector(ctxOpenTerminalCurrent))
            }
            return menu
        }

        private func addMenuItem(to menu: NSMenu, title: String, action: Selector) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }

        @objc private func ctxOpenFolder() {
            guard let single = activeMenuTargets.first, single.is_dir else { return }
            parent.store.navigate(to: single.path)
        }

        @objc private func ctxPreviewSingle() {
            guard let single = activeMenuTargets.first, !single.is_dir else { return }
            parent.store.previewEntry(single)
        }

        @objc private func ctxDownloadSingleSaveAs() {
            guard let single = activeMenuTargets.first else { return }
            parent.store.downloadEntryWithSavePanel(single)
        }

        @objc private func ctxDownloadToDownloads() {
            guard !activeMenuTargets.isEmpty else { return }
            parent.store.downloadEntriesToDownloadsFolder(activeMenuTargets)
        }

        @objc private func ctxDownloadMultipleToFolder() {
            guard !activeMenuTargets.isEmpty else { return }
            parent.store.downloadEntriesWithFolderPicker(activeMenuTargets)
        }

        @objc private func ctxOpenTerminalAtTarget() {
            guard let single = activeMenuTargets.first, single.is_dir else { return }
            parent.store.presentTerminal(cwd: single.path)
        }

        @objc private func ctxRenameSingle() {
            guard let single = activeMenuTargets.first else { return }
            parent.onRequestRename(single)
        }

        @objc private func ctxCopyRemotePath() {
            guard let single = activeMenuTargets.first else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(single.path, forType: .string)
        }

        @objc private func ctxDeleteTargets() {
            guard !activeMenuTargets.isEmpty else { return }
            parent.onRequestDelete(activeMenuTargets)
        }

        @objc private func ctxUploadToCurrent() {
            parent.onRequestUploadPicker()
        }

        @objc private func ctxNewFolder() {
            parent.onRequestNewFolder()
        }

        @objc private func ctxOpenTerminalCurrent() {
            parent.store.presentTerminal(cwd: parent.store.currentPath)
        }

        private static func formatModifiedDate(_ ms: UInt64) -> String {
            guard ms > 0 else { return "--" }
            let d = Date(timeIntervalSince1970: TimeInterval(ms) / 1000.0)
            return d.formatted(date: .abbreviated, time: .shortened)
        }
    }
}

// MARK: - Transfer Queue Popover

private struct TransferQueuePopover: View {
    @ObservedObject var store: RemoteToolsStore

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("传输列表")
                    .font(.headline)
                Spacer()
                Text(store.linkBadgeText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Divider()
            if store.transfers.isEmpty {
                Text("暂无传输记录")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 60)
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(store.transfers) { item in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Image(systemName: item.isDirectory ? "folder.fill" : "doc.fill")
                                        .font(.system(size: 11))
                                        .foregroundStyle(item.isDirectory ? Color.blue : Color.secondary)
                                    Text("\(item.direction == 0 ? "⬆" : "⬇") \(item.filename)")
                                        .font(.system(size: 12, weight: .medium))
                                        .lineLimit(1)
                                    Spacer()
                                    if item.state == 1 || item.state == 2 {
                                        Button("取消") { store.cancelTransfer(item.id) }
                                            .controlSize(.mini)
                                    } else if item.state == 0 && item.direction == 1 && !item.localDestPath.isEmpty {
                                        Button("在访达中显示") {
                                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.localDestPath)])
                                        }
                                        .controlSize(.mini)
                                    }
                                }
                                if item.state == 1 || item.state == 2 {
                                    if item.totalBytes > 0 {
                                        let frac = min(1.0, Double(item.transferredBytes) / Double(item.totalBytes))
                                        ProgressView(value: frac)
                                    } else {
                                        ProgressView()
                                            .controlSize(.small)
                                    }
                                    if !item.subtitle.isEmpty {
                                        Text(item.subtitle)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                } else {
                                    let baseStatus = item.state == 0
                                        ? (item.subtitle.isEmpty ? "已完成" : "已完成 · \(item.subtitle)")
                                        : item.state == 4 ? "已取消" : "失败: \(item.error)"
                                    Text(baseStatus)
                                        .font(.caption2)
                                        .foregroundStyle(item.state == 3 ? .red : .secondary)
                                }
                            }
                            Divider()
                        }
                    }
                }
                .frame(maxHeight: 260)
            }
        }
        .padding(12)
        .frame(width: 340)
    }
}

// MARK: - Real SwiftTerm Interactive Remote Terminal Window

struct RemoteTerminalView: View {
    @ObservedObject var store: RemoteToolsStore
    @State private var isDropTargeted = false

    private var activeTab: RemoteTerminalTab? {
        store.terminalTabs.first { $0.id == store.activeTermID }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Tabs & Toolbar
            HStack(spacing: 6) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(store.terminalTabs) { tab in
                            HStack(spacing: 5) {
                                Image(systemName: "terminal")
                                    .font(.system(size: 10))
                                Text("\(tab.shellName)\(tab.closed ? " (已退出)" : "")")
                                    .font(.system(size: 12, weight: tab.id == store.activeTermID ? .semibold : .regular))
                                Button {
                                    store.closeTerminalTab(tab.id)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 9))
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(tab.id == store.activeTermID ? Color.accentColor.opacity(0.22) : Color.secondary.opacity(0.1))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .onTapGesture { store.activeTermID = tab.id }
                        }
                        Button {
                            store.openNewTerminalTab()
                        } label: {
                            Image(systemName: "plus")
                        }
                        .controlSize(.small)
                        .disabled(!store.isSessionConnected)
                        .keyboardShortcut("t", modifiers: .command)
                    }
                }
                Spacer()
                Button {
                    store.presentFileManager(initialPath: activeTab?.cwd ?? "")
                } label: {
                    Label("文件管理", systemImage: "folder")
                }
                .controlSize(.small)
                .help("在文件管理中打开当前目录")
                Button { store.adjustTerminalFont(delta: -1) } label: { Text("A-") }
                    .controlSize(.small)
                    .keyboardShortcut("-", modifiers: .command)
                Button { store.adjustTerminalFont(delta: 1) } label: { Text("A+") }
                    .controlSize(.small)
                    .keyboardShortcut("+", modifiers: .command)
                Button { store.clearActiveTerminal() } label: { Text("清屏") }
                    .controlSize(.small)
                    .keyboardShortcut("k", modifiers: .command)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)

            Divider()

            // True Interactive SwiftTerm Viewport
            ZStack {
                if !store.isSessionConnected {
                    VStack(spacing: 14) {
                        ProgressView().controlSize(.large)
                        Text("正在连接 \(store.deviceName)…")
                            .font(.headline)
                        if !store.connectionStatusText.isEmpty {
                            Text(store.connectionStatusText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(red: 0.08, green: 0.08, blue: 0.10))
                } else if let tab = activeTab {
                    SwiftTermHostView(tab: tab)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView {
                        Label("暂无活跃终端", systemImage: "terminal")
                    } actions: {
                        Button("新建终端 (⌘T)") { store.openNewTerminalTab() }
                            .buttonStyle(.borderedProminent)
                    }
                }

                if let err = activeTab?.errorMessage {
                    VStack {
                        Spacer()
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            Text(err)
                                .font(.system(size: 12.5))
                            Spacer()
                        }
                        .padding(10)
                        .background(.ultraThinMaterial)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .padding(12)
                    }
                }
            }
            .overlay {
                if isDropTargeted {
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6]))
                        .padding(4)
                }
            }
            .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                let dest = activeTab?.cwd ?? store.currentPath
                for provider in providers {
                    provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                        let resolvedURL: URL?
                        if let url = item as? URL {
                            resolvedURL = url
                        } else if let nsURL = item as? NSURL {
                            resolvedURL = nsURL as URL
                        } else if let data = item as? Data {
                            resolvedURL = URL(dataRepresentation: data, relativeTo: nil)
                        } else {
                            resolvedURL = nil
                        }
                        if let url = resolvedURL {
                            Task { @MainActor in
                                store.uploadLocalURLs([url], destDir: dest)
                            }
                        }
                    }
                }
                return true
            }

            Divider()

            // Status bar: Link mode, RTT, cols x rows, encoding
            HStack(spacing: 10) {
                Text("● \(store.linkBadgeText)")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                if let tab = activeTab {
                    Text("\(tab.cols)×\(tab.rows)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                    if !tab.cwd.isEmpty {
                        Text(tab.cwd)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Spacer()
                Text("UTF-8 · 拖拽文件或文件夹到此上传至当前目录")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
        }
    }
}
