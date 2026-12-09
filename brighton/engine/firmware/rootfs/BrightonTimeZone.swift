import Foundation

// points the ios /var/db/timezone/localtime at the zone of the android device that
// configures it. ios reads that link at boot, and the ios clock comes from the host
// through brighton_netd. the firmware's zone data is from 2013 (moscow is still utc+4),
// so a zone whose offset today differs from the device's becomes the fixed Etc/GMT zone
enum BrightonTimeZone {
    static let link = "/private/var/db/timezone/localtime"
    private static let zoneinfo = "/usr/share/zoneinfo/"

    // zone file names to try for an android zone id, best match first, empty for an id that
    // is not a zone name. custom ids such as GMT+03:00 become the inverted Etc/GMT-3
    static func candidates(for id: String) -> [String] {
        guard !id.isEmpty, id.utf8.count <= 64,
              id.utf8.allSatisfy({ $0 == 0x2B || $0 == 0x2D || $0 == 0x2F || $0 == 0x3A || $0 == 0x5F || ($0 | 0x20 >= 0x61 && $0 | 0x20 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) }),
              !id.hasPrefix("/"), !id.hasPrefix("-"), !id.contains("//"), !id.contains("..") else { return [] }
        var names = [id, "Etc/" + id]
        if let hours = wholeHourOffset(id) {
            names.append(hours == 0 ? "Etc/GMT" : "Etc/GMT" + (hours > 0 ? "-" : "+") + String(abs(hours)))
        }
        return names
    }

    private static func wholeHourOffset(_ id: String) -> Int? {
        for prefix in ["GMT", "UTC"] where id.hasPrefix(prefix) {
            let rest = id.dropFirst(prefix.count)
            guard let sign = rest.first, sign == "+" || sign == "-" else { return nil }
            let parts = rest.dropFirst().split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count <= 2, let hours = Int(parts[0]), parts[0].count <= 2, (0...14).contains(hours) else { return nil }
            if parts.count == 2, parts[1] != "00" { return nil }
            return sign == "-" ? -hours : hours
        }
        return nil
    }

    // the zone file the link will name: the android zone when the ios rules give the same
    // offset as the device has now, else the fixed whole hour zone of the device
    static func choose(_ id: String, offset: Int?, now: Date = Date(), in builder: RootFilesystemBuilder) throws -> String {
        guard let name = candidates(for: id).first(where: { builder.contains(zoneinfo + $0) }) else {
            throw HFSPlusError.unsupported("time zone \(id) is not in the ios")
        }
        guard let offset, offset % 3600 == 0, (-12 * 3600...14 * 3600).contains(offset),
              let ios = try iosOffset(of: name, at: now, in: builder), ios != offset else { return name }
        let hours = offset / 3600
        let fixed = hours == 0 ? "Etc/GMT" : "Etc/GMT" + (hours > 0 ? "-" : "+") + String(abs(hours))
        return builder.contains(zoneinfo + fixed) ? fixed : name
    }

    static func install(_ id: String, offset: Int? = nil, in builder: RootFilesystemBuilder) throws {
        let name = try choose(id, offset: offset, in: builder)
        try builder.installSymbolicLink(link, target: zoneinfo + name, owner: 0, group: 0)
    }

    // utc offset in seconds that the zone file gives at `date`, nil when the file is not tzif data
    static func iosOffset(of name: String, at date: Date, in builder: RootFilesystemBuilder) throws -> Int? {
        var path = zoneinfo + name
        var data = try builder.contents(of: path)
        // a zone file can be a link to another one
        for _ in 0..<8 where !data.starts(with: Array("TZif".utf8)) {
            let target = String(decoding: data, as: UTF8.self)
            guard !target.isEmpty, data.count < 256 else { return nil }
            path = target.hasPrefix("/") ? target : (path as NSString).deletingLastPathComponent + "/" + target
            data = try builder.contents(of: path)
        }
        guard data.count >= 44, data.starts(with: Array("TZif".utf8)) else { return nil }
        func word(_ at: Int) -> Int? {
            guard at >= 0, at + 4 <= data.count else { return nil }
            return Int(UInt32(data[at]) << 24 | UInt32(data[at + 1]) << 16 | UInt32(data[at + 2]) << 8 | UInt32(data[at + 3]))
        }
        guard let timeCount = word(32), let typeCount = word(36), timeCount <= 4096, typeCount >= 1, typeCount <= 256 else { return nil }
        let times = 44, types = times + timeCount * 4, infos = types + timeCount
        guard infos + typeCount * 6 <= data.count else { return nil }
        func info(_ index: Int) -> Int? {
            guard index < typeCount, let raw = word(infos + index * 6) else { return nil }
            return Int(Int32(truncatingIfNeeded: raw))
        }
        let now = Int(date.timeIntervalSince1970)
        var type = 0
        for index in 0..<timeCount {
            guard let time = word(times + index * 4) else { return nil }
            if Int(Int32(truncatingIfNeeded: time)) > now { break }
            type = Int(data[types + index])
        }
        return info(type)
    }
}
