import AppKit
import Foundation
import ImageIO

// MARK: - Self-test (--selftest)

private final class MockOTITransport: OTIHIDTransport, OTIMultiBlockTransport {
    private let lock = NSLock()
    var incoming: [Data] = []
    var sent: [Data] = []
    var sentBlockBursts: [[Data]] = []
    var sentHID: [(kind: UInt8, data12: [UInt8])] = []
    var hidMouseUsesRelativeReports: Bool = true
    var failNextSendCount: Int = 0
    var forcedSendError: Error?

    func send(frame: Data) throws {
        try sendBlocks([frame])
    }

    func sendBlocks(_ blocks: [Data]) throws {
        try sendBlocks(blocks, maxAttempts: 4)
    }

    func sendBlocks(_ blocks: [Data], maxAttempts: Int) throws {
        _ = maxAttempts
        lock.lock()
        if let err = forcedSendError {
            lock.unlock()
            throw err
        }
        if failNextSendCount > 0 {
            failNextSendCount -= 1
            lock.unlock()
            throw NSError(domain: "KMLinkMock", code: 4, userInfo: [NSLocalizedDescriptionKey: "simulated bridge busy"])
        }
        sentBlockBursts.append(blocks)
        sent.append(contentsOf: blocks)
        lock.unlock()
    }

    func readFrame() throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return incoming.isEmpty ? nil : incoming.removeFirst()
    }

    func sendHID(kind: UInt8, data12: [UInt8]) throws {
        lock.lock()
        sentHID.append((kind: kind, data12: data12))
        lock.unlock()
    }
}

private func decodeSentFrames(_ blocks: [Data]) -> [OTIFrame] {
    var asm = OTIBlockAssembler()
    var frames: [OTIFrame] = []
    for block in blocks {
        if let assembled = asm.feed([UInt8](block)),
           let frame = OTIFrame.decode(assembled) {
            frames.append(frame)
        }
    }
    return frames
}

private func drainOutgoing(_ link: USBLink, maxSteps: Int = 500) throws {
    var steps = 0
    while link.hasPendingOutgoingTransfer {
        steps += 1
        if steps > maxSteps {
            throw NSError(domain: "KMLinkSelfTest", code: 2, userInfo: [NSLocalizedDescriptionKey: "drainOutgoing exceeded \(maxSteps) steps"])
        }
        _ = try link.stepOutgoingTransfer()
    }
}

private func assertTrue(_ cond: @autoclosure () -> Bool, _ message: String) throws {
    if !cond() {
        throw NSError(domain: "KMLinkSelfTest", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

private func runSelfTest() -> Int32 {
    do {
        // 1. OTIFrame 0x39 BE TX + BE/LE RX decode
        let xmlPayload = OTIXML.switchAcknowledgePayload()
        let f39 = OTIFrame(sequence: 1, payloadType: 0x39, payload: xmlPayload)
        let raw39 = f39.transferData()
        try assertTrue(raw39.count == OTIFrame.frameSize, "0x39 transferData must be 64 KB")
        try assertTrue(raw39[0x14] == 0x39, "0x39 byte at 0x14")
        let innerBE = (Int(raw39[0x15]) << 24) | (Int(raw39[0x16]) << 16) | (Int(raw39[0x17]) << 8) | Int(raw39[0x18])
        try assertTrue(innerBE == xmlPayload.count, "0x39 TX inner length must be BE")
        try assertTrue(raw39[0..<20] == raw39[OTIFrame.mirrorOffset..<(OTIFrame.mirrorOffset + 20)], "0x39 mirror mismatch")
        let dec39BE = OTIFrame.decode(raw39)
        try assertTrue(dec39BE?.payloadType == 0x39 && dec39BE?.payload == xmlPayload, "0x39 BE decode round-trip")

        // Simulate Windows LE innerLen on RX
        var raw39LE = raw39
        let leLen = UInt32(xmlPayload.count)
        raw39LE[0x15] = UInt8(leLen & 0xFF)
        raw39LE[0x16] = UInt8((leLen >> 8) & 0xFF)
        raw39LE[0x17] = UInt8((leLen >> 16) & 0xFF)
        raw39LE[0x18] = UInt8((leLen >> 24) & 0xFF)
        let dec39LE = OTIFrame.decode(raw39LE)
        try assertTrue(dec39LE?.payloadType == 0x39 && dec39LE?.payload == xmlPayload, "0x39 LE decode round-trip")
        print("PASS: OTIFrame 0x39 BE/LE")

        // 2. OTIFrame 0xA1 ResponseResult / domainFolders (0xAD) / driveInfo (0xA4)
        let login = OTIXML.loginPayload()
        try assertTrue(login.count == 44, "login payload must be 44 bytes")
        try assertTrue(login[0] == 0xA1 && login[1] == 0x01 && login[20] == 0x03 && login[34] == 0x28, "0xA1 OSVERSION=0x28 layout")
        let decLoginMac = OTIXML.decodeResponseResult(login)
        try assertTrue(decLoginMac?.requestCommand == 0x01 && decLoginMac?.requestResult == 0 && decLoginMac?.remoteOSVersion == 0x28, "decode Mac 0xA1")
        let winA1Hex = "a1010007070707000000000000000000000000030a0000004f5356455253494f4e07"
        var winA1Bytes = [UInt8]()
        var idx = winA1Hex.startIndex
        while idx < winA1Hex.endIndex {
            let nxt = winA1Hex.index(idx, offsetBy: 2)
            winA1Bytes.append(UInt8(winA1Hex[idx..<nxt], radix: 16)!)
            idx = nxt
        }
        let decLoginWin = OTIXML.decodeResponseResult(Data(winA1Bytes))
        try assertTrue(decLoginWin?.requestCommand == 0x01 && decLoginWin?.requestResult == 0 && decLoginWin?.remoteOSVersion == 0x07, "decode Windows 0xA1")

        let fA1 = OTIFrame(sequence: 1, payloadType: 0xA1, payload: login)
        try assertTrue(fA1.payloadLength == 44, "0xA1 payloadLength must be 44")
        let rawA1 = fA1.transferData()
        try assertTrue(rawA1[0x14] == 0xA1 && rawA1[0x15] == 0x01, "0xA1 must not duplicate command byte")
        let decA1 = OTIFrame.decode(rawA1)
        try assertTrue(decA1?.payloadType == 0xA1 && decA1?.payload == login, "0xA1 decode round-trip")

        let folders = OTIXML.domainFoldersPayload(desktop: "/Users/test/Desktop", documents: "/Users/test/Documents", music: "/Users/test/Music", pictures: "/Users/test/Pictures")
        try assertTrue(folders[0] == 0xAD && folders[5] == 4, "0xAD DomainFolders header")
        let drives = OTIXML.driveInfoPayload(volumes: [(name: "Macintosh HD", path: "/", type: 0x14)])
        try assertTrue(drives[0] == 0xA4 && drives[1] == 1 && drives[2] == 0 && drives[3] == 0 && drives[4] == 0x14, "0xA4 DriveInfo header")
        print("PASS: OTIFrame 0xA1 / 0xAD / 0xA4")

        // 3. OTIFileTransfer 0x10 parse from real capture bytes
        let pathUTF16 = "//Users/testuser/Desktop/sample-document.docx".data(using: .utf16LittleEndian)!
        var p10 = Data([0x10, 0xce, 0x0f, 0x25, 0x03, 0x01, 0x00, 0xcf, 0x0f, 0x25, 0x03])
        let plen = UInt16(pathUTF16.count)
        p10.append(UInt8(plen & 0xff))
        p10.append(UInt8(plen >> 8))
        p10.append(pathUTF16)
        let raw10 = OTIFrame(sequence: 0x03250fd0, payloadType: 0x10, payload: p10).transferData()
        let dec10 = OTIFrame.decode(raw10)
        try assertTrue(dec10?.payloadType == 0x10, "0x10 frame decode")
        let req10 = dec10.flatMap { OTIFileTransfer.parseDownloadRequest($0.payload) }
        try assertTrue(req10?.multiSessionID == 0x03250fce, "0x10 multiSessionID")
        try assertTrue(req10?.files.first?.fileID == 0x03250fcf, "0x10 fileID")
        try assertTrue(req10?.files.first?.path == "/Users/testuser/Desktop/sample-document.docx", "0x10 path")
        print("PASS: OTIFileTransfer 0x10 parse")

        // 4. OTIFileTransfer 0xA3 / 0xA1 / 0x37 / 0xA7
        let sampleData = Data("PK\u{03}\u{04}hello-oti-file".utf8)
        let pA3 = OTIFileTransfer.encodeFileData(sessionFileID: 0x03250fcf, totalCount: 1, currentCountIndex: 1, data: sampleData)
        let rawA3 = OTIFrame(sequence: 8, payloadType: 0xA3, payload: pA3).transferData()
        try assertTrue(rawA3[0x14] == 0xA3 && rawA3[0x15] == 0x03 && rawA3[0x18] == 0xcf, "0xA3 header layout")
        let decA3 = OTIFrame.decode(rawA3)
        let parsedA3 = decA3.flatMap { OTIFileTransfer.parseFileData($0.payload) }
        try assertTrue(parsedA3?.sessionFileID == 0x03250fcf && parsedA3?.data == sampleData && parsedA3?.truncated == false, "0xA3 decode")

        let ack34 = OTIFileTransfer.encodeDownloadAck(multiSessionID: 0x03250fce)
        try assertTrue(ack34.count == 34 && ack34[0] == 0xA1 && ack34[1] == 0x10 && ack34[3] == 0x03 && ack34[6] == 0xce, "0xA1 ack layout")
        let attr33 = OTIFileTransfer.encodeFileAttributes(createdAt: Date(), modifiedAt: Date(), accessedAt: Date())
        try assertTrue(attr33.count == 33 && attr33[0] == 0x37, "0x37 attr layout")
        let fin5 = OTIFileTransfer.encodeDownloadFinish(multiSessionID: 0x03250fce)
        try assertTrue(fin5 == Data([0xA7, 0x03, 0x25, 0x0f, 0xce]), "0xA7 finish layout")
        print("PASS: OTIFileTransfer 0xA3 / 0xA1 / 0x37 / 0xA7")

        // 5. NodeInfo 824B + Cmd_Late_Send_Drop_Data exact length check
        let now = Date()
        let nodeXML = OTIFileTransfer.nodeInfoListXML(files: [
            (path: "/Users/testuser/Desktop/sample-document.docx", size: 11459, createdAt: now, modifiedAt: now)
        ])
        let dropPayload = OTIXML.lateSendDropDataPayload(nodeInfoListXML: nodeXML)
        try assertTrue(dropPayload.count == 1998, "Cmd_Late_Send_Drop_Data payload must be 1998 bytes, got \(dropPayload.count)")
        let parsedNodes = OTIFileTransfer.parseNodeInfoList(Data(nodeXML.utf8))
        try assertTrue(parsedNodes.count == 1 && parsedNodes[0].size == 11459 && parsedNodes[0].path == "/Users/testuser/Desktop/sample-document.docx", "NodeInfo round-trip")
        print("PASS: NodeInfo 824B & LateSendDropData (1998B)")

        // 6. OTIBridge clipboard & KM switch parsing
        let clipPayload = OTIXML.clipboardPayload(text: "KMLink测试123")
        try assertTrue(OTIBridge.command(from: clipPayload) == OTIBridge.clipboardCommand, "clipboard command")
        try assertTrue(OTIBridge.clipboardText(from: clipPayload) == "KMLink测试123", "clipboard UTF-16LE round-trip")

        let switchXML = """
        <ExtraXmlCommand>HookAppService</ExtraXmlCommand><ExtraXmlParam><OTIMSG><NP_Cmd>Cmd_Notify_KM_Switch_To_Remote</NP_Cmd><NP_Up_Notice_NamePipe_Name>\\\\.\\pipe\\OTI_ClipboardAgent</NP_Up_Notice_NamePipe_Name><Param_Move_Out_Info><OTIMSG><Param_Move_Out_Direction>2</Param_Move_Out_Direction><Param_Move_Out_X>3860</Param_Move_Out_X><Param_Move_Out_Y>922</Param_Move_Out_Y><Param_Remote_Screen_Width>3840</Param_Remote_Screen_Width><Param_Remote_Screen_Height>2160</Param_Remote_Screen_Height></OTIMSG></Param_Move_Out_Info></OTIMSG></ExtraXmlParam>
        """
        let moveOut = OTIBridge.parseMoveOutInfo(from: Data(switchXML.utf8))
        try assertTrue(moveOut == KMSwitchMoveOutInfo(moveOutX: 3860, moveOutY: 922, remoteWidth: 3840, remoteHeight: 2160, direction: 2), "parseMoveOutInfo")
        let escapedSwitchXML = "<ExtraXmlCommand>HookAppService</ExtraXmlCommand><ExtraXmlParam><OTIMSG><NP_Cmd>Cmd_Notify_KM_Switch_To_Remote</NP_Cmd><Param_Move_Out_Info>&lt;OTIMSG&gt;&lt;Param_Move_Out_Direction&gt;1&lt;/Param_Move_Out_Direction&gt;&lt;Param_Move_Out_X&gt;10&lt;/Param_Move_Out_X&gt;&lt;Param_Move_Out_Y&gt;500&lt;/Param_Move_Out_Y&gt;&lt;Param_Remote_Screen_Width&gt;1920&lt;/Param_Remote_Screen_Width&gt;&lt;Param_Remote_Screen_Height&gt;1080&lt;/Param_Remote_Screen_Height&gt;&lt;/OTIMSG&gt;</Param_Move_Out_Info></OTIMSG></ExtraXmlParam>"
        try assertTrue(
            OTIBridge.parseMoveOutInfo(from: Data(escapedSwitchXML.utf8)) == KMSwitchMoveOutInfo(moveOutX: 10, moveOutY: 500, remoteWidth: 1920, remoteHeight: 1080, direction: 1),
            "parseMoveOutInfo escaped entities"
        )
        let moveInXML = "<OTIMSG><NP_Cmd>Cmd_Force_Remote_To_Switch_Local</NP_Cmd><Param_Move_In_Info><OTIMSG><Param_Move_In_Direction>2</Param_Move_In_Direction><Param_Move_In_X>5</Param_Move_In_X><Param_Move_In_Y>420</Param_Move_In_Y></OTIMSG></Param_Move_In_Info></OTIMSG>"
        try assertTrue(
            OTIBridge.parseMoveInInfo(from: Data(moveInXML.utf8)) == KMSwitchMoveInInfo(direction: 2, moveInX: 5, moveInY: 420),
            "parseMoveInInfo"
        )
        // Move-out geometry must survive one or two entity-escaping levels.
        let plainInfo = "<OTIMSG><Param_Move_Out_X>1511</Param_Move_Out_X><Param_Move_Out_Y>400</Param_Move_Out_Y><Param_Move_Out_Direction>2</Param_Move_Out_Direction><Param_Remote_Screen_Width>1512</Param_Remote_Screen_Width><Param_Remote_Screen_Height>982</Param_Remote_Screen_Height></OTIMSG>"
        let onceEscaped = plainInfo
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        let twiceEscaped = onceEscaped
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        let wrapper = "<ExtraXmlCommand>HookAppService</ExtraXmlCommand><ExtraXmlParam><OTIMSG><NP_Cmd>Cmd_Notify_KM_Switch_To_Remote</NP_Cmd><Param_Move_Out_Info>" 
        for (level, body) in [("plain", plainInfo), ("once", onceEscaped), ("twice", twiceEscaped)] {
            let payload = Data((wrapper + body + "</Param_Move_Out_Info></OTIMSG></ExtraXmlParam>").utf8)
            let parsed = OTIBridge.parseMoveOutInfo(from: payload)
            try assertTrue(parsed == KMSwitchMoveOutInfo(moveOutX: 1511, moveOutY: 400, remoteWidth: 1512, remoteHeight: 982, direction: 2),
                           "parseMoveOutInfo \(level)-escaped")
        }
        print("PASS: OTIBridge clipboard & KM switch")

        // 7. USBLink mock-transport end-to-end flow (clipboard, KM switch, drag info, 0x10 -> 0xA3)
        let tmpFile = FileManager.default.temporaryDirectory.appendingPathComponent("kmlink-selftest-\(UUID().uuidString).bin")
        let tmpContent = Data("USB-OTi-File-Payload-0123456789".utf8)
        try tmpContent.write(to: tmpFile)
        defer { try? FileManager.default.removeItem(at: tmpFile) }

        let mock = MockOTITransport()
        let link = USBLink(transport: mock)
        var gotClip: String?
        var gotSwitch: KMSwitchMoveOutInfo?
        var gotSentSize: UInt64 = 0
        link.onClipboard = { gotClip = $0 }
        link.onKMSwitchToLocal = { gotSwitch = $0 }
        link.onFileSent = { _, sz in gotSentSize = sz }
        link.stageFiles([tmpFile])
        try link.start()

        // Queue incoming frames: clipboard, switch, get dragging info, 0x10 download
        let reqPathBytes = ("/" + tmpFile.path).data(using: .utf16LittleEndian)!
        var dlPayload = Data([0x10, 0x11, 0x22, 0x33, 0x44, 0x01, 0x00, 0x55, 0x66, 0x77, 0x88])
        dlPayload.append(UInt8(reqPathBytes.count & 0xff))
        dlPayload.append(UInt8(reqPathBytes.count >> 8))
        dlPayload.append(reqPathBytes)

        // Also verify decoding Windows-style 0x01 LoginCommand frame
        let winLoginPayload = Data([0x01, 0x07, 0xa8, 0x03, 0x06, 0x57, 0x49, 0x4e, 0x50, 0x43, 0x31])
        let winLoginFrame = OTIFrame(sequence: 9, payloadType: 0x01, payload: winLoginPayload).transferData()
        let winDecoded = OTIFrame.decode(winLoginFrame)
        let winLoginInfo = winDecoded.flatMap { OTIXML.decodeLoginCommand($0.payload) }
        try assertTrue(
            winLoginInfo == OTIXML.LoginCommandInfo(osVersion: 0x07, codePage: 936, name: "WINPC1"),
            "Windows LoginCommand decode"
        )

        let switchOutXML = String(data: OTIXML.switchToRemotePayload(direction: 1, x: 0, y: 400, width: 1512, height: 982), encoding: .utf8) ?? ""
        try assertTrue(switchOutXML.contains("<Param_Move_Out_Direction>1</Param_Move_Out_Direction>"), "switchToRemote direction")
        try assertTrue(switchOutXML.contains("<Param_Other_PC_Position_Option>"), "switchToRemote Other_PC_Position_Option")
        try assertTrue(switchOutXML.contains("<Param_KM_Setting_Info>"), "switchToRemote KM_Setting_Info")
        print("PASS: switchToRemotePayload XML=\(switchOutXML)")

        mock.incoming = [
            OTIFrame(sequence: 9, payloadType: 0x01, payload: winLoginPayload).transferData(),
            OTIFrame(sequence: 10, payloadType: 0xA1, payload: Data(winA1Bytes)).transferData(),
            OTIFrame(sequence: 11, payloadType: 0x39, payload: OTIXML.clipboardPayload(text: "hello-usb")).transferData(),
            OTIFrame(sequence: 12, payloadType: 0x39, payload: Data(switchXML.utf8)).transferData(),
            OTIFrame(sequence: 13, payloadType: 0x39, payload: OTIXML.envelope("<OTIMSG><NP_Cmd>Cmd_Get_Remote_Dragging_Info</NP_Cmd></OTIMSG>")).transferData(),
            OTIFrame(sequence: 14, payloadType: 0x10, payload: dlPayload).transferData()
        ]
        try link.pump()
        try drainOutgoing(link)

        try assertTrue(gotClip == "hello-usb", "USBLink clipboard callback")
        try assertTrue(gotSwitch == moveOut, "USBLink switch callback")
        try assertTrue(gotSentSize == UInt64(tmpContent.count), "USBLink file sent callback")

        let sentDecoded = mock.sent.compactMap { OTIFrame.decode($0) }
        // Expected TX sequence: 0x01 LoginCommand (on start), then on the incoming
        // 0x01 LoginCommand a full handshake (0xA1 ResponseResult, own 0x01
        // LoginCommand re-announcement, 0xAD DomainFolders, 0xA4 DriveInfo), then
        // 0x39 switchAck, 0x39 DragBeginning, 0x39 LateDrop, 0xA1 dlAck, 0xA3 data,
        // 0x37 attr, 0xA7 finish.
        // The login handshake now also announces the login sub-command (0xA1
        // cmd=0x04) and our screen geometry (Cmd_Post_Remote_Screen_Info), so the
        // announcement block is six frames instead of four.
        try assertTrue(sentDecoded.count == 16, "USBLink expected 16 TX frames, got \(sentDecoded.count)")
        try assertTrue(sentDecoded[0].payloadType == 0x01, "TX[0] LoginCommand")
        let txLogin = OTIXML.decodeLoginCommand(sentDecoded[0].payload)
        try assertTrue(txLogin?.osVersion == 0x10 && !(txLogin?.name.isEmpty ?? true),
                       "TX[0] LoginCommand payload (original Mac form: flags=0x10 + name)")
        try assertTrue(
            sentDecoded[1].payloadType == 0xA1 && OTIXML.decodeResponseResult(sentDecoded[1].payload)?.remoteOSVersion == 0x28,
            "TX[1] Login ACK 0xA1 (got type=0x\(String(format: "%02x", sentDecoded[1].payloadType)) len=\(sentDecoded[1].payload.count) hex=\(sentDecoded[1].payload.prefix(44).map { String(format: "%02x", $0) }.joined()))"
        )
        try assertTrue(sentDecoded[2].payloadType == 0x01 && OTIXML.decodeLoginCommand(sentDecoded[2].payload)?.osVersion == 0x10,
                       "TX[2] LoginCommand re-announcement")
        try assertTrue(sentDecoded[3].payloadType == 0xAD, "TX[3] DomainFolders")
        try assertTrue(sentDecoded[4].payloadType == 0xA4, "TX[4] DriveInfo")
        try assertTrue(sentDecoded[5].payloadType == 0xA1 && sentDecoded[5].payload.count == 34
                        && sentDecoded[5].payload[1] == 0x04, "TX[5] login sub-command 0xA1 cmd=0x04")
        try assertTrue(OTIBridge.command(from: sentDecoded[6].payload) == "Cmd_Post_Remote_Screen_Info",
                       "TX[6] screen info")
        try assertTrue(OTIBridge.command(from: sentDecoded[7].payload) == "Cmd_Post_Remote_KM_Setting_Info",
                       "TX[7] KM setting announcement")
        try assertTrue(OTIBridge.command(from: sentDecoded[8].payload) == OTIBridge.switchAcknowledge,
                       "TX[8] capability ack announcement")
        try assertTrue(OTIBridge.command(from: sentDecoded[9].payload) == OTIBridge.switchAcknowledge, "TX[9] switchAck")
        try assertTrue(OTIBridge.command(from: sentDecoded[10].payload) == OTIBridge.dragFileIsBeginning, "TX[10] dragBegin")
        try assertTrue(OTIBridge.command(from: sentDecoded[11].payload) == OTIBridge.lateSendDropData, "TX[11] lateDrop")
        try assertTrue(sentDecoded[12].payloadType == 0xA1, "TX[12] dlAck")
        try assertTrue(sentDecoded[13].payloadType == 0xA3, "TX[13] fileData")
        try assertTrue(OTIFileTransfer.parseFileData(sentDecoded[13].payload)?.data == tmpContent, "TX[12] fileData bytes")
        try assertTrue(sentDecoded[14].payloadType == 0x37, "TX[14] fileAttr")
        try assertTrue(sentDecoded[15].payloadType == 0xA7, "TX[15] dlFinish")

        // Verify USB Master KM TX (SwitchToRemote + HID D9 33/34 + SwitchToLocal + Ack RX + ForceSwitchLocal RX)
        var gotAck = false
        link.onKMSwitch = { if $0 == OTIBridge.switchAcknowledge { gotAck = true } }
        var endedInfo: KMSwitchMoveInInfo?
        link.onKMRemoteEnded = { endedInfo = $0 }
        link.pointerPrePositionEnabled = false
        try link.sendSwitchToRemote(direction: 1, x: 0, y: 400, width: 1512, height: 982)
        try link.sendHID(event: KMEvent(kind: "mouseMoved", dx: 12, dy: -4))
        try link.sendHID(event: KMEvent(kind: "mouseDown", button: 0))
        try link.sendHID(event: KMEvent(kind: "keyDown", keyCode: 0, flags: 0))
        try link.sendHID(event: KMEvent(kind: "keyUp", keyCode: 0, flags: 0))
        try link.sendHID(event: KMEvent(kind: "mouseUp", button: 0))
        try link.sendSwitchToLocal()
        try assertTrue(mock.sentHID.count == 5, "Expected 5 HID packets, got \(mock.sentHID.count)")
        // Relative mouse report (bridge descriptor is 4 bytes, no report id):
        // [buttons, dx, dy, wheel].
        try assertTrue(mock.sentHID[0].kind == 0x33 && mock.sentHID[0].data12[0] == 0x00
            && mock.sentHID[0].data12[1] == 12 && mock.sentHID[0].data12[2] == UInt8(bitPattern: -4),
            "HID mouse move layout")
        try assertTrue(mock.sentHID[1].kind == 0x33 && mock.sentHID[1].data12[0] == 0x01, "HID mouse down")
        try assertTrue(mock.sentHID[2].kind == 0x34 && mock.sentHID[2].data12[0] == 0 && mock.sentHID[2].data12[2] == 4, "HID keyDown A")
        try assertTrue(mock.sentHID[3].kind == 0x34 && mock.sentHID[3].data12[2] == 0, "HID keyUp A")
        try assertTrue(mock.sentHID[4].kind == 0x33 && mock.sentHID[4].data12[0] == 0x00, "HID mouse up")
        let masterFrames = mock.sent.dropFirst(16).compactMap { OTIFrame.decode($0) }
        // SwitchToRemote also pre-positions the peer pointer, which is disabled
        // above for this mock, so only the XML frames remain.
        try assertTrue(masterFrames.count == 2, "Expected 2 master XML frames, got \(masterFrames.count)")
        try assertTrue(OTIBridge.command(from: masterFrames[0].payload) == OTIBridge.switchToRemote, "Master TX[0] switchToRemote")
        try assertTrue(OTIBridge.parseMoveOutInfo(from: masterFrames[0].payload)?.direction == 1, "Master TX[0] direction")
        try assertTrue(OTIBridge.command(from: masterFrames[1].payload) == OTIBridge.switchToLocal, "Master TX[1] switchToLocal")
        mock.incoming = [
            OTIFrame(sequence: 15, payloadType: 0x39, payload: OTIXML.switchAcknowledgePayload()).transferData(),
            OTIFrame(sequence: 16, payloadType: 0x39, payload: Data(moveInXML.utf8)).transferData()
        ]
        try link.pump()
        try assertTrue(gotAck, "RX Cmd_Get_KM_Switch_Acknowlege")
        try assertTrue(endedInfo == KMSwitchMoveInInfo(direction: 2, moveInX: 5, moveInY: 420), "RX Cmd_Force_Remote_To_Switch_Local")
        print("PASS: USBLink end-to-end mock session")

        // 8. KMEngine coordinate math
        let macUnion = CGRect(x: 0, y: 0, width: 1512, height: 982)
        if let moveOut {
            let pt = KMEngine.entryPoint(from: moveOut, in: macUnion)
            let expectedY = CGFloat(922.0 / 2160.0) * 982.0
            try assertTrue(abs(pt.x - 3.0) < 0.01 && abs(pt.y - expectedY) < 0.5, "KMEngine entryPoint math")
        }
        try assertTrue(KMEngine.returnDirection(from: 2, fallbackPeerPosition: "right") == 1, "returnDirection 2->1")
        try assertTrue(KMEngine.returnDirection(from: 1, fallbackPeerPosition: "left") == 2, "returnDirection 1->2")
        let appkitPt = CGPoint(x: 100, y: 200)
        let cgPt = KMEngine.cgPoint(fromAppKit: appkitPt)
        let mainH = CGDisplayBounds(CGMainDisplayID()).height
        try assertTrue(abs(cgPt.x - 100) < 0.01 && abs(cgPt.y - (mainH - 200)) < 0.01, "cgPoint(fromAppKit:)")
        // Original CKMEvent::SendMouseEvent damping: large deltas are halved,
        // then clamped to the int8 range of the relative HID report.
        try assertTrue(USBLink.dampedRelativeDelta(0) == 0, "damp 0")
        try assertTrue(USBLink.dampedRelativeDelta(12) == 12, "damp small")
        try assertTrue(USBLink.dampedRelativeDelta(40) == 20, "damp 40 -> 20")
        try assertTrue(USBLink.dampedRelativeDelta(-100) == -50, "damp -100 -> -50")
        try assertTrue(USBLink.dampedRelativeDelta(1000) == 127, "damp clamp +127")
        try assertTrue(USBLink.dampedRelativeDelta(-1000) == -127, "damp clamp -127")
        print("PASS: HID relative delta damping")

        let edgeUnion = CGRect(x: 0, y: 0, width: 1512, height: 982)
        try assertTrue(KMEngine.edgeIsOutward(peerPosition: "right", point: CGPoint(x: 1511, y: 500), dx: 4, dy: 0, union: edgeUnion, tolerance: 1), "right edge outward")
        try assertTrue(!KMEngine.edgeIsOutward(peerPosition: "right", point: CGPoint(x: 1511, y: 500), dx: -4, dy: 0, union: edgeUnion, tolerance: 1), "right edge inward")
        try assertTrue(KMEngine.edgeIsOutward(peerPosition: "left", point: CGPoint(x: 0, y: 500), dx: -3, dy: 0, union: edgeUnion, tolerance: 1), "left edge outward")
        try assertTrue(!KMEngine.edgeIsOutward(peerPosition: "left", point: CGPoint(x: 400, y: 500), dx: -3, dy: 0, union: edgeUnion, tolerance: 1), "left not at edge")
        try assertTrue(KMEngine.edgeIsOutward(peerPosition: "down", point: CGPoint(x: 500, y: 981), dx: 0, dy: 7, union: edgeUnion, tolerance: 1), "bottom edge outward")
        try assertTrue(!KMEngine.edgeIsOutward(peerPosition: "down", point: CGPoint(x: 500, y: 981), dx: 0, dy: -7, union: edgeUnion, tolerance: 1), "bottom edge inward")
        print("PASS: KMEngine edge detection")

        // 9. Multi-block OTi framing (200 KB with 0x00 bytes across fragment boundaries)
        var largePayload = Data(count: 200_000)
        for i in 0..<largePayload.count {
            if i == 0 {
                largePayload[i] = 0x3A
            } else if (65_480...65_510).contains(i) || (130_980...131_010).contains(i) {
                largePayload[i] = 0x00
            } else {
                largePayload[i] = UInt8((i * 7 + 3) & 0xFF)
            }
        }
        let bigFrame = OTIFrame(sequence: 0x01020304, payloadType: 0x3A, payload: largePayload)
        let txBlocks = bigFrame.encodedBlocks()
        try assertTrue(txBlocks.count == 4, "200 KB frame should split into 4 blocks, got \(txBlocks.count)")
        for (idx, blk) in txBlocks.enumerated() {
            try assertTrue(blk.count == OTIFrame.frameSize, "Block \(idx) must be 64 KB")
            let blkSeq = UInt32(blk[0]) | (UInt32(blk[1]) << 8) | (UInt32(blk[2]) << 16) | (UInt32(blk[3]) << 24)
            let msgSeq = UInt32(blk[4]) | (UInt32(blk[5]) << 8) | (UInt32(blk[6]) << 16) | (UInt32(blk[7]) << 24)
            let fragIdx = UInt32(blk[8]) | (UInt32(blk[9]) << 8) | (UInt32(blk[10]) << 16) | (UInt32(blk[11]) << 24)
            let fragTotal = UInt32(blk[12]) | (UInt32(blk[13]) << 8) | (UInt32(blk[14]) << 16) | (UInt32(blk[15]) << 24)
            try assertTrue(blkSeq == UInt32(0x01020304 + idx) && msgSeq == 0x01020304,
                           "Block \(idx) w[0]/w[1] sequence header mismatch")
            try assertTrue(fragIdx == UInt32(idx) && fragTotal == 4, "Block \(idx) fragment header mismatch")
        }
        var assembler = OTIBlockAssembler()
        var reassembled: Data?
        for (idx, blk) in txBlocks.enumerated() {
            let out = assembler.feed([UInt8](blk))
            if idx < txBlocks.count - 1 {
                try assertTrue(out == nil, "Intermediate block \(idx) must not emit early")
            } else {
                reassembled = out
            }
        }
        try assertTrue(reassembled != nil, "Assembler must emit on last block")
        let decodedBig = reassembled.flatMap { OTIFrame.decode($0) }
        try assertTrue(decodedBig?.sequence == 0x01020304 && decodedBig?.payloadType == 0x3A, "Reassembled big frame header")
        try assertTrue(decodedBig?.payload == largePayload, "Reassembled big frame payload byte-for-byte")
        print("PASS: Multi-block OTIFrame encodedBlocks + OTIBlockAssembler round-trip")

        // 10. UTF-16BE 0x10 DownloadMultipleFile + 0x3a MultipleFilePackage + 0xA9 ErrorResponse
        let winSrcPath = #"C:\Users\testuser\Downloads\测试文件清单.xlsx"#
        let macDstPath = "/Users/test/Downloads/测试文件清单.xlsx"
        let reqBE = OTIFileTransfer.encodeDownloadRequest(
            multiSessionID: 0x11223344,
            files: [(fileID: 0xAABBCCDD, path: winSrcPath, destinationPath: macDstPath, rawPath: nil)]
        )
        let expectedSrcBE = winSrcPath.data(using: .utf16BigEndian)! + Data([0x00, 0x00])
        let expectedDstBE = macDstPath.data(using: .utf16BigEndian)! + Data([0x00, 0x00])
        var expectedReq10 = Data([0x10, 0x11, 0x22, 0x33, 0x44, 0x00, 0x01, 0xAA, 0xBB, 0xCC, 0xDD])
        expectedReq10.append(UInt8(expectedSrcBE.count >> 8))
        expectedReq10.append(UInt8(expectedSrcBE.count & 0xFF))
        expectedReq10.append(expectedSrcBE)
        expectedReq10.append(UInt8(expectedDstBE.count >> 8))
        expectedReq10.append(UInt8(expectedDstBE.count & 0xFF))
        expectedReq10.append(expectedDstBE)
        try assertTrue(reqBE == expectedReq10, "0x10 Chinese UTF-16BE byte-exact match")

        // Build 0x3a MultipleFilePackage containing two Windows-LE 0xA3 chunks + one 0x37 attr
        func winSubA3(fileID: UInt32, totalCount: UInt32, index: UInt32, data: Data) -> Data {
            var out = Data([0xA3])
            for v in [fileID, totalCount, index, UInt32(data.count)] {
                var le = v.littleEndian
                withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
            }
            out.append(data)
            return out
        }
        func winFinA7(sessionID: UInt32) -> Data {
            var out = Data([0xA7])
            var le = sessionID.littleEndian
            withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
            return out
        }
        var chunkBytes = Data(count: 200_000)
        for i in 0..<chunkBytes.count {
            chunkBytes[i] = (65_480...65_520).contains(i) ? 0x00 : UInt8((i * 13 + 5) & 0xFF)
        }
        let splitIdx = 130_000
        let part1 = chunkBytes.subdata(in: 0..<splitIdx)
        let part2 = chunkBytes.subdata(in: splitIdx..<chunkBytes.count)
        let subA3_1 = winSubA3(fileID: 0x22334455, totalCount: 2, index: 1, data: part1)
        let subA3_2 = winSubA3(fileID: 0x22334455, totalCount: 2, index: 2, data: part2)
        let sub37 = OTIFileTransfer.encodeFileAttributes(createdAt: Date(timeIntervalSince1970: 1_700_000_000),
                                                       modifiedAt: Date(timeIntervalSince1970: 1_700_001_000),
                                                       accessedAt: Date(timeIntervalSince1970: 1_700_002_000))
        var pkg3a = Data([0x3A, 0x03, 0x00, 0x00, 0x00])
        pkg3a.append(Data(count: 11))
        pkg3a.append(subA3_1)
        pkg3a.append(subA3_2)
        pkg3a.append(sub37)
        let parsedPkg = OTIFileTransfer.parseMultipleFilePackage(pkg3a)
        try assertTrue(parsedPkg != nil, "0x3a MultipleFilePackage parse")

        var errA9 = Data([0xA9, 0x44, 0x33, 0x22, 0x11, 0x02, 0x00, 0x00, 0x00, 0x55, 0x44, 0x33, 0x22])
        errA9.append(Data("ErrStr".utf8))
        let errMsgData = "File in use".data(using: .utf16LittleEndian)!
        let errMsgLen = UInt32(errMsgData.count)
        errA9.append(Data([UInt8(errMsgLen & 0xFF), UInt8((errMsgLen >> 8) & 0xFF),
                           UInt8((errMsgLen >> 16) & 0xFF), UInt8((errMsgLen >> 24) & 0xFF)]))
        errA9.append(errMsgData)
        let parsedErr = OTIFileTransfer.parseErrorResponse(errA9)
        try assertTrue(parsedErr != nil, "0xA9 ErrorResponse parse")
        print("PASS: 0x10 UTF-16BE + 0x3a MultipleFilePackage + 0xA9 ErrorResponse")

        // 11. USBLink bidirectional file transfer mock tests (sendClipboardFiles + Win->Mac large Chinese RX + 0xA9 error)
        let biDirTmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("kmlink-bi-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: biDirTmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: biDirTmpDir) }
        let localSendFile = biDirTmpDir.appendingPathComponent("macToWin-测试.bin")
        var localSendData = Data(count: 70_000)
        for i in 0..<localSendData.count { localSendData[i] = UInt8((i * 11 + 1) & 0xFF) }
        try localSendData.write(to: localSendFile)

        let biMock = MockOTITransport()
        let biLink = USBLink(transport: biMock)
        biLink.downloadsDirectory = biDirTmpDir.appendingPathComponent("Downloads")
        try FileManager.default.createDirectory(at: biLink.downloadsDirectory, withIntermediateDirectories: true)
        var biReceivedURL: URL?
        var biErrors: [String] = []
        var biReceiveFailed: [String] = []
        var biSentPath: String?
        var biSentBytes: UInt64 = 0
        var biLogs: [String] = []
        biLink.onLog = { biLogs.append($0) }
        biLink.onFileReceived = { url in biReceivedURL = url }
        biLink.onFileReceiveFailed = { biReceiveFailed.append($0) }
        biLink.onFileError = { biErrors.append($0) }
        biLink.onFileSent = { path, sz in biSentPath = path; biSentBytes = sz }
        try biLink.start()

        // Complete login so file transfer & clipboard sending are active
        biMock.incoming = [
            OTIFrame(sequence: 1, payloadType: 0x01, payload: winLoginPayload).transferData(),
            OTIFrame(sequence: 2, payloadType: 0xA1, payload: Data(winA1Bytes)).transferData()
        ]
        try biLink.pump()
        biMock.sent.removeAll()

        // 11a. Mac -> Win clipboard file send
        try biLink.sendClipboardFiles([localSendFile])
        let clipTxFrames = biMock.sent.compactMap { OTIFrame.decode($0) }
        try assertTrue(clipTxFrames.count == 1, "sendClipboardFiles emits 1 XML frame")
        let clipTxXML = String(data: clipTxFrames[0].payload, encoding: .utf8) ?? ""
        let clipTxNodes = OTIFileTransfer.parseNodeInfoList(clipTxFrames[0].payload)
        try assertTrue(clipTxXML.contains("Cmd_Transfer_Clipboard") && clipTxXML.contains("CB_Format_File")
                       && clipTxNodes.count == 1 && clipTxNodes[0].path == localSendFile.path
                       && clipTxNodes[0].size == UInt64(localSendData.count),
                       "sendClipboardFiles XML/NodeInfo content")

        // Simulate Windows sending 0x10 download request for staged/clipboard Mac file (70 KB -> >1 chunk)
        biMock.sent.removeAll()
        let macReqPathBytes = ("/" + localSendFile.path).data(using: .utf16LittleEndian)!
        var winDlReq = Data([0x10, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x02, 0x00, 0x00, 0x00])
        winDlReq.append(UInt8(macReqPathBytes.count & 0xFF))
        winDlReq.append(UInt8(macReqPathBytes.count >> 8))
        winDlReq.append(macReqPathBytes)
        biMock.sentBlockBursts.removeAll()
        biMock.incoming = [OTIFrame(sequence: 3, payloadType: 0x10, payload: winDlReq).transferData()]
        try biLink.pump()
        try drainOutgoing(biLink)
        let macToWinBlocks = biMock.sentBlockBursts.flatMap { $0 }
        let macToWinBlockSeqs = macToWinBlocks.map { blk -> UInt32 in
            UInt32(blk[0]) | (UInt32(blk[1]) << 8) | (UInt32(blk[2]) << 16) | (UInt32(blk[3]) << 24)
        }
        try assertTrue(macToWinBlockSeqs.count >= 5 &&
                       zip(macToWinBlockSeqs, macToWinBlockSeqs.dropFirst()).allSatisfy { $0.1 == $0.0 &+ 1 },
                       "Mac->Win OTISession w[0] must advance +1 per 64 KB block across 0xA1/0xA3(2 blocks)/0x37/0xA7")
        let macToWinTx = decodeSentFrames(biMock.sent)
        let reassembledSent = macToWinTx
            .filter { $0.payloadType == 0xA3 }
            .compactMap { OTIFileTransfer.parseFileData($0.payload)?.data }
            .reduce(Data(), +)
        try assertTrue(biSentPath == localSendFile.path && biSentBytes == UInt64(localSendData.count), "Mac->Win onFileSent stats")
        try assertTrue(reassembledSent == localSendData, "Mac->Win streamed 0xA3 chunks match exact 70 KB bytes")
        try assertTrue(macToWinTx.last?.payloadType == 0xA7, "Mac->Win ends with 0xA7")
        try assertTrue(biMock.sentBlockBursts.contains(where: { $0.count == 2 }), "70 KB 0xA3 sends in 2-block multi-block burst")

        // 11b. Win -> Mac large Chinese file via CB_Format_File -> TX 0x10 -> RX reassembled 0x3a + 0xA7
        biMock.sent.removeAll()
        let winClipPayload = OTIXML.clipboardFilesPayload(
            files: [(path: winSrcPath, size: UInt64(chunkBytes.count), createdAt: now, modifiedAt: now)]
        )
        biMock.incoming = [OTIFrame(sequence: 4, payloadType: 0x39, payload: winClipPayload).transferData()]
        try biLink.pump()
        let reqFrames = biMock.sent.compactMap { OTIFrame.decode($0) }.filter { $0.payloadType == 0x10 }
        try assertTrue(reqFrames.count == 1, "Win->Mac clipboard file triggers 0x10 download request")
        // Extract exact session & fileID from TX 0x10 BE bytes: [1..4]=sess, [7..10]=fileID
        let tx10 = reqFrames[0].payload
        try assertTrue(tx10.count >= 13 && tx10[0] == 0x10, "TX 0x10 payload shape")
        let reqSessBE = (UInt32(tx10[1]) << 24) | (UInt32(tx10[2]) << 16) | (UInt32(tx10[3]) << 8) | UInt32(tx10[4])
        let reqFidBE = (UInt32(tx10[7]) << 24) | (UInt32(tx10[8]) << 16) | (UInt32(tx10[9]) << 8) | UInt32(tx10[10])

        let rxSub1 = winSubA3(fileID: reqFidBE, totalCount: 2, index: 1, data: part1)
        let rxSub2 = winSubA3(fileID: reqFidBE, totalCount: 2, index: 2, data: part2)
        var rx3a = Data([0x3A, 0x03, 0x00, 0x00, 0x00])
        rx3a.append(Data(count: 11))
        rx3a.append(rxSub1)
        rx3a.append(rxSub2)
        rx3a.append(sub37)
        let rxBlocks = OTIFrame(sequence: 5, payloadType: 0x3A, payload: rx3a).encodedBlocks()
        var rxAsm = OTIBlockAssembler()
        var rxAssembled3a: Data?
        for blk in rxBlocks {
            if let f = rxAsm.feed([UInt8](blk)) { rxAssembled3a = f }
        }
        try assertTrue(rxAssembled3a != nil, "Win->Mac 0x3a blocks reassembled")
        let rxFin = OTIFrame(sequence: 6, payloadType: 0xA7, payload: winFinA7(sessionID: reqSessBE)).transferData()
        biMock.incoming = [rxAssembled3a!, rxFin]
        try biLink.pump()
        try assertTrue(biReceivedURL?.lastPathComponent == "测试文件清单.xlsx",
                       "Win->Mac Chinese filename saved (got=\(String(describing: biReceivedURL)) errs=\(biErrors) logs=\(biLogs))")
        if let savedURL = biReceivedURL {
            let savedBytes = try Data(contentsOf: savedURL)
            try assertTrue(savedBytes == chunkBytes, "Win->Mac 200 KB file exact byte match")
        }

        // 11b2. Win -> Mac large standalone LE 0xA3 + standalone LE 0x37 + LE 0xA7 (e.g. >2 MB PDF)
        biMock.sent.removeAll()
        biReceivedURL = nil
        let pdfName = "（示例）测试文档_附件_01.pdf"
        let pdfWinPath = #"C:\Users\testuser\Downloads\"# + pdfName
        let pdfClipPayload = OTIXML.clipboardFilesPayload(
            files: [(path: pdfWinPath, size: UInt64(chunkBytes.count), createdAt: now, modifiedAt: now)]
        )
        biMock.incoming = [OTIFrame(sequence: 20, payloadType: 0x39, payload: pdfClipPayload).transferData()]
        try biLink.pump()
        let pdfReqFrames = biMock.sent.compactMap { OTIFrame.decode($0) }.filter { $0.payloadType == 0x10 }
        try assertTrue(pdfReqFrames.count == 1, "Win->Mac PDF triggers 0x10 download request")
        let pdfTx10 = pdfReqFrames[0].payload
        let pdfSessBE = (UInt32(pdfTx10[1]) << 24) | (UInt32(pdfTx10[2]) << 16) | (UInt32(pdfTx10[3]) << 8) | UInt32(pdfTx10[4])
        let pdfFidBE = (UInt32(pdfTx10[7]) << 24) | (UInt32(pdfTx10[8]) << 16) | (UInt32(pdfTx10[9]) << 8) | UInt32(pdfTx10[10])
        let standaloneA3 = winSubA3(fileID: pdfFidBE, totalCount: 1, index: 1, data: chunkBytes)
        let standaloneBlocks = OTIFrame(sequence: 21, payloadType: 0xA3, payload: standaloneA3).encodedBlocks()
        var pdfAsm = OTIBlockAssembler()
        var pdfAssembledA3: Data?
        for blk in standaloneBlocks {
            if let f = pdfAsm.feed([UInt8](blk)) { pdfAssembledA3 = f }
        }
        try assertTrue(pdfAssembledA3 != nil, "Win->Mac standalone LE 0xA3 blocks reassembled")
        let pdfDstPath = biLink.downloadsDirectory.appendingPathComponent(pdfName).path
        let pdfDstUTF16 = pdfDstPath.data(using: .utf16LittleEndian)! + Data([0x00, 0x00])
        var standalone37 = Data([0x37, 0x20, 0x00, 0x00, 0x00])
        var ftLE: UInt64 = (133_447_000_000_000_000 as UInt64).littleEndian
        for _ in 0..<3 { withUnsafeBytes(of: &ftLE) { standalone37.append(contentsOf: $0) } }
        var pLenLE = UInt32(pdfDstUTF16.count).littleEndian
        withUnsafeBytes(of: &pLenLE) { standalone37.append(contentsOf: $0) }
        standalone37.append(pdfDstUTF16)
        let pdfAttrFrame = OTIFrame(sequence: 22, payloadType: 0x37, payload: standalone37).transferData()
        let pdfFinFrame = OTIFrame(sequence: 23, payloadType: 0xA7, payload: winFinA7(sessionID: pdfSessBE)).transferData()
        biMock.incoming = [pdfAssembledA3!, pdfAttrFrame, pdfFinFrame]
        try biLink.pump()
        try assertTrue(biReceivedURL?.lastPathComponent == pdfName,
                       "Win->Mac standalone LE 0xA3 PDF saved (got=\(String(describing: biReceivedURL)))")
        if let savedPDF = biReceivedURL {
            let savedPDFBytes = try Data(contentsOf: savedPDF)
            try assertTrue(savedPDFBytes == chunkBytes, "Win->Mac standalone LE 0xA3 PDF byte match")
        }

        // 11c. 0xA9 + 0xA7 error response cleans up pending transfer and surfaces error
        biMock.sent.removeAll()
        biReceivedURL = nil
        let errClipPayload = OTIXML.clipboardFilesPayload(
            files: [(path: #"C:\Users\testuser\Downloads\broken.bin"#, size: 1234, createdAt: now, modifiedAt: now)]
        )
        biMock.incoming = [OTIFrame(sequence: 7, payloadType: 0x39, payload: errClipPayload).transferData()]
        try biLink.pump()
        if let txErr10 = biMock.sent.compactMap({ OTIFrame.decode($0) }).first(where: { $0.payloadType == 0x10 })?.payload,
           txErr10.count >= 11 {
            let errSess = (UInt32(txErr10[1]) << 24) | (UInt32(txErr10[2]) << 16) | (UInt32(txErr10[3]) << 8) | UInt32(txErr10[4])
            let errFid = (UInt32(txErr10[7]) << 24) | (UInt32(txErr10[8]) << 16) | (UInt32(txErr10[9]) << 8) | UInt32(txErr10[10])
            var a9 = Data([0xA9,
                           UInt8(errSess & 0xFF), UInt8((errSess >> 8) & 0xFF), UInt8((errSess >> 16) & 0xFF), UInt8((errSess >> 24) & 0xFF),
                           0x05, 0x00, 0x00, 0x00,
                           UInt8(errFid & 0xFF), UInt8((errFid >> 8) & 0xFF), UInt8((errFid >> 16) & 0xFF), UInt8((errFid >> 24) & 0xFF)])
            a9.append(Data("ErrStr".utf8))
            let em = "Access denied".data(using: .utf16LittleEndian)!
            a9.append(Data([UInt8(em.count & 0xFF), 0x00, 0x00, 0x00]))
            a9.append(em)
            let a9Frame = OTIFrame(sequence: 8, payloadType: 0xA9, payload: a9).transferData()
            let a7Frame = OTIFrame(sequence: 9, payloadType: 0xA7, payload: winFinA7(sessionID: errSess)).transferData()
            biMock.incoming = [a9Frame, a7Frame]
            try biLink.pump()
            let brokenPath = biLink.downloadsDirectory.appendingPathComponent("broken.bin").path
            try assertTrue(biReceiveFailed.contains("broken.bin")
                           && biReceivedURL == nil
                           && !FileManager.default.fileExists(atPath: brokenPath)
                           && biLogs.contains(where: { $0.contains("Access denied") }),
                           "0xA9 + 0xA7 invokes onFileReceiveFailed without saving empty file")
        } else {
            try assertTrue(false, "Expected 0x10 request for error cleanup test")
        }
        print("PASS: USBLink bidirectional file transfer + 0xA9 cleanup")

        // 12. ClipboardSync.capture prioritizes .fileURL over Finder .string fallback
        let capturedFileMsg = ClipboardSync.capture(fileURLs: [localSendFile], text: localSendFile.lastPathComponent)
        try assertTrue(capturedFileMsg?.filePaths == [localSendFile.path] && capturedFileMsg?.text == nil,
                       "ClipboardSync.capture prioritizes filePaths over Finder string fallback")
        let subDirURL = biDirTmpDir.appendingPathComponent("OnlyDir")
        try FileManager.default.createDirectory(at: subDirURL, withIntermediateDirectories: true)
        try assertTrue(ClipboardSync.capture(fileURLs: [subDirURL], text: "OnlyDir") == nil,
                       "ClipboardSync.capture ignores directories and their string names")
        let capturedPlainText = ClipboardSync.capture(fileURLs: [], text: "plain-clip")
        try assertTrue(capturedPlainText?.text == "plain-clip" && capturedPlainText?.filePaths == nil,
                       "ClipboardSync.capture preserves plain text when no fileURLs")
        let testPB = NSPasteboard.withUniqueName()
        defer { testPB.releaseGlobally() }
        testPB.clearContents()
        let pbItem = NSPasteboardItem()
        pbItem.setString(localSendFile.absoluteString, forType: .fileURL)
        pbItem.setString(localSendFile.lastPathComponent, forType: .string)
        if testPB.writeObjects([pbItem]) {
            let pbMsg = ClipboardSync.capture(from: testPB)
            try assertTrue(pbMsg?.filePaths == [localSendFile.path] && pbMsg?.text == nil,
                           "ClipboardSync.capture(from:) live pasteboard fileURL priority")
            testPB.clearContents()
            testPB.setString("only-text", forType: .string)
            try assertTrue(USBLink.readFileURLs(from: testPB).isEmpty,
                           "USBLink.readFileURLs skips non-fileURL pasteboard")
        }
        print("PASS: ClipboardSync fileURL priority")

        // 13. KMEngine off-main screen union & thread-safe state transitions
        let bgUnionGroup = DispatchGroup()
        var bgUnion: CGRect = .null
        bgUnionGroup.enter()
        DispatchQueue.global(qos: .userInteractive).async {
            bgUnion = KMEngine.cgScreenUnion()
            bgUnionGroup.leave()
        }
        bgUnionGroup.wait()
        try assertTrue(bgUnion == KMEngine.cgScreenUnion(), "KMEngine.cgScreenUnion consistent off main thread")
        let kmTest = KMEngine()
        kmTest.usbMode = true
        kmTest.canSwitch = true
        kmTest.peerPosition = "left"
        var switchReqButtons: UInt8 = 99
        kmTest.onRequestUSBRemoteSwitch = { _, _, _, buttons in switchReqButtons = buttons }
        kmTest.beginRemoteControl(from: CGPoint(x: 1, y: 200), isDragging: false)
        try assertTrue(kmTest.controllingRemote && switchReqButtons == 0, "KMEngine beginRemoteControl non-drag")
        kmTest.endRemoteControl(notifyPeer: false)
        try assertTrue(!kmTest.controllingRemote, "KMEngine endRemoteControl resets controllingRemote")
        print("PASS: KMEngine thread-safe state & CG geometry")

        // 14. Regression coverage for Windows->Mac (external mouse) reliability fixes
        let expectedPipeTag = "<NP_Up_Notice_NamePipe_Name>\\\\.\\pipe\\OTI_ClipboardAgent</NP_Up_Notice_NamePipe_Name>"
        let badPipeTag = "<NP_Up_Notice_NamePipe_Name>\\.\\pipe\\"
        let pipePayloads = [
            ("screenInfo", String(decoding: OTIXML.postRemoteScreenInfoPayload(width: 1512, height: 982), as: UTF8.self)),
            ("kmSetting", String(decoding: OTIXML.postRemoteKMSettingPayload(direction: 1, option: 3), as: UTF8.self)),
            ("switchToRemote", String(decoding: OTIXML.switchToRemotePayload(direction: 1, x: 0, y: 400, width: 1512, height: 982), as: UTF8.self))
        ]
        for (label, xml) in pipePayloads {
            try assertTrue(xml.contains(expectedPipeTag), "\(label) must include \\\\.\\pipe\\OTI_ClipboardAgent")
            try assertTrue(!xml.contains(badPipeTag), "\(label) must not omit leading backslash in pipe name")
        }
        try assertTrue(pipePayloads[0].1.contains("<Param_Screen_Info><OTIMSG>"),
                       "screenInfo must wrap geometry inside <Param_Screen_Info><OTIMSG>")
        let parsedSelfScreen = OTIBridge.parseScreenInfo(from: OTIXML.postRemoteScreenInfoPayload(width: 1512, height: 982))
        try assertTrue(parsedSelfScreen?.width == 1512 && parsedSelfScreen?.height == 982,
                       "screenInfo must round-trip through parseScreenInfo")

        // Option must always remain 3 across repeated reconnect/login announcements,
        // and handshake must resume after a transient write failure.
        let regMock = MockOTITransport()
        let regLink = USBLink(transport: regMock)
        regLink.localPeerPosition = "left"
        regLink.pointerPrePositionEnabled = false
        try regLink.start()

        for seq in UInt32(1)...UInt32(4) {
            if seq == 2 {
                regMock.failNextSendCount = 2
            }
            if seq == 4 {
                regLink.localPeerPosition = "right"
            }
            regMock.incoming = [OTIFrame(sequence: seq, payloadType: 0x01, payload: winLoginPayload).transferData()]
            try regLink.pump()
            if seq == 2 {
                for _ in 0..<2 {
                    usleep(400_000)
                    try regLink.pump()
                }
                try assertTrue(regMock.failNextSendCount == 0, "Simulated transient send failures should be drained")
            }
        }
        let kmSettingFrames = regMock.sent.compactMap { OTIFrame.decode($0) }.filter {
            OTIBridge.command(from: $0.payload) == "Cmd_Post_Remote_KM_Setting_Info"
        }
        try assertTrue(kmSettingFrames.count == 4, "Expected 4 KM setting announcements across 4 logins, got \(kmSettingFrames.count)")
        for (idx, frame) in kmSettingFrames.enumerated() {
            let rawXML = String(decoding: frame.payload, as: UTF8.self)
            try assertTrue(rawXML.contains("<Param_KM_Setting_Info><OTIMSG>"),
                           "KM setting #\(idx + 1) must wrap payload inside <Param_KM_Setting_Info><OTIMSG>")
            let innerXML = OTIBridge.unescapeLevels(rawXML, requiredTag: "Param_Move_Out_KM_Switch_Option") ?? ""
            try assertTrue(innerXML.contains("<Param_Move_Out_KM_Switch_Option>3</Param_Move_Out_KM_Switch_Option>"),
                           "KM setting #\(idx + 1) must keep option=3")
            let expectedDir = idx == 3 ? "<Param_Move_Out_Direction>2</Param_Move_Out_Direction>"
                                       : "<Param_Move_Out_Direction>1</Param_Move_Out_Direction>"
            try assertTrue(innerXML.contains(expectedDir), "KM setting #\(idx + 1) direction mismatch")
        }

        // Force-switch-local and 0x02 LogoutCommand must cancel pending switch resends.
        var logoutEndedCalls = 0
        regLink.onKMRemoteEnded = { if $0 == nil { logoutEndedCalls += 1 } }
        let beforeForceCount = regMock.sent.count
        try regLink.sendSwitchToRemote(direction: 1, x: 0, y: 400, width: 1512, height: 982)
        try regLink.sendForceRemoteSwitchLocal(x: 10, y: 400, direction: 2)
        let afterForceCount = regMock.sent.count
        usleep(600_000)
        try assertTrue(regMock.sent.count == afterForceCount && afterForceCount == beforeForceCount + 2,
                       "sendForceRemoteSwitchLocal must cancel switchToRemote resend")

        let screenAnnounce = Data("<ExtraXmlCommand>HookAppService</ExtraXmlCommand><ExtraXmlParam><OTIMSG><NP_Cmd>Cmd_Post_Remote_Screen_Info</NP_Cmd><Param_Remote_Screen_Width>2560</Param_Remote_Screen_Width><Param_Remote_Screen_Height>1440</Param_Remote_Screen_Height></OTIMSG></ExtraXmlParam>".utf8)
        let beforeLogoutTest = regMock.sent.count
        try regLink.sendSwitchToRemote(direction: 1, x: 0, y: 400, width: 1512, height: 982)
        regMock.incoming = [
            OTIFrame(sequence: 20, payloadType: 0x39, payload: screenAnnounce).transferData(),
            OTIFrame(sequence: 21, payloadType: 0x02, payload: Data([0x02])).transferData()
        ]
        try regLink.pump()
        try assertTrue(logoutEndedCalls == 1, "0x02 LogoutCommand must notify onKMRemoteEnded(nil)")
        try assertTrue(regLink.remoteScreenWidth == 2560 && regLink.remoteScreenHeight == 1440,
                       "Cmd_Post_Remote_Screen_Info must update USBLink dimensions")
        let afterLogoutTest = regMock.sent.count
        usleep(600_000)
        try assertTrue(regMock.sent.count == afterLogoutTest && afterLogoutTest == beforeLogoutTest + 1,
                       "0x02 LogoutCommand must cancel pending switchToRemote resend")
        regMock.sent.removeAll()
        regMock.incoming = [
            OTIFrame(sequence: 22, payloadType: 0xA1, payload: Data(winA1Bytes)).transferData()
        ]
        try regLink.pump()
        let a1ReconnectCmds = regMock.sent.compactMap { OTIFrame.decode($0) }.compactMap { OTIBridge.command(from: $0.payload) }
        try assertTrue(a1ReconnectCmds.contains("Cmd_Post_Remote_Screen_Info")
                        && a1ReconnectCmds.contains("Cmd_Post_Remote_KM_Setting_Info")
                        && a1ReconnectCmds.contains(OTIBridge.switchAcknowledge),
                       "Fast reconnect 0xA1(cmd=0x01) without 0x01 LoginCommand must announce screen & KM settings")
        regLink.stop()

        kmTest.forwardLocalInput = false
        kmTest.beginRemoteControl(from: CGPoint(x: 1, y: 200), isDragging: false)
        kmTest.beginUSBSlave(from: KMSwitchMoveOutInfo(moveOutX: 2559, moveOutY: 700, remoteWidth: 2560, remoteHeight: 1440, direction: 2))
        try assertTrue(!kmTest.controllingRemote && kmTest.usbSlaveActive, "beginUSBSlave takes slave state cleanly")
        kmTest.endUSBSlave(at: CGPoint(x: 0, y: 300), direction: 1, notifyPeer: false, becomeMaster: false)
        try assertTrue(!kmTest.usbSlaveActive && !kmTest.controllingRemote, "endUSBSlave(becomeMaster: false) stays local")
        print("PASS: Windows->Mac pipe name, option=3 stability, retry, cancel & slave hygiene")

        // 15. Disconnect / peer-offline guards against local cursor trapping
        kmTest.forwardLocalInput = true
        kmTest.canSwitch = false
        kmTest.beginRemoteControl(from: CGPoint(x: 0, y: 200), isDragging: false)
        try assertTrue(!kmTest.controllingRemote, "beginRemoteControl refuses when canSwitch is false")

        let offMock = MockOTITransport()
        let offLink = USBLink(transport: offMock)
        offLink.pointerPrePositionEnabled = false
        var switchThrewDisconnected = false
        do {
            try offLink.sendSwitchToRemote(direction: 1, x: 0, y: 400, width: 1512, height: 982)
        } catch {
            switchThrewDisconnected = SCSITaskTransport.isPeerOfflineError(error)
        }
        try assertTrue(switchThrewDisconnected, "sendSwitchToRemote throws notConnected when idle")

        var hidThrewDisconnected = false
        do {
            try offLink.sendHID(event: KMEvent(kind: "mouseMoved", dx: 5, dy: 0))
        } catch {
            hidThrewDisconnected = SCSITaskTransport.isPeerOfflineError(error)
        }
        try assertTrue(hidThrewDisconnected, "sendHID throws notConnected when idle")

        var onlineEvents: [Bool] = []
        offLink.onPeerOnlineChanged = { onlineEvents.append($0) }
        try offLink.start()
        try assertTrue(offLink.peerOnline, "peerOnline starts true after USB open")

        offMock.incoming = [OTIFrame(sequence: 30, payloadType: 0x02, payload: Data([0x02])).transferData()]
        try offLink.pump()
        try assertTrue(!offLink.peerOnline && onlineEvents == [false], "0x02 LogoutCommand sets peerOnline false")

        var switchThrewOffline = false
        do {
            try offLink.sendSwitchToRemote(direction: 1, x: 0, y: 400, width: 1512, height: 982)
        } catch {
            switchThrewOffline = SCSITaskTransport.isPeerOfflineError(error)
        }
        try assertTrue(switchThrewOffline, "sendSwitchToRemote fails fast while peer is logged out")

        offMock.incoming = [OTIFrame(sequence: 31, payloadType: 0x01, payload: winLoginPayload).transferData()]
        try offLink.pump()
        try assertTrue(offLink.peerOnline && onlineEvents == [false, true], "0x01 LoginCommand restores peerOnline")

        offMock.forcedSendError = SCSITaskTransport.TransportError.writeFailed(-3, 0x01, [])
        var switchThrewCodeMinus3 = false
        do {
            try offLink.sendSwitchToRemote(direction: 1, x: 0, y: 400, width: 1512, height: 982)
        } catch {
            switchThrewCodeMinus3 = SCSITaskTransport.isPeerOfflineError(error)
        }
        try assertTrue(switchThrewCodeMinus3 && !offLink.peerOnline && onlineEvents == [false, true, false],
                       "code=-3 offline failure aborts switch and marks peer offline")
        offLink.stop()

        let prefPayload = Data("<ExtraXmlCommand>HookAppService</ExtraXmlCommand><ExtraXmlParam><OTIMSG><NP_Cmd>Cmd_Post_Remote_KM_Preference_Setup_Info</NP_Cmd><Param_KM_Setting_Info><OTIMSG><KMSwitchMode>0</KMSwitchMode><ClipboardShareOption>1</ClipboardShareOption><BlockingBridge>0</BlockingBridge></OTIMSG></Param_KM_Setting_Info></OTIMSG></ExtraXmlParam>".utf8)
        let parsedPref = OTIBridge.parsePeerKMPreference(from: prefPayload)
        try assertTrue(parsedPref?.switchMode == 0 && parsedPref?.clipOption == 1 && parsedPref?.blocking == 0,
                       "parsePeerKMPreference decodes KMSwitchMode/ClipboardShareOption/BlockingBridge")
        print("PASS: Disconnect / peer-offline guards & preference parser")

        // 16. Multi-block 0xA3 encode -> OTIBlockAssembler -> decode round-trip (16 / 32 / 128 blocks)
        try assertTrue(OTIFileTransfer.alignedFileChunkSize(blocksPerFrame: 128) == 8_381_312,
                       "alignedFileChunkSize(128) must match Windows 8,381,312 B (128 * 65,479)")
        for blocksPerFrame in [16, 32, 128] {
            let chunkBytesLen = OTIFileTransfer.alignedFileChunkSize(blocksPerFrame: blocksPerFrame)
            try assertTrue(chunkBytesLen < 0x800000, "alignedFileChunkSize(\(blocksPerFrame)) must stay under 8 MB")
            var payloadData = Data(count: chunkBytesLen)
            for i in 0..<chunkBytesLen {
                let mod = i % OTIFrame.maxBlockPayload
                if mod < 16 || mod > OTIFrame.maxBlockPayload - 16 {
                    payloadData[i] = 0x00
                } else {
                    payloadData[i] = UInt8((i * 17 + blocksPerFrame) & 0xFF)
                }
            }
            let a3Payload = OTIFileTransfer.encodeFileData(
                sessionFileID: 0x12345678,
                totalCount: 1,
                currentCountIndex: 1,
                data: payloadData)
            let blocks = OTIFrame(sequence: UInt32(blocksPerFrame), payloadType: 0xA3, payload: a3Payload).encodedBlocks()
            try assertTrue(blocks.count == blocksPerFrame,
                           "Expected exactly \(blocksPerFrame) blocks for aligned chunk, got \(blocks.count)")
            for (idx, blk) in blocks.enumerated() {
                let w0 = UInt32(blk[0]) | (UInt32(blk[1]) << 8) | (UInt32(blk[2]) << 16) | (UInt32(blk[3]) << 24)
                try assertTrue(w0 == UInt32(blocksPerFrame + idx),
                               "Multi-block 0xA3 block \(idx) w[0] mismatch: expected \(blocksPerFrame + idx), got \(w0)")
                try assertTrue(blk[0..<20] == blk[OTIFrame.mirrorOffset..<(OTIFrame.mirrorOffset + 20)],
                               "Multi-block 0xA3 block \(idx) 0xFFEC mirror mismatch")
            }
            let decoded = decodeSentFrames(blocks)
            try assertTrue(decoded.count == 1 && decoded[0].payloadType == 0xA3, "Multi-block 0xA3 reassemble")
            let parsed = OTIFileTransfer.parseFileData(decoded[0].payload)
            try assertTrue(parsed?.sessionFileID == 0x12345678 && parsed?.data == payloadData && parsed?.truncated == false,
                           "Multi-block 0xA3 (\(blocksPerFrame) blocks) exact byte match")
        }
        print("PASS: Multi-block 0xA3 encode/reassemble round-trip (16/32/128 blocks)")

        // Helper to build a 0x10 download request targeting a Mac file
        func makeWinDownloadRequest(sessionID: UInt32, fileID: UInt32, path: String) -> Data {
            let pathBytes = ("/" + path).data(using: .utf16LittleEndian)!
            var req = Data([0x10])
            for v in [sessionID, 1 as UInt32] {
                if v == 1 {
                    req.append(contentsOf: [0x01, 0x00])
                } else {
                    var le = v.littleEndian
                    withUnsafeBytes(of: &le) { req.append(contentsOf: $0) }
                }
            }
            var fidLE = fileID.littleEndian
            withUnsafeBytes(of: &fidLE) { req.append(contentsOf: $0) }
            req.append(UInt8(pathBytes.count & 0xFF))
            req.append(UInt8(pathBytes.count >> 8))
            req.append(pathBytes)
            return req
        }

        // 17. Non-blocking OutgoingTransfer interleaving with Cmd_Notify_KM_Switch_To_Remote
        let bigSendFile = biDirTmpDir.appendingPathComponent("interleave-test.bin")
        var bigSendData = Data(count: 300_000)
        for i in 0..<bigSendData.count { bigSendData[i] = UInt8((i * 7 + 9) & 0xFF) }
        try bigSendData.write(to: bigSendFile)

        let ilMock = MockOTITransport()
        let ilLink = USBLink(transport: ilMock)
        ilLink.outgoingBlocksPerFrame = 1
        ilLink.outgoingRetryDelayScale = 0
        ilLink.stageFiles([bigSendFile])
        var ilSwitchHandledAtSentCount: Int?
        var ilSentSize: UInt64 = 0
        ilLink.onKMSwitchToLocal = { _ in
            ilSwitchHandledAtSentCount = ilMock.sent.count
        }
        ilLink.onFileSent = { _, sz in ilSentSize = sz }
        try ilLink.start()
        ilMock.sent.removeAll()
        ilMock.sentBlockBursts.removeAll()

        let ilReq = makeWinDownloadRequest(sessionID: 0x01020304, fileID: 0x05060708, path: bigSendFile.path)
        ilMock.incoming = [OTIFrame(sequence: 1, payloadType: 0x10, payload: ilReq).transferData()]
        try ilLink.pump()
        try assertTrue(ilLink.hasPendingOutgoingTransfer && ilMock.sent.isEmpty,
                       "0x10 enqueues OutgoingTransfer without blocking pump()")
        // Step 1: 0xA1 download ack
        let ilStep1 = try ilLink.stepOutgoingTransfer()
        try assertTrue(ilStep1, "Step 1 sends 0xA1 ack")
        // Step 2: first 0xA3 chunk (65 KB)
        let ilStep2 = try ilLink.stepOutgoingTransfer()
        try assertTrue(ilStep2, "Step 2 sends chunk 1/5")

        // Peer moves mouse back to Mac mid-transfer
        ilMock.incoming = [OTIFrame(sequence: 2, payloadType: 0x39, payload: Data(switchXML.utf8)).transferData()]
        try ilLink.pump()
        try assertTrue(ilSwitchHandledAtSentCount != nil, "KM switch handled immediately between chunks")
        let ackBetweenChunks = decodeSentFrames(ilMock.sent).contains {
            $0.payloadType == 0x39 && OTIBridge.command(from: $0.payload) == OTIBridge.switchAcknowledge
        }
        try assertTrue(ackBetweenChunks, "Cmd_Get_KM_Switch_Acknowlege sent before remaining chunks")

        try drainOutgoing(ilLink)
        let ilFrames = decodeSentFrames(ilMock.sent)
        let ilBytes = ilFrames
            .filter { $0.payloadType == 0xA3 }
            .compactMap { OTIFileTransfer.parseFileData($0.payload)?.data }
            .reduce(Data(), +)
        try assertTrue(ilSentSize == UInt64(bigSendData.count) && ilBytes == bigSendData,
                       "Interleaved file transfer completes with exact bytes")
        try assertTrue(ilFrames.last?.payloadType == 0xA7, "Interleaved transfer ends with 0xA7")
        print("PASS: Non-blocking OutgoingTransfer interleaving with KM switch")

        // 18. Transient chunk writeFailed retry + adaptive burst step-down
        let retryFile = biDirTmpDir.appendingPathComponent("retry-adaptive.bin")
        var retryData = Data(count: 1_200_000)
        for i in 0..<retryData.count { retryData[i] = UInt8((i * 19 + 3) & 0xFF) }
        try retryData.write(to: retryFile)

        // 18a: Mid-file chunk failure retries with strictly increasing sequence
        let rtMock = MockOTITransport()
        let rtLink = USBLink(transport: rtMock)
        rtLink.outgoingBlocksPerFrame = 8
        rtLink.outgoingRetryDelayScale = 0
        rtLink.stageFiles([retryFile])
        var rtSent: UInt64 = 0
        var rtErrors: [String] = []
        rtLink.onFileSent = { _, sz in rtSent = sz }
        rtLink.onFileError = { rtErrors.append($0) }
        try rtLink.start()
        rtMock.sent.removeAll()
        rtMock.incoming = [OTIFrame(sequence: 1, payloadType: 0x10,
                                    payload: makeWinDownloadRequest(sessionID: 0x21, fileID: 0x22, path: retryFile.path)).transferData()]
        try rtLink.pump()
        let rtStep1 = try rtLink.stepOutgoingTransfer()
        try assertTrue(rtStep1, "18a ack")
        let rtStep2 = try rtLink.stepOutgoingTransfer()
        try assertTrue(rtStep2, "18a chunk 1 succeeds")
        rtMock.failNextSendCount = 2
        try drainOutgoing(rtLink)
        let rtFrames = decodeSentFrames(rtMock.sent)
        let rtA3 = rtFrames.filter { $0.payloadType == 0xA3 }
        let rtBytes = rtA3.compactMap { OTIFileTransfer.parseFileData($0.payload)?.data }.reduce(Data(), +)
        let rtSeqs = rtFrames.map(\.sequence)
        let rtBlockSeqs = rtMock.sent.map { blk -> UInt32 in
            UInt32(blk[0]) | (UInt32(blk[1]) << 8) | (UInt32(blk[2]) << 16) | (UInt32(blk[3]) << 24)
        }
        try assertTrue(rtSent == UInt64(retryData.count) && rtErrors.isEmpty && rtBytes == retryData,
                       "18a mid-file transient retry preserves exact bytes")
        try assertTrue(zip(rtSeqs, rtSeqs.dropFirst()).allSatisfy { $0 < $1 },
                       "18a retried frames use strictly increasing sequence")
        try assertTrue(!rtBlockSeqs.isEmpty && zip(rtBlockSeqs, rtBlockSeqs.dropFirst()).allSatisfy { $0 < $1 },
                       "18a retried frames use strictly increasing per-block w[0] sequence")
        try assertTrue(rtFrames.last?.payloadType == 0xA7, "18a finishes with 0xA7")

        // 18b: Pre-first-chunk failure steps burst down 32 -> 16 and re-splits cleanly
        let adMock = MockOTITransport()
        let adLink = USBLink(transport: adMock)
        adLink.outgoingBlocksPerFrame = 32
        adLink.outgoingRetryDelayScale = 0
        adLink.stageFiles([retryFile])
        var adSent: UInt64 = 0
        var adLogs: [String] = []
        adLink.onFileSent = { _, sz in adSent = sz }
        adLink.onLog = { adLogs.append($0) }
        try adLink.start()
        adMock.sent.removeAll()
        adMock.sentBlockBursts.removeAll()
        adMock.incoming = [OTIFrame(sequence: 1, payloadType: 0x10,
                                    payload: makeWinDownloadRequest(sessionID: 0x31, fileID: 0x32, path: retryFile.path)).transferData()]
        try adLink.pump()
        let adStep1 = try adLink.stepOutgoingTransfer()
        try assertTrue(adStep1, "18b ack")
        adMock.failNextSendCount = 2
        try drainOutgoing(adLink)
        let adFrames = decodeSentFrames(adMock.sent)
        let adA3 = adFrames.filter { $0.payloadType == 0xA3 }
        let adBytes = adA3.compactMap { OTIFileTransfer.parseFileData($0.payload)?.data }.reduce(Data(), +)
        try assertTrue(adSent == UInt64(retryData.count) && adBytes == retryData,
                       "18b stepped-down transfer preserves exact 1.2 MB bytes")
        try assertTrue(adA3.count == 2, "18b 1.2 MB stepped down to 16 blocks splits into 2 chunks, got \(adA3.count)")
        try assertTrue(adLogs.contains(where: { $0.contains("stepped down to 16 block(s)") }),
                       "18b logs adaptive step-down to 16 blocks")

        // 18c: Pre-first-chunk failure steps burst down 128 -> 64 cleanly
        let step128File = biDirTmpDir.appendingPathComponent("retry-128-64.bin")
        var step128Data = Data(count: 5_000_000)
        for i in 0..<step128Data.count { step128Data[i] = UInt8((i * 29 + 5) & 0xFF) }
        try step128Data.write(to: step128File)
        let ad128Mock = MockOTITransport()
        let ad128Link = USBLink(transport: ad128Mock)
        try assertTrue(ad128Link.outgoingBlocksPerFrame == 128, "Default outgoingBlocksPerFrame should be 128")
        ad128Link.outgoingRetryDelayScale = 0
        ad128Link.stageFiles([step128File])
        var ad128Sent: UInt64 = 0
        var ad128Logs: [String] = []
        ad128Link.onFileSent = { _, sz in ad128Sent = sz }
        ad128Link.onLog = { ad128Logs.append($0) }
        try ad128Link.start()
        ad128Mock.sent.removeAll()
        ad128Mock.incoming = [OTIFrame(sequence: 1, payloadType: 0x10,
                                       payload: makeWinDownloadRequest(sessionID: 0x33, fileID: 0x34, path: step128File.path)).transferData()]
        try ad128Link.pump()
        _ = try ad128Link.stepOutgoingTransfer() // 0xA1 ack
        ad128Mock.failNextSendCount = 2
        try drainOutgoing(ad128Link)
        let ad128A3 = decodeSentFrames(ad128Mock.sent).filter { $0.payloadType == 0xA3 }
        let ad128Bytes = ad128A3.compactMap { OTIFileTransfer.parseFileData($0.payload)?.data }.reduce(Data(), +)
        try assertTrue(ad128Sent == UInt64(step128Data.count) && ad128Bytes == step128Data,
                       "18c 128->64 step-down preserves exact 5 MB bytes")
        try assertTrue(ad128A3.count == 2, "18c 5 MB stepped down to 64 blocks splits into 2 chunks, got \(ad128A3.count)")
        try assertTrue(ad128Logs.contains(where: { $0.contains("stepped down to 64 block(s)") }),
                       "18c logs adaptive step-down to 64 blocks")
        print("PASS: Transient chunk retry & adaptive burst step-down")

        // 19. Exhausted retries abort transfer cleanly WITHOUT sending 0xA7
        let exMock = MockOTITransport()
        let exLink = USBLink(transport: exMock)
        exLink.outgoingBlocksPerFrame = 1
        exLink.outgoingRetryDelayScale = 0
        exLink.stageFiles([bigSendFile])
        var exSentCount = 0
        var exErrors: [String] = []
        exLink.onFileSent = { _, _ in exSentCount += 1 }
        exLink.onFileError = { exErrors.append($0) }
        try exLink.start()
        exMock.sent.removeAll()
        exMock.incoming = [OTIFrame(sequence: 1, payloadType: 0x10,
                                    payload: makeWinDownloadRequest(sessionID: 0x41, fileID: 0x42, path: bigSendFile.path)).transferData()]
        try exLink.pump()
        let exStep1 = try exLink.stepOutgoingTransfer()
        try assertTrue(exStep1, "19 ack")
        exMock.forcedSendError = SCSITaskTransport.TransportError.writeFailed(2, 2, [0x70, 0x00, 0x09])
        try drainOutgoing(exLink)
        let exFrames = decodeSentFrames(exMock.sent)
        try assertTrue(exSentCount == 0 && exErrors.count == 1 && !exLink.hasPendingOutgoingTransfer,
                       "Exhausted retries abort and report error")
        try assertTrue(!exFrames.contains(where: { $0.payloadType == 0xA7 }),
                       "Exhausted retries must NOT send 0xA7 DownloadFinish")
        print("PASS: Exhausted retry aborts without sending 0xA7")

        // 20. Windows 0x11 / 0x0f transfer notice parsing & mid-transfer abort
        let raw11Bytes: [UInt8] = [
            0x11, 0x53, 0xb4, 0x02, 0x0d, 0x00, 0x00, 0x00, 0x00,
            0x45, 0x72, 0x72, 0x53, 0x74, 0x72, 0x10, 0x00, 0x00, 0x00,
            0x4e, 0x00, 0x6f, 0x00, 0x20, 0x00, 0x65, 0x00, 0x72, 0x00, 0x72, 0x00, 0x6f, 0x00, 0x72, 0x00
        ]
        let parsed11 = OTIFileTransfer.parseTransferStatusNotice(Data(raw11Bytes))
        try assertTrue(parsed11 == OTIFileTransfer.TransferStatusNotice(
            command: 0x11, targetID: 0x0d02b453, errorCode: 0, message: "No error"),
            "0x11 TransferStatusNotice parse")

        var raw0f = Data([0x0f, 0x54, 0xb4, 0x02, 0x0d, 0x02, 0x00, 0x00, 0x00])
        raw0f.append(Data("ErrStr".utf8))
        let msg0f = "No such file or directory".data(using: .utf16LittleEndian)!
        raw0f.append(Data([UInt8(msg0f.count & 0xFF), 0x00, 0x00, 0x00]))
        raw0f.append(msg0f)
        let parsed0f = OTIFileTransfer.parseTransferStatusNotice(raw0f)
        try assertTrue(parsed0f == OTIFileTransfer.TransferStatusNotice(
            command: 0x0f, targetID: 0x0d02b454, errorCode: 2, message: "No such file or directory"),
            "0x0f TransferStatusNotice parse")

        for (label, noticeFrame) in [
            ("0x11", OTIFrame(sequence: 50, payloadType: 0x11, payload: Data(raw11Bytes)).transferData()),
            ("0x0f", OTIFrame(sequence: 51, payloadType: 0x0f, payload: raw0f).transferData())
        ] {
            let abortMock = MockOTITransport()
            let abortLink = USBLink(transport: abortMock)
            abortLink.outgoingBlocksPerFrame = 1
            abortLink.stageFiles([bigSendFile])
            var abortErrors: [String] = []
            abortLink.onFileError = { abortErrors.append($0) }
            try abortLink.start()
            abortMock.sent.removeAll()
            let reqAbort = makeWinDownloadRequest(sessionID: 0x0d02b453, fileID: 0x0d02b454, path: bigSendFile.path)
            abortMock.incoming = [OTIFrame(sequence: 1, payloadType: 0x10, payload: reqAbort).transferData()]
            try abortLink.pump()
            let abortStep1 = try abortLink.stepOutgoingTransfer()
            try assertTrue(abortStep1, "\(label) ack")
            let abortStep2 = try abortLink.stepOutgoingTransfer()
            try assertTrue(abortStep2, "\(label) chunk 1")
            let sentCountBeforeNotice = abortMock.sent.count
            abortMock.incoming = [noticeFrame]
            try abortLink.pump()
            try assertTrue(!abortLink.hasPendingOutgoingTransfer, "\(label) immediately cancels active outgoing transfer")
            try assertTrue(abortMock.sent.count == sentCountBeforeNotice && abortErrors.count == 1,
                           "\(label) emits error without sending further 0xA3 or 0xA7")
        }
        print("PASS: Windows 0x11 / 0x0f transfer notice parsing & mid-transfer abort")

        // 21. Zero-copy sendFileDataChunk byte-exactness, tail zeroing, & non-zero startIndex slicing
        try assertTrue(OTIFileTransfer.defaultOutgoingBlocksPerFrame == 128,
                       "defaultOutgoingBlocksPerFrame must be 128")
        let chunkSizes = [0, 100, 65_479, 70_000, 2_095_328, 8_381_312, 100]
        let zcMock = MockOTITransport()
        let zcSession = OTISession(transport: zcMock)
        let refMock = MockOTITransport()
        let refSession = OTISession(transport: refMock)

        for (idx, sz) in chunkSizes.enumerated() {
            var raw = Data(count: sz + 5)
            for i in 0..<raw.count { raw[i] = UInt8((i * 31 + idx * 7 + 3) & 0xFF) }
            let slice = raw[5...] // verify non-zero startIndex Data handling
            let chunkIndex = UInt32(idx + 1)
            let totalChunks = UInt32(chunkSizes.count)
            try zcSession.sendFileDataChunk(
                sessionFileID: 0x11223344,
                totalCount: totalChunks,
                currentCountIndex: chunkIndex,
                data: slice,
                maxTransportAttempts: 1)
            let refPayload = OTIFileTransfer.encodeFileData(
                sessionFileID: 0x11223344,
                totalCount: totalChunks,
                currentCountIndex: chunkIndex,
                data: Data(slice))
            try refSession.sendFrame(payloadType: 0xA3, payload: refPayload, maxTransportAttempts: 1)

            try assertTrue(zcMock.sent == refMock.sent,
                           "sendFileDataChunk(\(sz)B, step \(idx)) must match encodedBlocks byte-for-byte")
            if idx == chunkSizes.count - 1, let lastSmallBlock = zcMock.sentBlockBursts.last?.last {
                let tailStart = 0x14 + OTIFileTransfer.fileDataHeaderSize + sz
                let tailAllZero = lastSmallBlock[tailStart..<OTIFrame.mirrorOffset].allSatisfy { $0 == 0 }
                try assertTrue(tailAllZero, "Staging buffer reuse after 8 MB burst must leave zero-padded tail")
            }
        }
        zcSession.releaseStagingBuffer()

        // Non-zero startIndex Data slice decode & parseFileData check (both 0xA3 and 0x39)
        let sliceSample = Data((0..<256).map { UInt8(($0 * 13 + 1) & 0xFF) })
        let sliceFrameA3 = OTIFrame(
            sequence: 77,
            payloadType: 0xA3,
            payload: OTIFileTransfer.encodeFileData(
                sessionFileID: 0xAABBCCDD,
                totalCount: 2,
                currentCountIndex: 1,
                data: sliceSample)).encoded()
        let prefixedA3 = Data([0x99, 0x88, 0x77]) + sliceFrameA3
        let decodedA3Slice = OTIFrame.decode(prefixedA3[3...])
        try assertTrue(decodedA3Slice?.sequence == 77 && decodedA3Slice?.payloadType == 0xA3,
                       "OTIFrame.decode must support non-zero startIndex 0xA3 slice")
        let prefixedA3Payload = Data([0x55, 0x66]) + decodedA3Slice!.payload
        let parsedA3Slice = OTIFileTransfer.parseFileData(prefixedA3Payload[2...])
        try assertTrue(parsedA3Slice?.sessionFileID == 0xAABBCCDD && parsedA3Slice?.data == sliceSample
                       && parsedA3Slice?.truncated == false && parsedA3Slice?.data.startIndex == 0,
                       "OTIFileTransfer.parseFileData must support non-zero startIndex slice")

        let xmlEnvelope = OTIXML.clipboardPayload(text: "slice-decode-check")
        let sliceFrame39 = OTIFrame(sequence: 88, payloadType: 0x39, payload: xmlEnvelope).encoded()
        let prefixed39 = Data([0x11, 0x22, 0x33, 0x44]) + sliceFrame39
        let decoded39Slice = OTIFrame.decode(prefixed39[4...])
        try assertTrue(decoded39Slice?.sequence == 88 && decoded39Slice?.payload == xmlEnvelope,
                       "OTIFrame.decode must support non-zero startIndex 0x39 slice")
        print("PASS: Zero-copy sendFileDataChunk, buffer reuse zero-tail, & non-zero slice decode")

        // 22. Clipboard file echo / third-party sync loop guards & pasteboard markers
        try assertTrue(
            USBLink.isPeerClipboardSyncCachePath(#"C:\Users\testuser\AppData\LocalLow\Tencent\WeType\Clipboard\1700000000000_d.png"#),
            "WeType AppData\\LocalLow cache path must be filtered")
        try assertTrue(
            USBLink.isPeerClipboardSyncCachePath(#"C:\Users\testuser\AppData\LocalLow\OtherSync\1700000000123_d.jpg"#),
            "AppData\\LocalLow <13-digit>_d.<img_ext> cache path must be filtered")
        try assertTrue(
            !USBLink.isPeerClipboardSyncCachePath(#"C:\Users\testuser\AppData\Local\Temp\shot_17000000000000.png"#)
            && !USBLink.isPeerClipboardSyncCachePath(#"C:\Users\testuser\Documents\WXWork\image.png"#)
            && !USBLink.isPeerClipboardSyncCachePath(#"C:\Users\testuser\Downloads\report.pdf"#),
            "Legitimate Windows user/app paths must not be filtered")

        let loopDir = FileManager.default.temporaryDirectory.appendingPathComponent("kmlink-loop-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: loopDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: loopDir) }

        let loopMock = MockOTITransport()
        let loopLink = USBLink(transport: loopMock)
        loopLink.downloadsDirectory = loopDir
        var loopReceived: [URL] = []
        loopLink.onFileReceived = { loopReceived.append($0) }
        try loopLink.start()
        loopMock.incoming = [
            OTIFrame(sequence: 1, payloadType: 0x01, payload: winLoginPayload).transferData(),
            OTIFrame(sequence: 2, payloadType: 0xA1, payload: Data(winA1Bytes)).transferData()
        ]
        try loopLink.pump()
        loopMock.sent.removeAll()

        let samplePNG = Data((0..<4096).map { UInt8(($0 * 17 + 5) & 0xFF) })
        var loopSeq: UInt32 = 100
        func deliverClipFiles(_ files: [(path: String, data: Data)]) throws -> Int {
            loopMock.sent.removeAll()
            let announce = OTIXML.clipboardFilesPayload(
                files: files.map { (path: $0.path, size: UInt64($0.data.count), createdAt: now, modifiedAt: now) }
            )
            loopSeq += 1
            loopMock.incoming = [OTIFrame(sequence: loopSeq, payloadType: 0x39, payload: announce).transferData()]
            try loopLink.pump()
            let reqs = loopMock.sent.compactMap { OTIFrame.decode($0) }.filter { $0.payloadType == 0x10 }
            if reqs.isEmpty { return 0 }
            var replyFrames: [Data] = []
            for (idx, req) in reqs.enumerated() where idx < files.count {
                let p = req.payload
                let sessBE = (UInt32(p[1]) << 24) | (UInt32(p[2]) << 16) | (UInt32(p[3]) << 8) | UInt32(p[4])
                let fidBE = (UInt32(p[7]) << 24) | (UInt32(p[8]) << 16) | (UInt32(p[9]) << 8) | UInt32(p[10])
                loopSeq += 1
                replyFrames.append(OTIFrame(sequence: loopSeq, payloadType: 0xA3,
                                            payload: winSubA3(fileID: fidBE, totalCount: 1, index: 1, data: files[idx].data)).transferData())
                loopSeq += 1
                replyFrames.append(OTIFrame(sequence: loopSeq, payloadType: 0xA7,
                                            payload: winFinA7(sessionID: sessBE)).transferData())
            }
            loopMock.incoming = replyFrames
            try loopLink.pump()
            return reqs.count
        }

        // 22a. Disabled receive skips download completely
        loopLink.clipboardFileReceiveEnabled = false
        let reqDisabled = try deliverClipFiles([(path: #"C:\Users\testuser\Downloads\disabled.png"#, data: samplePNG)])
        try assertTrue(reqDisabled == 0 && loopReceived.isEmpty,
                       "clipboardFileReceiveEnabled=false must skip 0x10 download")
        loopLink.clipboardFileReceiveEnabled = true

        // 22b. WeType cache path skipped pre-download
        let reqCache = try deliverClipFiles([(path: #"C:\Users\testuser\AppData\LocalLow\Tencent\WeType\1700000000000_d.png"#, data: samplePNG)])
        try assertTrue(reqCache == 0 && loopReceived.isEmpty,
                       "WeType LocalLow cache file must be skipped before 0x10 download")

        // 22c. Generic unknown-tool bounce loop: Hop 0 saved once, Hop 1 dropped by SHA-256, Hop 2 skipped pre-download
        let reqHop0 = try deliverClipFiles([(path: #"C:\Temp\SyncTool\snap1.png"#, data: samplePNG)])
        try assertTrue(reqHop0 == 1
                       && loopReceived.count == 1 && loopReceived[0].lastPathComponent == "snap1.png",
                       "First legitimate file from unknown sync path must be received once")
        let reqHop1 = try deliverClipFiles([(path: #"C:\Temp\SyncTool\snap2.png"#, data: samplePNG)])
        try assertTrue(reqHop1 == 1
                       && loopReceived.count == 1
                       && !FileManager.default.fileExists(atPath: loopDir.appendingPathComponent("snap2.png").path)
                       && !FileManager.default.fileExists(atPath: loopDir.appendingPathComponent("snap2.png.part").path),
                       "Identical SHA-256 bounce must be dropped without saving file or firing onFileReceived")
        let reqHop2 = try deliverClipFiles([(path: #"C:\Temp\SyncTool\snap3.png"#, data: samplePNG)])
        try assertTrue(reqHop2 == 0 && loopReceived.count == 1,
                       "Subsequent bounce of confirmed loop size must be skipped pre-download")

        // 22d. Local clipboard change clears remote echo suppression so intentional re-copy works
        loopLink.noteLocalClipboardChanged(fingerprints: [])
        let reqAfterLocal = try deliverClipFiles([(path: #"C:\Users\testuser\Downloads\snap4.png"#, data: samplePNG)])
        try assertTrue(reqAfterLocal == 1
                       && loopReceived.count == 2 && loopReceived[1].lastPathComponent == "snap4.png",
                       "Intentional re-copy after local clipboard change must succeed")

        // 22e. Deleting saved file on disk allows re-download even without clipboard change
        try FileManager.default.removeItem(at: loopReceived[1])
        let reqAfterDelete = try deliverClipFiles([(path: #"C:\Users\testuser\Downloads\snap5.png"#, data: samplePNG)])
        try assertTrue(reqAfterDelete == 1
                       && loopReceived.count == 3 && loopReceived[2].lastPathComponent == "snap5.png",
                       "Re-copy after deleting prior downloaded file must succeed")

        // 22f. Local Mac clipboard fingerprint blocks Hop-0 bounce back from peer
        let macPNG = Data((0..<2048).map { UInt8(($0 * 29 + 7) & 0xFF) })
        loopLink.noteLocalClipboardChanged(fingerprints: [
            USBLink.ClipboardFileFingerprint(sha256: USBLink.sha256(of: macPNG), fileExtension: "png", size: UInt64(macPNG.count))
        ])
        let countBeforeLocalEcho = loopReceived.count
        _ = try deliverClipFiles([(path: #"C:\Temp\OtherTool\bounced.png"#, data: macPNG)])
        try assertTrue(loopReceived.count == countBeforeLocalEcho
                       && !FileManager.default.fileExists(atPath: loopDir.appendingPathComponent("bounced.png").path),
                       "Peer bounce matching recent local Mac clipboard SHA-256 must be dropped")

        // 22g. Two identical files selected in a single batch both succeed
        let batchBytes = Data((0..<1024).map { UInt8(($0 * 7 + 2) & 0xFF) })
        loopLink.noteLocalClipboardChanged(fingerprints: [])
        let countBeforeBatch = loopReceived.count
        let reqBatch = try deliverClipFiles([
            (path: #"C:\Users\testuser\Downloads\batchA.png"#, data: batchBytes),
            (path: #"C:\Users\testuser\Downloads\batchB.png"#, data: batchBytes)
        ])
        try assertTrue(reqBatch == 2 && loopReceived.count == countBeforeBatch + 2,
                       "Identical files within the same multi-file batch must both be received")

        // 22h. ClipboardSync remote write markers & idempotency (no changeCount bump on identical re-write)
        let markerPB = NSPasteboard.withUniqueName()
        defer { markerPB.releaseGlobally() }
        let fileA = loopDir.appendingPathComponent("markerA.txt")
        let fileB = loopDir.appendingPathComponent("markerB.txt")
        try Data("A".utf8).write(to: fileA)
        try Data("B".utf8).write(to: fileB)
        markerPB.clearContents()
        let probeItem = NSPasteboardItem()
        probeItem.setString("probe", forType: .string)
        if markerPB.writeObjects([probeItem]) {
            let wroteFiles1 = ClipboardSync.writeRemoteFiles([fileA, fileB], to: markerPB)
            let ccAfterFiles1 = markerPB.changeCount
            let readBackFiles = USBLink.readFileURLs(from: markerPB).map { $0.standardizedFileURL.path }
            try assertTrue(wroteFiles1
                           && readBackFiles == [fileA.standardizedFileURL.path, fileB.standardizedFileURL.path]
                           && (markerPB.types?.contains(ClipboardSync.autoGeneratedType) == true)
                           && (markerPB.types?.contains(ClipboardSync.remoteOriginType) == true),
                           "writeRemoteFiles must preserve multi-file URLs and attach AutoGenerated + remote markers (wrote=\(wroteFiles1) readBack=\(readBackFiles) types=\(String(describing: markerPB.types?.map(\.rawValue))))")
            let wroteFiles2 = ClipboardSync.writeRemoteFiles([fileA, fileB], to: markerPB)
            try assertTrue(!wroteFiles2 && markerPB.changeCount == ccAfterFiles1,
                           "writeRemoteFiles must be idempotent and not bump changeCount for identical files")

            let textMsg = WireMessage(type: MessageType.clipboard.rawValue, text: "idempotent-sync-text")
            let wroteText1 = ClipboardSync.writeRemoteMessage(textMsg, to: markerPB)
            let ccAfterText1 = markerPB.changeCount
            try assertTrue(wroteText1
                           && markerPB.string(forType: .string) == "idempotent-sync-text"
                           && (markerPB.types?.contains(ClipboardSync.remoteOriginType) == true),
                           "writeRemoteMessage must write text and attach remote marker")
            let wroteText2 = ClipboardSync.writeRemoteMessage(textMsg, to: markerPB)
            try assertTrue(!wroteText2 && markerPB.changeCount == ccAfterText1,
                           "writeRemoteMessage must be idempotent and not bump changeCount for identical text")
        }
        print("PASS: Clipboard echo/loop guards & pasteboard markers")

        // 23. Native CB_Format_DIB bidirectional image clipboard codec & USBLink flow
        func makeAsymmetricPNG(topLeft: (UInt8, UInt8, UInt8),
                               topRight: (UInt8, UInt8, UInt8),
                               bottomLeft: (UInt8, UInt8, UInt8),
                               bottomRight: (UInt8, UInt8, UInt8)) throws -> Data {
            var rgba: [UInt8] = [
                topLeft.0, topLeft.1, topLeft.2, 255,
                topRight.0, topRight.1, topRight.2, 255,
                bottomLeft.0, bottomLeft.1, bottomLeft.2, 255,
                bottomRight.0, bottomRight.1, bottomRight.2, 255
            ]
            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            let cgImg: CGImage? = rgba.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress,
                      let ctx = CGContext(data: base, width: 2, height: 2,
                                          bitsPerComponent: 8, bytesPerRow: 8,
                                          space: colorSpace, bitmapInfo: bitmapInfo) else { return nil }
                return ctx.makeImage()
            }
            guard let img = cgImg else {
                throw NSError(domain: "KMLinkSelfTest", code: 230, userInfo: [NSLocalizedDescriptionKey: "failed to create test CGImage"])
            }
            let out = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, "public.png" as CFString, 1, nil) else {
                throw NSError(domain: "KMLinkSelfTest", code: 231, userInfo: [NSLocalizedDescriptionKey: "failed to create PNG dest"])
            }
            CGImageDestinationAddImage(dest, img, nil)
            guard CGImageDestinationFinalize(dest) else {
                throw NSError(domain: "KMLinkSelfTest", code: 232, userInfo: [NSLocalizedDescriptionKey: "failed to finalize test PNG"])
            }
            return out as Data
        }

        // 23a. OTIDIB encode/decode pixel channel + bottom-up orientation round-trip
        let dibPNG1 = try makeAsymmetricPNG(
            topLeft: (255, 0, 0),
            topRight: (0, 255, 0),
            bottomLeft: (0, 0, 255),
            bottomRight: (255, 255, 255))
        guard let encodedDIB1 = OTIDIB.encode(from: dibPNG1) else {
            throw NSError(domain: "KMLinkSelfTest", code: 233, userInfo: [NSLocalizedDescriptionKey: "OTIDIB.encode failed"])
        }
        try assertTrue(encodedDIB1.width == 2 && encodedDIB1.height == 2
                       && encodedDIB1.dib.count == 56 && encodedDIB1.bmp.count == 70,
                       "2x2 24-bit DIB must be 56B (40B header + 2*8B padded rows) and BMP 70B")
        let dibBytes1 = [UInt8](encodedDIB1.dib)
        try assertTrue(Array(dibBytes1[40..<46]) == [255, 0, 0, 255, 255, 255]
                       && Array(dibBytes1[48..<54]) == [0, 0, 255, 0, 255, 0],
                       "DIB rows must be bottom-up BGR (bottom=[blue,white], top=[red,green])")
        let decodedFromRawDIB = OTIDIB.decodeToPNG(from: encodedDIB1.dib)
        let decodedFromBMP = OTIDIB.decodeToPNG(from: encodedDIB1.bmp)
        try assertTrue(decodedFromRawDIB?.width == 2 && decodedFromRawDIB?.height == 2
                       && decodedFromRawDIB?.canonicalDIB == encodedDIB1.dib
                       && decodedFromBMP?.canonicalDIB == encodedDIB1.dib,
                       "OTIDIB.decodeToPNG must round-trip raw CF_DIB and BMP without flipping or swapping channels")

        // 23b. CB_Format_DIB XML encode/decode round-trip
        let dibAnnouncePayload = OTIXML.clipboardDIBPayload(
            imageFilePath: #"C:\Users\testuser\AppData\Local\Temp\CBA1111"#,
            bitmapImageFilePath: #"C:\Users\testuser\AppData\Local\Temp\CBA2222"#)
        let parsedDIBInfo = OTIBridge.clipboardImage(from: dibAnnouncePayload)
        try assertTrue(parsedDIBInfo?.formatType == "CB_Format_DIB"
                       && parsedDIBInfo?.imageFilePath == #"C:\Users\testuser\AppData\Local\Temp\CBA1111"#
                       && parsedDIBInfo?.bitmapImageFilePath == #"C:\Users\testuser\AppData\Local\Temp\CBA2222"#
                       && OTIBridge.clipboardText(from: dibAnnouncePayload) == nil
                       && OTIFileTransfer.parseNodeInfoList(dibAnnouncePayload).isEmpty,
                       "CB_Format_DIB XML must parse cleanly without matching text or file-list parsers")

        // 23c. Win -> Mac CB_Format_DIB RX + echo guards (DIB->DIB and DIB->Mac WeType PNG file)
        let dibDownloadsDir = loopDir.appendingPathComponent("dib-downloads")
        let dibCacheDir = loopDir.appendingPathComponent("dib-cache")
        try FileManager.default.createDirectory(at: dibDownloadsDir, withIntermediateDirectories: true)
        let dibMock = MockOTITransport()
        let dibLink = USBLink(transport: dibMock)
        dibLink.downloadsDirectory = dibDownloadsDir
        dibLink.clipboardImageCacheDirectory = dibCacheDir
        var dibReceivedPNGs: [Data] = []
        var dibReceivedFiles: [URL] = []
        dibLink.onClipboardImage = { dibReceivedPNGs.append($0) }
        dibLink.onFileReceived = { dibReceivedFiles.append($0) }
        try dibLink.start()
        dibMock.incoming = [
            OTIFrame(sequence: 1, payloadType: 0x01, payload: winLoginPayload).transferData(),
            OTIFrame(sequence: 2, payloadType: 0xA1, payload: Data(winA1Bytes)).transferData()
        ]
        try dibLink.pump()
        dibMock.sent.removeAll()

        var dibSeq: UInt32 = 200
        func deliverWinDIB(primary: Data, bitmap: Data?) throws -> Int {
            dibMock.sent.removeAll()
            let announce = OTIXML.clipboardDIBPayload(
                imageFilePath: #"C:\Users\testuser\AppData\Local\Temp\CBA_primary_\#(dibSeq)"#,
                bitmapImageFilePath: bitmap != nil ? #"C:\Users\testuser\AppData\Local\Temp\CBA_bitmap_\#(dibSeq)"# : nil)
            dibSeq += 1
            dibMock.incoming = [OTIFrame(sequence: dibSeq, payloadType: 0x39, payload: announce).transferData()]
            try dibLink.pump()
            let reqs = dibMock.sent.compactMap { OTIFrame.decode($0) }.filter { $0.payloadType == 0x10 }
            if reqs.isEmpty { return 0 }
            let payloads: [Data] = bitmap != nil ? [primary, bitmap!] : [primary]
            var replies: [Data] = []
            for (idx, req) in reqs.enumerated() where idx < payloads.count {
                let p = req.payload
                let sessBE = (UInt32(p[1]) << 24) | (UInt32(p[2]) << 16) | (UInt32(p[3]) << 8) | UInt32(p[4])
                let fidBE = (UInt32(p[7]) << 24) | (UInt32(p[8]) << 16) | (UInt32(p[9]) << 8) | UInt32(p[10])
                dibSeq += 1
                replies.append(OTIFrame(sequence: dibSeq, payloadType: 0xA3,
                                        payload: winSubA3(fileID: fidBE, totalCount: 1, index: 1, data: payloads[idx])).transferData())
                dibSeq += 1
                replies.append(OTIFrame(sequence: dibSeq, payloadType: 0xA7,
                                        payload: winFinA7(sessionID: sessBE)).transferData())
            }
            dibMock.incoming = replies
            try dibLink.pump()
            return reqs.count
        }

        let dibReqCount1 = try deliverWinDIB(primary: encodedDIB1.dib, bitmap: encodedDIB1.bmp)
        let downloadsAfterDIB = (try? FileManager.default.contentsOfDirectory(atPath: dibDownloadsDir.path)) ?? []
        let winCleanupCmds = dibMock.sent.compactMap { OTIFrame.decode($0) }
            .filter { $0.payloadType == 0x39 && OTIBridge.command(from: $0.payload) == OTIBridge.deleteSrcTempFile }
            .compactMap { OTIBridge.deleteTempFilePath(from: $0.payload) }
        try assertTrue(dibReqCount1 == 1 && dibReceivedPNGs.count == 1
                       && OTIDIB.decodeToPNG(from: dibReceivedPNGs[0])?.canonicalDIB == encodedDIB1.dib
                       && downloadsAfterDIB.isEmpty && dibReceivedFiles.isEmpty
                       && winCleanupCmds.count == 2,
                       "Win->Mac CB_Format_DIB must pull primary once, clean up both peer temp files, and never write to downloadsDirectory")

        // Duplicate DIB from peer must be suppressed
        _ = try deliverWinDIB(primary: encodedDIB1.dib, bitmap: nil)
        try assertTrue(dibReceivedPNGs.count == 1, "Duplicate remote DIB must be suppressed")

        // Third-party sync tool materializing that exact image into a Mac PNG file must not bounce back
        try assertTrue(
            USBLink.isLocalClipboardSyncCachePath("/Users/testuser/Library/Caches/WeType/1700000000001.png")
            && USBLink.isLocalClipboardSyncCachePath("/Users/testuser/Library/Group Containers/com.tencent.wetype/clip.png")
            && USBLink.isLocalClipboardSyncCachePath("/var/folders/aa/bb/T/1700000000001.png")
            && !USBLink.isLocalClipboardSyncCachePath("/Users/testuser/Desktop/photo.png")
            && !USBLink.isLocalClipboardSyncCachePath("/Users/testuser/Downloads/1700000000001.png"),
            "isLocalClipboardSyncCachePath must match local sync-cache files without matching user folders")
        let macSyncEchoFile = loopDir.appendingPathComponent("sync-remote-echo.png")
        try dibReceivedPNGs[0].write(to: macSyncEchoFile)
        dibMock.sent.removeAll()
        let bouncedFile = try dibLink.sendClipboardFiles([macSyncEchoFile], suppressRemoteDIBEcho: true)
        try assertTrue(!bouncedFile && dibMock.sent.isEmpty,
                       "Local PNG file matching active remote DIB pixel hash must not bounce back as CB_Format_File")

        // 23d. Mac -> Win sendClipboardImage + 0x10 download pull + Cmd_Delete_Src_Temp_File + echo suppression
        let dibPNG2 = try makeAsymmetricPNG(
            topLeft: (255, 255, 0),
            topRight: (0, 255, 255),
            bottomLeft: (255, 0, 255),
            bottomRight: (0, 0, 0))
        guard let encodedDIB2 = OTIDIB.encode(from: dibPNG2) else {
            throw NSError(domain: "KMLinkSelfTest", code: 234, userInfo: [NSLocalizedDescriptionKey: "OTIDIB.encode 2 failed"])
        }
        dibMock.sent.removeAll()
        let sentDIB2 = try dibLink.sendClipboardImage(dibPNG2)
        let txDIBFrames = dibMock.sent.compactMap { OTIFrame.decode($0) }.filter { $0.payloadType == 0x39 }
        guard let txDIBInfo = txDIBFrames.first.flatMap({ OTIBridge.clipboardImage(from: $0.payload) }) else {
            throw NSError(domain: "KMLinkSelfTest", code: 235, userInfo: [NSLocalizedDescriptionKey: "sendClipboardImage did not emit valid CB_Format_DIB"])
        }
        let localDIBPath = OTIFileTransfer.decodeMacPeerPath(txDIBInfo.imageFilePath)
        let localBMPPath = OTIFileTransfer.decodeMacPeerPath(txDIBInfo.bitmapImageFilePath ?? "")
        let stagedDIBBytes = try Data(contentsOf: URL(fileURLWithPath: localDIBPath))
        let stagedBMPBytes = try Data(contentsOf: URL(fileURLWithPath: localBMPPath))
        try assertTrue(sentDIB2 && txDIBFrames.count == 1
                       && txDIBInfo.imageFilePath.hasPrefix("/\\")
                       && (txDIBInfo.bitmapImageFilePath?.hasPrefix("/\\") == true)
                       && stagedDIBBytes == encodedDIB2.dib && stagedBMPBytes == encodedDIB2.bmp,
                       "sendClipboardImage must emit OTi /\\ backslash paths and stage exact DIB + BMP files")

        // Windows converts '\' -> '/' (yielding //...) when pulling the staged DIB via little-endian 0x10
        dibMock.sent.removeAll()
        let winMappedPath = txDIBInfo.imageFilePath.replacingOccurrences(of: "\\", with: "/")
        let dibReqPathBytes = winMappedPath.data(using: .utf16LittleEndian)!
        var winPullReq = Data([0x10, 0x99, 0x00, 0x00, 0x00, 0x01, 0x00, 0x9A, 0x00, 0x00, 0x00])
        winPullReq.append(UInt8(dibReqPathBytes.count & 0xFF))
        winPullReq.append(UInt8(dibReqPathBytes.count >> 8))
        winPullReq.append(dibReqPathBytes)
        dibSeq += 1
        dibMock.incoming = [OTIFrame(sequence: dibSeq, payloadType: 0x10, payload: winPullReq).transferData()]
        try dibLink.pump()
        while try dibLink.stepOutgoingTransfer() {}
        let pulledFrames = decodeSentFrames(dibMock.sent)
        let pulledData = pulledFrames.filter { $0.payloadType == 0xA3 }
            .compactMap { OTIFileTransfer.parseFileData($0.payload)?.data }
            .reduce(Data(), +)
        try assertTrue(pulledFrames.map(\.payloadType) == [0xA1, 0xA3, 0x37, 0xA7]
                       && pulledData == encodedDIB2.dib,
                       "0x10 pull of staged DIB must stream exact CF_DIB bytes via 0xA1/0xA3/0x37/0xA7 (got=\(pulledFrames.map(\.payloadType)) bytes=\(pulledData.count))")

        // Windows Cmd_Delete_Src_Temp_File cleans up staged DIB file, but ignores unrelated files
        let innocentFile = loopDir.appendingPathComponent("do-not-delete.txt")
        try Data("keep".utf8).write(to: innocentFile)
        dibSeq += 1
        let delStaged = OTIFrame(sequence: dibSeq, payloadType: 0x39,
                                 payload: OTIXML.deleteSrcTempFilePayload(path: txDIBInfo.imageFilePath)).transferData()
        dibSeq += 1
        let delInnocent = OTIFrame(sequence: dibSeq, payloadType: 0x39,
                                   payload: OTIXML.deleteSrcTempFilePayload(path: OTIFileTransfer.encodeMacPeerPath(innocentFile.path))).transferData()
        dibMock.incoming = [delStaged, delInnocent]
        try dibLink.pump()
        try assertTrue(!FileManager.default.fileExists(atPath: localDIBPath)
                       && FileManager.default.fileExists(atPath: localBMPPath)
                       && FileManager.default.fileExists(atPath: innocentFile.path),
                       "Cmd_Delete_Src_Temp_File must only remove the named staged clipboard image file")

        // Local sync tool (e.g. WeType on Mac) bouncing our JUST-SENT Mac image onto
        // Mac pasteboard as a file-url must NOT overwrite Windows's CF_DIB clipboard!
        let localDIBEchoFile = loopDir.appendingPathComponent("reencoded-local-echo.png")
        try dibPNG2.write(to: localDIBEchoFile)
        dibMock.sent.removeAll()
        let bouncedLocalDIB = try dibLink.sendClipboardFiles([localDIBEchoFile], suppressRemoteDIBEcho: true)
        try assertTrue(!bouncedLocalDIB && dibMock.sent.isEmpty,
                       "Local PNG file matching recent local DIB pixel hash must not overwrite Windows CF_DIB with CB_Format_File")
        let cacheBounceFile = loopDir.appendingPathComponent("1700000000002.png")
        try dibPNG1.write(to: cacheBounceFile)
        dibMock.sent.removeAll()
        let bouncedCacheFile = try dibLink.sendClipboardFiles([cacheBounceFile], suppressRemoteDIBEcho: true)
        try assertTrue(!bouncedCacheFile && dibMock.sent.isEmpty,
                       "Local clipboard-sync cache PNG file must be skipped on automatic clipboard sync")

        // Peer bouncing the Mac-copied image back as DIB or PNG file must be ignored
        let countBeforeEcho2 = dibReceivedPNGs.count
        _ = try deliverWinDIB(primary: encodedDIB2.dib, bitmap: nil)
        try assertTrue(dibReceivedPNGs.count == countBeforeEcho2,
                       "Windows echoing our own Mac DIB back must be suppressed")

        dibMock.sent.removeAll()
        let bounceFileAnnounce = OTIXML.clipboardFilesPayload(files: [
            (path: #"C:\Temp\Bounce\copied.png"#, size: UInt64(dibPNG2.count), createdAt: now, modifiedAt: now)
        ])
        dibSeq += 1
        dibMock.incoming = [OTIFrame(sequence: dibSeq, payloadType: 0x39, payload: bounceFileAnnounce).transferData()]
        try dibLink.pump()
        if let bounceReq = dibMock.sent.compactMap({ OTIFrame.decode($0) }).first(where: { $0.payloadType == 0x10 }) {
            let p = bounceReq.payload
            let sessBE = (UInt32(p[1]) << 24) | (UInt32(p[2]) << 16) | (UInt32(p[3]) << 8) | UInt32(p[4])
            let fidBE = (UInt32(p[7]) << 24) | (UInt32(p[8]) << 16) | (UInt32(p[9]) << 8) | UInt32(p[10])
            dibSeq += 1
            let fA3 = OTIFrame(sequence: dibSeq, payloadType: 0xA3,
                               payload: winSubA3(fileID: fidBE, totalCount: 1, index: 1, data: dibPNG2)).transferData()
            dibSeq += 1
            let fA7 = OTIFrame(sequence: dibSeq, payloadType: 0xA7,
                               payload: winFinA7(sessionID: sessBE)).transferData()
            dibMock.incoming = [fA3, fA7]
            try dibLink.pump()
        }
        try assertTrue(dibReceivedFiles.isEmpty
                       && !FileManager.default.fileExists(atPath: dibDownloadsDir.appendingPathComponent("copied.png").path),
                       "Hop-0 CB_Format_File bounce of exact Mac PNG image must be suppressed")

        // 23e. ClipboardSync remote PNG pasteboard write markers & idempotency
        markerPB.clearContents()
        let imgProbe = NSPasteboardItem()
        imgProbe.setString("probe-img", forType: .string)
        if markerPB.writeObjects([imgProbe]) {
            let imgMsg = WireMessage(type: MessageType.clipboard.rawValue, png: dibPNG1)
            let wroteImg1 = ClipboardSync.writeRemoteMessage(imgMsg, to: markerPB)
            let ccAfterImg1 = markerPB.changeCount
            try assertTrue(wroteImg1
                           && markerPB.data(forType: .png) == dibPNG1
                           && (markerPB.types?.contains(.tiff) == true)
                           && (markerPB.types?.contains(ClipboardSync.autoGeneratedType) == true)
                           && (markerPB.types?.contains(ClipboardSync.remoteOriginType) == true),
                           "writeRemoteMessage(png) must write PNG + TIFF and attach AutoGenerated + remote markers")
            let wroteImg2 = ClipboardSync.writeRemoteMessage(imgMsg, to: markerPB)
            try assertTrue(!wroteImg2 && markerPB.changeCount == ccAfterImg1,
                           "writeRemoteMessage(png) must be idempotent and not bump changeCount for identical PNG")

            // WeChat chat-bubble image copy (file-url + tiff + WeChat_RichEdit_Format) must capture as image, not filePaths
            let chatImgFile = loopDir.appendingPathComponent("chat-bubble-copy.png")
            try dibPNG2.write(to: chatImgFile)
            markerPB.clearContents()
            _ = markerPB.writeObjects([chatImgFile as NSURL])
            markerPB.addTypes([.tiff, ClipboardSync.weChatRichEditType], owner: nil)
            markerPB.setData(NSImage(data: dibPNG2)?.tiffRepresentation ?? Data([1, 2, 3]), forType: .tiff)
            markerPB.setData(Data([1]), forType: ClipboardSync.weChatRichEditType)
            let capturedChatImg = ClipboardSync.capture(from: markerPB)
            try assertTrue(capturedChatImg?.filePaths == nil && capturedChatImg?.png == dibPNG2,
                           "WeChat chat-bubble static image copy must capture as PNG image for CB_Format_DIB")

            // Ordinary Finder copy of the same PNG (without WeChat_RichEdit_Format) must keep filePaths
            markerPB.clearContents()
            _ = markerPB.writeObjects([chatImgFile as NSURL])
            let capturedFinderPNG = ClipboardSync.capture(from: markerPB)
            try assertTrue(capturedFinderPNG?.filePaths == [chatImgFile.path] && capturedFinderPNG?.png == nil,
                           "Finder copy of PNG file must still capture as filePaths for CB_Format_File")
        }

        dibLink.stop()
        try assertTrue(!FileManager.default.fileExists(atPath: localBMPPath),
                       "USBLink.stop() must remove remaining staged clipboard DIB cache files")
        print("PASS: Bidirectional CB_Format_DIB image clipboard & echo guards")

        // 24. Received-file folder settings & safe retention cleanup
        try assertTrue(
            AppSettings.ReceiveFolderLocation.caches.directoryURL.path.hasSuffix("/KMLink/ReceivedFiles")
            && AppSettings.ReceiveFolderLocation.downloads.directoryURL.path.hasSuffix("/KMLink")
            && AppSettings.ReceiveAutoCleanRetention.off.maxAgeSeconds == nil
            && AppSettings.ReceiveAutoCleanRetention.hours24.maxAgeSeconds == 24 * 3600
            && AppSettings.ReceiveAutoCleanRetention.days7.maxAgeSeconds == 7 * 24 * 3600
            && AppSettings.ReceiveAutoCleanRetention.days30.maxAgeSeconds == 30 * 24 * 3600,
            "ReceiveFolderLocation and ReceiveAutoCleanRetention definitions must match expected paths and durations")

        let cleanDir = loopDir.appendingPathComponent("received-clean-test", isDirectory: true)
        try FileManager.default.createDirectory(at: cleanDir, withIntermediateDirectories: true)
        let refNow = Date()
        let oldWindowsDate = Date(timeIntervalSince1970: 1_577_836_800) // 2020-01-01

        let freshBackdated = cleanDir.appendingPathComponent("fresh-old-mtime.pdf")
        let expiredFile = cleanDir.appendingPathComponent("expired-report.pdf")
        let protectedExpired = cleanDir.appendingPathComponent("still-on-clipboard.pdf")
        let activePart = cleanDir.appendingPathComponent("downloading.bin.part")
        let hiddenMeta = cleanDir.appendingPathComponent(".DS_Store")

        try Data(repeating: 0x41, count: 100).write(to: freshBackdated)
        try FileManager.default.setAttributes([.creationDate: oldWindowsDate, .modificationDate: oldWindowsDate],
                                              ofItemAtPath: freshBackdated.path)
        ReceivedFileCleanup.stampReceivedTimestamp(at: freshBackdated, date: refNow.addingTimeInterval(-300))

        try Data(repeating: 0x42, count: 250).write(to: expiredFile)
        ReceivedFileCleanup.stampReceivedTimestamp(at: expiredFile, date: refNow.addingTimeInterval(-(25 * 3600)))

        try Data(repeating: 0x43, count: 300).write(to: protectedExpired)
        ReceivedFileCleanup.stampReceivedTimestamp(at: protectedExpired, date: refNow.addingTimeInterval(-(48 * 3600)))

        try Data(repeating: 0x44, count: 500).write(to: activePart)
        try Data(repeating: 0x45, count: 64).write(to: hiddenMeta)

        let statsBefore = ReceivedFileCleanup.folderStats(in: cleanDir)
        try assertTrue(statsBefore.fileCount == 3 && statsBefore.totalBytes == 650,
                       "folderStats must count only completed regular visible files (got=\(statsBefore))")

        let autoResult = ReceivedFileCleanup.clean(
            directory: cleanDir,
            maxAge: 24 * 3600,
            now: refNow,
            protectedPaths: [protectedExpired.standardizedFileURL.path])
        try assertTrue(autoResult.removedCount == 1 && autoResult.removedBytes == 250 && autoResult.skippedProtectedCount == 1
                       && FileManager.default.fileExists(atPath: freshBackdated.path)
                       && !FileManager.default.fileExists(atPath: expiredFile.path)
                       && FileManager.default.fileExists(atPath: protectedExpired.path)
                       && FileManager.default.fileExists(atPath: activePart.path)
                       && FileManager.default.fileExists(atPath: hiddenMeta.path),
                       "Auto-clean must honor receivedAt xattr (not old Windows mtime), delete expired files, and preserve clipboard/.part/hidden files")

        let manualResult = ReceivedFileCleanup.clean(
            directory: cleanDir,
            maxAge: nil,
            now: refNow,
            protectedPaths: [protectedExpired.standardizedFileURL.path])
        let statsAfterManual = ReceivedFileCleanup.folderStats(in: cleanDir)
        try assertTrue(manualResult.removedCount == 1 && manualResult.removedBytes == 100 && manualResult.skippedProtectedCount == 1
                       && !FileManager.default.fileExists(atPath: freshBackdated.path)
                       && FileManager.default.fileExists(atPath: protectedExpired.path)
                       && FileManager.default.fileExists(atPath: activePart.path)
                       && statsAfterManual.fileCount == 1 && statsAfterManual.totalBytes == 300,
                       "Manual Clean Now must remove non-protected files while preserving clipboard and active .part downloads")

        // Custom-folder safety: onlyTaggedFiles=true must never count or delete unrelated user files
        let customDir = loopDir.appendingPathComponent("custom-user-folder", isDirectory: true)
        try FileManager.default.createDirectory(at: customDir, withIntermediateDirectories: true)
        let userPersonalDoc = customDir.appendingPathComponent("personal-notes.txt")
        let kmTaggedExpired = customDir.appendingPathComponent("from-windows-old.pdf")
        let kmTaggedFresh = customDir.appendingPathComponent("from-windows-new.pdf")
        try Data(repeating: 0x50, count: 400).write(to: userPersonalDoc)
        try FileManager.default.setAttributes([.creationDate: oldWindowsDate, .modificationDate: oldWindowsDate],
                                              ofItemAtPath: userPersonalDoc.path)
        try Data(repeating: 0x51, count: 150).write(to: kmTaggedExpired)
        ReceivedFileCleanup.stampReceivedTimestamp(at: kmTaggedExpired, date: refNow.addingTimeInterval(-(30 * 3600)))
        try Data(repeating: 0x52, count: 180).write(to: kmTaggedFresh)
        ReceivedFileCleanup.stampReceivedTimestamp(at: kmTaggedFresh, date: refNow.addingTimeInterval(-60))

        let customStats = ReceivedFileCleanup.folderStats(in: customDir, onlyTaggedFiles: true)
        try assertTrue(customStats.fileCount == 2 && customStats.totalBytes == 330,
                       "Custom folder stats must ignore untagged user files (got=\(customStats))")
        let customAuto = ReceivedFileCleanup.clean(
            directory: customDir, maxAge: 24 * 3600, now: refNow, onlyTaggedFiles: true)
        try assertTrue(customAuto.removedCount == 1
                       && FileManager.default.fileExists(atPath: userPersonalDoc.path)
                       && !FileManager.default.fileExists(atPath: kmTaggedExpired.path)
                       && FileManager.default.fileExists(atPath: kmTaggedFresh.path),
                       "Custom folder auto-clean must never delete untagged user files")
        let customManual = ReceivedFileCleanup.clean(
            directory: customDir, maxAge: nil, now: refNow, onlyTaggedFiles: true)
        try assertTrue(customManual.removedCount == 1
                       && FileManager.default.fileExists(atPath: userPersonalDoc.path)
                       && !FileManager.default.fileExists(atPath: kmTaggedFresh.path),
                       "Custom folder manual Clean Now must only delete KMLink-tagged files")
        print("PASS: Received-file folder settings & safe retention cleanup")

        print("ALL SELFTESTS PASSED")
        return 0
    } catch {
        print("FAIL: \(error.localizedDescription)")
        return 1
    }
}



// MARK: - HID injection probe (--hidtest)
//
// Sends a short burst of relative mouse reports through the bridge without any
// KM handshake. If the other machine's pointer moves, hardware HID injection
// works on its own and the KM XML is only needed for mode hand-off.
private func runHIDTest() -> Int32 {
    let transport = SCSITaskTransport()
    defer { transport.close() }
    do {
        try transport.open()
        let session = OTISession(transport: transport)
        try session.sendLoginCommand(name: Host.current().localizedName ?? "kmlink")
        print("HIDTEST: connected, moving the other machine's pointer 30 x +6 px")
        var ok = 0
        for i in 1...30 {
            var pkt = [UInt8](repeating: 0, count: 12)
            pkt[0] = 0
            pkt[1] = 6
            pkt[2] = 0
            pkt[3] = 0
            do {
                try transport.sendHID(kind: 0x33, data12: pkt)
                ok += 1
            } catch {
                print("HIDTEST: report \(i) failed: \(error)")
            }
            usleep(12_000)
        }
        print("HIDTEST: \(ok)/30 reports accepted")
        return ok > 0 ? 0 : 1
    } catch {
        print("HIDTEST: setup failed: \(error)")
        return 2
    }
}

// MARK: - Switch-command send probe (--switchtest)
//
// Exercises the real 0x39 KM switch frame through SCSITaskTransport so we can
// verify the write path without moving a physical mouse.
private func runSwitchTest() -> Int32 {
    let transport = SCSITaskTransport()
    defer { transport.close() }
    do {
        try transport.open()
        let session = OTISession(transport: transport)
        try session.sendLoginCommand(name: Host.current().localizedName ?? "kmlink")
        print("SWITCHTEST: connected, sending 5 switch frames")
        var ok = 0
        for i in 1...5 {
            let payload = OTIXML.switchToRemotePayload(direction: 1, x: 0, y: 400,
                                                       width: 1512, height: 982)
            let frame = OTIFrame(sequence: UInt32(i), payloadType: 0x39, payload: payload)
            let started = Date()
            do {
                try transport.send(frame: frame.transferData())
                let ms = Int(Date().timeIntervalSince(started) * 1000)
                print("SWITCHTEST: frame \(i) OK (\(frame.payloadLength) B payload, \(ms) ms)")
                ok += 1
            } catch {
                print("SWITCHTEST: frame \(i) FAILED \(error)")
            }
            _ = try? transport.pollStatus()
            usleep(150_000)
        }
        print("SWITCHTEST: \(ok)/5 accepted")
        return ok == 5 ? 0 : 1
    } catch {
        print("SWITCHTEST: setup failed: \(error)")
        return 2
    }
}

// MARK: - Live USB Probe (--usbprobe)

private func runUSBProbe() -> Int32 {
    let transport = SCSITaskTransport()
    defer { transport.close() }
    do {
        print("USBPROBE: opening IOCompactDiscServices via SCSITaskLib (native arm64)...")
        try transport.open()
        print("USBPROBE: open + handshake OK")

        let st = try transport.pollStatus()
        let hex = st.map { String(format: "%02x", $0) }.joined(separator: " ")
        print("USBPROBE: D8 00 03 status = [\(hex)]")

        if st.first == 0x05, st.count >= 3, st[2] > 0 {
            print("USBPROBE: RX pending (\(st[2]) blocks), draining...")
            while let raw = try transport.readFrame() {
                if let frame = OTIFrame.decode(raw) {
                    let cmd = frame.payloadType == 0x39 ? (OTIBridge.command(from: frame.payload) ?? "xml") : "bin"
                    print(String(format: "USBPROBE: RX frame seq=%u type=0x%02x len=%d cmd=%@",
                                 frame.sequence, frame.payloadType, frame.payload.count, cmd))
                } else {
                    print("USBPROBE: RX raw block (\(raw.count) bytes)")
                }
            }
        }

        if st.first == 0x07 || st.first == 0x05 {
            let session = OTISession(transport: transport)
            if CommandLine.arguments.contains("--probe-login") {
                let modeArg = CommandLine.arguments.first(where: { $0.hasPrefix("--mode=") }) ?? "--mode=a1"
                let mode = String(modeArg.dropFirst("--mode=".count))
                let localName = ProcessInfo.processInfo.hostName
                let cleanName = localName.hasSuffix(".local") ? String(localName.dropLast(6)) : localName
                try session.sendLoginCommand(name: cleanName)
                print("PROBE: TX 0x01 LoginCommand (\(cleanName))")
                let start = Date()
                var sentReply = false
                var testedStatus = false
                while Date().timeIntervalSince(start) < 13.5 {
                    let s = try transport.pollStatus()
                    if s.first == 0x04 {
                        let sHex = s.map { String(format: "%02x", $0) }.joined(separator: " ")
                        print(String(format: "PROBE [%.2fs]: POLL RESET status=[%@]", Date().timeIntervalSince(start), sHex))
                    }
                    while let raw = try transport.readFrame() {
                        if let f = OTIFrame.decode(raw) {
                            print(String(format: "PROBE [%.2fs]: RX type=0x%02x len=%d", Date().timeIntervalSince(start), f.payloadType, f.payload.count))
                            if f.payloadType == 0xAD {
                                print("PROBE RX 0xAD hex=" + f.payload.map { String(format: "%02x", $0) }.joined())
                            }
                            if f.payloadType == 0x01 && !sentReply {
                                sentReply = true
                                if mode != "none" {
                                    var a1 = OTIXML.loginResponsePayload(requestCommand: 0x01, requestResult: 0x00, osVersion: 0x28)
                                    if mode.contains("len10") {
                                        a1[20] = 0x0a
                                    }
                                    if mode.contains("34b") {
                                        a1 = Data(a1.prefix(34))
                                        a1[20] = 0x0a
                                    }
                                    try session.sendFrame(payloadType: 0xA1, payload: a1)
                                    print("PROBE: TX 0xA1 (\(a1.count)B extraLen=\(a1[20]))")
                                } else {
                                    print("PROBE: mode=none (skipping 0xA1/0xAD/0xA4)")
                                }
                                if mode.contains("+ad") {
                                    let fm = FileManager.default
                                    let home = fm.homeDirectoryForCurrentUser.path
                                    if mode.contains("be_len1") || mode.contains("be_misc") || mode.contains("le_misc") {
                                        var items: [(UInt32, String)] = [
                                            (0x0000_F00F, "\(home)/Desktop"),
                                            (0x0100_F00F, "\(home)/Documents"),
                                            (0x0300_F00F, "\(home)/Music"),
                                            (0x0400_F00F, "\(home)/Pictures"),
                                        ]
                                        if mode.contains("misc") {
                                            let miscPath = "/tmp/GSMiscInfo.dat"
                                            let minimalMisc = "<OTiMiscInfo><OSVer>40</OSVer><Theme>light</Theme></OTiMiscInfo>"
                                            try? minimalMisc.write(toFile: miscPath, atomically: true, encoding: .utf8)
                                            items.append((0x0200_F00F, miscPath))
                                        }
                                        var sub = Data()
                                        let useLE = mode.contains("le_misc")
                                        for (tag, p) in items {
                                            var t = useLE ? tag.bigEndian : tag.littleEndian
                                            sub.append(Data(bytes: &t, count: 4))
                                            var uni: Data
                                            if useLE {
                                                uni = p.precomposedStringWithCanonicalMapping.data(using: .utf16LittleEndian) ?? Data()
                                                uni.append(contentsOf: [0x00, 0x00])
                                            } else {
                                                uni = OTIXML.otiUnicodeBigEndianData(p)
                                            }
                                            var ulen = useLE ? UInt32(uni.count).littleEndian : UInt32(uni.count).bigEndian
                                            sub.append(Data(bytes: &ulen, count: 4))
                                            sub.append(uni)
                                        }
                                        var ad = Data([0xAD])
                                        let lenVal = mode.contains("exact") ? UInt32(sub.count) : UInt32(sub.count + 1)
                                        var subLen = lenVal.littleEndian
                                        ad.append(Data(bytes: &subLen, count: 4))
                                        ad.append(UInt8(items.count))
                                        ad.append(sub)
                                        try session.sendFrame(payloadType: 0xAD, payload: ad)
                                        print("PROBE: TX custom 0xAD mode=\(mode) len=\(ad.count) subLen=\(lenVal)")
                                    } else {
                                        try session.sendDomainFolders(desktop: "\(home)/Desktop", documents: "\(home)/Documents", music: "\(home)/Music", pictures: "\(home)/Pictures")
                                        print("PROBE: TX 0xAD")
                                    }
                                }
                                if mode.contains("+a4") {
                                    let rootName = FileManager.default.displayName(atPath: "/")
                                    try session.sendDriveInfo(volumes: [(name: rootName, path: "/", type: 0x14)])
                                    print("PROBE: TX 0xA4")
                                }
                            }
                            if f.payloadType == 0x39, let cmd = OTIBridge.command(from: f.payload) {
                                print(String(format: "PROBE [%.2fs]: RX XML cmd=%@", Date().timeIntervalSince(start), cmd))
                                if cmd == OTIBridge.switchAcknowledge {
                                    try? session.sendSwitchToLocal()
                                    print(String(format: "PROBE [%.2fs]: GOT SWITCH ACK! TX switchToLocal", Date().timeIntervalSince(start)))
                                }
                            }
                        }
                    }
                    if !testedStatus && sentReply && Date().timeIntervalSince(start) > 2.5 {
                        testedStatus = true
                        if CommandLine.arguments.contains("--test-switch") {
                            try session.sendSwitchToRemote(direction: 1, x: 0, y: 400, width: 1512, height: 982)
                            print(String(format: "PROBE [%.2fs]: TX switchToRemote OK", Date().timeIntervalSince(start)))
                        } else {
                            try session.sendFrame(payloadType: 0x39, payload: OTIXML.replayBridgeBlockStatusPayload(blocked: false))
                            print(String(format: "PROBE [%.2fs]: TX blockStatus OK", Date().timeIntervalSince(start)))
                        }
                    }
                    usleep(100_000)
                }
                print("PROBE: finished cleanly (mode=\(mode))")
                return 0
            }
            try session.login()
            print("USBPROBE: A1 login frame TX OK")
            if CommandLine.arguments.contains("--send-clipboard") {
                try session.sendClipboard("KMLink arm64 native USB probe")
                print("USBPROBE: clipboard TX OK")
            }
        } else {
            print(String(format: "USBPROBE: bridge local open OK, remote host status=0x%02x (Windows GO! Bridge offline)", st.first ?? 0))
        }
        return 0
    } catch {
        print("USBPROBE FAIL: \(error)")
        return 1
    }
}

// MARK: - Entry

if CommandLine.arguments.contains("--selftest") {
    exit(runSelfTest())
}

if CommandLine.arguments.contains("--pintest") {
    let union = KMEngine.cgScreenUnion()
    print("screen union:", union)
    for dir in 1...2 {
        let pin = KMEngine.pinTargetPoint(at: CGPoint(x: union.minX, y: union.height / 2), direction: dir)
        CGWarpMouseCursorPosition(pin)
        usleep(120_000)
        let now = CGEvent(source: nil)?.location ?? .zero
        print("dir=\(dir) pin=\(pin) cursorAfterWarp=\(now)")
    }
    exit(0)
}

if CommandLine.arguments.contains("--hidtest") {
    exit(runHIDTest())
}

if CommandLine.arguments.contains("--switchtest") {
    exit(runSwitchTest())
}

if CommandLine.arguments.contains("--usbprobe") {
    exit(runUSBProbe())
}

if CommandLine.arguments.contains("--kmcheck") {
    let engine = KMEngine()
    var status = ""
    engine.onStatus = { text in status = text; print("KM \(text)") }
    print("AX \(KMEngine.hasAccessibility())")
    engine.start()
    RunLoop.current.run(until: Date().addingTimeInterval(1))
    engine.stop()
    exit(status.contains("active") ? 0 : 1)
}

private func renderViewToPNG(_ view: NSView, background: NSColor, output: String) {
    view.appearance = NSAppearance(named: .aqua)
    view.wantsLayer = true
    view.layer?.backgroundColor = background.cgColor
    view.layoutSubtreeIfNeeded()
    guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
    NSGraphicsContext.saveGraphicsState()
    if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
        NSGraphicsContext.current = ctx
        background.setFill()
        view.bounds.fill()
    }
    NSGraphicsContext.restoreGraphicsState()
    view.cacheDisplay(in: view.bounds, to: rep)
    if let png = rep.representation(using: .png, properties: [:]) {
        try? png.write(to: URL(fileURLWithPath: output))
        print("rendered \(output) \(Int(view.bounds.width))x\(Int(view.bounds.height))")
    }
}

if let index = CommandLine.arguments.firstIndex(of: "--render-settings"),
   index + 1 < CommandLine.arguments.count {
    let output = CommandLine.arguments[index + 1]
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    app.appearance = NSAppearance(named: .aqua)
    let model = AppModel(previewMode: true)
    let controller = SettingsWindowController(model: model)
    if let window = controller.window, let view = window.contentView {
        window.appearance = NSAppearance(named: .aqua)
        window.backgroundColor = .windowBackgroundColor
        renderViewToPNG(view, background: .windowBackgroundColor, output: output)
    }
    exit(0)
}

if let index = CommandLine.arguments.firstIndex(of: "--render"),
   index + 1 < CommandLine.arguments.count {
    let output = CommandLine.arguments[index + 1]
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    app.appearance = NSAppearance(named: .aqua)
    let model = AppModel(previewMode: true)
    let controller = MainViewController(model: model)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 640),
                          styleMask: [.titled], backing: .buffered, defer: false)
    window.appearance = NSAppearance(named: .aqua)
    window.backgroundColor = .windowBackgroundColor
    window.contentViewController = controller
    controller.view.frame = NSRect(x: 0, y: 0, width: 560, height: 640)
    controller.refresh()
    renderViewToPNG(controller.view, background: .windowBackgroundColor, output: output)
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
