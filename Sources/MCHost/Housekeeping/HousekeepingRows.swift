import Darwin
import Foundation

/// The folder rows of `HousekeepingConfig` ("Never touch" and the projects whose build
/// folders may go by themselves): what a row may be, and how one is compared with the
/// folders a scan looks at.
enum HousekeepingRows {
    static let volumes = "/Volumes"
    static let network = "/Network"

    /// A full path: starts with "/", has no "." or ".." part and no control character, and
    /// fits in `HousekeepingConfig.maxExclusionBytes`.
    static func isRow(_ raw: String) -> Bool {
        guard raw.hasPrefix("/"), raw.utf8.count <= HousekeepingConfig.maxExclusionBytes,
              !raw.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
        else { return false }
        return !raw.split(separator: "/").contains { $0 == "." || $0 == ".." }
    }

    /// The valid rows, first of each, at most 50.
    static func kept(_ rows: [String]) -> [String] {
        var seen = Set<String>()
        return Array(rows.filter { isRow($0) && seen.insert($0).inserted }.prefix(HousekeepingConfig.maxExclusions))
    }

    /// Rows as a file stores them, `~` and `~/…` opened into `home`, the first of each
    /// kept. Rows that are still not full paths, or past the 50th, stay as they are
    /// (`HousekeepingConfig.damage`). Without a home a `~` row stays as written: it is not
    /// a full path, so it reads as damage and nothing is cleaned on its account.
    static func read(_ stored: [String], home: String?) -> [String] {
        var seen = Set<String>()
        return stored.map { row in
            guard let home, row == "~" || row.hasPrefix("~/") else { return row }
            return home + row.dropFirst()
        }.filter { seen.insert($0).inserted }
    }

    /// The row with doubled and trailing slashes removed, and `.` and `..` (which only a
    /// followed link brings in) taken as written.
    static func tidy(_ row: String) -> String {
        var parts: [Substring] = []
        for part in row.split(separator: "/") where part != "." {
            if part == ".." { _ = parts.popLast() } else { parts.append(part) }
        }
        return "/" + parts.joined(separator: "/")
    }

    static func roots(of scope: DiskScope) -> [String] {
        [scope.home, scope.scratchRoot, scope.appSupport] + scope.projects
    }

    /// The rows that can matter to a scan over `roots`: those in a root or holding one, as
    /// written (tidied) or by where they really are. One that cannot lead into the scope
    /// (`/etc`) is dropped; one not made yet is kept, so that it holds the moment it is
    /// made. A row on a mounted disk (`/Volumes/<name>/…`, `/Network/…`) is never resolved,
    /// since this runs on the engine and a disk may not answer: it is kept whenever a
    /// root lies on the same mount (compared without regard to case), and a `/Volumes`
    /// name that is a link (the startup disk's) is followed by reading the link only.
    static func within(_ rows: [String], roots: [String], volumes: String = volumes) -> [String] {
        rows.filter { reaches(tidy($0), roots: roots, volumes: volumes, followsAlias: true) }
    }

    private static func reaches(_ row: String, roots: [String], volumes: String, followsAlias: Bool) -> Bool {
        if touches(row, roots) { return true }
        guard let mount = mount(of: row, volumes: volumes) else { return touches(DiskScope.canonical(row), roots) }
        if roots.contains(where: { DiskScope.isInside($0.lowercased(), mount.lowercased()) }) { return true }
        guard followsAlias, let target = aliasTarget(mount, volumes: volumes) else { return false }
        return reaches(tidy(target + "/" + row.dropFirst(mount.count)), roots: roots, volumes: volumes, followsAlias: false)
    }

    private static func touches(_ path: String, _ roots: [String]) -> Bool {
        path == "/" || roots.contains { DiskScope.isInside(path, $0) || DiskScope.isInside($0, path) }
    }

    /// `/Volumes/<name>` (in `volumes`) or `/Network` for a row on a mounted disk.
    static func mount(of row: String, volumes: String = volumes) -> String? {
        if DiskScope.isInside(row, network) { return network }
        guard row.hasPrefix(volumes + "/") else { return nil }
        let name = row.dropFirst(volumes.count + 1).prefix { $0 != "/" }
        return name.isEmpty ? nil : volumes + "/" + name
    }

    /// Where a `/Volumes` entry that is a link leads, read from the folder's own listing
    /// (its entries' types) and the link itself: nothing on a mounted disk is asked.
    /// Matched without regard to case.
    static func aliasTarget(_ mount: String, volumes: String = volumes) -> String? {
        let name = String(mount.dropFirst(volumes.count + 1)).lowercased()
        guard let folder = opendir(volumes) else { return nil }
        defer { closedir(folder) }
        while let entry = readdir(folder) {
            let entryName = withUnsafeBytes(of: entry.pointee.d_name) { String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self) }
            guard entryName.lowercased() == name, entry.pointee.d_type == DT_LNK else { continue }
            var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
            let count = readlink(volumes + "/" + entryName, &buffer, Int(PATH_MAX))
            guard count > 0 else { return nil }
            let target = String(decoding: buffer.prefix(count).map { UInt8(bitPattern: $0) }, as: UTF8.self)
            return target.hasPrefix("/") ? target : volumes + "/" + target
        }
        return nil
    }

    /// Whether `checkout` (a real path) is under one of `rows`, as written or by where the
    /// row really is (a row on a mounted disk only as written).
    static func covers(_ rows: [String], _ checkout: String) -> Bool {
        rows.map(tidy).contains { row in
            DiskScope.isInside(checkout, row)
                || (mount(of: row) == nil && DiskScope.isInside(checkout, DiskScope.canonical(row)))
        }
    }
}
