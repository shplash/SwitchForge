import Foundation
import Compression

/// A streaming ZIP writer, which is what an IPA is: a zip whose root holds `Payload/`.
///
/// **Why not `FileManager`'s archive APIs.** There are none on iOS, and a build has to
/// write gigabytes without holding them: an app is hundreds of megabytes and a shader
/// library can be more. So entries are streamed from a file into the archive in pieces,
/// with the CRC computed as they go and the sizes patched into the local header
/// afterwards.
///
/// **The format is the ordinary one**, and the parts that matter to a sideloader are
/// the ones `dm/ios/tools/pack_ipa.py` also gets right: folders get their own entries
/// ending in `/`, the executable keeps its Unix mode so it stays executable, names that
/// are not ASCII set the UTF-8 flag, and a size or offset past its 32-bit field goes to
/// a zip64 record. A deflated entry that does not come out smaller is stored instead,
/// which is zip's own rule and what makes an already-compressed payload no larger.
enum ZipWriter {

    enum Method: UInt16 {
        case stored = 0
        case deflated = 8
    }

    /// One file to put into the archive.
    struct Entry {
        /// Its path in the archive, with `/` separators. A folder's ends in `/`.
        var name: String
        /// Where its bytes are. Ignored for a folder.
        var source: URL?
        /// Whether it is a folder, which decides the mode and the trailing slash.
        var isDirectory: Bool
        /// The Unix mode the entry keeps: `0o755` for the executable and for folders,
        /// `0o644` for everything else.
        var mode: UInt16
        /// Its modification time, so an installed app has a plausible date.
        var modified: Date

        static func file(_ name: String, at source: URL, executable: Bool = false, modified: Date = Date()) -> Entry {
            Entry(
                name: name,
                source: source,
                isDirectory: false,
                mode: executable ? 0o100755 : 0o100644,
                modified: modified
            )
        }

        static func folder(_ name: String, modified: Date = Date()) -> Entry {
            let path = name.hasSuffix("/") ? name : name + "/"
            return Entry(name: path, source: nil, isDirectory: true, mode: 0o040755, modified: modified)
        }
    }

    struct Result {
        var entryCount: Int
        var fileCount: Int
        var uncompressedBytes: Int64
        var compressedBytes: Int64
        var path: String
        var steps: [Step]
    }

    struct Step {
        var title: String
        var detail: String
    }

    enum Error: LocalizedError {
        case noEntries
        case duplicateName(String)
        case invalidName(String)
        case missingSource(String)
        case writeFailed(String, String)
        case archiveTooLarge(String)

        var errorDescription: String? {
            switch self {
            case .noEntries:
                return "The archive would hold no entries, so there is nothing to install."
            case .duplicateName(let name):
                return "Two entries would take the name \(name) in the archive."
            case .invalidName(let name):
                return "\(name) is not a usable name inside an archive."
            case .missingSource(let name):
                return "The file for \(name) is not on disk."
            case .writeFailed(let name, let why):
                return "Writing \(name) into the archive failed: \(why)"
            case .archiveTooLarge(let why):
                return "The archive cannot be written: \(why)"
            }
        }
    }

    /// The chunk a file is read and deflated in.
    static let chunkSize = 1 << 20
    /// The most a zip64 field holds, and the threshold that sends a value to one.
    static let max32: UInt64 = 0xFFFF_FFFF
    static let max16: UInt64 = 0xFFFF
    /// Zip's own rule: a deflated entry at least this large is worth trying.
    static let minDeflateBytes = 32

    // MARK: - Writing

    /// Writes an archive to `<output>.part` and renames it at the end, so a run that is
    /// stopped leaves no file that looks like a finished IPA.
    static func write(
        entries: [Entry],
        to output: URL,
        isCancelled: () -> Bool = { false }
    ) throws -> Result {
        guard !entries.isEmpty else { throw Error.noEntries }
        var seen = Set<String>()
        for entry in entries {
            try check(name: entry.name, isDirectory: entry.isDirectory)
            guard seen.insert(entry.name).inserted else { throw Error.duplicateName(entry.name) }
            if !entry.isDirectory {
                guard let source = entry.source,
                      FileManager.default.fileExists(atPath: source.path) else {
                    throw Error.missingSource(entry.name)
                }
            }
        }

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
            throw Error.writeFailed(part.lastPathComponent, "the archive could not be created")
        }
        let out: FileHandle
        do { out = try FileHandle(forWritingTo: part) }
        catch { throw Error.writeFailed(part.lastPathComponent, error.localizedDescription) }

        var offset: UInt64 = 0
        var central: [UInt8] = []
        var files = 0
        var totalIn: Int64 = 0
        var totalOut: Int64 = 0
        let needsZip64 = entries.count > Int(max16)

        func emit(_ bytes: [UInt8]) throws {
            try out.write(contentsOf: Data(bytes))
            offset += UInt64(bytes.count)
        }

        do {
            for entry in entries {
                if isCancelled() { throw Error.writeFailed(entry.name, "the build was stopped") }
                let nameBytes = Array(entry.name.utf8)
                let utf8Flag: UInt16 = nameBytes.contains { $0 > 0x7F } ? 0x0800 : 0
                let (time, date) = dosStamp(entry.modified)
                let localOffset = offset
                // A local header is 30 fixed bytes plus the name. The space is reserved
                // before the data is streamed, so the data goes where it will stay and
                // the header is written into the gap afterwards. Writing the data first
                // and the header at its start would overwrite the first 30-odd bytes of
                // the entry — an archive whose every file is corrupt by one header's
                // length, which a CRC check would report as damage.
                let headerLength = 30 + nameBytes.count
                try emit([UInt8](repeating: 0, count: headerLength))

                let crc: UInt32
                let compressedSize: UInt64
                let uncompressedSize: UInt64
                let method: Method

                if entry.isDirectory {
                    crc = 0
                    compressedSize = 0
                    uncompressedSize = 0
                    method = .stored
                } else {
                    guard let source = entry.source else { throw Error.missingSource(entry.name) }
                    // The sizes are only known after the data has been written, which is
                    // why the header is filled in below rather than as it is laid out.
                    let start = offset
                    let written = try stream(source: source, into: out, isCancelled: isCancelled)
                    // `stream` writes straight to the handle, so it reports how many bytes
                    // it put there; `offset` is not advanced by those writes. Reading the
                    // size off `offset - start` would give 0 for every entry.
                    compressedSize = written.written
                    offset = start + written.written
                    uncompressedSize = written.bytes
                    crc = written.crc
                    method = written.method
                    files += 1
                    totalIn += Int64(uncompressedSize)
                    totalOut += Int64(compressedSize)
                }

                var local: [UInt8] = []
                put32(&local, 0x04034b50)                          // local file header
                put16(&local, 20)                                   // version needed
                put16(&local, utf8Flag)                             // flags
                put16(&local, method.rawValue)
                put16(&local, time)
                put16(&local, date)
                put32(&local, crc)
                put32(&local, UInt32(truncatingIfNeeded: min(compressedSize, max32)))
                put32(&local, UInt32(truncatingIfNeeded: min(uncompressedSize, max32)))
                put16(&local, UInt16(truncatingIfNeeded: nameBytes.count))
                put16(&local, 0)                                    // extra length
                local.append(contentsOf: nameBytes)
                guard local.count == headerLength else {
                    throw Error.writeFailed(
                        entry.name,
                        "its header is \(local.count) bytes where \(headerLength) were reserved"
                    )
                }

                // The gap is exactly the header's size, so filling it in leaves every
                // byte of the data where it was streamed.
                try out.seek(toOffset: localOffset)
                try out.write(contentsOf: Data(local))
                offset = localOffset + UInt64(headerLength) + compressedSize
                try out.seek(toOffset: offset)

                var record: [UInt8] = []
                put32(&record, 0x02014b50)                          // central directory header
                put16(&record, 0x031E)                              // made by: Unix, 3.0
                put16(&record, 20)
                put16(&record, utf8Flag)
                put16(&record, method.rawValue)
                put16(&record, time)
                put16(&record, date)
                put32(&record, crc)
                put32(&record, UInt32(truncatingIfNeeded: min(compressedSize, max32)))
                put32(&record, UInt32(truncatingIfNeeded: min(uncompressedSize, max32)))
                put16(&record, UInt16(truncatingIfNeeded: nameBytes.count))
                put16(&record, 0)                                   // extra length
                put16(&record, 0)                                   // comment length
                put16(&record, 0)                                   // disk number
                put16(&record, 0)                                   // internal attributes
                put32(&record, UInt32(entry.mode) << 16)            // external attributes: the Unix mode
                put32(&record, UInt32(truncatingIfNeeded: min(localOffset, max32)))
                record.append(contentsOf: nameBytes)
                central.append(contentsOf: record)
            }

            let directoryOffset = offset
            try emit(central)

            var end: [UInt8] = []
            put32(&end, 0x06054b50)                                 // end of central directory
            put16(&end, 0)                                          // disk
            put16(&end, 0)                                          // directory's disk
            put16(&end, UInt16(truncatingIfNeeded: min(UInt64(entries.count), max16)))
            put16(&end, UInt16(truncatingIfNeeded: min(UInt64(entries.count), max16)))
            put32(&end, UInt32(truncatingIfNeeded: min(UInt64(central.count), max32)))
            put32(&end, UInt32(truncatingIfNeeded: min(directoryOffset, max32)))
            put16(&end, 0)                                          // comment length
            try emit(end)

            try out.synchronize()
            try out.close()

            // A count, an offset or a size past its 32-bit field makes an archive no
            // reader can open, and zip64 is only correct when every record agrees. This
            // project refuses rather than writing one it cannot verify.
            if needsZip64 || directoryOffset > max32 || UInt64(central.count) > max32 {
                throw Error.archiveTooLarge(
                    "this build needs \(entries.count) entries and a \(offset)-byte archive, past what a "
                        + "zip32 archive holds; zip64 is not written yet"
                )
            }

            try manager.moveItem(at: part, to: output)
            return Result(
                entryCount: entries.count,
                fileCount: files,
                uncompressedBytes: totalIn,
                compressedBytes: totalOut,
                path: output.path,
                steps: [
                    Step(
                        title: "Archive written",
                        detail: "\(entries.count) entries (\(files) file(s)), \(totalIn) byte(s) in, "
                            + "\(totalOut) byte(s) stored, \(offset) bytes in all"
                    ),
                    Step(title: "Published", detail: output.lastPathComponent + " is in place")
                ]
            )
        } catch {
            try? out.close()
            try? manager.removeItem(at: part)
            throw error
        }
    }

    /// Streams one file into the archive, deflating it when that makes it smaller.
    ///
    /// The file is read once, computing its CRC and its deflate stream. Deflate is a
    /// stream, so a file that does not shrink has to be written a second time, stored;
    /// that second pass only happens for data that is already compressed.
    ///
    /// **A deflate that fails means stored, never a short stream.** A truncated deflate
    /// record would produce an archive whose entry inflates to the wrong size, so any
    /// error from the compressor discards the deflated bytes and the file is stored.
    ///
    /// It reports `written`, the number of bytes it put into the archive, because it writes
    /// straight to the handle and the caller's own position counter cannot see them.
    private static func stream(
        source: URL,
        into out: FileHandle,
        isCancelled: () -> Bool
    ) throws -> (bytes: UInt64, written: UInt64, crc: UInt32, method: Method) {
        let input: FileHandle
        do { input = try FileHandle(forReadingFrom: source) }
        catch { throw Error.writeFailed(source.lastPathComponent, error.localizedDescription) }
        defer { try? input.close() }

        var crc = CRC32()
        var bytes: UInt64 = 0
        var deflated: [UInt8] = []
        let deflater = Deflater()
        var worthDeflating = true

        do {
            while true {
                if isCancelled() { throw Error.writeFailed(source.lastPathComponent, "the build was stopped") }
                let piece = try input.read(upToCount: chunkSize) ?? Data()
                if piece.isEmpty { break }
                crc.update(piece)
                bytes += UInt64(piece.count)
                if worthDeflating {
                    deflated.append(contentsOf: deflater.compress(piece))
                    // A file whose deflate has already outgrown it is not going to shrink,
                    // and a compressor that failed is not going to be written.
                    if deflater.failed || deflated.count > Int(bytes) {
                        worthDeflating = false
                        deflated = []
                    }
                }
            }
            if worthDeflating {
                deflated.append(contentsOf: deflater.finish())
                if deflater.failed { worthDeflating = false; deflated = [] }
            }
        } catch let error as Error {
            throw error
        } catch {
            throw Error.writeFailed(source.lastPathComponent, error.localizedDescription)
        }

        let value = crc.finalize()
        if worthDeflating, bytes >= UInt64(minDeflateBytes), deflated.count < Int(bytes) {
            try out.write(contentsOf: Data(deflated))
            return (bytes, UInt64(deflated.count), value, .deflated)
        }

        // Stored: the bytes again, verbatim.
        var stored: UInt64 = 0
        do {
            try input.seek(toOffset: 0)
            while true {
                let piece = try input.read(upToCount: chunkSize) ?? Data()
                if piece.isEmpty { break }
                try out.write(contentsOf: piece)
                stored += UInt64(piece.count)
            }
        } catch {
            throw Error.writeFailed(source.lastPathComponent, error.localizedDescription)
        }
        return (bytes, stored, value, .stored)
    }

    // MARK: - Reading an archive back

    /// The entries an archive holds, from its central directory.
    ///
    /// This is a reader, not a validator of everything zip allows: it is what a test
    /// uses to prove a written archive is readable, and what the packaging stage uses to
    /// check that the app it produced carries what it should.
    struct EntryInfo {
        var name: String
        var isDirectory: Bool
        var compressedSize: UInt64
        var uncompressedSize: UInt64
        var crc: UInt32
        var method: UInt16
        var mode: UInt16
        var localOffset: UInt64
    }

    static func read(at url: URL) throws -> [EntryInfo] {
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: url) }
        catch { throw Error.writeFailed(url.lastPathComponent, error.localizedDescription) }
        defer { try? handle.close() }
        let total: UInt64
        do { total = try handle.seekToEnd() }
        catch { throw Error.writeFailed(url.lastPathComponent, error.localizedDescription) }
        guard total >= 22 else {
            throw Error.writeFailed(url.lastPathComponent, "it is too short to be an archive")
        }

        // Only the tail is read to find the end record, because an archive is read on a
        // phone: an IPA of a few hundred megabytes must not be loaded to list what is in
        // it. A comment may follow the record, so the window is the record's own size plus
        // the longest comment a zip32 archive can carry.
        let tailLength = Int(min(total, UInt64(22 + Int(max16))))
        do { try handle.seek(toOffset: total - UInt64(tailLength)) }
        catch { throw Error.writeFailed(url.lastPathComponent, error.localizedDescription) }
        let tail = [UInt8](try handle.read(upToCount: tailLength) ?? Data())
        guard tail.count == tailLength else {
            throw Error.writeFailed(url.lastPathComponent, "its end could not be read")
        }

        // The end record is found from the back, since a comment may follow it.
        var endAt = -1
        var cursor = tail.count - 22
        while cursor >= 0 {
            if u32(tail, cursor) == 0x06054b50 { endAt = cursor; break }
            cursor -= 1
        }
        guard endAt >= 0 else {
            throw Error.writeFailed(url.lastPathComponent, "it has no end-of-directory record")
        }
        let count = Int(u16(tail, endAt + 10))
        let directorySize = UInt64(u32(tail, endAt + 12))
        let directoryOffset = UInt64(u32(tail, endAt + 16))
        guard directoryOffset <= total, directorySize <= total - directoryOffset,
              directorySize <= UInt64(Int.max) else {
            throw Error.writeFailed(url.lastPathComponent, "its directory is not inside the file")
        }

        // Then the central directory alone, which is the only other part this reader needs.
        do { try handle.seek(toOffset: directoryOffset) }
        catch { throw Error.writeFailed(url.lastPathComponent, error.localizedDescription) }
        let bytes = [UInt8](try handle.read(upToCount: Int(directorySize)) ?? Data())
        guard bytes.count == Int(directorySize) else {
            throw Error.writeFailed(url.lastPathComponent, "its directory could not be read whole")
        }

        var out: [EntryInfo] = []
        out.reserveCapacity(count)
        var at = 0
        for _ in 0..<count {
            guard at + 46 <= bytes.count, u32(bytes, at) == 0x02014b50 else {
                throw Error.writeFailed(url.lastPathComponent, "a directory record is not where it should be")
            }
            let method = u16(bytes, at + 10)
            let crc = u32(bytes, at + 16)
            let compressedSize = UInt64(u32(bytes, at + 20))
            let uncompressedSize = UInt64(u32(bytes, at + 24))
            let nameLength = Int(u16(bytes, at + 28))
            let extraLength = Int(u16(bytes, at + 30))
            let commentLength = Int(u16(bytes, at + 32))
            let mode = UInt16(truncatingIfNeeded: u32(bytes, at + 38) >> 16)
            let localOffset = UInt64(u32(bytes, at + 42))
            let nameStart = at + 46
            guard nameStart + nameLength <= bytes.count else {
                throw Error.writeFailed(url.lastPathComponent, "an entry's name runs past the directory")
            }
            let name = String(decoding: bytes[nameStart..<(nameStart + nameLength)], as: UTF8.self)
            out.append(EntryInfo(
                name: name,
                isDirectory: name.hasSuffix("/"),
                compressedSize: compressedSize,
                uncompressedSize: uncompressedSize,
                crc: crc,
                method: method,
                mode: mode,
                localOffset: localOffset
            ))
            at = nameStart + nameLength + extraLength + commentLength
        }
        return out
    }

    /// One entry's bytes, inflated when it was deflated.
    ///
    /// Only that entry is read: the local header to find where its data starts, then its
    /// compressed bytes. A file of a hundred megabytes costs a hundred megabytes, not the
    /// whole archive, which matters on a phone.
    static func contents(of entry: EntryInfo, in url: URL) throws -> [UInt8] {
        guard entry.compressedSize <= UInt64(Int.max), entry.uncompressedSize <= UInt64(Int.max) else {
            throw Error.writeFailed(entry.name, "it is larger than this reader can address")
        }
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: url) }
        catch { throw Error.writeFailed(url.lastPathComponent, error.localizedDescription) }
        defer { try? handle.close() }

        do { try handle.seek(toOffset: entry.localOffset) }
        catch { throw Error.writeFailed(entry.name, error.localizedDescription) }
        let head = [UInt8](try handle.read(upToCount: 30) ?? Data())
        guard head.count == 30, u32(head, 0) == 0x04034b50 else {
            throw Error.writeFailed(url.lastPathComponent, "an entry's header is not where its directory says")
        }
        let skip = UInt64(u16(head, 26)) + UInt64(u16(head, 28))
        do { try handle.seek(toOffset: entry.localOffset + 30 + skip) }
        catch { throw Error.writeFailed(entry.name, error.localizedDescription) }
        let raw = [UInt8](try handle.read(upToCount: Int(entry.compressedSize)) ?? Data())
        guard raw.count == Int(entry.compressedSize) else {
            throw Error.writeFailed(entry.name, "its bytes run past the end of the file")
        }
        guard entry.method == Method.deflated.rawValue else { return raw }
        return try Inflater.inflate(raw, expecting: Int(entry.uncompressedSize))
    }

    // MARK: - CRC-32

    /// The CRC zip uses, table-driven, over a stream.
    struct CRC32 {
        private static let table: [UInt32] = (0..<256).map { index -> UInt32 in
            var value = UInt32(index)
            for _ in 0..<8 {
                value = (value & 1) != 0 ? (value >> 1) ^ 0xEDB8_8320 : value >> 1
            }
            return value
        }

        private var running: UInt32 = 0xFFFF_FFFF

        mutating func update(_ data: Data) {
            for byte in data { running = (running >> 8) ^ Self.table[Int((running ^ UInt32(byte)) & 0xFF)] }
        }

        func finalize() -> UInt32 { running ^ 0xFFFF_FFFF }
    }

    // MARK: - Deflate

    /// A raw DEFLATE stream, which is what zip's method 8 holds.
    ///
    /// Apple's `COMPRESSION_ZLIB` is raw DEFLATE — no zlib header, no checksum — which is
    /// exactly the wire format a zip entry needs. The CRC is computed separately, above.
    ///
    /// **A class, not a struct, and that is not a style choice.** A struct cannot declare a
    /// deinitializer in Swift, so a struct holding this `compression_stream` could not
    /// release it: `stream()` abandons a deflater as soon as it decides a file is not
    /// worth compressing, and a struct would leak one stream per such file. As a class,
    /// `deinit` releases whatever is still open.
    final class Deflater {
        private var stream: UnsafeMutablePointer<compression_stream>?
        /// Set when the compressor could not be started or reported an error, so a caller
        /// stores the file instead of writing a stream it cannot trust.
        private(set) var failed = false

        init() {
            let pointer = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
            let started = compression_stream_init(pointer, COMPRESSION_STREAM_ENCODE, COMPRESSION_ZLIB)
            if started == COMPRESSION_STATUS_OK {
                stream = pointer
            } else {
                pointer.deallocate()
                failed = true
            }
        }

        func compress(_ data: Data) -> [UInt8] {
            run(data, finish: false)
        }

        func finish() -> [UInt8] {
            run(nil, finish: true)
        }

        private func run(_ data: Data?, finish: Bool) -> [UInt8] {
            guard let pointer = stream else { return [] }
            var out: [UInt8] = []
            var buffer = [UInt8](repeating: 0, count: max(64 * 1024, (data?.count ?? 0) + 64))
            let flags = Int32(finish ? COMPRESSION_STREAM_FINALIZE.rawValue : 0)

            // The output buffer's pointer is only valid inside this closure, and the
            // compressor holds it between calls, so every use of it stays here.
            buffer.withUnsafeMutableBufferPointer { destination in
                guard let base = destination.baseAddress else { return }

                // `src_ptr` is imported non-optional, so a call that finishes the stream
                // with no input passes the output buffer with a length of zero: a size of
                // zero means the pointer is never read.
                func pump(_ source: UnsafePointer<UInt8>, count: Int) {
                    pointer.pointee.src_ptr = source
                    pointer.pointee.src_size = count
                    repeat {
                        pointer.pointee.dst_ptr = base
                        pointer.pointee.dst_size = destination.count
                        let result = compression_stream_process(pointer, flags)
                        let produced = destination.count - pointer.pointee.dst_size
                        if produced > 0 {
                            out.append(contentsOf: UnsafeBufferPointer(start: base, count: produced))
                        }
                        if result == COMPRESSION_STATUS_ERROR {
                            self.failed = true
                            return
                        }
                        if result == COMPRESSION_STATUS_END { return }
                        // A full output buffer with nothing consumed means the stream is
                        // waiting for input; the caller will give it more.
                        if pointer.pointee.dst_size == 0 { continue }
                    } while pointer.pointee.src_size > 0
                }

                if let data, !data.isEmpty {
                    data.withUnsafeBytes { raw in
                        if let source = raw.bindMemory(to: UInt8.self).baseAddress {
                            pump(source, count: data.count)
                        }
                    }
                } else if finish {
                    pump(base, count: 0)
                }
            }
            if finish { release() }
            return out
        }

        /// Ends the stream and gives its memory back.
        private func release() {
            guard let stream else { return }
            compression_stream_destroy(stream)
            stream.deallocate()
            self.stream = nil
        }

        deinit { release() }
    }

    /// Raw DEFLATE in, bytes out. Apple's decoder wants to know how much to expect, and
    /// a zip entry says so in its header.
    enum Inflater {
        static func inflate(_ input: [UInt8], expecting size: Int) throws -> [UInt8] {
            guard size > 0 else { return [] }
            let pointer = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
            defer { pointer.deallocate() }
            guard compression_stream_init(pointer, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
                throw Error.writeFailed("an archive entry", "the decompressor could not be started")
            }
            defer { compression_stream_destroy(pointer) }

            var out = [UInt8](repeating: 0, count: size)
            var produced = 0
            try input.withUnsafeBufferPointer { source in
                guard let base = source.baseAddress else { return }
                pointer.pointee.src_ptr = base
                pointer.pointee.src_size = source.count
                while produced < size {
                    let written: Int = out.withUnsafeMutableBufferPointer { destination in
                        pointer.pointee.dst_ptr = destination.baseAddress!.advanced(by: produced)
                        pointer.pointee.dst_size = size - produced
                        let result = compression_stream_process(pointer, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                        if result == COMPRESSION_STATUS_ERROR {
                            return -1
                        }
                        return (size - produced) - pointer.pointee.dst_size
                    }
                    if written < 0 {
                        throw Error.writeFailed("an archive entry", "its deflate stream is damaged")
                    }
                    if written == 0 { break }
                    produced += written
                }
            }
            guard produced == size else {
                throw Error.writeFailed(
                    "an archive entry",
                    "it inflated to \(produced) bytes and its header says \(size)"
                )
            }
            return out
        }
    }

    // MARK: - Small helpers

    /// A name inside an archive: no absolute path, no `.` or `..`, no empty component,
    /// and the trailing slash that makes a folder a folder.
    static func check(name: String, isDirectory: Bool) throws {
        guard !name.isEmpty, !name.hasPrefix("/"), !name.contains("\0") else {
            throw Error.invalidName(name)
        }
        guard name.hasSuffix("/") == isDirectory else {
            throw Error.invalidName("\(name) and its kind disagree about the trailing slash")
        }
        let body = isDirectory ? String(name.dropLast()) : name
        guard !body.isEmpty else { throw Error.invalidName(name) }
        for component in body.split(separator: "/", omittingEmptySubsequences: false) {
            guard !component.isEmpty, component != ".", component != ".." else {
                throw Error.invalidName(name)
            }
        }
    }

    /// An MS-DOS time and date, which is what a zip record holds.
    static func dosStamp(_ date: Date) -> (time: UInt16, date: UInt16) {
        let calendar = Calendar(identifier: .gregorian)
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = min(max(parts.year ?? 1980, 1980), 2107)
        let month = min(max(parts.month ?? 1, 1), 12)
        let day = min(max(parts.day ?? 1, 1), 31)
        let hour = min(max(parts.hour ?? 0, 0), 23)
        let minute = min(max(parts.minute ?? 0, 0), 59)
        let second = min(max(parts.second ?? 0, 0), 59)
        let time = UInt16((hour << 11) | (minute << 5) | (second / 2))
        let stamp = UInt16(((year - 1980) << 9) | (month << 5) | day)
        return (time, stamp)
    }

    private static func put16(_ bytes: inout [UInt8], _ value: UInt16) {
        bytes.append(UInt8(truncatingIfNeeded: value))
        bytes.append(UInt8(truncatingIfNeeded: value >> 8))
    }

    private static func put32(_ bytes: inout [UInt8], _ value: UInt32) {
        for byte in 0..<4 { bytes.append(UInt8(truncatingIfNeeded: value >> (8 * UInt32(byte)))) }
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
}
