import AppKit

/// Read-only plan that carries the Apple Dock's apps and placement into ZigDock.
/// Nothing here writes, logs or caches the Dock's preferences.
struct DockMigration {
    let pins: [String]
    let position: String
    let autoHide: Bool

    /// Everything the plan reads, so tests can replace each input.
    struct Source {
        /// A com.apple.dock preference value.
        var preference: (String) -> Any?
        /// The installed app for a bundle identifier.
        var application: (String) -> URL?
        /// False for paths on network or unknown volumes, which are never touched.
        var isLocal: (String) -> Bool
        /// scripts/dock-lib.sh's zig-hidden snapshot of the Apple Dock's own settings.
        var hiddenSnapshot: URL
    }

    enum Failure: LocalizedError {
        case invalidAppPath, invalidSetting, pinListTooLarge

        var errorDescription: String? {
            switch self {
            case .invalidAppPath: "A Dock app path cannot be stored."
            case .invalidSetting: "The Dock position cannot be stored."
            case .pinListTooLarge: "The Dock has too many apps to store."
            }
        }
    }

    /// The files src/Store.zig reads: a JSON array of app paths, then one word per setting.
    var files: [String: Data] {
        get throws {
            guard ["bottom", "top", "left", "right"].contains(position) else { throw Failure.invalidSetting }
            guard pins.allSatisfy(Self.storable) else { throw Failure.invalidAppPath }
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            var json = try encoder.encode(pins)
            json.append(0x0A)
            guard json.count <= 4 * 1024 * 1024 else { throw Failure.pinListTooLarge }
            return [
                "pins.json": json,
                "position": Data("\(position)\n".utf8),
                "autohide": Data((autoHide ? "on\n" : "off\n").utf8),
            ]
        }
    }

    static func current() -> DockMigration { plan(.native) }

    static func plan(_ source: Source) -> DockMigration {
        var pins: [String] = []
        var seen = Set<String>()
        func add(_ path: String?) {
            if let path, seen.insert(path).inserted { pins.append(path) }
        }
        // The Apple Dock always shows Finder first without storing a tile for it.
        add(source.application("com.apple.finder").flatMap { resolve($0, source, keepMissing: false) })
        for case let tile as [String: Any] in source.preference("persistent-apps") as? [Any] ?? [] {
            add(pin(tile, source))
        }
        let orientation = source.preference("orientation") as? String ?? ""
        return DockMigration(
            pins: pins,
            position: ["left", "right"].contains(orientation) ? orientation : "bottom",
            autoHide: hiddenAutoHide(source.hiddenSnapshot) ?? flag(source.preference("autohide")) ?? false)
    }

    /// Only app tiles migrate; spacers, stacks, recents and web links do not.
    private static func pin(_ tile: [String: Any], _ source: Source) -> String? {
        guard tile["tile-type"] as? String == "file-tile", let data = tile["tile-data"] as? [String: Any] else { return nil }
        let file = data["file-data"] as? [String: Any]
        guard let recorded = file?["_CFURLString"], (recorded as? String)?.isEmpty != true else {
            return (data["bundle-identifier"] as? String).flatMap(source.application)
                .flatMap { resolve($0, source, keepMissing: false) }
        }
        guard let string = recorded as? String else { return nil }
        switch file?["_CFURLStringType"] as? Int {
        case 0:
            return string.hasPrefix("/") ? resolve(URL(fileURLWithPath: string, isDirectory: false), source, keepMissing: true) : nil
        case 15:
            guard let url = URL(string: string), url.isFileURL, ["", "localhost"].contains(url.host ?? "") else { return nil }
            return resolve(url, source, keepMissing: true)
        default:
            return nil
        }
    }

    /// The path ZigDock records for an app (see dockCanonicalAppPath). An app on a
    /// network volume, or a recorded app that is missing or on a disconnected
    /// volume, keeps its recorded path, as ZigDock keeps such pins.
    private static func resolve(_ url: URL, _ source: Source, keepMissing: Bool) -> String? {
        let recorded = url.path
        guard url.isFileURL, recorded.hasPrefix("/"), !recorded.utf8.contains(0) else { return nil }
        var app = URL(fileURLWithPath: recorded, isDirectory: false).standardizedFileURL
        if source.isLocal(app.path) {
            if (try? app.checkResourceIsReachable()) == true {
                if let target = try? URL(resolvingAliasFileAt: app, options: [.withoutUI, .withoutMounting]) { app = target }
                app = app.resolvingSymlinksInPath().standardizedFileURL
                guard (try? app.resourceValues(forKeys: [.isApplicationKey]))?.isApplication == true else { return nil }
            } else if !keepMissing {
                return nil
            }
        }
        let path = String(cString: FileManager.default.fileSystemRepresentation(withPath: app.path))
        return storable(path) ? path : nil
    }

    /// Store.zig's pin rule: absolute, ends in ".app" (ASCII case-insensitive), no NUL.
    private static func storable(_ path: String) -> Bool {
        let bytes = path.utf8
        return bytes.first == 0x2F && !bytes.contains(0) && bytes.suffix(4).elementsEqual(".app".utf8) {
            byte, expected in byte == expected || (byte >= 0x41 && byte <= 0x5A && byte + 0x20 == expected)
        }
    }

    /// While zig-hidden mode forces the Apple Dock to auto-hide, its snapshot holds the user's choice.
    private static func hiddenAutoHide(_ snapshot: URL) -> Bool? {
        func read(_ name: String) -> String? {
            try? String(contentsOf: snapshot.appendingPathComponent(name), encoding: .utf8)
        }
        guard read("domain") == "com.apple.dock", let type = read("autohide.type"),
              let value = read("autohide.value") else { return nil }
        switch type {
        case "absent": return false
        case "string": return truth(value) ?? false
        case "boolean", "integer", "float": return truth(value)
        default: return nil
        }
    }

    private static func flag(_ value: Any?) -> Bool? {
        switch value {
        case let number as NSNumber: number.doubleValue != 0
        case let string as String: truth(string)
        default: nil
        }
    }

    private static func truth(_ text: String) -> Bool? {
        let word = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if word == "yes" || word == "true" { return true }
        if word == "no" || word == "false" { return false }
        return Double(word).flatMap { $0.isFinite ? $0 != 0 : nil }
    }
}

extension DockMigration.Source {
    static var native: Self {
        let mounts = localMounts()
        return Self(
            preference: { CFPreferencesCopyAppValue($0 as CFString, "com.apple.dock" as CFString) },
            application: { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) },
            isLocal: { path in
                mounts.lazy.filter { path == $0.path || path.hasPrefix($0.path == "/" ? "/" : $0.path + "/") }
                    .max { $0.path.count < $1.path.count }?.local ?? false
            },
            hiddenSnapshot: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
                "Library/Application Support/local.zigdock.scripts/apple-dock-hidden-prefs", isDirectory: true))
    }

    /// The mount table as the kernel last recorded it; MNT_NOWAIT never queries a file server.
    private static func localMounts() -> [(path: String, local: Bool)] {
        let capacity = getfsstat(nil, 0, MNT_NOWAIT)
        guard capacity > 0 else { return [] }
        var table = Array<statfs>(repeating: .init(), count: Int(capacity))
        let count = getfsstat(&table, Int32(MemoryLayout<statfs>.stride * table.count), MNT_NOWAIT)
        return table.prefix(max(Int(count), 0)).map { entry in
            let path = withUnsafeBytes(of: entry.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            return (path, entry.f_flags & UInt32(MNT_LOCAL) != 0)
        }
    }
}
