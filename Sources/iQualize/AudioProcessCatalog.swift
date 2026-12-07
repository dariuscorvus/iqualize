// AudioProcessCatalog — the processes Core Audio knows about, for the App
// Mixer, each tied to the app it belongs to.
//
// The main app reads this, not the capture helper: the app owns no tap, so
// the process properties are not subject to the silent-listener behavior the
// helper sees (#87), and keeping the catalog here leaves the helper as a
// pure executor of PID sets.

import CoreAudio
import Darwin
import Foundation

struct AudioProcessInfo: Equatable, Sendable {
    let pid: Int32
    /// The process's own bundle ID (kAudioProcessPropertyBundleID), if any.
    let bundleID: String?
    /// Whether the process is currently producing output.
    let isPlaying: Bool
    /// Bundle ID of the outermost .app containing the executable. For a
    /// helper inside Claude.app this is Claude's bundle ID.
    let appBundleID: String?
    /// Display name of that outermost app, or the executable name.
    let appName: String
    /// True when the executable sits in a bundle nested inside another app
    /// (Electron/Chromium audio service, WebKit content process, ...).
    let isHelper: Bool

    /// The key a rule for this process's app is stored under.
    var appRuleKey: String? { appBundleID ?? bundleID }
}

enum AudioProcessCatalog {
    /// Every process Core Audio has a process object for, except iQualize
    /// itself and its capture helper.
    @MainActor
    static func snapshot() -> [AudioProcessInfo] {
        let ownBundlePath = Bundle.main.bundleURL.standardizedFileURL.path
        let ownPID = getpid()
        return processObjectIDs().compactMap { obj -> AudioProcessInfo? in
            guard let pid = pidProperty(obj), pid > 0, pid != ownPID else { return nil }
            let path = executablePath(pid: pid)
            let outer = path.flatMap(outermostAppBundlePath(executablePath:))
            if let outer, outer == ownBundlePath { return nil }
            let inner = path.flatMap(innermostAppBundlePath(executablePath:))
            let bundleID = stringProperty(obj, kAudioProcessPropertyBundleID)
            let outerInfo = outer.map { BundleInfoCache.info(forBundlePath: $0) }
            let name = outerInfo?.name
                ?? path.map { ($0 as NSString).lastPathComponent }
                ?? bundleID
                ?? "PID \(pid)"
            return AudioProcessInfo(
                pid: pid,
                bundleID: bundleID,
                isPlaying: flagProperty(obj, kAudioProcessPropertyIsRunningOutput),
                appBundleID: outerInfo?.bundleID ?? bundleID,
                appName: name,
                isHelper: inner != nil && inner != outer
            )
        }
        .sorted { ($0.appName.localizedLowercase, $0.pid) < ($1.appName.localizedLowercase, $1.pid) }
    }

    // MARK: Bundle path logic (pure, unit-tested)

    /// The outermost `.app` directory on the executable's path:
    /// `/Applications/Claude.app/Contents/Frameworks/Claude Helper.app/Contents/MacOS/Claude Helper`
    /// gives `/Applications/Claude.app`.
    static func outermostAppBundlePath(executablePath: String) -> String? {
        appBundlePrefixes(executablePath).first
    }

    /// The innermost `.app` directory on the executable's path, i.e. the
    /// bundle the executable itself belongs to.
    static func innermostAppBundlePath(executablePath: String) -> String? {
        appBundlePrefixes(executablePath).last
    }

    private static func appBundlePrefixes(_ path: String) -> [String] {
        let components = (path as NSString).standardizingPath
            .split(separator: "/", omittingEmptySubsequences: true)
        var prefixes: [String] = []
        var current = ""
        // The last component is the executable itself, never a bundle.
        for component in components.dropLast() {
            current += "/" + component
            if component.lowercased().hasSuffix(".app") {
                prefixes.append(current)
            }
        }
        return prefixes
    }

    // MARK: Core Audio and libproc reads

    private static func processObjectIDs() -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return [] }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        guard count > 0 else { return [] }
        var ids = [AudioObjectID](repeating: AudioObjectID(kAudioObjectUnknown), count: count)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    private static func pidProperty(_ obj: AudioObjectID) -> Int32? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var pid: pid_t = 0
        var size = UInt32(MemoryLayout<pid_t>.size)
        guard AudioObjectGetPropertyData(obj, &address, 0, nil, &size, &pid) == noErr else { return nil }
        return pid
    }

    private static func flagProperty(_ obj: AudioObjectID, _ selector: AudioObjectPropertySelector) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(obj, &address, 0, nil, &size, &value) == noErr else { return false }
        return value != 0
    }

    private static func stringProperty(_ obj: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let err = withUnsafeMutablePointer(to: &value) { ptr in
            AudioObjectGetPropertyData(obj, &address, 0, nil, &size, ptr)
        }
        guard err == noErr, let value else { return nil }
        let string = value.takeRetainedValue() as String
        return string.isEmpty ? nil : string
    }

    private static func executablePath(pid: Int32) -> String? {
        // PROC_PIDPATHINFO_MAXSIZE (4 * MAXPATHLEN) is a macro Swift does not import.
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}

/// Bundle lookups hit the disk; the App Mixer polls once a second, so cache
/// them per bundle path for the app's lifetime. Apps rarely change identity
/// at a path while running.
@MainActor
private enum BundleInfoCache {
    struct Info {
        let bundleID: String?
        let name: String
    }

    private static var cache: [String: Info] = [:]

    static func info(forBundlePath path: String) -> Info {
        if let cached = cache[path] { return cached }
        let bundle = Bundle(path: path)
        let displayName = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? FileManager.default.displayName(atPath: path)
        let info = Info(bundleID: bundle?.bundleIdentifier, name: displayName)
        cache[path] = info
        return info
    }
}
