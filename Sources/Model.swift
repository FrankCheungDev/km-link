import Foundation
import Darwin

// MARK: - Internal message types

enum MessageType: String, Codable {
    case clipboard
    case km
    case switchRemote, switchLocal
}

struct KMEvent: Codable {
    var kind: String          // keyDown, keyUp, flags, mouseDown, mouseUp, mouseMoved, mouseDragged, scroll, otherDown, otherUp
    var keyCode: UInt16?
    var flags: UInt64?
    var down: Bool?
    var dx: Double?
    var dy: Double?
    var nx: Double? = nil
    var ny: Double? = nil
    var button: Int?
    var scrollX: Int32?
    var scrollY: Int32?
}

struct WireMessage: Codable {
    var type: String
    var deviceID: String?
    var deviceName: String?
    var text: String?
    var rtf: Data?
    var html: Data?
    var png: Data?
    var tiff: Data?
    var filePaths: [String]? = nil
    var clipboardChange: Int?
    var km: KMEvent?
}

// MARK: - Peer

struct Peer: Identifiable, Hashable {
    let id: String
    let name: String
    var endpoint: String?
    var isConnected: Bool = false
}

// MARK: - Settings

final class AppSettings {
    static let shared = AppSettings()

    private let defaults = UserDefaults.standard

    var deviceID: String {
        if let value = defaults.string(forKey: "deviceID") { return value }
        let value = UUID().uuidString
        defaults.set(value, forKey: "deviceID")
        return value
    }

    var displayName: String {
        get { defaults.string(forKey: "displayName") ?? Host.current().localizedName ?? "Mac" }
        set { defaults.set(newValue, forKey: "displayName") }
    }

    var kmEnabled: Bool {
        get { defaults.object(forKey: "kmEnabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "kmEnabled") }
    }

    var clipboardEnabled: Bool {
        get { defaults.object(forKey: "clipboardEnabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "clipboardEnabled") }
    }

    /// Where the other computer sits relative to this one: left, right, up, down.
    var peerPosition: String {
        get { defaults.string(forKey: "peerPosition") ?? "left" }
        set { defaults.set(newValue, forKey: "peerPosition") }
    }

    var edgeSwitchingEnabled: Bool {
        get { defaults.object(forKey: "edgeSwitchingEnabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "edgeSwitchingEnabled") }
    }

    var middleButtonSwitch: Bool {
        get { defaults.object(forKey: "middleButtonSwitch") as? Bool ?? false }
        set { defaults.set(newValue, forKey: "middleButtonSwitch") }
    }

    var hotCornerSwitch: Bool {
        get { defaults.object(forKey: "hotCornerSwitch") as? Bool ?? false }
        set { defaults.set(newValue, forKey: "hotCornerSwitch") }
    }

    var edgeTolerance: Double {
        get { defaults.object(forKey: "edgeTolerance") as? Double ?? 1.0 }
        set { defaults.set(newValue, forKey: "edgeTolerance") }
    }

    /// Pointer speed multiplier applied to the KM pointer.
    ///
    /// 1.0 keeps macOS defaults (no HID override at all). Values below 1.0 make
    /// the bridge's virtual mouse slower, which is the knob to use when the
    /// pointer feels far too fast after the other PC takes control. Lower
    /// `HIDPointerAcceleration`/`HIDMouseAcceleration` values would make this
    /// bridge faster, so the C shim divides the system defaults by this value.
    var mouseSensitivity: Double {
        get { defaults.object(forKey: "mouseSensitivity") as? Double ?? 1.0 }
        set { defaults.set(newValue, forKey: "mouseSensitivity") }
    }

    var clipboardSendEnabled: Bool {
        get { defaults.object(forKey: "clipboardSendEnabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "clipboardSendEnabled") }
    }

    var clipboardReceiveEnabled: Bool {
        get { defaults.object(forKey: "clipboardReceiveEnabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "clipboardReceiveEnabled") }
    }

    var blockFileSending: Bool {
        get { defaults.object(forKey: "blockFileSending") as? Bool ?? false }
        set { defaults.set(newValue, forKey: "blockFileSending") }
    }

    /// Host mode: forward this Mac's input to the peer when the pointer leaves
    /// the screen. Off keeps this Mac passive and lets the peer drive.
    var forwardLocalInput: Bool {
        get { defaults.object(forKey: "forwardLocalInput") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "forwardLocalInput") }
    }

    /// Keep retrying the bridge in the background so a re-plug connects on its
    /// own, like the original app's device polling.
    var autoConnectUSB: Bool {
        get { defaults.object(forKey: "autoConnectUSB") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "autoConnectUSB") }
    }

    /// Start KMLink when the user logs in.
    var launchAtLogin: Bool {
        get { defaults.object(forKey: "launchAtLogin") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "launchAtLogin") }
    }

    /// Where Windows -> Mac received clipboard files are stored so ⌘V can paste
    /// them in Finder. Defaults to Caches to keep ~/Downloads tidy.
    enum ReceiveFolderLocation: String, CaseIterable {
        case caches = "caches"
        case downloads = "downloads"
        case custom = "custom"

        var displayTitle: String {
            switch self {
            case .caches:    return "Caches (KMLink/ReceivedFiles)"
            case .downloads: return "Downloads (~/Downloads/KMLink)"
            case .custom:    return "Custom folder…"
            }
        }

        var directoryURL: URL {
            let fm = FileManager.default
            switch self {
            case .caches:
                let base = fm.urls(for: .cachesDirectory, in: .userDomainMask).first
                    ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches", isDirectory: true)
                return base.appendingPathComponent("KMLink/ReceivedFiles", isDirectory: true)
            case .downloads:
                let base = fm.urls(for: .downloadsDirectory, in: .userDomainMask).first
                    ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
                return base.appendingPathComponent("KMLink", isDirectory: true)
            case .custom:
                return AppSettings.shared.customReceiveFolderURL ?? Self.caches.directoryURL
            }
        }
    }

    /// Retention window for automatically cleaning received clipboard files.
    enum ReceiveAutoCleanRetention: Int, CaseIterable {
        case off = 0
        case hours24 = 24
        case days7 = 168
        case days30 = 720

        var displayTitle: String {
            switch self {
            case .off:     return "Off"
            case .hours24: return "After 24 hours"
            case .days7:   return "After 7 days"
            case .days30:  return "After 30 days"
            }
        }

        var maxAgeSeconds: TimeInterval? {
            rawValue > 0 ? TimeInterval(rawValue) * 3600 : nil
        }
    }

    var receiveFolderLocation: ReceiveFolderLocation {
        get {
            guard let raw = defaults.string(forKey: "receiveFolderLocation"),
                  let loc = ReceiveFolderLocation(rawValue: raw) else {
                return .caches
            }
            if loc == .custom, customReceiveFolderURL == nil {
                return .caches
            }
            return loc
        }
        set { defaults.set(newValue.rawValue, forKey: "receiveFolderLocation") }
    }

    var customReceiveFolderPath: String? {
        get {
            guard let path = defaults.string(forKey: "customReceiveFolderPath")?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !path.isEmpty else { return nil }
            return path
        }
        set {
            if let value = newValue?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                defaults.set(value, forKey: "customReceiveFolderPath")
            } else {
                defaults.removeObject(forKey: "customReceiveFolderPath")
            }
        }
    }

    var customReceiveFolderURL: URL? {
        guard let path = customReceiveFolderPath else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// Custom folders may contain the user's own unrelated files (e.g. Desktop
    /// or Downloads), so cleanup must only touch files explicitly tagged by
    /// KMLink (`com.local.kmlink.receivedAt`).
    var cleanOnlyTaggedReceivedFiles: Bool {
        receiveFolderLocation == .custom
    }

    var receiveAutoCleanRetention: ReceiveAutoCleanRetention {
        get {
            guard defaults.object(forKey: "receiveAutoCleanHours") != nil else {
                return .hours24
            }
            let hours = defaults.integer(forKey: "receiveAutoCleanHours")
            return ReceiveAutoCleanRetention(rawValue: hours) ?? .hours24
        }
        set { defaults.set(newValue.rawValue, forKey: "receiveAutoCleanHours") }
    }

    var downloadsDirectory: URL {
        receiveFolderLocation.directoryURL
    }
}

/// Manages statistics and safe retention cleanup for the Windows -> Mac
/// received clipboard-file directory.
enum ReceivedFileCleanup {
    static let receivedAtAttrName = "com.local.kmlink.receivedAt"

    struct FolderStats: Equatable {
        var fileCount: Int
        var totalBytes: UInt64
    }

    struct CleanResult: Equatable {
        var removedCount: Int
        var removedBytes: UInt64
        var skippedProtectedCount: Int
    }

    /// Stamps the local receipt timestamp as an extended attribute so auto-clean
    /// measures retention from when the file arrived on this Mac rather than the
    /// original Windows creation/modification date restored onto the file.
    static func stampReceivedTimestamp(at url: URL, date: Date = Date()) {
        var timestamp = date.timeIntervalSince1970
        _ = withUnsafeBytes(of: &timestamp) { raw in
            url.withUnsafeFileSystemRepresentation { pathPtr in
                guard let pathPtr, let base = raw.baseAddress else { return Int32(-1) }
                return setxattr(pathPtr, receivedAtAttrName, base, raw.count, 0, 0)
            }
        }
    }

    /// Reads only KMLink's own `com.local.kmlink.receivedAt` xattr, returning
    /// `nil` for files not created/tagged by KMLink.
    static func taggedReceivedDate(for url: URL) -> Date? {
        var timestamp: Double = 0
        let size = MemoryLayout<Double>.size
        let readCount: Int = withUnsafeMutableBytes(of: &timestamp) { raw in
            url.withUnsafeFileSystemRepresentation { pathPtr in
                guard let pathPtr, let base = raw.baseAddress else { return -1 }
                return getxattr(pathPtr, receivedAtAttrName, base, size, 0, 0)
            }
        }
        if readCount == size, timestamp.isFinite, timestamp > 0 {
            return Date(timeIntervalSince1970: timestamp)
        }
        return nil
    }

    static func receivedDate(for url: URL) -> Date? {
        if let tagged = taggedReceivedDate(for: url) {
            return tagged
        }
        let values = try? url.resourceValues(forKeys: [.addedToDirectoryDateKey, .contentModificationDateKey])
        return values?.addedToDirectoryDate ?? values?.contentModificationDate
    }

    /// Counts regular completed files inside `directory` (excluding `.part`
    /// in-flight downloads, hidden metadata like `.DS_Store`, and subdirectories).
    /// When `onlyTaggedFiles` is true (used for user-chosen custom folders), only
    /// files tagged with `com.local.kmlink.receivedAt` are counted.
    static func folderStats(in directory: URL, onlyTaggedFiles: Bool = false) -> FolderStats {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return FolderStats(fileCount: 0, totalBytes: 0)
        }
        var count = 0
        var totalBytes: UInt64 = 0
        for url in items {
            if url.pathExtension.lowercased() == "part" { continue }
            guard let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  vals.isRegularFile == true else { continue }
            if onlyTaggedFiles, taggedReceivedDate(for: url) == nil { continue }
            count += 1
            totalBytes += UInt64(max(0, vals.fileSize ?? 0))
        }
        return FolderStats(fileCount: count, totalBytes: totalBytes)
    }

    /// Removes completed regular files from `directory` that are older than
    /// `maxAge` (or all eligible files when `maxAge == nil`, used by manual
    /// "Clean Now"), always preserving `.part` files and `protectedPaths`.
    /// When `onlyTaggedFiles` is true (custom folders), files without KMLink's
    /// `com.local.kmlink.receivedAt` xattr are never touched.
    @discardableResult
    static func clean(
        directory: URL,
        maxAge: TimeInterval?,
        now: Date = Date(),
        protectedPaths: Set<String> = [],
        onlyTaggedFiles: Bool = false
    ) -> CleanResult {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .addedToDirectoryDateKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return CleanResult(removedCount: 0, removedBytes: 0, skippedProtectedCount: 0)
        }
        var removedCount = 0
        var removedBytes: UInt64 = 0
        var skippedProtectedCount = 0
        for url in items {
            if url.pathExtension.lowercased() == "part" { continue }
            guard let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  vals.isRegularFile == true else { continue }
            let arrivedAt: Date?
            if onlyTaggedFiles {
                guard let tagged = taggedReceivedDate(for: url) else { continue }
                arrivedAt = tagged
            } else {
                arrivedAt = receivedDate(for: url)
            }
            let stdPath = url.standardizedFileURL.path
            if protectedPaths.contains(stdPath) {
                skippedProtectedCount += 1
                continue
            }
            if let maxAge {
                guard let arrivedAt, now.timeIntervalSince(arrivedAt) >= maxAge else {
                    continue
                }
            }
            let size = UInt64(max(0, vals.fileSize ?? 0))
            if (try? fm.removeItem(at: url)) != nil {
                removedCount += 1
                removedBytes += size
            }
        }
        return CleanResult(
            removedCount: removedCount,
            removedBytes: removedBytes,
            skippedProtectedCount: skippedProtectedCount)
    }
}
