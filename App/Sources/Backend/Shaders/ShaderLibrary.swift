import Foundation

/// A game's compiled shader libraries as the one file the host mounts, plus the
/// per-shader cache names the translator and the Metal stage agree on.
///
/// **The format is upstream's, not this project's.** `dm/tools/shader_lib.py` writes
/// `b-<chain>.img` beside the folder `b-<chain>/` that `dmsh_build.py` fills, and the
/// host reads it in place through an index (`dm/gfx/nvn/msl_image.h`). The image is the
/// `DMROMFS1` layout — the same one the game-data image uses — with one flat folder of
/// files and each file's data aligned to `ALIGN` bytes, because Metal is handed a
/// pointer into the mapped file:
///
///     ALIGN = 16   "of each file's data: the file is mapped by pages, so its first
///                  byte's alignment is its offset's in the image"
///
/// The files inside are named `<key>_b.metallib` and `<key>_b.json`, where `<key>` is the
/// Switch control-section key (16 hex digits) that `shader_map.tsv` column 4 names. The
/// `.json` is the replay reflection `dmsh_build.py` writes; `.metallib` and `.json` and
/// `.tsv` are what an app carries (`shader_lib.py` `APP_SUFFIXES`), and the Mac build's
/// `.metal` sources are not.
///
/// **Why a separate writer rather than `GameDataArchive`.** That one is tied to an
/// extraction manifest and a path tree; a shader library is flat, aligned and has no
/// manifest. Sharing the layout is the point; sharing the code would drag the
/// extraction model into the shader stage.
enum ShaderLibrary {

    /// `shader_lib.py`'s `ALIGN`: the alignment of each file's data in the image.
    static let alignment = 16
    /// The `DMROMFS1` header, as `romfs_image.py` writes it.
    static let headerSize = 32
    static let entrySize = 24
    static let magic = Array("DMROMFS1".utf8)
    /// What an app carries: `shader_lib.py` `APP_SUFFIXES`.
    static let appSuffixes = [".metallib", ".json", ".tsv"]
    /// The suffix of a shader's compiled library, so a name is never guessed at.
    static let librarySuffix = "_b.metallib"
    /// The suffix of a *pulling* vertex library: `shader_lib.py`'s `PULLING`
    /// (`_bp.metallib`), built by `dmsh_pull.py` for a vertex shader that reads its inputs
    /// from a buffer. An iPhone library may leave these out, which `_bp_left_out` records,
    /// so a reader that only knew `_b.metallib` would mis-handle every pulling shader.
    static let pullingSuffix = "_bp.metallib"
    /// The marker `shader_lib.py` writes into an image that has no pulling libraries.
    static let pullingLeftOutMarker = "_bp_left_out"
    static let reflectionSuffix = "_b.json"
    /// What an app's image does not carry: `shader_lib.py`'s `APP_LEAVE_OUT`, the build's
    /// own report.
    static let appLeaveOut = ["_b_build.json"]
    /// The most files a library may hold, so a damaged index cannot ask for a huge
    /// allocation on a phone. A real game's library is tens of thousands of files
    /// (Tears of the Kingdom has 28,669 shaders), so this is generous.
    static let maxFiles = 400_000
    /// The longest name the host's loader accepts, from `romfs_image.h`.
    static let maxNameLength = 0x300

    /// One file of a library.
    struct File {
        var name: String
        var bytes: [UInt8]

        /// Whether an app carries this file.
        ///
        /// The suffix decides (`shader_lib.py`'s `APP_SUFFIXES`), except for the build's own
        /// report, which is also a `.json` and is `APP_LEAVE_OUT`: it names the tools' inputs
        /// and is not something the host reads.
        var isCarriedByAnApp: Bool {
            guard !ShaderLibrary.appLeaveOut.contains(where: { name.hasSuffix($0) }) else { return false }
            return ShaderLibrary.appSuffixes.contains { name.hasSuffix($0) }
        }
    }

    struct Result {
        var fileCount: Int
        var totalBytes: Int64
        var imageBytes: Int64
        var indexBytes: Int64
        var imagePath: String
        var verifiedBytes: Int64
        var steps: [Step]
    }

    struct Step {
        var title: String
        var detail: String
    }

    enum Error: LocalizedError {
        case noFiles
        case tooManyFiles(Int, Int)
        case invalidName(String)
        case duplicateName(String)
        case writeFailed(String, String)
        case notAnImage(String)
        case imageTruncated(String)
        case indexInvalid(String)
        case verifyMismatch(String)
        case cancelled(Int, Int)

        var errorDescription: String? {
            switch self {
            case .noFiles:
                return "The shader library holds no files, so there is nothing for the host to mount."
            case .tooManyFiles(let needed, let limit):
                return "This library needs \(needed) files and one image holds \(limit)."
            case .invalidName(let name):
                return "The library holds the name \"\(name)\", which the host's loader would refuse: "
                    + "a name must be non-empty, free of \"/\" and NUL, not \".\" or \"..\", and at most "
                    + "\(maxNameLength) bytes."
            case .duplicateName(let name):
                return "The library holds \"\(name)\" twice, so one of them would be unreachable."
            case .writeFailed(let path, let why):
                return "Writing \(path) failed: \(why)"
            case .notAnImage(let why):
                return "This is not a shader library image: \(why)"
            case .imageTruncated(let why):
                return "The shader library image is incomplete: \(why)"
            case .indexInvalid(let why):
                return "The shader library's index is not usable: \(why)"
            case .verifyMismatch(let why):
                return "The shader library did not read back as written: \(why)"
            case .cancelled(let done, let total):
                return "Packing the shader library was stopped after \(done) of \(total) file(s)."
            }
        }
    }

    // MARK: - Naming

    /// The library file name for a shader key, `<key>_b.metallib`.
    static func libraryName(for key: String) -> String { key + librarySuffix }

    /// The name of a pulling vertex library for a key, `<key>_bp.metallib`.
    static func pullingName(for key: String) -> String { key + pullingSuffix }

    /// The reflection file name for a shader key, `<key>_b.json`.
    static func reflectionName(for key: String) -> String { key + reflectionSuffix }

    /// The key a library file belongs to, or nil when the name is not one.
    ///
    /// Both suffixes are accepted: `<key>_b.metallib` is the ordinary library and
    /// `<key>_bp.metallib` the pulling one, and a reader that knew only the first would
    /// report every pulling shader as an unknown file.
    static func key(ofLibraryName name: String) -> String? {
        for suffix in [librarySuffix, pullingSuffix] where name.hasSuffix(suffix) {
            let key = String(name.dropLast(suffix.count))
            guard key.count == 16, key.allSatisfy({ $0.isHexDigit }) else { return nil }
            return key.lowercased()
        }
        return nil
    }

    /// Whether a name is a pulling library.
    static func isPulling(name: String) -> Bool { name.hasSuffix(pullingSuffix) }

    /// The name of a library image, `b-<chain>.img`, and of the folder beside it.
    ///
    /// The chain version `V` is not this project's to choose. `dmsh_chain.py` computes it
    /// as the first 12 hex digits of a SHA-256 over the chain's own tool sources and the
    /// translation options, writes it into `dm/gfx/nvn/dmsh_chain.h` as `DMSH_CHAIN`, and
    /// the host is compiled with that value and **loads only** `<msl>/b-<V>/`. A build
    /// that invents its own version produces a library the host never opens.
    static func imageName(chain: String) -> String { "b-\(chain).img" }
    static func folderName(chain: String) -> String { "b-\(chain)" }

    /// Whether a string is a chain version: 12 lower-case hex digits, which is what
    /// `dmsh_chain.py` prints and `DMSH_CHAIN` holds.
    static func isChainVersion(_ chain: String) -> Bool {
        chain.count == 12 && chain.allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }

    // MARK: - Writing an image

    /// Packs a flat set of library files into one image and reads it back.
    ///
    /// The image is written to `<image>.part`, read back in full, and only then renamed,
    /// so a run that stops part-way never leaves a file the host would mount as a
    /// finished library.
    static func write(
        files: [File],
        chain: String,
        output: URL,
        isCancelled: () -> Bool = { false }
    ) throws -> Result {
        guard !files.isEmpty else { throw Error.noFiles }
        guard files.count + 1 <= maxFiles else {
            throw Error.tooManyFiles(files.count + 1, maxFiles)
        }

        var seen = Set<String>()
        for file in files {
            try check(name: file.name)
            guard seen.insert(file.name).inserted else { throw Error.duplicateName(file.name) }
        }
        // The host's loader requires each directory's children in name order, and a flat
        // library is one directory, so the order is decided here rather than by the caller.
        let ordered = files.sorted { Array($0.name.utf8).lexicographicallyPrecedes(Array($1.name.utf8)) }

        let manager = FileManager.default
        do {
            try manager.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            throw Error.writeFailed(output.lastPathComponent, error.localizedDescription)
        }

        let part = output.deletingLastPathComponent()
            .appendingPathComponent(output.lastPathComponent + ".part")
        try? manager.removeItem(at: part)
        guard manager.createFile(atPath: part.path, contents: nil) else {
            throw Error.writeFailed(part.lastPathComponent, "the image could not be created")
        }
        let handle: FileHandle
        do { handle = try FileHandle(forWritingTo: part) }
        catch { throw Error.writeFailed(part.lastPathComponent, error.localizedDescription) }

        var steps: [Step] = []
        var offsets: [UInt64] = []
        var offset = UInt64(headerSize)
        var done = 0
        var total: Int64 = 0

        do {
            try handle.seek(toOffset: offset)
            for file in ordered {
                if isCancelled() { throw Error.cancelled(done, ordered.count) }
                let padded = aligned(offset)
                if padded != offset {
                    try handle.write(contentsOf: Data(repeating: 0, count: Int(padded - offset)))
                    offset = padded
                }
                offsets.append(offset)
                try handle.write(contentsOf: Data(file.bytes))
                offset += UInt64(file.bytes.count)
                total += Int64(file.bytes.count)
                done += 1
            }

            let indexOffset = offset
            var index: [UInt8] = []
            var pool: [UInt8] = []
            index.reserveCapacity((ordered.count + 1) * entrySize)
            // Entry 0 is the root: a directory whose single child run is entries 1...n.
            appendEntry(&index, a: 1, b: UInt64(ordered.count), nameOffset: 0, nameLength: 0, type: 0)
            for (position, file) in ordered.enumerated() {
                let name = Array(file.name.utf8)
                appendEntry(
                    &index,
                    a: offsets[position],
                    b: UInt64(file.bytes.count),
                    nameOffset: pool.count,
                    nameLength: name.count,
                    type: 1
                )
                pool.append(contentsOf: name)
            }
            let indexSize = UInt64(index.count + pool.count)
            try handle.write(contentsOf: Data(index))
            try handle.write(contentsOf: Data(pool))

            var header = [UInt8](repeating: 0, count: headerSize)
            replace(&header, 0, magic)
            putU64(&header, 8, indexOffset)
            putU64(&header, 16, indexSize)
            putU64(&header, 24, UInt64(ordered.count + 1))
            try handle.seek(toOffset: 0)
            try handle.write(contentsOf: Data(header))
            try handle.synchronize()
            try handle.close()

            steps.append(Step(
                title: "Shader library written",
                detail: "\(ordered.count) file(s), \(total) byte(s), as one image with a "
                    + "\(indexSize)-byte index over \(ordered.count + 1) entries"
            ))

            // Read it back before publishing: the index and every file's bytes have to
            // come out as they went in, or the host would mount a library that disagrees
            // with the reflection beside it.
            let verified = try verify(image: part, expecting: ordered)
            steps.append(Step(
                title: "Shader library verified",
                detail: "every one of the \(ordered.count) file(s) was read back out of the image and "
                    + "compared byte for byte"
            ))

            try manager.moveItem(at: part, to: output)
            steps.append(Step(title: "Published", detail: output.lastPathComponent + " is in place"))

            return Result(
                fileCount: ordered.count,
                totalBytes: total,
                imageBytes: Int64(indexOffset + indexSize),
                indexBytes: Int64(indexSize),
                imagePath: output.path,
                verifiedBytes: verified,
                steps: steps
            )
        } catch {
            try? handle.close()
            try? manager.removeItem(at: part)
            throw error
        }
    }

    // MARK: - Reading an image back

    /// Every file in an image, checked against the rules the host's loader enforces.
    ///
    /// The checks are the ones in `dm/host/romfs_image.h`: a 32-byte header whose index
    /// ends at the end of the file, entry 0 a nameless directory, each directory's child
    /// run contiguous and in name order, names the loader would accept, and every file's
    /// range inside the data region. A library this reader accepts is one the host's
    /// loader accepts — subject to the same caveat the game-data image carries, that this
    /// is a transcription of that loader rather than the C itself.
    static func read(at url: URL) throws -> [File] {
        let attributes = (try? FileManager.default.attributesOfItem(atPath: url.path)) ?? [:]
        guard let size = (attributes[.size] as? NSNumber)?.int64Value else {
            throw Error.notAnImage("there is no image at \(url.path)")
        }
        let length = UInt64(max(0, size))
        guard length >= UInt64(headerSize) else {
            throw Error.notAnImage("it is \(length) bytes, shorter than the 32-byte header")
        }
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: url) }
        catch { throw Error.notAnImage(error.localizedDescription) }
        defer { try? handle.close() }

        let head = try handle.read(upToCount: headerSize) ?? Data()
        let header = [UInt8](head)
        guard header.count == headerSize else { throw Error.notAnImage("its header is short") }
        guard Array(header[0..<8]) == magic else {
            throw Error.notAnImage("its magic is not \(String(decoding: magic, as: UTF8.self))")
        }
        let indexOffset = u64(header, 8)
        let indexSize = u64(header, 16)
        let count = u64(header, 24)
        guard count > 0 else { throw Error.indexInvalid("it claims no entries") }
        guard indexOffset >= UInt64(headerSize), indexOffset <= length else {
            throw Error.imageTruncated("its index starts at \(indexOffset) and the file is \(length) bytes")
        }
        guard indexSize == length - indexOffset else {
            throw Error.imageTruncated(
                "its index is \(indexSize) bytes at \(indexOffset) and the file is \(length) bytes, so it "
                    + "does not end at the end of the file"
            )
        }
        guard count <= UInt64(maxFiles), indexSize <= UInt64(Int.max) else {
            throw Error.indexInvalid("it claims \(count) entries")
        }
        let entries = Int(count)
        guard indexSize >= UInt64(entries) * UInt64(entrySize) else {
            throw Error.indexInvalid("its index is too small for \(entries) entries")
        }

        try handle.seek(toOffset: indexOffset)
        let indexData = try handle.read(upToCount: Int(indexSize)) ?? Data()
        let bytes = [UInt8](indexData)
        guard bytes.count == Int(indexSize) else { throw Error.imageTruncated("its index could not be read") }
        let poolStart = entries * entrySize
        let poolSize = bytes.count - poolStart

        struct Entry { var a: UInt64; var b: UInt64; var name: String; var isDirectory: Bool }
        var table: [Entry] = []
        table.reserveCapacity(entries)
        for position in 0..<entries {
            let at = position * entrySize
            let a = u64(bytes, at)
            let b = u64(bytes, at + 8)
            let nameOffset = Int(u32(bytes, at + 16))
            let nameLength = Int(u16(bytes, at + 20))
            let type = bytes[at + 22]
            let flags = bytes[at + 23]
            guard type <= 1 else { throw Error.indexInvalid("entry \(position) has type \(type)") }
            guard flags == 0 else {
                throw Error.indexInvalid(
                    "entry \(position) carries flags \(flags); a shader library has no damaged-file flag"
                )
            }
            guard nameOffset <= poolSize, nameLength <= poolSize - nameOffset else {
                throw Error.indexInvalid("entry \(position) names bytes outside the name pool")
            }
            let start = poolStart + nameOffset
            guard let name = String(bytes: bytes[start..<(start + nameLength)], encoding: .utf8) else {
                throw Error.indexInvalid("entry \(position) has a name that is not UTF-8")
            }
            if position == 0 {
                guard type == 0, name.isEmpty else {
                    throw Error.indexInvalid("entry 0 is not a nameless directory")
                }
            } else {
                try check(name: name)
            }
            table.append(Entry(a: a, b: b, name: name, isDirectory: type == 0))
        }

        var nextChild: UInt64 = 1
        for (position, entry) in table.enumerated() {
            if entry.isDirectory {
                guard entry.a == nextChild, entry.a > UInt64(position),
                      entry.a <= count, entry.b <= count - entry.a else {
                    throw Error.indexInvalid(
                        "directory \(position) starts its children at \(entry.a) where the run before it "
                            + "ended at \(nextChild)"
                    )
                }
                nextChild = entry.a + entry.b
            } else {
                guard entry.a >= UInt64(headerSize), entry.a <= indexOffset,
                      entry.b <= indexOffset - entry.a else {
                    throw Error.indexInvalid("file \(position) names bytes outside the image's data")
                }
            }
        }
        guard nextChild == count else {
            throw Error.indexInvalid("the index holds \(count) entries and its directories own only \(nextChild)")
        }
        for (position, entry) in table.enumerated() where entry.isDirectory {
            var previous: [UInt8]?
            for child in Int(entry.a)..<Int(entry.a + entry.b) {
                let name = Array(table[child].name.utf8)
                if let previous, !previous.lexicographicallyPrecedes(name) {
                    throw Error.indexInvalid(
                        "directory \(position) does not list its children in name order at entry \(child)"
                    )
                }
                previous = name
            }
        }

        // The root's child run is the whole library, since a library is one flat folder.
        guard table[0].b == count - 1 else {
            throw Error.indexInvalid("the root does not own every entry")
        }

        var out: [File] = []
        out.reserveCapacity(entries - 1)
        for entry in table.dropFirst() {
            try handle.seek(toOffset: entry.a)
            let piece = try handle.read(upToCount: Int(entry.b)) ?? Data()
            guard piece.count == Int(entry.b) else {
                throw Error.imageTruncated("\(entry.name) could not be read whole")
            }
            out.append(File(name: entry.name, bytes: [UInt8](piece)))
        }
        return out
    }

    /// Reads an image back and compares it with what was written.
    @discardableResult
    static func verify(image url: URL, expecting files: [File]) throws -> Int64 {
        let read = try ShaderLibrary.read(at: url)
        var expected: [String: File] = [:]
        for file in files { expected[file.name] = file }
        var total: Int64 = 0
        for file in read {
            guard let want = expected[file.name] else {
                throw Error.verifyMismatch("the image holds \(file.name), which was not written")
            }
            guard file.bytes == want.bytes else {
                throw Error.verifyMismatch("\(file.name) reads back with different bytes")
            }
            total += Int64(file.bytes.count)
        }
        guard read.count == files.count else {
            throw Error.verifyMismatch(
                "the image holds \(read.count) file(s) and \(files.count) were written"
            )
        }
        return total
    }

    // MARK: - Names the loader accepts

    /// The loader's rules for a name, from `romfs_image.h`'s per-entry check.
    static func check(name: String) throws {
        guard !name.isEmpty, name.utf8.count <= maxNameLength else { throw Error.invalidName(name) }
        guard !name.contains("/"), !name.contains("\0") else { throw Error.invalidName(name) }
        guard name != ".", name != ".." else { throw Error.invalidName(name) }
    }

    // MARK: - Small helpers

    /// The next multiple of `alignment` at or after `value`.
    static func aligned(_ value: UInt64) -> UInt64 {
        let a = UInt64(alignment)
        let remainder = value % a
        return remainder == 0 ? value : value + (a - remainder)
    }

    private static func appendEntry(
        _ index: inout [UInt8],
        a: UInt64,
        b: UInt64,
        nameOffset: Int,
        nameLength: Int,
        type: UInt8
    ) {
        for byte in 0..<8 { index.append(UInt8(truncatingIfNeeded: a >> (8 * UInt64(byte)))) }
        for byte in 0..<8 { index.append(UInt8(truncatingIfNeeded: b >> (8 * UInt64(byte)))) }
        let offset = UInt32(truncatingIfNeeded: nameOffset)
        for byte in 0..<4 { index.append(UInt8(truncatingIfNeeded: offset >> (8 * UInt64(byte)))) }
        let length = UInt16(truncatingIfNeeded: nameLength)
        for byte in 0..<2 { index.append(UInt8(truncatingIfNeeded: length >> (8 * UInt64(byte)))) }
        index.append(type)
        index.append(0)
    }

    private static func u16(_ bytes: [UInt8], _ at: Int) -> UInt16 {
        guard at >= 0, at + 2 <= bytes.count else { return 0 }
        return UInt16(bytes[at]) | UInt16(bytes[at + 1]) << 8
    }

    private static func u32(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        guard at >= 0, at + 4 <= bytes.count else { return 0 }
        return UInt32(bytes[at])
            | UInt32(bytes[at + 1]) << 8
            | UInt32(bytes[at + 2]) << 16
            | UInt32(bytes[at + 3]) << 24
    }

    private static func u64(_ bytes: [UInt8], _ at: Int) -> UInt64 {
        guard at >= 0, at + 8 <= bytes.count else { return 0 }
        var value: UInt64 = 0
        for index in (0..<8).reversed() { value = (value << 8) | UInt64(bytes[at + index]) }
        return value
    }

    private static func putU64(_ bytes: inout [UInt8], _ at: Int, _ value: UInt64) {
        guard at >= 0, at + 8 <= bytes.count else { return }
        for byte in 0..<8 { bytes[at + byte] = UInt8(truncatingIfNeeded: value >> (8 * UInt64(byte))) }
    }

    private static func replace(_ bytes: inout [UInt8], _ at: Int, _ value: [UInt8]) {
        guard at >= 0, at + value.count <= bytes.count else { return }
        bytes.replaceSubrange(at..<(at + value.count), with: value)
    }
}
