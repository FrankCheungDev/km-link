// OTIBridge.swift
// Translation between OTi uPipe XML and app-level events.

import CoreGraphics
import Foundation
import ImageIO

public struct KMSwitchMoveOutInfo: Equatable {
    public var moveOutX: Int
    public var moveOutY: Int
    public var remoteWidth: Int
    public var remoteHeight: Int
    public var direction: Int
}

public struct KMSwitchMoveInInfo: Equatable {
    public var direction: Int
    public var moveInX: Int
    public var moveInY: Int
}

public struct ClipboardImageInfo: Equatable {
    public var formatType: String
    public var imageFilePath: String
    public var bitmapImageFilePath: String?
}

/// Converts between macOS image payloads (PNG/TIFF/etc.) and Windows `CF_DIB` / BMP
/// byte streams used by OTi `CB_Format_DIB` clipboard transfers.
public enum OTIDIB {
    public struct EncodedImage {
        public let dib: Data
        public let bmp: Data
        public let width: Int
        public let height: Int
    }

    public struct DecodedImage {
        public let png: Data
        public let canonicalDIB: Data
        public let width: Int
        public let height: Int
    }

    /// Encodes a macOS image (PNG, TIFF, JPEG, BMP, etc.) into both a raw Windows
    /// 24-bit bottom-up `CF_DIB` (`BITMAPINFOHEADER` + BGR pixels) and a complete
    /// Windows `.bmp` (`BITMAPFILEHEADER` + DIB).
    public static func encode(from imageData: Data) -> EncodedImage? {
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        return encode(cgImage: cgImage)
    }

    public static func encode(cgImage: CGImage) -> EncodedImage? {
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0, width <= 8192, height <= 8192, width * height <= 33_554_432 else {
            return nil
        }
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let srcBytesPerRow = width * 4
        var rgba = [UInt8](repeating: 255, count: srcBytesPerRow * height)
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue
        let drew: Bool = rgba.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(data: base,
                                      width: width,
                                      height: height,
                                      bitsPerComponent: 8,
                                      bytesPerRow: srcBytesPerRow,
                                      space: colorSpace,
                                      bitmapInfo: bitmapInfo) else {
                return false
            }
            ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drew else { return nil }

        let dibStride = ((width * 3) + 3) & ~3
        let imageByteCount = dibStride * height
        var dib = Data(count: 40 + imageByteCount)
        dib.withUnsafeMutableBytes { raw in
            guard let dst = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            writeU32LE(dst, 0, 40) // biSize (BITMAPINFOHEADER)
            writeU32LE(dst, 4, UInt32(bitPattern: Int32(width)))
            writeU32LE(dst, 8, UInt32(bitPattern: Int32(height))) // positive = bottom-up
            writeU16LE(dst, 12, 1) // biPlanes
            writeU16LE(dst, 14, 24) // biBitCount
            writeU32LE(dst, 16, 0) // biCompression (BI_RGB)
            writeU32LE(dst, 20, UInt32(imageByteCount))
            writeU32LE(dst, 24, 3780) // ~96 DPI
            writeU32LE(dst, 28, 3780)
            writeU32LE(dst, 32, 0)
            writeU32LE(dst, 36, 0)

            for dibRow in 0..<height {
                let srcRow = height - 1 - dibRow
                let srcRowStart = srcRow * srcBytesPerRow
                let dstRowStart = 40 + dibRow * dibStride
                for x in 0..<width {
                    let s = srcRowStart + x * 4
                    let d = dstRowStart + x * 3
                    dst[d] = rgba[s + 2]     // B
                    dst[d + 1] = rgba[s + 1] // G
                    dst[d + 2] = rgba[s]     // R
                }
            }
        }

        var bmp = Data(count: 14)
        bmp.withUnsafeMutableBytes { raw in
            guard let p = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            p[0] = 0x42 // 'B'
            p[1] = 0x4D // 'M'
            writeU32LE(p, 2, UInt32(14 + dib.count))
            writeU32LE(p, 6, 0)
            writeU32LE(p, 10, 54) // 14 + 40
        }
        bmp.append(dib)
        return EncodedImage(dib: dib, bmp: bmp, width: width, height: height)
    }

    /// Wraps a raw Windows `CF_DIB` (`BITMAPINFOHEADER` / V4 / V5 + pixels) with a
    /// 14-byte `BITMAPFILEHEADER` so ImageIO can decode it as a standard BMP.
    public static func wrapRawDIBAsBMP(_ raw: Data) -> Data? {
        guard raw.count >= 40 else { return nil }
        let bytes = [UInt8](raw.prefix(40))
        let headerSize = Int(u32le(bytes, 0))
        guard [40, 52, 56, 108, 124].contains(headerSize), headerSize <= raw.count else {
            return nil
        }
        let width = Int32(bitPattern: u32le(bytes, 4))
        let height = Int32(bitPattern: u32le(bytes, 8))
        let planes = u16le(bytes, 12)
        let bitCount = u16le(bytes, 14)
        let compression = u32le(bytes, 16)
        let clrUsed = u32le(bytes, 32)
        guard width > 0, width <= 16384, height != 0, abs(height) <= 16384, planes == 1 else {
            return nil
        }

        var colorTableBytes = 0
        if headerSize == 40 {
            if clrUsed > 0 {
                colorTableBytes = Int(clrUsed) * 4
            } else if bitCount <= 8 {
                colorTableBytes = (1 << Int(bitCount)) * 4
            } else if compression == 3 {
                colorTableBytes = 12 // BI_BITFIELDS (3 masks)
            } else if compression == 6 {
                colorTableBytes = 16 // BI_ALPHABITFIELDS (4 masks)
            }
        } else {
            if clrUsed > 0 {
                colorTableBytes = Int(clrUsed) * 4
            } else if bitCount <= 8 {
                colorTableBytes = (1 << Int(bitCount)) * 4
            }
        }
        let pixelOffset = 14 + headerSize + colorTableBytes
        guard pixelOffset <= 14 + raw.count else { return nil }

        var bmp = Data(count: 14)
        bmp.withUnsafeMutableBytes { ptr in
            guard let p = ptr.bindMemory(to: UInt8.self).baseAddress else { return }
            p[0] = 0x42
            p[1] = 0x4D
            writeU32LE(p, 2, UInt32(14 + raw.count))
            writeU32LE(p, 6, 0)
            writeU32LE(p, 10, UInt32(pixelOffset))
        }
        bmp.append(raw)
        return bmp
    }

    /// Decodes a Windows `CB_Format_DIB` file (BMP, raw `CF_DIB`, PNG, JPEG, or TIFF)
    /// into PNG bytes plus a canonical 24-bit DIB for deterministic pixel hashing.
    public static func decodeToPNG(from raw: Data) -> DecodedImage? {
        guard raw.count >= 8 else { return nil }
        let candidate: Data
        if raw.starts(with: [0x42, 0x4D])
            || raw.starts(with: [0x89, 0x50, 0x4E, 0x47])
            || raw.starts(with: [0xFF, 0xD8, 0xFF])
            || raw.starts(with: [0x49, 0x49, 0x2A, 0x00])
            || raw.starts(with: [0x4D, 0x4D, 0x00, 0x2A])
            || raw.starts(with: [0x47, 0x49, 0x46, 0x38]) {
            candidate = raw
        } else if let wrapped = wrapRawDIBAsBMP(raw) {
            candidate = wrapped
        } else {
            candidate = raw
        }
        guard let source = CGImageSourceCreateWithData(candidate as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let encoded = encode(cgImage: cgImage) else {
            return nil
        }
        let pngData: Data
        if raw.starts(with: [0x89, 0x50, 0x4E, 0x47]) {
            pngData = raw
        } else {
            let out = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, "public.png" as CFString, 1, nil) else {
                return nil
            }
            CGImageDestinationAddImage(dest, cgImage, nil)
            guard CGImageDestinationFinalize(dest) else { return nil }
            pngData = out as Data
        }
        return DecodedImage(png: pngData, canonicalDIB: encoded.dib, width: encoded.width, height: encoded.height)
    }

    private static func u16le(_ b: [UInt8], _ o: Int) -> UInt16 {
        UInt16(b[o]) | (UInt16(b[o + 1]) << 8)
    }

    private static func u32le(_ b: [UInt8], _ o: Int) -> UInt32 {
        UInt32(b[o]) | (UInt32(b[o + 1]) << 8) | (UInt32(b[o + 2]) << 16) | (UInt32(b[o + 3]) << 24)
    }

    private static func writeU16LE(_ p: UnsafeMutablePointer<UInt8>, _ o: Int, _ v: UInt16) {
        p[o] = UInt8(v & 0xFF)
        p[o + 1] = UInt8((v >> 8) & 0xFF)
    }

    private static func writeU32LE(_ p: UnsafeMutablePointer<UInt8>, _ o: Int, _ v: UInt32) {
        p[o] = UInt8(v & 0xFF)
        p[o + 1] = UInt8((v >> 8) & 0xFF)
        p[o + 2] = UInt8((v >> 16) & 0xFF)
        p[o + 3] = UInt8((v >> 24) & 0xFF)
    }
}

public enum OTIBridge {
    public static let clipboardCommand = "Cmd_Transfer_Clipboard"
    public static let switchToRemote = "Cmd_Notify_KM_Switch_To_Remote"
    public static let switchToLocal = "Cmd_Notify_KM_Switch_To_Local"
    public static let notifySwitchBack = "Cmd_Notify_Remote_To_Switch_Back"
    public static let forceSwitchLocal = "Cmd_Force_Remote_To_Switch_Local"
    public static let switchAcknowledge = "Cmd_Get_KM_Switch_Acknowlege"
    public static let postRemoteScreenInfo = "Cmd_Post_Remote_Screen_Info"
    public static let postRemoteKMPreference = "Cmd_Post_Remote_KM_Preference_Setup_Info"
    public static let getRemoteDraggingInfo = "Cmd_Get_Remote_Dragging_Info"
    public static let dragFileIsBeginning = "Cmd_Drag_File_Is_Beginning"
    public static let lateSendDropData = "Cmd_Late_Send_Drop_Data"
    public static let deleteSrcTempFile = "Cmd_Delete_Src_Temp_File"

    /// Extract text from a clipboard payload containing
    /// <CP_Content>UTF-16LE hex</CP_Content>.
    public static func clipboardText(from payload: Data) -> String? {
        guard let xml = String(data: payload, encoding: .utf8) else { return nil }
        // The two implementations use different tag names for the payload:
        // the Mac side sends `CP_Content` with `CB_Format_Text`, while Windows
        // sends `CP_Content_Text` (and sometimes `HTML Format`) — only handling
        // the first one made Windows -> Mac silently drop every clipboard.
        let candidates = ["CP_Content", "CP_Content_Text", "CP_Content_UnicodeText"]
        for name in candidates {
            guard let raw = tagValue(name, in: xml)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else { continue }
            if let text = decodeClipboardPayload(raw), !text.isEmpty { return text }
        }
        return nil
    }

    /// Extract image file paths from a `CB_Format_DIB` clipboard payload containing
    /// `<CP_Content_ImageFile>` (and optionally `<CP_Content_Bitmap_ImageFile>`).
    public static func clipboardImage(from payload: Data) -> ClipboardImageInfo? {
        guard let xml = String(data: payload, encoding: .utf8),
              let format = tagValue("CB_Format_Type", in: xml)?.trimmingCharacters(in: .whitespacesAndNewlines),
              format == "CB_Format_DIB" else { return nil }
        let imagePath = tagValue("CP_Content_ImageFile", in: xml)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : decodeClipboardPayload($0) }
        let bitmapPath = tagValue("CP_Content_Bitmap_ImageFile", in: xml)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : decodeClipboardPayload($0) }
        guard let primary = imagePath ?? bitmapPath, !primary.isEmpty else { return nil }
        let secondary = (imagePath != nil) ? bitmapPath : nil
        return ClipboardImageInfo(formatType: format, imageFilePath: primary, bitmapImageFilePath: secondary)
    }

    /// Extract the temporary file path from a `Cmd_Delete_Src_Temp_File` payload.
    public static func deleteTempFilePath(from payload: Data) -> String? {
        guard let xml = String(data: payload, encoding: .utf8),
              let raw = tagValue("Param_Temp_File_Path_Unicode", in: xml)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        return decodeClipboardPayload(raw)
    }

    /// Decodes the hex payload used by both sides: UTF-16LE with a trailing
    /// `0000`, falling back to UTF-8 for callers that send raw bytes.
    private static func decodeClipboardPayload(_ raw: String) -> String? {
        let hex = raw.filter { !$0.isWhitespace }
        if hex.count >= 2, hex.count % 2 == 0, hex.allSatisfy({ $0.isHexDigit }) {
            var bytes = [UInt8]()
            bytes.reserveCapacity(hex.count / 2)
            var index = hex.startIndex
            while index < hex.endIndex {
                let next = hex.index(index, offsetBy: 2)
                guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
                bytes.append(byte)
                index = next
            }
            while bytes.count >= 2 && bytes[bytes.count - 1] == 0 && bytes[bytes.count - 2] == 0 {
                bytes.removeLast(2)
            }
            guard !bytes.isEmpty else { return nil }
            if let text = String(data: Data(bytes), encoding: .utf16LittleEndian), !text.isEmpty {
                return text
            }
            return String(data: Data(bytes), encoding: .utf8)
        }
        // Not hex: the tag already carried plain text.
        return raw
    }

    /// Extract <NP_Cmd>...</NP_Cmd> from a uPipe XML payload.
    public static func command(from payload: Data) -> String? {
        guard let xml = String(data: payload, encoding: .utf8) else { return nil }
        return tagValue("NP_Cmd", in: xml)
    }

    /// Parse <Param_Move_Out_Info> fields from Cmd_Notify_KM_Switch_To_Remote.
    ///
    /// The same structure arrives escaped zero, one or two times depending on
    /// which side built it (`<Param_Move_Out_Info>` is placed inside
    /// `ExtraXmlParam`, and the inner `<OTIMSG>` may be entity-escaped), so try
    /// every unescaping level before giving up.
    public static func parseMoveOutInfo(from payload: Data) -> KMSwitchMoveOutInfo? {
        guard let xml = unescapeLevels(String(decoding: payload, as: UTF8.self),
                                      requiredTag: "Param_Move_Out_X") else { return nil }
        guard let moveOutX = tagInt("Param_Move_Out_X", in: xml),
              let moveOutY = tagInt("Param_Move_Out_Y", in: xml),
              let direction = tagInt("Param_Move_Out_Direction", in: xml) else {
            return nil
        }
        let remoteWidth = tagInt("Param_Remote_Screen_Width", in: xml) ?? 0
        let remoteHeight = tagInt("Param_Remote_Screen_Height", in: xml) ?? 0
        return KMSwitchMoveOutInfo(
            moveOutX: moveOutX,
            moveOutY: moveOutY,
            remoteWidth: remoteWidth,
            remoteHeight: remoteHeight,
            direction: direction)
    }

    public static func parseMoveInInfo(from payload: Data) -> KMSwitchMoveInInfo? {
        guard let xml = unescapeLevels(String(decoding: payload, as: UTF8.self),
                                      requiredTag: "Param_Move_In_X") else { return nil }
        guard let moveInX = tagInt("Param_Move_In_X", in: xml),
              let moveInY = tagInt("Param_Move_In_Y", in: xml),
              let direction = tagInt("Param_Move_In_Direction", in: xml) else {
            return nil
        }
        return KMSwitchMoveInInfo(direction: direction, moveInX: moveInX, moveInY: moveInY)
    }

    public static func parseScreenInfo(from payload: Data) -> (width: Int, height: Int)? {
        guard let xml = unescapeLevels(String(decoding: payload, as: UTF8.self),
                                       requiredTag: "Param_Remote_Screen_Width") else { return nil }
        guard let width = tagInt("Param_Remote_Screen_Width", in: xml),
              let height = tagInt("Param_Remote_Screen_Height", in: xml),
              width > 0, height > 0 else {
            return nil
        }
        return (width, height)
    }

    /// Returns the first escaping level that contains `requiredTag`, or nil.
    static func unescapeLevels(_ raw: String, requiredTag: String, maxLevels: Int = 3) -> String? {
        var current = raw
        for _ in 0...maxLevels {
            if current.contains("<\(requiredTag)>") { return current }
            let next = unescapedEntities(current)
            if next == current { break }
            current = next
        }
        return nil
    }

    public static func parsePeerKMPreference(from payload: Data) -> (switchMode: Int, clipOption: Int?, blocking: Int?)? {
        guard let xml = String(data: payload, encoding: .utf8),
              let mode = tagInt("KMSwitchMode", in: xml) else {
            return nil
        }
        return (switchMode: mode, clipOption: tagInt("ClipboardShareOption", in: xml),
                blocking: tagInt("BlockingBridge", in: xml))
    }

    private static func unescapedEntities(_ s: String) -> String {
        s.replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&dq;", with: "\"")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    private static func tagInt(_ tag: String, in xml: String) -> Int? {
        guard let raw = tagValue(tag, in: xml)?
            .trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        return Int(raw)
    }

    private static func tagValue(_ tag: String, in xml: String) -> String? {
        guard let start = xml.range(of: "<\(tag)>"),
              let end = xml.range(of: "</\(tag)>", range: start.upperBound..<xml.endIndex) else {
            return nil
        }
        return String(xml[start.upperBound..<end.lowerBound])
    }
}
