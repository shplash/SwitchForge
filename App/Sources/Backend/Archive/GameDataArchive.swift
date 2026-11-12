import Foundation
import CryptoKit

/// A game's data as one small index plus a few shard files.
///
/// The product reason is a measurement, not a preference: a game with 304,000
/// files packed into one IPA produces an archive of 372,660 entries that iOS
/// refuses with `PackageExtractionFailed`, and the ZIP central directory alone
/// starts at 17.8 GB. Copying the same tree file by file through Files costs a
/// round trip per file and hours of waiting. One index plus shards of bounded size
/// is 127 files instead of 300,000, and the data can be imported once through
/// Files rather than installed inside the app.
///
/// The layout is deliberately simple enough to read with `pread` and no seeking
/// tables:
///
///     <archive>/index.sfidx     header, shard table, entries, names
///     <archive>/shard-000.bin   file bytes, in path order
///     <archive>/archive.json    what the archive claims, covering itself
///
/// An index entry is 64 bytes and the entries are sorted by path, so a path is
/// found by binary search and a directory listing is a contiguous run. The names
/// are one blob the entries point into.
///
/// Everything here is bounded in memory: the index is proportional to the file
/// count (a 300,000-file game is about 30 MB) and file bytes are always streamed in
/// 1 MiB pieces, never loaded.
enum GameDataArchive {

    /// Bumped whenever the layout or the meaning of a manifest changes, so an old
    /// archive is refused rather than misread.
    static let format = 1
    static let toolName = "SwitchForge game data archive"
    static let magic = Array("SFDATA01".utf8)

    static let indexName = "index.sfidx"
    static let manifestName = "archive.json"
    static let shardPrefix = "shard-"
    static let shardSuffix = ".bin"

    /// 200 MiB, the size the fork of upstream that measured the failure uses. Big
    /// enough that a 15 GB game is about 80 files, small enough that one shard is
    /// never a large share of the free space a build needs.
    static let defaultShardSize = 200 << 20
    /// Never more shards than a reader can hold open at once.
    static let maxShards = 512
    /// The chunk every read and write uses. Bounded memory, whatever the file.
    static let chunkSize = 1 << 20

    static let headerSize = 64
    static let entrySize = 64

    // MARK: - What an archive holds

    struct Entry: Equatable {
        var path: String
        var shard: Int
        var offset: UInt64
        var size: UInt64
        /// Lower-case hex, the same form the RomFS manifest uses.
        var sha256: String
    }

    struct Step {
        var title: String
        var detail: String
    }

    /// What a finished archive claims, in a form that can be re-checked.
    ///
    /// `digest` covers every other field, and `indexSHA256` covers the index file
    /// itself, so an archive whose index was edited or replaced is refused instead
    /// of being read as the truth about bytes that no longer match it.
    struct Manifest: Codable {
        var format: Int
        var tool: String
        var sourceIdentity: String
        var sourcePackage: String
        var programID: String
        var fileCount: Int
        var totalBytes: Int64
        var shardSize: Int64
        var shards: [Shard]
        var indexBytes: Int64
        var indexSHA256: String
        var digest: String

        struct Shard: Codable, Equatable {
            var name: String
            var bytes: Int64
            var files: Int
        }
    }

    struct Result {
        var fileCount: Int
        var totalBytes: Int64
        var shardCount: Int
        var shardBytes: Int64
        var indexBytes: Int64
        var verifiedBytes: Int64
        var archivePath: String
        var manifestPath: String
        /// True when a matching, verified archive already existed and nothing was
        /// written.
        var alreadyComplete: Bool
        var steps: [Step]
    }

    enum Error: LocalizedError {
        case noFiles
        case invalidPath(String)
        case sourceMissing(String)
        case sourceChanged(path: String, expectedBytes: Int, foundBytes: Int)
        case sourceHashMismatch(path: String, expected: String, found: String)
        case tooManyShards(Int, Int)
        case writeFailed(String, String)
        case indexInvalid(String)
        case archiveInvalid(String)
        case shardMissing(String)
        case verifyMismatch(path: String, expected: String, found: String)
        case verifySize(path: String, expected: UInt64, found: UInt64)
        case cancelled(Int, Int)
        case publishFailed(String)

        var errorDescription: String? {
            switch self {
            case .noFiles:
                return "The extracted RomFS lists no files, so there is no game data to archive."
            case .invalidPath(let path):
                return "The RomFS lists the path \"\(path)\", which cannot be stored safely: it is empty, "
                    + "absolute or contains a parent reference."
            case .sourceMissing(let path):
                return "\(path) is in the extraction manifest but not in the extracted folder, so the "
                    + "archive would be incomplete. Nothing was published."
            case .sourceChanged(let path, let expected, let found):
                return "\(path) is \(found) bytes on disk and \(expected) in the extraction manifest, so the "
                    + "extracted folder is not the one that was verified. Nothing was published."
            case .sourceHashMismatch(let path, let expected, let found):
                return "\(path) hashes to \(found.prefix(16))… and the extraction manifest says "
                    + "\(expected.prefix(16))…, so the extracted folder has been changed since it was "
                    + "verified. Nothing was published."
            case .tooManyShards(let needed, let limit):
                return "This game needs \(needed) shards of the size chosen and at most \(limit) can be read "
                    + "at once. Nothing was published."
            case .writeFailed(let path, let why):
                return "Writing \(path) failed: \(why)"
            case .indexInvalid(let why):
                return "The archive index is not usable: \(why)"
            case .archiveInvalid(let why):
                return "The archive manifest does not describe this archive: \(why)"
            case .shardMissing(let name):
                return "The archive's shard \(name) is missing, so the data it holds is gone."
            case .verifyMismatch(let path, let expected, let found):
                return "\(path) reads back as SHA-256 \(found.prefix(16))… instead of \(expected.prefix(16))…, "
                    + "so the archive does not hold the bytes that were written. Nothing was published."
            case .verifySize(let path, let expected, let found):
                return "\(path) reads back as \(found) bytes instead of \(expected), so the archive is not "
                    + "what it claims. Nothing was published."
            case .cancelled(let done, let total):
                return "Archiving was stopped after \(done) of \(total) file(s). What was written is kept in "
                    + "the staging folder; nothing was published."
            case .publishFailed(let why):
                return "The verified archive could not be moved into place: \(why)"
            }
        }
    }

    // MARK: - Paths

    static func stagingFolder(for output: URL) -> URL {
        output.deletingLastPathComponent()
            .appendingPathComponent(output.lastPathComponent + ".partial", isDirectory: true)
    }

    static func previousFolder(for output: URL) -> URL {
        output.deletingLastPathComponent()
            .appendingPathComponent(output.lastPathComponent + ".previous", isDirectory: true)
    }

    static func indexURL(in folder: URL) -> URL {
        folder.appendingPathComponent(indexName)
    }

    static func manifestURL(in folder: URL) -> URL {
        folder.appendingPathComponent(manifestName)
    }

    static func shardName(_ index: Int) -> String {
        String(format: "%@%03d%@", shardPrefix, index, shardSuffix)
    }

    // MARK: - Writing

    /// Turns a published RomFS extraction into an archive.
    ///
    /// The extraction's own manifest is the source of truth for which files exist
    /// and what they should hash to, and every file is hashed again as it is copied.
    /// The archive is written into a staging folder, read back in full, and only
    /// then published, so a run that stops part-way leaves any previous archive
    /// exactly as it was.
    static func write(
        romFS: URL,
        extraction: RomFSExtractor.Manifest,
        output: URL,
        shardSize: Int = defaultShardSize,
        isCancelled: () -> Bool = { false }
    ) throws -> Result {
        guard !extraction.files.isEmpty else { throw Error.noFiles }
        let manager = FileManager.default
        let filesRoot = romFS.appendingPathComponent(RomFSExtractor.filesFolderName, isDirectory: true)
        // A file is never split across shards, so the shard size is free to be
        // anything positive; the header records it in 32 bits.
        let shardLimit = min(max(shardSize, 1), Int(UInt32.max))

        // Path order, so a directory's files are contiguous in one shard and a
        // reader can list a directory by walking one run.
        let files = extraction.files.sorted { $0.path < $1.path }
        for file in files { try check(path: file.path) }

        // What this archive would contain, so a matching one already published is
        // re-checked instead of written again.
        let identity = sourceIdentity(extraction: extraction, shardSize: shardLimit, fileCount: files.count)
        if let existing = try? loadManifest(at: output),
           existing.format == format,
           existing.sourceIdentity == identity,
           (try? verify(at: output)) != nil {
            return Result(
                fileCount: existing.fileCount,
                totalBytes: existing.totalBytes,
                shardCount: existing.shards.count,
                shardBytes: existing.shards.reduce(0) { $0 + $1.bytes },
                indexBytes: existing.indexBytes,
                verifiedBytes: existing.totalBytes,
                archivePath: output.path,
                manifestPath: manifestURL(in: output).path,
                alreadyComplete: true,
                steps: [Step(
                    title: "Already archived",
                    detail: "the published archive matches this extraction, so its \(existing.fileCount) "
                        + "file(s) were re-checked and nothing was rewritten"
                )]
            )
        }

        // Lay the shards out before writing anything: a plan that cannot work must
        // fail before it has spent an hour on the disk.
        //
        // A shard is closed when the next file would push it past the limit, so a
        // file is never split across two shards and a file larger than the limit
        // gets a shard of its own. A zero-byte file shares the shard it lands in
        // rather than starting an empty one.
        var plan: [(file: RomFSExtractor.File, shard: Int, offset: UInt64)] = []
        var shardBytes: [Int64] = []
        var shardFiles: [Int] = []
        var current: UInt64 = 0
        var currentShard = -1
        for file in files {
            let size = UInt64(max(0, file.bytes))
            let startsShard = currentShard < 0 || (current > 0 && current + size > UInt64(shardLimit))
            if startsShard {
                shardBytes.append(0)
                shardFiles.append(0)
                currentShard = shardBytes.count - 1
                current = 0
            }
            plan.append((file, currentShard, current))
            shardBytes[currentShard] += Int64(file.bytes)
            shardFiles[currentShard] += 1
            current += size
        }
        guard shardBytes.count <= maxShards else {
            throw Error.tooManyShards(shardBytes.count, maxShards)
        }

        let staging = stagingFolder(for: output)
        var steps: [Step] = []
        do {
            try? manager.removeItem(at: staging)
            try manager.createDirectory(at: staging, withIntermediateDirectories: true)
        } catch {
            throw Error.writeFailed(output.lastPathComponent + ".partial", error.localizedDescription)
        }

        // Write the shards, one open at a time, hashing every file as it is copied.
        var handles: [Int: FileHandle] = [:]
        defer { for handle in handles.values { try? handle.close() } }

        var written: [Entry] = []
        written.reserveCapacity(files.count)
        var copied: Int64 = 0

        for (position, item) in plan.enumerated() {
            if isCancelled() {
                throw Error.cancelled(position, plan.count)
            }

            let shardURL = staging.appendingPathComponent(shardName(item.shard))
            let handle: FileHandle
            if let open = handles[item.shard] {
                handle = open
            } else {
                guard manager.createFile(atPath: shardURL.path, contents: nil) else {
                    throw Error.writeFailed(shardName(item.shard), "the shard file could not be created")
                }
                do { handle = try FileHandle(forWritingTo: shardURL) }
                catch { throw Error.writeFailed(shardName(item.shard), error.localizedDescription) }
                handles[item.shard] = handle
            }

            let source = filesRoot.appendingPathComponent(item.file.path)
            let record = try copy(
                file: item.file, from: source, into: handle, at: item.offset, shard: item.shard
            )
            written.append(record)
            copied += Int64(record.size)
        }
        for handle in handles.values { try? handle.synchronize(); try? handle.close() }
        handles.removeAll()

        steps.append(Step(
            title: "Shards written",
            detail: "\(plan.count) file(s), \(ByteText.string(copied)), in \(shardBytes.count) shard(s) of at "
                + "most \(ByteText.string(Int64(shardLimit))), each file hashed as it was copied"
        ))

        // The index, then its own hash, then the manifest that covers both.
        let index = try writeIndex(
            entries: written,
            shardSizes: shardBytes.map { UInt64($0) },
            shardLimit: shardLimit,
            totalBytes: UInt64(copied),
            to: indexURL(in: staging)
        )
        steps.append(Step(
            title: "Index written",
            detail: "\(written.count) entries sorted by path, \(ByteText.string(Int64(index.bytes))), "
                + "SHA-256 \(index.sha256.prefix(16))…"
        ))

        var shards: [Manifest.Shard] = []
        shards.reserveCapacity(shardBytes.count)
        for index in 0..<shardBytes.count {
            shards.append(Manifest.Shard(
                name: shardName(index), bytes: shardBytes[index], files: shardFiles[index]
            ))
        }
        var manifest = Manifest(
            format: format,
            tool: toolName,
            sourceIdentity: identity,
            sourcePackage: extraction.packageName,
            programID: extraction.programID,
            fileCount: written.count,
            totalBytes: copied,
            shardSize: Int64(shardLimit),
            shards: shards,
            indexBytes: Int64(index.bytes),
            indexSHA256: index.sha256,
            digest: ""
        )
        manifest.digest = digest(of: manifest)
        try writeManifest(manifest, to: staging)
        do { _ = try loadManifest(at: staging) }
        catch { throw Error.archiveInvalid(error.localizedDescription) }

        // Read the whole archive back before publishing it. This is the same
        // standard the extraction is held to, and it is the only thing that proves
        // the shards hold what the index says they do.
        let verified = try verify(at: staging)
        steps.append(Step(
            title: "Archive verified",
            detail: "every one of the \(written.count) file(s) was read back out of its shard in "
                + "\(ByteText.string(Int64(chunkSize))) pieces and its SHA-256 matched"
        ))

        // Publish by rename, keeping the old archive until the new one is in place.
        let previous = previousFolder(for: output)
        do {
            try? manager.removeItem(at: previous)
            if manager.fileExists(atPath: output.path) {
                try manager.moveItem(at: output, to: previous)
            }
            try manager.moveItem(at: staging, to: output)
        } catch {
            if !manager.fileExists(atPath: output.path), manager.fileExists(atPath: previous.path) {
                try? manager.moveItem(at: previous, to: output)
            }
            throw Error.publishFailed(error.localizedDescription)
        }
        try? manager.removeItem(at: previous)
        steps.append(Step(
            title: "Published",
            detail: "\(output.lastPathComponent) now holds \(manifest.shards.count) shard(s) and an index the "
                + "manifest covers"
        ))

        return Result(
            fileCount: manifest.fileCount,
            totalBytes: manifest.totalBytes,
            shardCount: manifest.shards.count,
            shardBytes: manifest.shards.reduce(0) { $0 + $1.bytes },
            indexBytes: manifest.indexBytes,
            verifiedBytes: verified,
            archivePath: output.path,
            manifestPath: manifestURL(in: output).path,
            alreadyComplete: false,
            steps: steps
        )
    }

    /// Streams one file into a shard, hashing it as it goes, and refuses it if the
    /// bytes on disk are not the bytes the extraction manifest promised.
    private static func copy(
        file: RomFSExtractor.File,
        from source: URL,
        into shard: FileHandle,
        at offset: UInt64,
        shard shardIndex: Int
    ) throws -> Entry {
        guard FileManager.default.fileExists(atPath: source.path) else {
            throw Error.sourceMissing(file.path)
        }
        let input: FileHandle
        do { input = try FileHandle(forReadingFrom: source) }
        catch { throw Error.sourceMissing(file.path) }
        defer { try? input.close() }

        var hasher = SHA256()
        var total: UInt64 = 0
        do {
            try shard.seek(toOffset: offset)
            while true {
                let piece = try input.read(upToCount: chunkSize) ?? Data()
                if piece.isEmpty { break }
                hasher.update(data: piece)
                try shard.write(contentsOf: piece)
                total += UInt64(piece.count)
            }
        } catch {
            throw Error.writeFailed(file.path, error.localizedDescription)
        }

        guard total == UInt64(max(0, file.bytes)) else {
            throw Error.sourceChanged(path: file.path, expectedBytes: file.bytes, foundBytes: Int(total))
        }
        let hash = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard hash == file.sha256 else {
            throw Error.sourceHashMismatch(path: file.path, expected: file.sha256, found: hash)
        }
        return Entry(path: file.path, shard: shardIndex, offset: offset, size: total, sha256: hash)
    }

    // MARK: - The index

    private struct WrittenIndex {
        var bytes: Int
        var sha256: String
    }

    private static func writeIndex(
        entries: [Entry],
        shardSizes: [UInt64],
        shardLimit: Int,
        totalBytes: UInt64,
        to url: URL
    ) throws -> WrittenIndex {
        let manager = FileManager.default
        try? manager.removeItem(at: url)
        guard manager.createFile(atPath: url.path, contents: nil) else {
            throw Error.writeFailed(indexName, "the index file could not be created")
        }
        let handle: FileHandle
        do { handle = try FileHandle(forWritingTo: url) }
        catch { throw Error.writeFailed(indexName, error.localizedDescription) }

        var names: [UInt8] = []
        var nameOffsets: [Int] = []
        nameOffsets.reserveCapacity(entries.count)
        for entry in entries {
            nameOffsets.append(names.count)
            names.append(contentsOf: Array(entry.path.utf8))
        }

        let entriesOffset = UInt64(headerSize + shardSizes.count * 8)
        let namesOffset = entriesOffset + UInt64(entries.count * entrySize)

        var header = [UInt8](repeating: 0, count: headerSize)
        replace(&header, 0, magic)
        putU32(&header, 8, UInt32(format))
        putU32(&header, 12, UInt32(headerSize))
        putU64(&header, 16, UInt64(entries.count))
        putU32(&header, 24, UInt32(shardSizes.count))
        putU32(&header, 28, UInt32(shardLimit))
        putU64(&header, 32, entriesOffset)
        putU64(&header, 40, namesOffset)
        putU64(&header, 48, UInt64(names.count))
        putU64(&header, 56, totalBytes)

        do {
            try handle.write(contentsOf: Data(header))
            var table: [UInt8] = []
            table.reserveCapacity(shardSizes.count * 8)
            for size in shardSizes { appendU64(&table, size) }
            try handle.write(contentsOf: Data(table))

            for (index, entry) in entries.enumerated() {
                var record = [UInt8](repeating: 0, count: entrySize)
                putU32(&record, 0, UInt32(nameOffsets[index]))
                putU32(&record, 4, UInt32(entry.path.utf8.count))
                putU32(&record, 8, UInt32(entry.shard))
                putU32(&record, 12, 0)
                putU64(&record, 16, entry.offset)
                putU64(&record, 24, entry.size)
                replace(&record, 32, hexBytes(entry.sha256))
                try handle.write(contentsOf: Data(record))
            }
            try handle.write(contentsOf: Data(names))
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            throw Error.writeFailed(indexName, error.localizedDescription)
        }

        // The size the header arithmetic says the file must have. It is compared
        // with the real one, because an index whose length disagrees with its own
        // header is a file nothing should trust.
        let expected = headerSize + shardSizes.count * 8 + entries.count * entrySize + names.count
        let attributes = (try? FileManager.default.attributesOfItem(atPath: url.path)) ?? [:]
        let size = (attributes[.size] as? NSNumber)?.intValue ?? expected
        guard size == expected else {
            throw Error.writeFailed(
                indexName, "the index is \(size) bytes and its own tables need \(expected)"
            )
        }
        let hash = try hashFile(at: url)
        return WrittenIndex(bytes: size, sha256: hash)
    }

    // MARK: - Reading

    /// An archive opened for reading: the index in memory, the shards on disk.
    struct Reader {
        var folder: URL
        var entries: [Entry]
        var shardSizes: [UInt64]
        var totalBytes: UInt64

        /// A path's entry, by binary search over the sorted table.
        func entry(_ path: String) -> Entry? {
            var low = 0
            var high = entries.count - 1
            while low <= high {
                let middle = (low + high) / 2
                let candidate = entries[middle].path
                if candidate == path { return entries[middle] }
                if candidate < path { low = middle + 1 } else { high = middle - 1 }
            }
            return nil
        }

        /// Streams one file out of its shard in bounded pieces.
        func stream(_ entry: Entry, _ body: (Data) throws -> Void) throws {
            let url = folder.appendingPathComponent(GameDataArchive.shardName(entry.shard))
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw Error.shardMissing(GameDataArchive.shardName(entry.shard))
            }
            let handle: FileHandle
            do { handle = try FileHandle(forReadingFrom: url) }
            catch { throw Error.shardMissing(GameDataArchive.shardName(entry.shard)) }
            defer { try? handle.close() }
            do { try handle.seek(toOffset: entry.offset) }
            catch { throw Error.indexInvalid("\(entry.path) points past the end of its shard") }

            var done: UInt64 = 0
            while done < entry.size {
                let want = Int(min(UInt64(GameDataArchive.chunkSize), entry.size - done))
                let piece = try handle.read(upToCount: want) ?? Data()
                if piece.isEmpty {
                    throw Error.verifySize(path: entry.path, expected: entry.size, found: done)
                }
                try body(piece)
                done += UInt64(piece.count)
            }
        }
    }

    static func open(at folder: URL) throws -> Reader {
        let url = indexURL(in: folder)
        guard let data = try? Data(contentsOf: url) else {
            throw Error.indexInvalid("there is no \(indexName) at \(url.path)")
        }
        guard data.count >= headerSize else {
            throw Error.indexInvalid("it is \(data.count) bytes, shorter than the header")
        }
        let bytes = [UInt8](data)
        guard Array(bytes[0..<8]) == magic else {
            throw Error.indexInvalid("its magic is not \(String(decoding: magic, as: UTF8.self))")
        }
        let version = Int(readU32(bytes, 8))
        guard version == format else {
            throw Error.indexInvalid("it is format \(version) and this build reads \(format)")
        }
        guard Int(readU32(bytes, 12)) == headerSize else {
            throw Error.indexInvalid("its header is \(readU32(bytes, 12)) bytes, not \(headerSize)")
        }
        // Every count and offset comes out of a file that could be damaged or
        // hostile, so each one is converted with a range check rather than with a
        // trapping `Int(_:)`.
        guard let entryCount = count(readU64(bytes, 16)),
              let shardCount = count(UInt64(readU32(bytes, 24))),
              let entriesOffset = count(readU64(bytes, 32)),
              let namesOffset = count(readU64(bytes, 40)),
              let namesLength = count(readU64(bytes, 48)) else {
            throw Error.indexInvalid("one of its counts or offsets does not fit an address")
        }
        let totalBytes = readU64(bytes, 56)

        guard shardCount > 0, shardCount <= maxShards else {
            throw Error.indexInvalid("it names \(shardCount) shard(s)")
        }
        let tableEnd = headerSize + shardCount * 8
        guard entriesOffset >= tableEnd, namesOffset >= entriesOffset,
              entriesOffset <= data.count else {
            throw Error.indexInvalid("its tables overlap")
        }
        guard entryCount <= (data.count - entriesOffset) / entrySize else {
            throw Error.indexInvalid("it claims \(entryCount) entries, more than the file holds")
        }
        guard namesOffset <= data.count, namesLength <= data.count - namesOffset else {
            throw Error.indexInvalid("its names run past the end of the file")
        }

        var shardSizes: [UInt64] = []
        shardSizes.reserveCapacity(shardCount)
        for index in 0..<shardCount {
            shardSizes.append(readU64(bytes, headerSize + index * 8))
        }

        var entries: [Entry] = []
        entries.reserveCapacity(entryCount)
        for index in 0..<entryCount {
            let at = entriesOffset + index * entrySize
            let nameOffset = Int(readU32(bytes, at))
            let nameLength = Int(readU32(bytes, at + 4))
            let shard = Int(readU32(bytes, at + 8))
            let offset = readU64(bytes, at + 16)
            let size = readU64(bytes, at + 24)
            guard nameLength <= namesLength, nameOffset <= namesLength - nameLength else {
                throw Error.indexInvalid("entry \(index) names bytes outside the names table")
            }
            guard shard < shardCount else {
                throw Error.indexInvalid("entry \(index) is in shard \(shard) of \(shardCount)")
            }
            let start = namesOffset + nameOffset
            guard start + nameLength <= data.count,
                  let path = String(bytes: bytes[start..<(start + nameLength)], encoding: .utf8) else {
                throw Error.indexInvalid("entry \(index) has a name that is not UTF-8")
            }
            try check(path: path)
            let end = offset.addingReportingOverflow(size)
            guard !end.overflow, end.partialValue <= shardSizes[shard] else {
                throw Error.indexInvalid("\(path) runs past the end of shard \(shard)")
            }
            entries.append(Entry(
                path: path,
                shard: shard,
                offset: offset,
                size: size,
                sha256: hexString(bytes, at: at + 32)
            ))
        }
        for (a, b) in zip(entries, entries.dropFirst()) where a.path >= b.path {
            throw Error.indexInvalid("its entries are not sorted by path, so a lookup would miss")
        }

        return Reader(folder: folder, entries: entries, shardSizes: shardSizes, totalBytes: totalBytes)
    }

    /// Re-checks an archive against its manifest and its own bytes.
    ///
    /// Returns the number of bytes verified. This reads every shard in full, which
    /// is the point: it is the only way to know the archive holds what it says.
    @discardableResult
    static func verify(at folder: URL) throws -> Int64 {
        let manifest = try loadManifest(at: folder)
        let indexFile = indexURL(in: folder)
        guard let indexData = try? Data(contentsOf: indexFile) else {
            throw Error.indexInvalid("there is no \(indexName) at \(indexFile.path)")
        }
        guard Int64(indexData.count) == manifest.indexBytes else {
            throw Error.archiveInvalid(
                "the index is \(indexData.count) bytes and the manifest says \(manifest.indexBytes)"
            )
        }
        let indexHash = SHA256.hash(data: indexData).map { String(format: "%02x", $0) }.joined()
        guard indexHash == manifest.indexSHA256 else {
            throw Error.archiveInvalid("the index does not hash to the digest the manifest records")
        }

        let reader = try open(at: folder)
        guard reader.entries.count == manifest.fileCount else {
            throw Error.archiveInvalid(
                "the index lists \(reader.entries.count) file(s) and the manifest says \(manifest.fileCount)"
            )
        }
        guard reader.shardSizes.count == manifest.shards.count else {
            throw Error.archiveInvalid(
                "the index names \(reader.shardSizes.count) shard(s) and the manifest \(manifest.shards.count)"
            )
        }
        for (index, shard) in manifest.shards.enumerated() {
            let url = folder.appendingPathComponent(shard.name)
            let attributes = (try? FileManager.default.attributesOfItem(atPath: url.path)) ?? [:]
            guard let size = (attributes[.size] as? NSNumber)?.int64Value else {
                throw Error.shardMissing(shard.name)
            }
            guard size == shard.bytes else {
                throw Error.archiveInvalid("\(shard.name) is \(size) bytes and the manifest says \(shard.bytes)")
            }
            guard reader.shardSizes[index] == UInt64(shard.bytes) else {
                throw Error.archiveInvalid("the index disagrees with the manifest about \(shard.name)")
            }
        }

        var total: Int64 = 0
        for entry in reader.entries {
            var hasher = SHA256()
            var read: UInt64 = 0
            try reader.stream(entry) { piece in
                hasher.update(data: piece)
                read += UInt64(piece.count)
            }
            guard read == entry.size else {
                throw Error.verifySize(path: entry.path, expected: entry.size, found: read)
            }
            let hash = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            guard hash == entry.sha256 else {
                throw Error.verifyMismatch(path: entry.path, expected: entry.sha256, found: hash)
            }
            total += Int64(read)
        }
        guard total == manifest.totalBytes else {
            throw Error.archiveInvalid("the files add up to \(total) bytes and the manifest says "
                + "\(manifest.totalBytes)")
        }
        return total
    }

    // MARK: - The manifest

    /// What makes one archive different from another. It names the extraction, not
    /// any key: the RomFS manifest's identity is already a digest of the source
    /// description, and no key material is in it.
    static func sourceIdentity(
        extraction: RomFSExtractor.Manifest,
        shardSize: Int,
        fileCount: Int
    ) -> String {
        let description = [
            "format \(format)",
            "tool \(toolName)",
            "extraction \(extraction.identity)",
            "shard \(shardSize)",
            "files \(fileCount)",
            "total \(extraction.totalBytes)"
        ].joined(separator: "\n")
        return SHA256.hash(data: Data(description.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func digest(of manifest: Manifest) -> String {
        var text = [
            "format \(manifest.format)",
            "tool \(manifest.tool)",
            "source \(manifest.sourceIdentity)",
            "package \(manifest.sourcePackage)",
            "program \(manifest.programID)",
            "files \(manifest.fileCount)",
            "total \(manifest.totalBytes)",
            "shardSize \(manifest.shardSize)",
            "index \(manifest.indexBytes) \(manifest.indexSHA256)"
        ].joined(separator: "\n")
        for shard in manifest.shards {
            text += "\n\(shard.name) \(shard.bytes) \(shard.files)"
        }
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func loadManifest(at folder: URL) throws -> Manifest {
        let url = manifestURL(in: folder)
        guard let data = try? Data(contentsOf: url) else {
            throw Error.archiveInvalid("there is no \(manifestName) at \(url.path)")
        }
        let manifest: Manifest
        do { manifest = try JSONDecoder().decode(Manifest.self, from: data) }
        catch { throw Error.archiveInvalid("it is not readable: \(error.localizedDescription)") }
        guard manifest.format == format else {
            throw Error.archiveInvalid("it is format \(manifest.format) and this build writes \(format)")
        }
        guard manifest.digest == digest(of: manifest) else {
            throw Error.archiveInvalid("its digest does not cover its own contents, so it was edited")
        }
        return manifest
    }

    private static func writeManifest(_ manifest: Manifest, to folder: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data: Data
        do { data = try encoder.encode(manifest) }
        catch { throw Error.archiveInvalid("it could not be encoded: \(error.localizedDescription)") }

        let destination = manifestURL(in: folder)
        let temporary = destination.deletingLastPathComponent()
            .appendingPathComponent("." + manifestName + ".part")
        do {
            try data.write(to: temporary, options: .atomic)
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: temporary, to: destination)
        } catch {
            throw Error.publishFailed("the manifest could not be written: \(error.localizedDescription)")
        }
    }

    // MARK: - Paths that may be stored

    /// A path is stored as it will be read, so it must be a plain relative path.
    private static func check(path: String) throws {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\0"), !path.contains("\\") else {
            throw Error.invalidPath(path)
        }
        for component in path.split(separator: "/", omittingEmptySubsequences: false) {
            if component.isEmpty || component == "." || component == ".." {
                throw Error.invalidPath(path)
            }
        }
    }

    // MARK: - Small helpers

    /// A count or offset from a file, as an `Int`, or nil when it cannot be one.
    /// `Int(_:)` on a `UInt64` traps above `Int.max`, which a damaged index could
    /// reach, so nothing read out of an archive is converted without this.
    private static func count(_ value: UInt64) -> Int? {
        guard value <= UInt64(Int.max) else { return nil }
        return Int(value)
    }

    private static func hashFile(at url: URL) throws -> String {
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: url) }
        catch { throw Error.writeFailed(url.lastPathComponent, error.localizedDescription) }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let piece = try handle.read(upToCount: chunkSize) ?? Data()
            if piece.isEmpty { break }
            hasher.update(data: piece)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func hexBytes(_ hex: String) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(hex.utf8.count / 2)
        var high: UInt8?
        for character in hex.utf8 {
            guard let value = nibble(character) else { high = nil; continue }
            if let pending = high {
                out.append(pending << 4 | value)
                high = nil
            } else {
                high = value
            }
        }
        if out.count < 32 { out.append(contentsOf: [UInt8](repeating: 0, count: 32 - out.count)) }
        return Array(out.prefix(32))
    }

    private static func hexString(_ bytes: [UInt8], at offset: Int) -> String {
        guard offset >= 0, offset + 32 <= bytes.count else { return String(repeating: "0", count: 64) }
        return bytes[offset..<(offset + 32)].map { String(format: "%02x", $0) }.joined()
    }

    private static func nibble(_ character: UInt8) -> UInt8? {
        switch character {
        case 48...57: return character - 48            // 0-9
        case 97...102: return character - 87           // a-f
        case 65...70: return character - 55            // A-F
        default: return nil
        }
    }

    private static func readU32(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        guard at >= 0, at + 4 <= bytes.count else { return 0 }
        return UInt32(bytes[at])
            | UInt32(bytes[at + 1]) << 8
            | UInt32(bytes[at + 2]) << 16
            | UInt32(bytes[at + 3]) << 24
    }

    private static func readU64(_ bytes: [UInt8], _ at: Int) -> UInt64 {
        guard at >= 0, at + 8 <= bytes.count else { return 0 }
        var value: UInt64 = 0
        for index in (0..<8).reversed() { value = (value << 8) | UInt64(bytes[at + index]) }
        return value
    }

    private static func putU32(_ bytes: inout [UInt8], _ at: Int, _ value: UInt32) {
        replace(&bytes, at, [
            UInt8(truncatingIfNeeded: value),
            UInt8(truncatingIfNeeded: value >> 8),
            UInt8(truncatingIfNeeded: value >> 16),
            UInt8(truncatingIfNeeded: value >> 24)
        ])
    }

    private static func putU64(_ bytes: inout [UInt8], _ at: Int, _ value: UInt64) {
        replace(&bytes, at, (0..<8).map { UInt8(truncatingIfNeeded: value >> (8 * UInt64($0))) })
    }

    private static func appendU64(_ bytes: inout [UInt8], _ value: UInt64) {
        for index in 0..<8 { bytes.append(UInt8(truncatingIfNeeded: value >> (8 * UInt64(index)))) }
    }

    private static func replace(_ bytes: inout [UInt8], _ at: Int, _ value: [UInt8]) {
        guard at >= 0, at + value.count <= bytes.count else { return }
        bytes.replaceSubrange(at..<(at + value.count), with: value)
    }
}
