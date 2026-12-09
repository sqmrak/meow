import Foundation

// c interface of the stopped-ios disk editor, see BrightonDiskEditor. a job is a json object
// {"operations": [{"operation": "install_ipa", "path": "/abs/app.ipa"},
//                 {"operation": "remove_app", "folder": "Name"},
//                 {"operation": "put", "kind": "photo" | "inbox" | "file", "path": "/abs/file", "name": "file.jpg"},
//                 {"operation": "set_option", "option": "status_bar_name", "enabled": true},
//                 {"operation": "set_status_name", "name": "text, empty for the stock label"},
//                 {"operation": "set_zone", "zone": "Europe/Moscow", "offset": 10800}]}
// the edits are written together or not at all

private let operationLimit = 64
let brightonDiskJobLimit = 256 << 10

enum BrightonDiskCommands {
    /// json for `brighton_disk_apps`, with the icons written to `icons`
    static func apps(disk: URL, icons iconDirectory: URL) throws -> String {
        let editor = try BrightonDiskEditor(disk: disk)
        try FileManager.default.createDirectory(at: iconDirectory, withIntermediateDirectories: true)
        var entries: [[String: Any]] = []
        for (index, app) in try editor.apps().enumerated() {
            var entry: [String: Any] = ["folder": app.folder, "name": app.name, "id": app.bundleIdentifier,
                                        "version": app.version, "protected": app.isProtected]
            if let icon = app.icon {
                let name = "icon-\(index).png"
                try Data(icon).write(to: iconDirectory.appendingPathComponent(name), options: .atomic)
                entry["icon"] = name
            }
            entries.append(entry)
        }
        let crashes = crashLogs(editor)
        let report: [String: Any] = [
            "apps": entries, "free": editor.freeBytes,
            "status_bar_name": try editor.isEnabled(.statusBarName),
            "status_bar_name_available": try editor.isAvailable(.statusBarName),
            "status_bar_text_available": try editor.carrierNameAvailable(),
            "status_bar_text": try editor.carrierName() ?? "",
            "crash_names": crashes.names, "crash_logs": crashes.logs]
        return String(decoding: try JSONSerialization.data(withJSONObject: report, options: []), as: UTF8.self)
    }

    private static let crashDirectory = "/private/var/mobile/Library/Logs/CrashReporter"
    private static let crashLogCount = 6, crashLogBytes = 12 << 10

    /// what ReportCrash left on the disk: every file name, and the text of the newest few, cut to a size a report can
    /// hold. an app that died (or the memory pressure that killed it) is told apart there, the console only says it
    /// was started again. a disk without the folder or a file that cannot be read just has less to show
    static func crashLogs(_ editor: BrightonDiskEditor) -> (names: [String], logs: [[String: String]]) {
        guard editor.exists(crashDirectory), let names = try? editor.children(of: crashDirectory) else { return ([], []) }
        let ordered = newestFirst(names)
        var logs: [[String: String]] = []
        for name in ordered where logs.count < crashLogCount {
            guard let bytes = try? editor.read(crashDirectory + "/" + name), !bytes.isEmpty else { continue }
            logs.append(["name": name, "bytes": String(bytes.count), "text": String(decoding: bytes.prefix(crashLogBytes), as: UTF8.self)])
        }
        return (Array(ordered.prefix(80)), logs)
    }

    /// the names carry the time of the crash as yyyy-mm-dd-hhmmss, the newest first, a name without one last
    static func newestFirst(_ names: [String]) -> [String] {
        func stamp(_ name: String) -> String {
            guard let range = name.range(of: "[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{6}", options: .regularExpression) else { return "" }
            return String(name[range])
        }
        return names.sorted { (stamp($0), $0) > (stamp($1), $1) }
    }

    static func apply(disk: URL, job: Data) throws {
        guard let object = try JSONSerialization.jsonObject(with: job) as? [String: Any],
              let operations = object["operations"] as? [[String: Any]], operations.count <= operationLimit else {
            throw HFSPlusError.unsupported("the disk job is not a list of at most \(operationLimit) operations")
        }
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("brighton-disk-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: staging) }
        let editor = try BrightonDiskEditor(disk: disk)
        func text(_ operation: [String: Any], _ key: String) throws -> String {
            guard let value = operation[key] as? String, !value.isEmpty, value.utf8.count <= 4096 else {
                throw HFSPlusError.unsupported("operation field \(key) is missing")
            }
            return value
        }
        func file(_ operation: [String: Any]) throws -> URL {
            let path = try text(operation, "path")
            guard path.hasPrefix("/") else { throw HFSPlusError.unsupported("operation path must be absolute") }
            return URL(fileURLWithPath: path)
        }
        var ipas: [URL] = []
        for operation in operations {
            switch try text(operation, "operation") {
            case "install_ipa": ipas.append(try file(operation))
            case "remove_app": try editor.removeApp(folder: try text(operation, "folder"))
            case "put":
                let kinds: [String: BrightonDiskEditor.Kind] = ["photo": .photo, "inbox": .inbox, "file": .file]
                guard let kind = kinds[try text(operation, "kind")] else { throw HFSPlusError.unsupported("unknown file kind") }
                let source = try file(operation)
                try editor.put(source, kind: kind, name: (operation["name"] as? String) ?? source.lastPathComponent)
            case "set_option":
                let options: [String: BrightonDiskEditor.Option] = ["status_bar_name": .statusBarName]
                guard let option = options[try text(operation, "option")], let enabled = operation["enabled"] as? Bool else {
                    throw HFSPlusError.unsupported("unknown disk option")
                }
                try editor.set(option, enabled: enabled)
            case "desktop_status_name":
                try editor.applyDesktopStatusBarName()
            case "set_status_name":
                guard let name = operation["name"] as? String else { throw HFSPlusError.unsupported("operation field name is missing") }
                try editor.setStatusName(name)
            case "set_zone":
                try editor.setTimeZone(try text(operation, "zone"), utcOffset: (operation["offset"] as? NSNumber)?.intValue)
            default:
                throw HFSPlusError.unsupported("unknown disk operation")
            }
        }
        // the installer checks all archives together, so the ipas go in one batch
        if !ipas.isEmpty { try editor.installIPAs(ipas, staging: staging) }
        try editor.commit()
    }
}
