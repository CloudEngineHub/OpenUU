using System.Collections.Specialized;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.IO;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Windows.Threading;

namespace OpenUU.Shared;

/// <summary>
/// Bidirectional Windows clipboard synchronizer (UTF-8 text + PNG/JPEG images + regular files &lt;= 512 MiB)
/// with <c>GetClipboardSequenceNumber</c> zero-lock polling, atomic Win32 clipboard reading (bypassing cross-user
/// <c>NT AUTHORITY\SYSTEM</c> OLE COM marshaling failures and multi-open lock races), active-item multi-fingerprint
/// deduplication (allowing <c>A -&gt; B -&gt; A</c> re-copies while defeating third-party clipboard history rewrites),
/// and password-manager sensitive clipboard filtering.
/// </summary>
public sealed class ClipboardSyncManager
{
    public bool IsEnabled { get; set; } = true;
    public Dispatcher? UiDispatcher { get; set; }
    public Action<string, string>? OnSendText { get; set; }
    public Action<string, string, byte[]>? OnSendImage { get; set; }
    public Action<IReadOnlyList<string>>? OnSendFiles { get; set; }
    public Action<string>? OnStatusLog { get; set; }

    private enum ClipboardOrigin
    {
        None,
        Local,
        Remote
    }

    private DispatcherTimer? _pollTimer;
    private bool _isRunning;
    private uint _lastSequenceNumber;
    private uint? _ignoredSequence;
    private readonly HashSet<string> _currentClipboardHashes = new(StringComparer.Ordinal);
    private ClipboardOrigin _currentOrigin = ClipboardOrigin.None;
    private long _lastLocalCaptureTickMs;
    private readonly Dictionary<string, long> _recentRemoteGuardUntilMs = new(StringComparer.Ordinal);
    private DateTime _postApplyCooldownUntilUtc = DateTime.MinValue;
    private bool _lastAppliedWasImage;

    private static readonly uint CfExcludeMonitor =
        Win32Interop.RegisterClipboardFormatW("ExcludeClipboardContentFromMonitorProcessing");
    private static readonly uint CfViewerIgnore =
        Win32Interop.RegisterClipboardFormatW("Clipboard Viewer Ignore");
    private static readonly uint CfPng =
        Win32Interop.RegisterClipboardFormatW("PNG");

    // Monotonic generation & per-peer tracking so explicit paste (`SyncNowIfChanged(target)`) can push
    // clipboard content that predates `Start()` (or was re-copied after remote changes) ONLY to the target
    // session, without mistaking active-clipboard fingerprint state for "peer currently holds this".
    private sealed class PeerClipboardState
    {
        public long ConnectedAtGeneration;
        public long DirectUpdatedGeneration;
        public string? DirectHash;
        public string? DirectImagePixelHash;
    }

    private readonly ConditionalWeakTable<OpenUUBridge, PeerClipboardState> _peerStates = new();
    private long _stateGeneration;
    private long _lastBroadcastGeneration;
    private string? _lastBroadcastHash;
    private string? _lastBroadcastImagePixelHash;

    private const long LocalRecopyBroadcastCooldownMs = 1000;
    private const long RemoteEchoGuardDurationMs = 1200;
    private static readonly HashSet<string> ImageExtensions = new(StringComparer.OrdinalIgnoreCase)
    {
        ".png", ".jpg", ".jpeg", ".tiff", ".tif", ".webp", ".bmp", ".gif"
    };

    private const int MaxTextBytes = 2 * 1024 * 1024;
    private const int MaxImageBytes = 12 * 1024 * 1024;
    private const int PngToJpegThreshold = 5 * 1024 * 1024;
    private const long MaxFileBytes = 512L * 1024 * 1024;

    public void Start()
    {
        if (_isRunning) return;
        _isRunning = true;
        _lastSequenceNumber = Win32Interop.GetClipboardSequenceNumber();
        _pollTimer?.Stop();
        var disp = UiDispatcher ?? System.Windows.Application.Current?.Dispatcher ?? Dispatcher.CurrentDispatcher;
        _pollTimer = new DispatcherTimer(
            TimeSpan.FromMilliseconds(300),
            DispatcherPriority.Background,
            (_, _) => CheckLocalClipboardIfChanged(),
            disp
        );
        _pollTimer.Start();
    }

    public void Stop()
    {
        _isRunning = false;
        _pollTimer?.Stop();
        _pollTimer = null;
        _currentClipboardHashes.Clear();
        _currentOrigin = ClipboardOrigin.None;
        _lastLocalCaptureTickMs = 0;
        _recentRemoteGuardUntilMs.Clear();
        _peerStates.Clear();
        _lastBroadcastGeneration = 0;
        _lastBroadcastHash = null;
        _lastBroadcastImagePixelHash = null;
        _postApplyCooldownUntilUtc = DateTime.MinValue;
        _lastAppliedWasImage = false;
    }

    /// <summary>
    /// Resets per-peer clipboard knowledge when a session (re)connects so pre-connection local clipboard
    /// content can be pushed on demand if the user pastes into that session.
    /// </summary>
    public void ResetPeerState(OpenUUBridge peer)
    {
        var state = _peerStates.GetOrCreateValue(peer);
        state.ConnectedAtGeneration = ++_stateGeneration;
        state.DirectUpdatedGeneration = 0;
        state.DirectHash = null;
        state.DirectImagePixelHash = null;
    }

    private PeerClipboardState GetPeerState(OpenUUBridge peer)
        => _peerStates.GetOrCreateValue(peer);

    private bool PeerCurrentlyHolds(OpenUUBridge peer, string dataHash, string? imagePixelHash = null)
    {
        var state = GetPeerState(peer);
        string? effectiveHash;
        string? effectivePxHash;
        if (_lastBroadcastGeneration > state.ConnectedAtGeneration &&
            _lastBroadcastGeneration >= state.DirectUpdatedGeneration)
        {
            effectiveHash = _lastBroadcastHash;
            effectivePxHash = _lastBroadcastImagePixelHash;
        }
        else if (state.DirectUpdatedGeneration > state.ConnectedAtGeneration)
        {
            effectiveHash = state.DirectHash;
            effectivePxHash = state.DirectImagePixelHash;
        }
        else
        {
            return false;
        }

        if (!string.IsNullOrEmpty(dataHash) && string.Equals(dataHash, effectiveHash, StringComparison.Ordinal))
            return true;
        if (!string.IsNullOrEmpty(imagePixelHash) && string.Equals(imagePixelHash, effectivePxHash, StringComparison.Ordinal))
            return true;
        return false;
    }

    private void RecordPeerHolds(OpenUUBridge peer, string? dataHash, string? imagePixelHash)
    {
        var state = GetPeerState(peer);
        state.DirectUpdatedGeneration = ++_stateGeneration;
        state.DirectHash = dataHash;
        state.DirectImagePixelHash = imagePixelHash;
    }

    private void RecordBroadcastHolds(string? dataHash, string? imagePixelHash)
    {
        _lastBroadcastGeneration = ++_stateGeneration;
        _lastBroadcastHash = dataHash;
        _lastBroadcastImagePixelHash = imagePixelHash;
    }

    /// <summary>
    /// Runs right before forwarding a paste shortcut. When <paramref name="target"/> is provided, also pushes
    /// local text/image content that predates <see cref="Start"/> (or is no longer held by <paramref name="target"/>)
    /// solely to that peer, without triggering unintended file transfers.
    /// </summary>
    public bool SyncNowIfChanged(OpenUUBridge? target = null)
    {
        if (!_isRunning || !IsEnabled) return false;
        return CheckLocalClipboardIfChanged(target);
    }

    public void IgnoreCurrentClipboardChange()
    {
        _lastSequenceNumber = Win32Interop.GetClipboardSequenceNumber();
        _ignoredSequence = _lastSequenceNumber;
    }

    public void ApplyRemoteClipboardFiles(IReadOnlyList<string> filePaths, bool forceWriteForDropPaste = false)
    {
        if ((!IsEnabled && !forceWriteForDropPaste) || filePaths.Count == 0) return;
        var existing = filePaths.Where(File.Exists).ToList();
        if (existing.Count == 0) return;

        var hashes = new List<string> { ComputeFileListContentHash(existing) };
        bool singleImage = existing.Count == 1 && IsImageFile(existing[0]);
        if (singleImage)
        {
            if (ComputeCanonicalImagePixelHashFromFile(existing[0]) is { } pxHash)
                hashes.Add(pxHash);
            try
            {
                var fi = new FileInfo(existing[0]);
                if (fi.Length > 0 && fi.Length <= MaxImageBytes)
                {
                    byte[] raw = File.ReadAllBytes(existing[0]);
                    hashes.Add(Sha256Hex("image:", raw));
                }
            }
            catch
            {
            }
        }

        long nowMs = Environment.TickCount64;
        if (!forceWriteForDropPaste && ShouldSkipApplyingRemote(hashes))
        {
            MergeIntoCurrentClipboard(hashes);
            RecordRecentRemoteGuard(hashes, nowMs);
            CleanupTempInboxFilesIfNeeded(existing);
            return;
        }
        ReplaceCurrentClipboard(hashes, ClipboardOrigin.Remote, nowMs);
        RecordRecentRemoteGuard(hashes, nowMs);

        RunOnStaClipboard(() =>
        {
            var sc = new StringCollection();
            foreach (var p in existing) sc.Add(p);
            System.Windows.Forms.Clipboard.SetFileDropList(sc);
            _lastSequenceNumber = Win32Interop.GetClipboardSequenceNumber();
        });
        _postApplyCooldownUntilUtc = DateTime.UtcNow.AddSeconds(1.0);
        _lastAppliedWasImage = singleImage;

        if (!forceWriteForDropPaste)
        {
            var names = string.Join(", ", existing.Select(Path.GetFileName));
            OnStatusLog?.Invoke(L10n.F("clip.applied_files", names));
        }
    }

    public void ApplyRemoteClipboard(
        string hash,
        int clipKind,
        string? text,
        string? mimeType,
        string? imageBase64,
        OpenUUBridge? sourceBridge = null
    )
    {
        if (!IsEnabled || string.IsNullOrEmpty(hash)) return;
        long nowMs = Environment.TickCount64;
        if (ShouldSkipApplyingRemote(new[] { hash }))
        {
            RecordRecentRemoteGuard(new[] { hash }, nowMs);
            if (sourceBridge != null)
                RecordPeerHolds(sourceBridge, hash, null);
            return;
        }

        switch (clipKind)
        {
            case 0: // TEXT
            {
                if (string.IsNullOrEmpty(text)) return;
                string localTextHash = Sha256Hex("text:", Encoding.UTF8.GetBytes(text));
                var textHashes = new[] { hash, localTextHash };
                if (ShouldSkipApplyingRemote(textHashes))
                {
                    MergeIntoCurrentClipboard(textHashes);
                    RecordRecentRemoteGuard(textHashes, nowMs);
                    if (sourceBridge != null)
                        RecordPeerHolds(sourceBridge, localTextHash, null);
                    return;
                }
                ReplaceCurrentClipboard(textHashes, ClipboardOrigin.Remote, nowMs);
                RecordRecentRemoteGuard(textHashes, nowMs);

                RunOnStaClipboard(() =>
                {
                    if (!Win32Interop.TrySetClipboardUnicodeText(text))
                    {
                        System.Windows.Forms.Clipboard.SetText(text, System.Windows.Forms.TextDataFormat.UnicodeText);
                    }
                    _lastSequenceNumber = Win32Interop.GetClipboardSequenceNumber();
                    if (sourceBridge != null)
                        RecordPeerHolds(sourceBridge, localTextHash, null);
                });
                _postApplyCooldownUntilUtc = DateTime.UtcNow.AddMilliseconds(800);
                _lastAppliedWasImage = false;
                OnStatusLog?.Invoke(L10n.F("clip.applied_text", text.Length));
                break;
            }
            case 1: // IMAGE
            {
                if (string.IsNullOrEmpty(imageBase64)) return;
                byte[] bytes;
                try { bytes = Convert.FromBase64String(imageBase64); }
                catch { return; }
                if (bytes.Length == 0) return;

                string localImageHash = Sha256Hex("image:", bytes);
                var hashes = new List<string> { hash, localImageHash };
                string? pxHash = ComputeCanonicalImagePixelHashFromBytes(bytes);
                if (pxHash != null)
                    hashes.Add(pxHash);
                if (ShouldSkipApplyingRemote(hashes))
                {
                    MergeIntoCurrentClipboard(hashes);
                    RecordRecentRemoteGuard(hashes, nowMs);
                    if (sourceBridge != null)
                        RecordPeerHolds(sourceBridge, localImageHash, pxHash);
                    return;
                }
                ReplaceCurrentClipboard(hashes, ClipboardOrigin.Remote, nowMs);
                RecordRecentRemoteGuard(hashes, nowMs);

                RunOnStaClipboard(() =>
                {
                    using var ms = new MemoryStream(bytes);
                    using var bmp = new Bitmap(ms);
                    var dataObj = new System.Windows.Forms.DataObject();
                    dataObj.SetImage(new Bitmap(bmp));
                    if ((mimeType ?? "image/png").Contains("png", StringComparison.OrdinalIgnoreCase))
                    {
                        dataObj.SetData("PNG", new MemoryStream(bytes));
                    }
                    System.Windows.Forms.Clipboard.SetDataObject(dataObj, true);
                    _lastSequenceNumber = Win32Interop.GetClipboardSequenceNumber();
                    if (sourceBridge != null)
                        RecordPeerHolds(sourceBridge, localImageHash, pxHash);
                });
                _postApplyCooldownUntilUtc = DateTime.UtcNow.AddSeconds(1.0);
                _lastAppliedWasImage = true;
                int kb = Math.Max(1, bytes.Length / 1024);
                OnStatusLog?.Invoke(L10n.F("clip.applied_img", kb));
                break;
            }
        }
    }

    private readonly struct RawClipboardSnapshot
    {
        public bool IsConcealed { get; init; }
        public IReadOnlyList<string>? Files { get; init; }
        public (string MimeType, byte[] Data)? Image { get; init; }
        public string? Text { get; init; }
    }

    private bool CheckLocalClipboardIfChanged(OpenUUBridge? pasteTarget = null)
    {
        if (!_isRunning || !IsEnabled) return false;
        uint curSeq = Win32Interop.GetClipboardSequenceNumber();
        if (curSeq == _ignoredSequence)
            return false;

        bool seqChanged = curSeq != _lastSequenceNumber;
        if (!seqChanged && pasteTarget == null)
            return false;

        long nowMs = Environment.TickCount64;
        bool inPostApplyWindow = DateTime.UtcNow < _postApplyCooldownUntilUtc;

        // Capture a consistent clipboard snapshot BEFORE advancing `_lastSequenceNumber` so transient
        // `OpenClipboard` lock contention (e.g. Chromium/Electron/Codex Copy button + cbdhsvc) never drops a copy.
        if (!TryCaptureClipboardSnapshot(curSeq, out var snap))
            return false;

        if (snap.IsConcealed)
        {
            if (seqChanged)
                _lastSequenceNumber = curSeq;
            return false;
        }

        // Priority 1: File drop list copied in Explorer / WeChat / clipboard manager
        if (snap.Files is { Count: > 0 } dropFiles)
        {
            // Never initiate a file transfer for pre-existing Explorer file clipboard items just because Paste was pressed.
            if (!seqChanged)
                return false;

            _lastSequenceNumber = curSeq;
            var regularFiles = new List<string>();
            foreach (string item in dropFiles)
            {
                if (string.IsNullOrWhiteSpace(item)) continue;
                var fi = new FileInfo(item);
                if (fi.Exists && fi.Length > 0 && fi.Length <= MaxFileBytes)
                    regularFiles.Add(fi.FullName);
            }
            if (regularFiles.Count > 0)
            {
                var candidateHashes = new List<string> { ComputeFileListContentHash(regularFiles) };
                bool singleImage = regularFiles.Count == 1 && IsImageFile(regularFiles[0]);
                string? singlePxHash = null;
                if (singleImage)
                {
                    if (ComputeCanonicalImagePixelHashFromFile(regularFiles[0]) is { } pxHash)
                    {
                        singlePxHash = pxHash;
                        candidateHashes.Add(pxHash);
                    }
                    var fi = new FileInfo(regularFiles[0]);
                    if (fi.Length <= MaxImageBytes)
                    {
                        byte[] raw = File.ReadAllBytes(regularFiles[0]);
                        candidateHashes.Add(Sha256Hex("image:", raw));
                    }
                }

                bool isCacheFile = singleImage && LooksLikeClipboardManagerCacheFile(regularFiles[0]);
                if (ShouldSuppressLocalBroadcast(candidateHashes, nowMs, isClipboardManagerRewrite: isCacheFile))
                {
                    MergeIntoCurrentClipboard(candidateHashes);
                    return false;
                }
                if (inPostApplyWindow && _lastAppliedWasImage && singleImage)
                {
                    MergeIntoCurrentClipboard(candidateHashes);
                    return false;
                }
                ReplaceCurrentClipboard(candidateHashes, ClipboardOrigin.Local, nowMs);
                RecordBroadcastHolds(candidateHashes[0], singlePxHash);
                OnSendFiles?.Invoke(regularFiles);
                return true;
            }
            return false;
        }

        _lastSequenceNumber = curSeq;

        // Priority 2: Image on clipboard (Win+Shift+S Snipping Tool, browser Copy Image, WeChat Copy Image)
        if (snap.Image != null)
        {
            var (mime, imgBytes) = snap.Image.Value;
            if (imgBytes.Length > 0 && imgBytes.Length <= MaxImageBytes)
            {
                string dataHash = Sha256Hex("image:", imgBytes);
                var hashes = new List<string> { dataHash };
                string? pxHash = ComputeCanonicalImagePixelHashFromBytes(imgBytes);
                if (pxHash != null)
                    hashes.Add(pxHash);

                if (seqChanged &&
                    !ShouldSuppressLocalBroadcast(hashes, nowMs, isClipboardManagerRewrite: false) &&
                    !(inPostApplyWindow && _lastAppliedWasImage))
                {
                    ReplaceCurrentClipboard(hashes, ClipboardOrigin.Local, nowMs);
                    RecordBroadcastHolds(dataHash, pxHash);
                    OnSendImage?.Invoke(dataHash, mime, imgBytes);
                    return true;
                }

                if (pasteTarget != null && !PeerCurrentlyHolds(pasteTarget, dataHash, pxHash))
                {
                    if (!MatchesCurrentClipboard(hashes))
                        ReplaceCurrentClipboard(hashes, ClipboardOrigin.Local, nowMs);
                    RecordPeerHolds(pasteTarget, dataHash, pxHash);
                    pasteTarget.SendClipboardImage(dataHash, mime, imgBytes);
                    OpenUULogger.Shared.Debug("CLIP", "pre-paste: pushed local clipboard image to active session");
                    return true;
                }

                if (MatchesCurrentClipboard(hashes))
                    MergeIntoCurrentClipboard(hashes);
            }
            return false;
        }

        // Priority 3: UTF-8 text
        if (!string.IsNullOrEmpty(snap.Text))
        {
            string text = snap.Text;
            byte[] utf8 = Encoding.UTF8.GetBytes(text);
            if (utf8.Length <= MaxTextBytes)
            {
                string hash = Sha256Hex("text:", utf8);
                var textHashes = new[] { hash };
                if (seqChanged && !ShouldSuppressLocalBroadcast(textHashes, nowMs, isClipboardManagerRewrite: false))
                {
                    ReplaceCurrentClipboard(textHashes, ClipboardOrigin.Local, nowMs);
                    RecordBroadcastHolds(hash, null);
                    OnSendText?.Invoke(hash, text);
                    return true;
                }

                if (pasteTarget != null && !PeerCurrentlyHolds(pasteTarget, hash))
                {
                    if (!MatchesCurrentClipboard(textHashes))
                        ReplaceCurrentClipboard(textHashes, ClipboardOrigin.Local, nowMs);
                    RecordPeerHolds(pasteTarget, hash, null);
                    pasteTarget.SendClipboardText(hash, text);
                    OpenUULogger.Shared.Debug("CLIP", "pre-paste: pushed local clipboard text to active session");
                    return true;
                }
            }
            return false;
        }

        if (seqChanged && !inPostApplyWindow)
        {
            _currentClipboardHashes.Clear();
            _currentOrigin = ClipboardOrigin.None;
        }
        return false;
    }

    private static unsafe bool TryCaptureClipboardSnapshot(uint expectedSeq, out RawClipboardSnapshot snapshot)
    {
        snapshot = default;

        // Fast & SYSTEM-safe path: read kernel Win32 clipboard handles directly in a single OpenClipboard lock,
        // avoiding cross-user (`NT AUTHORITY\SYSTEM` <-> interactive user) OLE `OleGetClipboard` RPC failures.
        if (!Win32Interop.TryOpenClipboardWithRetry(maxAttempts: 3, retryDelayMs: 6))
            return false;

        List<string>? win32Files = null;
        byte[]? rawPngBytes = null;
        byte[]? rawDibBytes = null;
        string? unicodeText = null;
        bool isConcealed = false;

        try
        {
            if (Win32Interop.GetClipboardSequenceNumber() != expectedSeq)
                return false;

            // Respect Windows password manager concealed clipboard markers (1Password, Bitwarden, KeePass, Windows Cloud Clipboard)
            if ((CfExcludeMonitor != 0 && Win32Interop.IsClipboardFormatAvailable(CfExcludeMonitor)) ||
                (CfViewerIgnore != 0 && Win32Interop.IsClipboardFormatAvailable(CfViewerIgnore)))
            {
                isConcealed = true;
            }
            else if (Win32Interop.IsClipboardFormatAvailable(Win32Interop.CF_HDROP))
            {
                IntPtr hDrop = Win32Interop.GetClipboardData(Win32Interop.CF_HDROP);
                if (hDrop != IntPtr.Zero)
                {
                    uint count = Win32Interop.DragQueryFileW(hDrop, 0xFFFFFFFFu, null, 0);
                    if (count > 0 && count <= 4096)
                    {
                        win32Files = new List<string>((int)count);
                        for (uint i = 0; i < count; i++)
                        {
                            uint chars = Win32Interop.DragQueryFileW(hDrop, i, null, 0);
                            if (chars == 0 || chars > 32768) continue;
                            var sb = new StringBuilder((int)chars + 2);
                            if (Win32Interop.DragQueryFileW(hDrop, i, sb, (uint)sb.Capacity) > 0)
                                win32Files.Add(sb.ToString());
                        }
                    }
                }
            }
            else
            {
                if (CfPng != 0 && Win32Interop.IsClipboardFormatAvailable(CfPng))
                {
                    rawPngBytes = CopyClipboardHGlobalBytes(CfPng, MaxImageBytes * 2);
                }
                if (rawPngBytes == null && Win32Interop.IsClipboardFormatAvailable(Win32Interop.CF_DIB))
                {
                    rawDibBytes = CopyClipboardHGlobalBytes(Win32Interop.CF_DIB, 64 * 1024 * 1024);
                }
                if (Win32Interop.IsClipboardFormatAvailable(Win32Interop.CF_UNICODETEXT))
                {
                    IntPtr hGlobal = Win32Interop.GetClipboardData(Win32Interop.CF_UNICODETEXT);
                    if (hGlobal != IntPtr.Zero)
                    {
                        ulong byteSize = (ulong)Win32Interop.GlobalSize(hGlobal);
                        ulong maxUtf16Bytes = (ulong)MaxTextBytes * 2 + 4;
                        if (byteSize >= sizeof(char) && byteSize <= maxUtf16Bytes)
                        {
                            IntPtr locked = Win32Interop.GlobalLock(hGlobal);
                            if (locked != IntPtr.Zero)
                            {
                                try
                                {
                                    int maxChars = (int)(byteSize / sizeof(char));
                                    var span = new ReadOnlySpan<char>((void*)locked, maxChars);
                                    int nul = span.IndexOf('\0');
                                    if (nul >= 0) span = span.Slice(0, nul);
                                    if (!span.IsEmpty)
                                        unicodeText = new string(span);
                                }
                                finally
                                {
                                    Win32Interop.GlobalUnlock(hGlobal);
                                }
                            }
                        }
                    }
                }
            }
        }
        finally
        {
            Win32Interop.CloseClipboard();
        }

        if (Win32Interop.GetClipboardSequenceNumber() != expectedSeq)
            return false;

        if (isConcealed)
        {
            snapshot = new RawClipboardSnapshot { IsConcealed = true };
            return true;
        }

        if (win32Files is { Count: > 0 })
        {
            snapshot = new RawClipboardSnapshot { Files = win32Files };
            return true;
        }

        if (rawPngBytes is { Length: > 0 })
        {
            var img = CompressPngIfNeeded(rawPngBytes);
            if (img != null)
            {
                snapshot = new RawClipboardSnapshot { Image = img };
                return true;
            }
        }

        if (rawDibBytes is { Length: >= 40 })
        {
            var img = TryDecodeDibToPayload(rawDibBytes);
            if (img != null)
            {
                snapshot = new RawClipboardSnapshot { Image = img };
                return true;
            }
        }

        if (!string.IsNullOrEmpty(unicodeText))
        {
            snapshot = new RawClipboardSnapshot { Text = unicodeText };
            return true;
        }

        // Fallback to OLE IDataObject only if raw Win32 handles were empty (e.g. delayed-rendered virtual formats).
        try
        {
            var dataObj = System.Windows.Forms.Clipboard.GetDataObject();
            if (dataObj == null || Win32Interop.GetClipboardSequenceNumber() != expectedSeq)
                return true;

            if (dataObj.GetDataPresent("ExcludeClipboardContentFromMonitorProcessing") ||
                dataObj.GetDataPresent("Clipboard Viewer Ignore"))
            {
                snapshot = new RawClipboardSnapshot { IsConcealed = true };
                return true;
            }

            if (dataObj.GetDataPresent(System.Windows.Forms.DataFormats.FileDrop) &&
                dataObj.GetData(System.Windows.Forms.DataFormats.FileDrop) is string[] files &&
                files.Length > 0)
            {
                snapshot = new RawClipboardSnapshot { Files = files };
                return true;
            }

            var imgPayload = ExtractImageFromClipboard(dataObj);
            if (imgPayload != null)
            {
                snapshot = new RawClipboardSnapshot { Image = imgPayload };
                return true;
            }

            string? oleText = (dataObj.GetData(System.Windows.Forms.DataFormats.UnicodeText) as string)
                              ?? (dataObj.GetData(System.Windows.Forms.DataFormats.Text) as string);
            if (!string.IsNullOrEmpty(oleText))
            {
                snapshot = new RawClipboardSnapshot { Text = oleText };
                return true;
            }
        }
        catch
        {
            // OLE fallback is best-effort (may be unavailable under SYSTEM); Win32 path above already succeeded.
        }

        return Win32Interop.GetClipboardSequenceNumber() == expectedSeq;
    }

    private static byte[]? CopyClipboardHGlobalBytes(uint format, int maxBytes)
    {
        IntPtr hGlobal = Win32Interop.GetClipboardData(format);
        if (hGlobal == IntPtr.Zero) return null;
        ulong size = (ulong)Win32Interop.GlobalSize(hGlobal);
        if (size == 0 || size > (ulong)maxBytes) return null;
        IntPtr locked = Win32Interop.GlobalLock(hGlobal);
        if (locked == IntPtr.Zero) return null;
        try
        {
            byte[] buf = new byte[(int)size];
            Marshal.Copy(locked, buf, 0, buf.Length);
            return buf;
        }
        finally
        {
            Win32Interop.GlobalUnlock(hGlobal);
        }
    }

    private static (string MimeType, byte[] Data)? TryDecodeDibToPayload(byte[] dibBytes)
    {
        try
        {
            uint biSize = BitConverter.ToUInt32(dibBytes, 0);
            if (biSize < 40 || biSize > (uint)dibBytes.Length)
                return null;

            ushort biBitCount = BitConverter.ToUInt16(dibBytes, 14);
            uint biCompression = BitConverter.ToUInt32(dibBytes, 16);
            uint biClrUsed = BitConverter.ToUInt32(dibBytes, 32);

            uint paletteBytes = 0;
            if (biClrUsed > 0)
                paletteBytes = biClrUsed * 4u;
            else if (biBitCount > 0 && biBitCount <= 8)
                paletteBytes = (1u << biBitCount) * 4u;
            else if (biSize == 40 && biCompression == 3u /* BI_BITFIELDS */)
                paletteBytes = 12u;
            else if (biSize == 40 && biCompression == 6u /* BI_ALPHABITFIELDS */)
                paletteBytes = 16u;

            uint bfOffBits = 14u + biSize + paletteBytes;
            if (bfOffBits > (uint)(14 + dibBytes.Length))
                return null;

            byte[] bmpFile = new byte[14 + dibBytes.Length];
            bmpFile[0] = (byte)'B';
            bmpFile[1] = (byte)'M';
            BitConverter.TryWriteBytes(bmpFile.AsSpan(2, 4), bmpFile.Length);
            BitConverter.TryWriteBytes(bmpFile.AsSpan(10, 4), bfOffBits);
            Buffer.BlockCopy(dibBytes, 0, bmpFile, 14, dibBytes.Length);

            using var bmpStream = new MemoryStream(bmpFile);
            using var img = new Bitmap(bmpStream);
            using var pngStream = new MemoryStream();
            img.Save(pngStream, ImageFormat.Png);
            return CompressPngIfNeeded(pngStream.ToArray(), img);
        }
        catch
        {
            return null;
        }
    }

    private bool MatchesCurrentClipboard(IEnumerable<string> hashes)
    {
        foreach (var h in hashes)
        {
            if (!string.IsNullOrEmpty(h) && _currentClipboardHashes.Contains(h))
                return true;
        }
        return false;
    }

    private void ReplaceCurrentClipboard(IEnumerable<string> hashes, ClipboardOrigin origin, long nowMs)
    {
        _currentClipboardHashes.Clear();
        foreach (var h in hashes)
        {
            if (!string.IsNullOrEmpty(h))
                _currentClipboardHashes.Add(h);
        }
        _currentOrigin = origin;
        if (origin == ClipboardOrigin.Local)
            _lastLocalCaptureTickMs = nowMs;
    }

    private void MergeIntoCurrentClipboard(IEnumerable<string> hashes)
    {
        if (_currentClipboardHashes.Count >= 16) return;
        foreach (var h in hashes)
        {
            if (!string.IsNullOrEmpty(h))
                _currentClipboardHashes.Add(h);
        }
    }

    private void RecordRecentRemoteGuard(IEnumerable<string> hashes, long nowMs)
    {
        PruneExpiredRemoteGuards(nowMs);
        long expiry = nowMs + RemoteEchoGuardDurationMs;
        foreach (var h in hashes)
        {
            if (!string.IsNullOrEmpty(h))
                _recentRemoteGuardUntilMs[h] = expiry;
        }
    }

    private bool IsRecentlyRemoteApplied(IEnumerable<string> hashes, long nowMs)
    {
        PruneExpiredRemoteGuards(nowMs);
        foreach (var h in hashes)
        {
            if (!string.IsNullOrEmpty(h) &&
                _recentRemoteGuardUntilMs.TryGetValue(h, out long exp) &&
                nowMs < exp)
            {
                return true;
            }
        }
        return false;
    }

    private void PruneExpiredRemoteGuards(long nowMs)
    {
        if (_recentRemoteGuardUntilMs.Count == 0) return;
        List<string>? expired = null;
        foreach (var kv in _recentRemoteGuardUntilMs)
        {
            if (kv.Value <= nowMs)
            {
                expired ??= new List<string>();
                expired.Add(kv.Key);
            }
        }
        if (expired != null)
        {
            foreach (var k in expired)
                _recentRemoteGuardUntilMs.Remove(k);
        }
    }

    private bool ShouldSkipApplyingRemote(IEnumerable<string> hashes)
    {
        if (!MatchesCurrentClipboard(hashes))
            return false;
        return Win32Interop.GetClipboardSequenceNumber() == _lastSequenceNumber ||
               DateTime.UtcNow < _postApplyCooldownUntilUtc;
    }

    private bool ShouldSuppressLocalBroadcast(IEnumerable<string> hashes, long nowMs, bool isClipboardManagerRewrite)
    {
        if (IsRecentlyRemoteApplied(hashes, nowMs))
            return true;
        if (!MatchesCurrentClipboard(hashes))
            return false;
        if (_currentOrigin == ClipboardOrigin.Remote || isClipboardManagerRewrite)
            return true;
        return (nowMs - _lastLocalCaptureTickMs) < LocalRecopyBroadcastCooldownMs;
    }

    private static bool LooksLikeClipboardManagerCacheFile(string path)
    {
        string lower = path.Replace('/', '\\').ToLowerInvariant();
        return lower.Contains("\\clipbara") ||
               lower.Contains("\\ecopaste") ||
               lower.Contains("\\ditto") ||
               lower.Contains("\\snipaste") ||
               lower.Contains("\\utools") ||
               lower.Contains("\\copyq") ||
               lower.Contains("\\openuu-inbox\\");
    }

    private static bool IsImageFile(string path)
        => ImageExtensions.Contains(Path.GetExtension(path));

    private static void CleanupTempInboxFilesIfNeeded(IEnumerable<string> paths)
    {
        foreach (var p in paths)
        {
            if (p.Contains("openuu-inbox", StringComparison.OrdinalIgnoreCase))
            {
                try
                {
                    string? dir = Path.GetDirectoryName(p);
                    if (!string.IsNullOrEmpty(dir) && Directory.Exists(dir))
                        Directory.Delete(dir, true);
                }
                catch
                {
                }
            }
        }
    }

    private static string? ComputeCanonicalImagePixelHashFromFile(string path)
    {
        try
        {
            using var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
            using var img = Image.FromStream(fs, useEmbeddedColorManagement: false, validateImageData: false);
            return ComputeCanonicalImagePixelHash(img);
        }
        catch
        {
            return null;
        }
    }

    private static string? ComputeCanonicalImagePixelHashFromBytes(byte[] bytes)
    {
        try
        {
            using var ms = new MemoryStream(bytes);
            using var img = Image.FromStream(ms, useEmbeddedColorManagement: false, validateImageData: false);
            return ComputeCanonicalImagePixelHash(img);
        }
        catch
        {
            return null;
        }
    }

    private static string? ComputeCanonicalImagePixelHash(Image img)
    {
        int origW = img.Width;
        int origH = img.Height;
        if (origW <= 0 || origH <= 0) return null;

        const int side = 64;
        using var resized = new Bitmap(side, side, PixelFormat.Format32bppArgb);
        using (var g = Graphics.FromImage(resized))
        {
            g.InterpolationMode = InterpolationMode.Bilinear;
            g.PixelOffsetMode = PixelOffsetMode.Half;
            g.DrawImage(img, new Rectangle(0, 0, side, side));
        }

        var rect = new Rectangle(0, 0, side, side);
        var bmpData = resized.LockBits(rect, ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        byte[] bgra = new byte[side * side * 4];
        try
        {
            Marshal.Copy(bmpData.Scan0, bgra, 0, bgra.Length);
        }
        finally
        {
            resized.UnlockBits(bmpData);
        }

        // Convert BGRA -> premultiplied RGBA masked with 0xF8 (matching macOS `computeCanonicalImagePixelHash`).
        byte[] rgba = new byte[bgra.Length];
        for (int i = 0; i < bgra.Length; i += 4)
        {
            byte b = bgra[i];
            byte g = bgra[i + 1];
            byte r = bgra[i + 2];
            byte a = bgra[i + 3];
            byte pr = (byte)((r * a + 127) / 255);
            byte pg = (byte)((g * a + 127) / 255);
            byte pb = (byte)((b * a + 127) / 255);
            rgba[i] = (byte)(pr & 0xF8);
            rgba[i + 1] = (byte)(pg & 0xF8);
            rgba[i + 2] = (byte)(pb & 0xF8);
            rgba[i + 3] = (byte)(a & 0xF8);
        }

        return Sha256Hex($"img-px:{origW}x{origH}:", rgba);
    }

    private static (string MimeType, byte[] Data)? ExtractImageFromClipboard(System.Windows.Forms.IDataObject dataObj)
    {
        if (dataObj.GetDataPresent("PNG") && dataObj.GetData("PNG") is MemoryStream pngStream)
        {
            byte[] pngBytes = pngStream.ToArray();
            if (pngBytes.Length > 0)
                return CompressPngIfNeeded(pngBytes);
        }

        if (System.Windows.Forms.Clipboard.ContainsImage())
        {
            using var img = System.Windows.Forms.Clipboard.GetImage();
            if (img != null)
            {
                using var ms = new MemoryStream();
                img.Save(ms, ImageFormat.Png);
                return CompressPngIfNeeded(ms.ToArray(), img);
            }
        }
        return null;
    }

    private static (string MimeType, byte[] Data)? CompressPngIfNeeded(byte[] pngBytes, Image? existingImg = null)
    {
        if (pngBytes.Length <= PngToJpegThreshold)
            return ("image/png", pngBytes);

        try
        {
            Image? owned = null;
            var src = existingImg;
            if (src == null)
            {
                owned = Image.FromStream(new MemoryStream(pngBytes));
                src = owned;
            }
            try
            {
                var jpegCodec = ImageCodecInfo.GetImageEncoders().FirstOrDefault(c => c.FormatID == ImageFormat.Jpeg.Guid);
                if (jpegCodec != null)
                {
                    using var encParams = new EncoderParameters(1);
                    encParams.Param[0] = new EncoderParameter(System.Drawing.Imaging.Encoder.Quality, 88L);
                    using var jpgStream = new MemoryStream();
                    src.Save(jpgStream, jpegCodec, encParams);
                    byte[] jpgBytes = jpgStream.ToArray();
                    if (jpgBytes.Length <= MaxImageBytes)
                        return ("image/jpeg", jpgBytes);
                }
            }
            finally
            {
                owned?.Dispose();
            }
        }
        catch
        {
        }

        return pngBytes.Length <= MaxImageBytes ? ("image/png", pngBytes) : null;
    }

    private void RunOnStaClipboard(Action action)
    {
        var disp = UiDispatcher ?? System.Windows.Application.Current?.Dispatcher;
        if (disp != null && !disp.CheckAccess())
        {
            disp.Invoke(action);
            return;
        }
        try
        {
            action();
        }
        catch
        {
        }
    }

    private static string Sha256Hex(string prefix, ReadOnlySpan<byte> payload)
    {
        byte[] prefixBytes = Encoding.UTF8.GetBytes(prefix);
        using var sha = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
        sha.AppendData(prefixBytes);
        sha.AppendData(payload);
        return Convert.ToHexString(sha.GetHashAndReset()).ToLowerInvariant();
    }

    private static string ComputeFileListContentHash(IEnumerable<string> paths)
    {
        var summary = string.Join("|", paths
            .Select(ComputeSingleFileContentHash)
            .OrderBy(s => s, StringComparer.Ordinal));
        return Sha256Hex("files-content:", Encoding.UTF8.GetBytes(summary));
    }

    private static string ComputeSingleFileContentHash(string path)
    {
        try
        {
            var fi = new FileInfo(path);
            if (!fi.Exists || fi.Length <= 0)
                return $"{fi.Name}:0";

            const int sampleChunk = 1024 * 1024; // 1 MiB
            using var sha = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
            sha.AppendData(Encoding.UTF8.GetBytes($"sz={fi.Length}:"));

            using var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
            byte[] buf = new byte[Math.Min(sampleChunk, (int)Math.Min(fi.Length, sampleChunk))];
            int headRead = fs.Read(buf, 0, buf.Length);
            if (headRead > 0)
                sha.AppendData(buf.AsSpan(0, headRead));

            if (fi.Length > sampleChunk)
            {
                long tailOffset = fi.Length > sampleChunk * 2L ? (fi.Length - sampleChunk) : sampleChunk;
                fs.Seek(tailOffset, SeekOrigin.Begin);
                int tailRead = fs.Read(buf, 0, buf.Length);
                if (tailRead > 0)
                    sha.AppendData(buf.AsSpan(0, tailRead));
            }
            return Convert.ToHexString(sha.GetHashAndReset()).ToLowerInvariant();
        }
        catch
        {
            return Path.GetFileName(path);
        }
    }
}
