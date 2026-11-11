import Foundation

/// What a game package's own bytes tell us. Nothing here guesses from a file
/// name: a container is identified by its header, and a file whose header we do
/// not recognise is reported as unrecognised rather than assumed.
enum PackageInspector {

    struct Result {
        var kind: PackageKind
        var summary: String
    }

    /// Header bytes are all we need, and all we read: a 4 GB dump costs one
    /// small read, which matters when the file sits on iCloud or a slow
    /// external drive.
    static func inspect(url: URL) -> Result {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return Result(kind: .unknown, summary: "The file could not be opened.")
        }
        defer { try? handle.close() }

        let header: Data
        do {
            header = try handle.read(upToCount: 0x400) ?? Data()
        } catch {
            return Result(kind: .unknown, summary: "The file could not be read: \(error.localizedDescription)")
        }

        if header.count < 4 {
            return Result(kind: .unknown, summary: "The file is too short to hold a package header.")
        }

        // PFS0: the NSP layout. An NSZ keeps the same header, with its NCAs
        // compressed inside, so the header alone cannot tell the two apart.
        if header.starts(with: Array("PFS0".utf8)) {
            let files = count(in: header, at: 4)
            return Result(
                kind: .nsp,
                summary: "PFS0 container with \(files) file\(files == 1 ? "" : "s"). "
                    + "An NSZ keeps this header too, with compressed members."
            )
        }

        // XCI: a game card image carries its root header at 0x100.
        if header.count >= 0x104, header[0x100..<0x104].elementsEqual(Array("HEAD".utf8)) {
            return Result(kind: .xci, summary: "XCI game card image.")
        }

        // XCZ is an XCI whose members are compressed; the header is unchanged,
        // so it reads as an XCI here.
        if header.starts(with: Array("NUP".utf8)) {
            return Result(kind: .nup, summary: "NUP container (Switch 2).")
        }

        // Hex, not an ASCII rendering: a header dump is read by people
        // comparing it against a format document, and hex never depends on how
        // an unprintable byte is escaped.
        let magic = header.prefix(4).map { String(format: "%02X", $0) }.joined(separator: " ")
        return Result(kind: .unknown, summary: "Unrecognised header (\(magic)).")
    }

    private static func count(in header: Data, at offset: Int) -> Int {
        guard header.count >= offset + 4 else { return 0 }
        let value = header[offset..<(offset + 4)].withUnsafeBytes { raw in
            raw.loadUnaligned(as: UInt32.self)
        }
        // A corrupt header can claim millions of files; the count is only
        // shown, so a plausible cap keeps the message honest.
        return Int(min(value, 99_999))
    }

    /// Recursively lists a folder of packages, skipping anything that is not a
    /// regular file so a stray directory cannot stall the walk.
    static func scan(folder: URL) -> [GameFile] {
        let manager = FileManager.default
        guard let enumerator = manager.enumerator(
            at: folder,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var files: [GameFile] = []
        let basePath = folder.standardizedFileURL.path

        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values?.isRegularFile == true else { continue }
            let result = inspect(url: url)
            var path = url.standardizedFileURL.path
            if path.hasPrefix(basePath) { path = String(path.dropFirst(basePath.count)) }
            path = path.hasPrefix("/") ? String(path.dropFirst()) : path
            files.append(
                GameFile(
                    relativePath: path,
                    size: Int64(values?.fileSize ?? 0),
                    kind: result.kind,
                    summary: result.summary
                )
            )
        }
        return files.sorted { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }
    }
}
