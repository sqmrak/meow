import Foundation
import BrightonEngine
#if canImport(Glibc)
import Glibc
#elseif canImport(ucrt)
import ucrt
#endif

func usage() -> Never {
    fputs("""
    usage: BrightonDiskTool apps DISK [ICON_DIR]
           BrightonDiskTool install DISK IPA...
           BrightonDiskTool remove DISK APP_FOLDER
           BrightonDiskTool put DISK photo|inbox|file SOURCE [NAME]
           BrightonDiskTool ls DISK PATH
           BrightonDiskTool cat DISK PATH
           BrightonDiskTool rm DISK PATH
           BrightonDiskTool resize DISK GIB

    """, stderr)
    exit(2)
}

let arguments = CommandLine.arguments
guard arguments.count >= 3 else { usage() }
if arguments[1] == "resize" {
    guard arguments.count == 4, let gib = UInt64(arguments[3]) else { usage() }
    do { try BrightonDiskResize.resize(URL(fileURLWithPath: arguments[2]), bytes: gib << 30) }
    catch {
        fputs("\(error)\n", stderr)
        exit(1)
    }
    exit(0)
}
do {
    let editor = try BrightonDiskEditor(disk: URL(fileURLWithPath: arguments[2]))
    switch arguments[1] {
    case "apps":
        let icons = arguments.count > 3 ? URL(fileURLWithPath: arguments[3]) : nil
        if let icons { try FileManager.default.createDirectory(at: icons, withIntermediateDirectories: true) }
        for app in try editor.apps(icons: icons != nil) {
            print("\(app.folder)\t\(app.name)\t\(app.bundleIdentifier)\t\(app.version)\t\(app.isProtected ? "protected" : "")")
            if let icons, let icon = app.icon { try Data(icon).write(to: icons.appendingPathComponent(app.folder + ".png")) }
        }
    case "install":
        guard arguments.count > 3 else { usage() }
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("brighton-disk-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: staging) }
        for name in try editor.installIPAs(arguments[3...].map { URL(fileURLWithPath: $0) }, staging: staging) { print("installed \(name)") }
        try editor.commit()
    case "remove":
        guard arguments.count == 4 else { usage() }
        try editor.removeApp(folder: arguments[3])
        try editor.commit()
    case "put":
        guard arguments.count >= 5, let kind = ["photo": BrightonDiskEditor.Kind.photo, "inbox": .inbox, "file": .file][arguments[3]] else { usage() }
        let source = URL(fileURLWithPath: arguments[4])
        try editor.put(source, kind: kind, name: arguments.count > 5 ? arguments[5] : source.lastPathComponent)
        try editor.commit()
    case "ls":
        guard arguments.count == 4 else { usage() }
        for name in try editor.children(of: arguments[3]) { print(name) }
    case "rm":
        guard arguments.count == 4 else { usage() }
        try editor.removeItem(arguments[3])
        print(try editor.commit() ? "removed \(arguments[3])" : "no such path")
    case "cat":
        guard arguments.count == 4 else { usage() }
        FileHandle.standardOutput.write(Data(try editor.read(arguments[3])))
    default:
        usage()
    }
} catch {
    fputs("\(error)\n", stderr)
    exit(1)
}
