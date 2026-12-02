// LinkNode.swift
// USB-only replacement for the former Bonjour/TLS LinkNode.
// Keeps the same callback surface used by Clipboard/FileTransfer/UI,
// backed by native arm64 SCSITaskTransport.

import AppKit
import Foundation

final class LinkNode {
    let deviceID: String
    let deviceName: String

    private(set) var peers: [Peer] = []
    private(set) var connectedPeer: Peer?
    private(set) var isListening = false
    private let peerStateLock = NSLock()
    private var _hasConnectedPeer = false
    var hasConnectedPeer: Bool {
        peerStateLock.lock()
        defer { peerStateLock.unlock() }
        return _hasConnectedPeer
    }

    var onPeersChanged: (([Peer]) -> Void)?
    var onConnected: ((Peer) -> Void)?
    var onDisconnected: (() -> Void)?
    var onMessage: ((WireMessage) -> Void)?
    var onLog: ((String) -> Void)?
    var onUSBKMSwitchToLocal: ((KMSwitchMoveOutInfo) -> Void)?
    var onUSBKMSwitchAck: (() -> Void)?
    /// Called whenever the peer sends us a KM command: it drives the KM state
    /// machine itself, so our local edge fallback must stay out of the way.
    var onPeerKMCommand: (() -> Void)?
    var onUSBKMRemoteEnded: ((KMSwitchMoveInInfo?) -> Void)?
    var onUSBRemoteScreenInfo: ((Int, Int) -> Void)?
    var onDragHandoffCompleted: (() -> Void)?
    var onPeerOnlineChanged: ((Bool) -> Void)?
    var onUSBControlLost: (() -> Void)?
    var onFileProgress: ((String, UInt64, UInt64, Double) -> Void)?

    private let usb = USBLink()
    private let usbQueue = DispatchQueue(label: "kmlink.usb")
    private let hidLock = NSLock()
    private var pendingMouseDX: Double = 0
    private var pendingMouseDY: Double = 0
    private var mouseFlushScheduled = false
    private var running = false
    private var timer: DispatchSourceTimer?
    private var consecutivePollErrors = 0
    private var consecutiveHIDFailures = 0
    private var outgoingPumpScheduled = false
    private var outgoingImmediatePending = false
    private var outgoingWakeWorkItem: DispatchWorkItem?
    private var peerEndedMasterDuringDrain = false
    /// While a KM switch is in flight the bridge must not be polled between the
    /// readiness poll and the 64 KB data-out: background polls measurably make
    /// the data-out abort (standalone probe: 8/8 success with no polling, 2/8
    /// with the 50 ms pump running). The pump only slows down, it keeps reading
    /// so the peer's ACK still arrives.
    private var switchInFlight = false
    private var reportedPeerOffline = false

    init(deviceID: String, name: String) {
        self.deviceID = deviceID
        self.deviceName = name
    }

    func start() {
        guard !running else { return }
        running = true
        isListening = true

        let peer = Peer(id: "usb-bridge", name: "USB bridge", endpoint: "USB", isConnected: false)
        peers = [peer]
        onPeersChanged?(peers)

        usb.onState = { [weak self] state in
            DispatchQueue.main.async {
                guard let self else { return }
                switch state {
                case .connecting:
                    self.onLog?("USB connecting…")
                case .connected:
                    var connected = peer
                    connected.isConnected = true
                    self.peerStateLock.lock()
                    self._hasConnectedPeer = true
                    self.peerStateLock.unlock()
                    self.connectedPeer = connected
                    self.peers = [connected]
                    self.onPeersChanged?(self.peers)
                    self.onConnected?(connected)
                case .failed(let message):
                    self.isListening = false
                    self.peerStateLock.lock()
                    self._hasConnectedPeer = false
                    self.peerStateLock.unlock()
                    if self.connectedPeer != nil {
                        self.connectedPeer = nil
                        self.peers = [peer]
                        self.onPeersChanged?(self.peers)
                        self.onDisconnected?()
                    }
                    self.onLog?("USB unavailable: \(message)")
                case .idle:
                    self.peerStateLock.lock()
                    self._hasConnectedPeer = false
                    self.peerStateLock.unlock()
                    if self.connectedPeer != nil {
                        self.connectedPeer = nil
                        self.peers = [peer]
                        self.onPeersChanged?(self.peers)
                        self.onDisconnected?()
                    }
                }
            }
        }
        usb.onPeerOnlineChanged = { [weak self] online in
            DispatchQueue.main.async {
                guard let self else { return }
                if !online {
                    self.reportedPeerOffline = true
                    self.onLog?("Other PC offline or logged out — pausing edge switch")
                } else if self.reportedPeerOffline {
                    self.reportedPeerOffline = false
                    self.onLog?("Other PC back online — edge switch re-enabled")
                }
                self.onPeerOnlineChanged?(online)
            }
        }
        usb.onClipboard = { [weak self] text in
            let message = WireMessage(type: MessageType.clipboard.rawValue, text: text)
            DispatchQueue.main.async { self?.onMessage?(message) }
        }
        usb.onClipboardImage = { [weak self] png in
            let message = WireMessage(type: MessageType.clipboard.rawValue, png: png)
            DispatchQueue.main.async { self?.onMessage?(message) }
        }
        usb.onKMSwitch = { [weak self] command in
            DispatchQueue.main.async {
                self?.onLog?("USB KM event: \(command)")
                self?.onPeerKMCommand?()
                if command == OTIBridge.switchAcknowledge {
                    self?.setSwitchInFlight(false)
                    self?.onUSBKMSwitchAck?()
                }
            }
        }
        usb.onKMSwitchToLocal = { [weak self] info in
            if let self {
                self.clearPendingMouseMoves()
                self.peerEndedMasterDuringDrain = true
            }
            DispatchQueue.main.async { self?.onUSBKMSwitchToLocal?(info) }
        }
        usb.onKMRemoteEnded = { [weak self] info in
            if let self {
                self.clearPendingMouseMoves()
                self.peerEndedMasterDuringDrain = true
            }
            DispatchQueue.main.async { self?.onUSBKMRemoteEnded?(info) }
        }
        usb.onRemoteScreenInfo = { [weak self] w, h in
            DispatchQueue.main.async { self?.onUSBRemoteScreenInfo?(w, h) }
        }
        usb.onFileSent = { [weak self] path, size in
            let name = URL(fileURLWithPath: path).lastPathComponent
            DispatchQueue.main.async { self?.onLog?("USB sent \(name) (\(size) bytes)") }
        }
        usb.onFileProgress = { [weak self] path, sent, total, speedMBps in
            let name = URL(fileURLWithPath: path).lastPathComponent
            let pct = total > 0 ? Int((Double(sent) * 100.0 / Double(total)).rounded()) : 100
            let sentMB = String(format: "%.1f", Double(sent) / (1024.0 * 1024.0))
            let totalMB = String(format: "%.1f", Double(total) / (1024.0 * 1024.0))
            let speedText = String(format: "%.1f", speedMBps)
            DispatchQueue.main.async {
                guard let self else { return }
                if total >= 1_048_576 {
                    self.onLog?("USB sending \(name): \(pct)% (\(sentMB)/\(totalMB) MB, \(speedText) MB/s)")
                }
                self.onFileProgress?(path, sent, total, speedMBps)
            }
        }
        usb.onFileError = { [weak self] message in
            DispatchQueue.main.async { self?.onLog?("USB file error: \(message)") }
        }
        usb.onLog = { [weak self] message in
            DispatchQueue.main.async { self?.onLog?(message) }
        }
        usb.onDragHandoffCompleted = { [weak self] in
            DispatchQueue.main.async { self?.onDragHandoffCompleted?() }
        }

        usbQueue.async { [weak self] in
            guard let self else { return }
            do {
                self.consecutivePollErrors = 0
                self.consecutiveHIDFailures = 0
                self.reportedPeerOffline = false
                try self.usb.start()
            } catch {
                DispatchQueue.main.async { self.onLog?("USB start failed: \(error)") }
            }
        }

        let timer = DispatchSource.makeTimerSource(queue: usbQueue)
        timer.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(50),
                       leeway: .milliseconds(5))
        timer.setEventHandler { [weak self] in
            guard let self, self.usb.state == .connected else { return }
            if self.outgoingImmediatePending && self.usb.hasPendingOutgoingTransfer {
                return
            }
            do {
                try self.usb.pump()
                self.consecutivePollErrors = 0
                if self.usb.hasPendingOutgoingTransfer {
                    self.scheduleOutgoingTransferStep()
                }
            } catch {
                self.handlePumpError(error)
            }
        }
        timer.resume()
        self.timer = timer
    }

    private func handlePumpError(_ error: Error) {
        // A rejected write (transient bridge state) must not drop the
        // session; only read/poll failures count towards the limit.
        let text = String(describing: error)
        if text.contains("code=-3") {
            if !reportedPeerOffline {
                reportedPeerOffline = true
                DispatchQueue.main.async {
                    self.onLog?("Other PC offline: the bridge reports remote host status 0x01 — "
                        + "start GO! Bridge on the Windows machine")
                    self.onPeerOnlineChanged?(false)
                }
            } else {
                DispatchQueue.main.async { self.onUSBControlLost?() }
            }
            return
        }
        if text.contains("write failed") {
            if consecutivePollErrors == 0 {
                DispatchQueue.main.async { self.onLog?("USB write skipped (bridge busy)") }
            }
            return
        }
        consecutivePollErrors += 1
        if consecutivePollErrors == 1 {
            DispatchQueue.main.async { self.onLog?("USB transient poll error: \(error)") }
        }
        if consecutivePollErrors >= 5 {
            cancelOutgoingTransferSchedule()
            usb.stop()
            DispatchQueue.main.async { self.onLog?("USB read failed: \(error)") }
        }
    }

    private func cancelOutgoingTransferSchedule() {
        outgoingWakeWorkItem?.cancel()
        outgoingWakeWorkItem = nil
        outgoingPumpScheduled = false
        outgoingImmediatePending = false
    }

    private func scheduleOutgoingTransferStep() {
        guard running, usb.state == .connected, usb.hasPendingOutgoingTransfer else { return }
        guard !outgoingPumpScheduled else { return }
        outgoingPumpScheduled = true
        let now = Date()
        let nextAt = usb.nextOutgoingTransferAttemptAt ?? now
        let delay = max(0, nextAt.timeIntervalSince(now))
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.outgoingPumpScheduled = false
            self.outgoingWakeWorkItem = nil
            self.runOutgoingTransferStep()
        }
        outgoingWakeWorkItem = item
        if delay > 0.005 {
            outgoingImmediatePending = false
            usbQueue.asyncAfter(deadline: .now() + delay, execute: item)
        } else {
            outgoingImmediatePending = true
            usbQueue.async(execute: item)
        }
    }

    private func runOutgoingTransferStep() {
        outgoingImmediatePending = false
        guard running, usb.state == .connected else { return }
        do {
            try usb.pump()
            consecutivePollErrors = 0
        } catch {
            handlePumpError(error)
        }
        guard running, usb.state == .connected, usb.hasPendingOutgoingTransfer else { return }
        do {
            let more = try usb.stepOutgoingTransfer()
            if more {
                scheduleOutgoingTransferStep()
            }
        } catch {
            DispatchQueue.main.async { self.onLog?("USB file transfer step failed: \(error)") }
            if usb.hasPendingOutgoingTransfer {
                scheduleOutgoingTransferStep()
            }
        }
    }

    /// Slows the bridge poll loop down while a KM switch command is in flight.
    func setSwitchInFlight(_ active: Bool) {
        usbQueue.async { [weak self] in
            guard let self, self.switchInFlight != active else { return }
            self.switchInFlight = active
            let interval = active ? 500 : 50
            self.timer?.schedule(deadline: .now() + .milliseconds(interval),
                                 repeating: .milliseconds(interval),
                                 leeway: .milliseconds(5))
            self.onLog?("USB poll interval -> \(interval) ms")
        }
    }

    /// Keeps the announced KM arrangement in sync with the user's setting.
    func setPeerPosition(_ name: String) {
        usbQueue.async { [weak self] in
            guard let usb = self?.usb else { return }
            let changed = usb.localPeerPosition != name
            usb.localPeerPosition = name
            if changed, usb.state == .connected {
                try? usb.sendKMSettingAnnouncement()
            }
        }
    }

    func stop() {
        timer?.cancel()
        timer = nil
        usbQueue.sync {
            cancelOutgoingTransferSchedule()
            usb.stop()
        }
        running = false
        isListening = false
        connectedPeer = nil
        peers = []
        onPeersChanged?([])
    }

    func connect(to peer: Peer) {
        _ = peer
        usbQueue.async { [weak self] in
            guard let self, self.usb.state != .connected else { return }
            do {
                try self.usb.start()
            } catch {
                DispatchQueue.main.async { self.onLog?("USB connect failed: \(error)") }
            }
        }
    }

    /// Background retry used by auto-connect: logs only when the failure reason
    /// changes, so a missing bridge does not spam the log every 2 s.
    private var lastAutoConnectError: String?

    func autoConnect() {
        usbQueue.async { [weak self] in
            guard let self, self.usb.state != .connected else { return }
            do {
                try self.usb.start()
                self.lastAutoConnectError = nil
            } catch {
                let text = "\(error)"
                guard text != self.lastAutoConnectError else { return }
                self.lastAutoConnectError = text
                DispatchQueue.main.async {
                    self.onLog?("Auto-connect waiting: \(text)")
                }
            }
        }
    }

    func disconnect() {
        usbQueue.async { [weak self] in
            self?.cancelOutgoingTransferSchedule()
            self?.usb.stop()
        }
        isListening = false
    }

    /// Files arriving from the peer land in the user's downloads directory.
    func setDownloadsDirectory(_ url: URL) {
        usbQueue.async { [weak self] in
            self?.usb.downloadsDirectory = url
        }
    }

    /// Controls whether clipboard file announcements from the peer are downloaded.
    func setClipboardFileReceiveEnabled(_ enabled: Bool) {
        usbQueue.async { [weak self] in
            self?.usb.clipboardFileReceiveEnabled = enabled
        }
    }

    /// Informs USBLink of local clipboard changes and content fingerprints so
    /// third-party clipboard sync tools cannot bounce the same files/images back
    /// into a download loop.
    func noteLocalClipboardChanged(fingerprints: [USBLink.ClipboardFileFingerprint]) {
        usbQueue.async { [weak self] in
            self?.usb.noteLocalClipboardChanged(fingerprints: fingerprints)
        }
    }

    var onFileReceived: ((URL) -> Void)? {
        didSet {
            usbQueue.async { [weak self] in
                guard let self else { return }
                let handler = self.onFileReceived
                self.usb.onFileReceived = { url in
                    DispatchQueue.main.async { handler?(url) }
                }
                self.usb.onFileReceiveFailed = { message in
                    DispatchQueue.main.async { self.onLog?("File RX failed: \(message)") }
                }
            }
        }
    }

    func stageFiles(_ urls: [URL]) {
        let fileURLs = urls.filter { $0.isFileURL }
        usbQueue.async { [weak self] in
            self?.usb.stageFiles(fileURLs)
        }
        if !fileURLs.isEmpty {
            onLog?("Staged \(fileURLs.count) file(s) for USB drag/transfer")
        }
    }

    func sendFilesViaClipboard(_ urls: [URL], fromClipboardSync: Bool = false) {
        let fileURLs = urls.filter { $0.isFileURL }
        guard !fileURLs.isEmpty else { return }
        usbQueue.async { [weak self] in
            do {
                let sent = try self?.usb.sendClipboardFiles(
                    fileURLs,
                    suppressRemoteDIBEcho: fromClipboardSync) ?? false
                if sent {
                    DispatchQueue.main.async {
                        self?.onLog?("Copied \(fileURLs.count) file(s) to USB clipboard (Ctrl+V on Windows)")
                    }
                }
            } catch {
                DispatchQueue.main.async { self?.onLog?("USB clipboard files send failed: \(error)") }
            }
        }
    }

    func sendImageViaClipboard(_ imageData: Data) {
        guard !imageData.isEmpty else { return }
        usbQueue.async { [weak self] in
            do {
                let sent = try self?.usb.sendClipboardImage(imageData) ?? false
                if sent {
                    DispatchQueue.main.async {
                        self?.onLog?("Copied image to USB clipboard (Ctrl+V on Windows)")
                    }
                }
            } catch {
                DispatchQueue.main.async { self?.onLog?("USB clipboard image send failed: \(error)") }
            }
        }
    }

    func startUSBRemoteControl(direction: Int, x: Int, y: Int, width: Int, height: Int,
                               mouseButtons: UInt8 = 0) {
        clearPendingMouseMoves()
        usbQueue.async { [weak self] in
            guard let self else { return }
            self.peerEndedMasterDuringDrain = false
            if (mouseButtons & 0x01) != 0 {
                let draggedFiles = USBLink.readDragPasteboardFileURLs()
                if !draggedFiles.isEmpty {
                    self.usb.stageDragFiles(draggedFiles)
                }
            }
            do {
                try self.usb.sendSwitchToRemote(direction: direction, x: x, y: y,
                                                width: width, height: height,
                                                initialMouseButtons: mouseButtons)
                self.consecutiveHIDFailures = 0
            } catch {
                DispatchQueue.main.async {
                    self.onLog?("USB switch-to-remote failed: \(error)")
                    self.onUSBControlLost?()
                }
            }
        }
    }

    func handleUSBReturnEdge(at point: CGPoint, direction: Int) {
        let leftButtonDown = CGEventSource.buttonState(.combinedSessionState, button: .left)
        usbQueue.async { [weak self] in
            guard let self else { return }
            self.peerEndedMasterDuringDrain = false
            if leftButtonDown {
                let dragged = USBLink.readDragPasteboardFileURLs()
                if !dragged.isEmpty {
                    self.usb.stageDragFiles(dragged)
                }
            }
            do {
                try self.usb.sendForceRemoteSwitchLocal(
                    x: Int(point.x.rounded()),
                    y: Int(point.y.rounded()),
                    direction: direction)
            } catch {
                DispatchQueue.main.async { self.onLog?("USB return-edge switch failed: \(error)") }
            }
        }
    }

    func send(_ message: WireMessage) {
        if message.type == MessageType.clipboard.rawValue {
            if let filePaths = message.filePaths, !filePaths.isEmpty {
                sendFilesViaClipboard(filePaths.map { URL(fileURLWithPath: $0) }, fromClipboardSync: true)
                return
            }
            if let text = message.text, !text.isEmpty {
                usbQueue.async { [weak self] in
                    do { try self?.usb.sendClipboard(text) } catch {
                        DispatchQueue.main.async { self?.onLog?("USB clipboard send failed: \(error)") }
                    }
                }
                return
            }
            if let imageData = message.png ?? message.tiff, !imageData.isEmpty {
                sendImageViaClipboard(imageData)
                return
            }
            if let text = message.text {
                usbQueue.async { [weak self] in
                    do { try self?.usb.sendClipboard(text) } catch {
                        DispatchQueue.main.async { self?.onLog?("USB clipboard send failed: \(error)") }
                    }
                }
                return
            }
            return
        }
        if message.type == MessageType.km.rawValue, let km = message.km {
            if km.kind == "mouseMoved" || km.kind == "mouseDragged" {
                hidLock.lock()
                pendingMouseDX += km.dx ?? 0
                pendingMouseDY += km.dy ?? 0
                let needSchedule = !mouseFlushScheduled
                mouseFlushScheduled = true
                hidLock.unlock()
                if needSchedule {
                    usbQueue.async { [weak self] in self?.flushPendingMouseMoves() }
                }
            } else {
                usbQueue.async { [weak self] in
                    guard let self else { return }
                    self.flushPendingMouseMoves()
                    do {
                        try self.usb.sendHID(event: km)
                        self.consecutiveHIDFailures = 0
                    } catch {
                        self.handleHIDFailure(error, context: "USB HID send failed")
                    }
                }
            }
            return
        }
        if message.type == MessageType.switchLocal.rawValue {
            hidLock.lock()
            pendingMouseDX = 0
            pendingMouseDY = 0
            mouseFlushScheduled = false
            hidLock.unlock()
            usbQueue.async { [weak self] in
                do { try self?.usb.sendSwitchToLocal() } catch {
                    DispatchQueue.main.async { self?.onLog?("USB switch-to-local failed: \(error)") }
                }
            }
            return
        }
        onLog?("USB: unsupported message \(message.type) (not implemented yet)")
    }

    /// Hands control back while we are the master, echoing the peer's own cursor
    /// position so it does not move. Returns the equivalent local height for the
    /// pointer we leave behind.
    func handBackFromPeerCursor() -> CGFloat {
        let union = KMEngine.cgScreenUnion()
        let peerY = usb.peerCursorY
        let peerH = max(1, usb.peerScreenHeight)
        let localH = union.isNull ? 982 : union.height
        let localY = union.minY + CGFloat(peerY) / CGFloat(peerH) * localH
        let direction = usb.localPeerPosition == "left" ? 1 : 2
        usbQueue.async { [weak self] in
            do {
                try self?.usb.sendForceRemoteSwitchLocalPeerSpace(direction: direction)
            } catch {
                DispatchQueue.main.async { self?.onLog?("USB hand-back failed: \(error)") }
            }
        }
        return min(max(localY, union.isNull ? 0 : union.minY), union.isNull ? localH : union.maxY)
    }

    /// Called after each forwarded batch: while we drive the other machine, the
    /// mirrored peer pointer is the only way to detect "the user pushed back out
    /// of that machine", because our own cursor is pinned on the exit edge.
    var onPeerCursorMaybeExited: (() -> Void)?

    private func clearPendingMouseMoves() {
        hidLock.lock()
        pendingMouseDX = 0
        pendingMouseDY = 0
        mouseFlushScheduled = false
        hidLock.unlock()
    }

    private func flushPendingMouseMoves() {
        if usb.hasQueuedRx {
            do {
                try usb.pump()
                consecutivePollErrors = 0
            } catch {
                handlePumpError(error)
            }
        }
        if peerEndedMasterDuringDrain {
            clearPendingMouseMoves()
            return
        }
        hidLock.lock()
        let dx = pendingMouseDX
        let dy = pendingMouseDY
        pendingMouseDX = 0
        pendingMouseDY = 0
        mouseFlushScheduled = false
        hidLock.unlock()
        guard dx.rounded() != 0 || dy.rounded() != 0 else { return }
        do {
            try usb.sendHID(event: KMEvent(kind: "mouseMoved", dx: dx, dy: dy))
            consecutiveHIDFailures = 0
            if usb.localPeerPosition == "left" || usb.localPeerPosition == "right" {
                let exitEdge = usb.localPeerPosition == "left" ? 2 : 1
                if usb.peerCursorExited(edge: exitEdge, margin: 40) {
                    DispatchQueue.main.async { self.onPeerCursorMaybeExited?() }
                }
            }
        } catch {
            handleHIDFailure(error, context: "USB HID move failed")
        }
    }

    private func handleHIDFailure(_ error: Error, context: String) {
        consecutiveHIDFailures += 1
        let immediateAbort = SCSITaskTransport.isPeerOfflineError(error) || consecutiveHIDFailures >= 3
        DispatchQueue.main.async {
            self.onLog?("\(context): \(error)")
            if immediateAbort {
                self.onUSBControlLost?()
            }
        }
    }
}
