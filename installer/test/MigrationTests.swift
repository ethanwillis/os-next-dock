import Foundation

// Every input is a fake under a private temporary directory; nothing reads or
// prints the user's own Dock, apps or settings.
@main
struct MigrationTests {
    static var failures = 0

    static func check(_ ok: Bool, _ what: String, line: Int = #line) {
        if !ok {
            failures += 1
            print("FAIL line \(line): \(what)")
        }
    }

    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("zigdock-migration-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let real = root.resolvingSymlinksInPath().path

        func app(_ relative: String) throws -> URL {
            let url = root.appendingPathComponent(relative, isDirectory: true)
            try fm.createDirectory(at: url.appendingPathComponent("Contents"), withIntermediateDirectories: true)
            return url
        }
        let finder = try app("System/Finder.app")
        let mail = try app("Apps/My Mail.app")
        let notes = try app("Apps/Notes.app")
        let cafe = try app("Apps/Caf\u{e9}.app")
        let byID = try app("Apps/ByID.app")
        let target = try app("Elsewhere/Target.app")
        try fm.createSymbolicLink(at: root.appendingPathComponent("Apps/Link.app"), withDestinationURL: notes)
        try URL.writeBookmarkData(target.bookmarkData(options: .suitableForBookmarkFile),
                                  to: root.appendingPathComponent("Apps/Alias"))
        try fm.createDirectory(at: root.appendingPathComponent("Apps/Folder"), withIntermediateDirectories: true)
        let gone = "/Volumes/ZigDockTest-\(UUID().uuidString)/Gone.app"

        var looked: [String] = []
        func source(_ prefs: [String: Any], apps: [String: URL] = ["com.apple.finder": finder],
                    isLocal: @escaping (String) -> Bool = { _ in true },
                    snapshot: URL = root.appendingPathComponent("no-snapshot")) -> DockMigration.Source {
            DockMigration.Source(
                preference: { prefs[$0] },
                application: { looked.append($0); return apps[$0] },
                isLocal: isLocal, hiddenSnapshot: snapshot)
        }
        func tile(_ string: String?, type: Int = 15, tileType: String = "file-tile", id: String? = nil) -> [String: Any] {
            var data: [String: Any] = [:]
            if let string { data["file-data"] = ["_CFURLString": string, "_CFURLStringType": type] }
            if let id { data["bundle-identifier"] = id }
            return ["tile-type": tileType, "tile-data": data]
        }
        func fileURL(_ url: URL) -> String { url.absoluteString }

        // Finder first, Dock order kept, every spelling of one app collapses to its canonical path.
        let main = DockMigration.plan(source(["persistent-apps": [
            tile(fileURL(mail)),
            tile(nil, tileType: "spacer-tile"),
            tile(nil, tileType: "small-spacer-tile"),
            tile(root.appendingPathComponent("Apps/Link.app").path, type: 0),
            tile(fileURL(notes) + "/"),
            tile(notes.path + "/../Notes.app", type: 0),
            tile(fileURL(root.appendingPathComponent("Apps/Alias"))),
            tile(fileURL(finder)),
            tile(cafe.path.precomposedStringWithCanonicalMapping, type: 0),
            tile(fileURL(URL(fileURLWithPath: cafe.path.decomposedStringWithCanonicalMapping))),
            tile(gone, type: 0),
            tile("file://" + gone.replacingOccurrences(of: "/Gone", with: "/Gon%65")),
            tile(nil, id: "test.byid"),
            tile("", id: "test.byid"),
            tile(nil, id: "test.unknown"),
            tile(root.appendingPathComponent("Apps/Missing.app").path, type: 0, id: "test.notused"),
        ]], apps: ["com.apple.finder": finder, "test.byid": byID, "test.notused": byID]))
        let fsCafe = String(cString: fm.fileSystemRepresentation(withPath: real + "/Apps/Caf\u{e9}.app"))
        check(main.pins == [
            real + "/System/Finder.app", real + "/Apps/My Mail.app", real + "/Apps/Notes.app",
            real + "/Elsewhere/Target.app", fsCafe, gone, real + "/Apps/ByID.app", root.path + "/Apps/Missing.app",
        ], "order, dedupe, aliases, missing pins: \(main.pins)")
        check(!looked.contains("test.notused"), "bundle identifier used although the tile has a URL")
        check(looked.contains("test.unknown"), "bundle identifier fallback not attempted")

        // Tiles that are not app pins, or are malformed, are skipped.
        looked = []
        let skipped = DockMigration.plan(source(["persistent-apps": [
            "not a tile", 7,
            ["tile-type": "file-tile"],
            ["tile-type": "file-tile", "tile-data": "x"],
            ["tile-data": ["file-data": ["_CFURLString": fileURL(mail), "_CFURLStringType": 15]]],
            tile(fileURL(mail), tileType: "directory-tile"),
            tile(fileURL(mail), tileType: "recents-tile"),
            tile("https://example.com/Web.app", tileType: "url-tile"),
            tile("https://example.com/Web.app"),
            tile("file://server/Share/Remote.app"),
            tile("afp://server/Share/Remote.app"),
            tile("Apps/Relative.app", type: 0),
            tile(fileURL(mail), type: 99),
            tile("not a url at all %%", type: 15),
            tile("file:///Volumes/X/Nul%00.app"),
            tile(root.appendingPathComponent("Apps/Folder").path, type: 0),
            tile("/Volumes/X/Readme.txt", type: 0),
            ["tile-type": "file-tile", "tile-data": ["file-data": ["_CFURLString": 3, "_CFURLStringType": 0],
                                                    "bundle-identifier": "test.byid"]],
        ]], apps: [:]))
        check(skipped.pins.isEmpty, "malformed or non-app tiles migrated: \(skipped.pins)")
        check(looked == ["com.apple.finder"], "unexpected bundle lookups: \(looked)")

        // A non-local volume is never touched: the recorded path stays, unresolved.
        let network = root.appendingPathComponent("Apps").path
        let remote = DockMigration.plan(source(["persistent-apps": [
            tile(root.appendingPathComponent("Apps/Link.app").path, type: 0),
            tile(root.appendingPathComponent("Apps/Folder").path, type: 0),
        ]], apps: [:], isLocal: { !$0.hasPrefix(network) }))
        check(remote.pins.count == 1 && remote.pins[0].hasSuffix("/Apps/Link.app"), "network pin: \(remote.pins)")

        // Placement and auto-hide, with Apple's defaults when absent.
        let empty = DockMigration.plan(source([:], apps: [:]))
        check(empty.pins.isEmpty && empty.position == "bottom" && !empty.autoHide, "defaults")
        for (orientation, expected) in [("left", "left"), ("right", "right"), ("bottom", "bottom"), ("top", "bottom"), ("Left", "bottom")] {
            check(DockMigration.plan(source(["orientation": orientation])).position == expected, "orientation \(orientation)")
        }
        check(DockMigration.plan(source(["orientation": 1])).position == "bottom", "non-string orientation")
        let autohides: [(Any, Bool)] = [(true, true), (false, false), (1, true), (0, false), ("YES", true), ("no", false), ("maybe", false)]
        for (value, expected) in autohides {
            check(DockMigration.plan(source(["autohide": value])).autoHide == expected, "autohide \(value)")
        }

        // zig-hidden forces the Apple Dock's auto-hide on; its snapshot holds the original.
        func snapshot(_ files: [String: String]) throws -> URL {
            let dir = root.appendingPathComponent("snapshot-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            for (name, text) in files { try Data(text.utf8).write(to: dir.appendingPathComponent(name)) }
            return dir
        }
        let cases: [([String: String], Bool)] = [
            (["domain": "com.apple.dock", "autohide.type": "boolean", "autohide.value": "0"], false),
            (["domain": "com.apple.dock", "autohide.type": "absent", "autohide.value": ""], false),
            (["domain": "com.apple.dock", "autohide.type": "integer", "autohide.value": "0"], false),
            (["domain": "com.apple.dock", "autohide.type": "string", "autohide.value": "garbage"], false),
            (["domain": "/tmp/other.plist", "autohide.type": "boolean", "autohide.value": "0"], true),
            (["domain": "com.apple.dock", "autohide.type": "boolean", "autohide.value": "maybe"], true),
            (["domain": "com.apple.dock", "autohide.type": "dictionary", "autohide.value": "0"], true),
            (["domain": "com.apple.dock", "autohide.type": "boolean"], true),
            ([:], true),
        ]
        for (files, expected) in cases {
            let plan = DockMigration.plan(source(["autohide": true], snapshot: try snapshot(files)))
            check(plan.autoHide == expected, "snapshot \(files)")
        }
        let shown = DockMigration.plan(source(["autohide": false], snapshot: try snapshot(
            ["domain": "com.apple.dock", "autohide.type": "boolean", "autohide.value": "1"])))
        check(shown.autoHide, "snapshot of auto-hide on")

        // Store.zig's file formats and limits.
        let files = try DockMigration(pins: ["/Applications/A.app", "/Volumes/B c/\u{e9}\"\\.APP"], position: "left", autoHide: false).files
        check(files.keys.sorted() == ["autohide", "pins.json", "position"], "file names")
        check(files["pins.json"] == Data("[\"/Applications/A.app\",\"/Volumes/B c/\u{e9}\\\"\\\\.APP\"]\n".utf8), "pins.json bytes")
        check(files["position"] == Data("left\n".utf8) && files["autohide"] == Data("off\n".utf8), "setting words")
        check(try DockMigration(pins: [], position: "top", autoHide: true).files["autohide"] == Data("on\n".utf8), "auto-hide on")
        check(try DockMigration(pins: [], position: "bottom", autoHide: false).files["pins.json"] == Data("[]\n".utf8), "empty pins")
        func fails(_ plan: DockMigration, _ expected: DockMigration.Failure) -> Bool {
            do { _ = try plan.files; return false } catch { return (error as? DockMigration.Failure) == expected }
        }
        for bad in ["Applications/A.app", "/Applications/A", "/A.app/", "/A\u{0}.app", ".app", "/A.app\u{301}", "/A\u{e}app"] {
            check(fails(DockMigration(pins: [bad], position: "bottom", autoHide: false), .invalidAppPath), "accepted \(bad.debugDescription)")
        }
        check(fails(DockMigration(pins: [], position: "middle", autoHide: false), .invalidSetting), "accepted position")
        let long = "/" + String(repeating: "x", count: 1020) + ".app"
        check(fails(DockMigration(pins: Array(repeating: long, count: 4200), position: "bottom", autoHide: false), .pinListTooLarge), "size bound")
        check((try? DockMigration(pins: Array(repeating: long, count: 4000), position: "bottom", autoHide: false).files) != nil, "within size bound")

        if failures > 0 {
            print("\(failures) migration test(s) failed")
            exit(1)
        }
        print("migration tests passed")
    }
}
