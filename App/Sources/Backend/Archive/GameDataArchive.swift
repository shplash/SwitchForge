import Foundation
import CryptoKit

/// A game's data as one indexed image file the host can mount.
///
/// The product reason is a measurement, not a preference: a game with 304,000 files
/// packed into one IPA produces 372,660 archive entries that iOS refuses with
/// `PackageExtractionFailed`, and copying that tree file by file through Files runs
/// the phone's file service out of descriptors. One image copies at full speed and
/// the host keeps one descriptor open for the whole RomFS.
///
/// **The layout is nxnative's `DMROMFS1`**, taken from `dm/tools/romfs_image.py` at
/// upstream commit `0c07813` and written here so that a vendored host reads a
/// SwitchForge image with no change. Inventing a format would have meant changing
/// the host as well, and there is a shipping implementation of this one:
///
///     header  32 bytes: "DMROMFS1", u64 index offset, u64 index size, u64 entries
///     data    each file's bytes, one after another
///     index   `entries` × 24 bytes, then the name pool
///
/// An index entry is `u64 a, u64 b, u32 name offset, u16 name length, u8 type,
/// u8 flags`. For a directory `a` is its first child's entry and `b` its child
/// count; for a file `a` is its data offset and `b` its size. Entry 0 is the root,
/// with an empty name. Each directory's children are consecutive entries sorted by
/// name bytes, and directories are numbered breadth-first, so a path is found by
/// binary search per component and a listing is one contiguous run.
///
/// **The index comes last on purpose.** A copy cut off part way leaves a header
/// pointing past the end of the file, so the host refuses it rather than mounting a
/// game missing its last files. The same is true here.
///
/// Everything is bounded in memory: the index is proportional to the file count and
/// file bytes are streamed in 1 MiB pieces, never loaded.
///
/// The image holds no per-file hashes — upstream's format has none, because the
/// NCA's own hashes were the record at extraction. `archive.json` beside the image
/// keeps them, so a later run can re-check a published image without the game dump.
enum GameDataArchive {

    /// Bumped whenever the layout or the meaning of a manifest changes, so an old
    /// archive is refused rather than misread.
    static let format = 1
    static let toolName = "SwitchForge game data image"
    static let magic = Array("DMROMFS1".utf8)
    static let identityMagic = "DMROMFSID1"

    /// The name the host looks for in the app's `Documents`.
    static let imageName = "RomFS.img"
    static let manifestName = "archive.json"
    /// The suffix a half-written image carries, which the host never takes.
    static let partialSuffix = ".part"

    static let headerSize = 32
    static let entrySize = 24
    /// The chunk every read and write uses. Bounded memory, whatever the file.
    static let chunkSize = 1 << 20
    /// The most entries an image may hold. Tears of the Kingdom, the largest game
    /// measured for this project, has 304,243 files and so a little over 330,000
    /// entries; this allows three times that and still bounds the reader, which holds
    /// the index and one record per entry, to about 100 MB on a phone.
    static let maxEntries = 1_000_000
    /// The longest name the host's loader accepts in a 24-byte entry, from
    /// `romfs_image.h`. A longer one would make an image that never mounts.
    static let maxNameLength = 0x300

    static let typeDirectory: UInt8 = 0
    static let typeFile: UInt8 = 1

    // MARK: - What an image holds

    /// One index entry with its name and, where it has one, its full path.
    struct Entry {
        /// The name alone, as the image stores it. Empty for the root.
        var name: String
        /// A directory's first child, or a file's data offset.
        var a: UInt64
        /// A directory's child count, or a file's size.
        var b: UInt64
        var isDirectory: Bool
        /// The path from the root, joined with `/`. Empty for the root itself.
        var path: String

        var dataOffset: UInt64? { isDirectory ? nil : a }
        var size: UInt64? { isDirectory ? nil : b }
    }

    struct Step {
        var title: String
        var detail: String
    }

    /// What a finished image claims, in a form that can be re-checked.
    ///
    /// `digest` covers every other field, so a manifest edited on disk is refused
    /// instead of being read as the truth about an image that no longer matches it.
    struct Manifest: Codable {
        var format: Int
        var tool: String
        var sourceIdentity: String
        var sourcePackage: String
        var programID: String
        var imageName: String
        var imageBytes: Int64
        var indexOffset: Int64
        var indexSize: Int64
        var entryCount: Int
        var fileCount: Int
        var totalBytes: Int64
        var indexSHA256: String
        /// The `DMROMFSID1` line: the image's size and an FNV-1a hash of its header
        /// and index, which is what the host compares before it mounts.
        var identity: String
        var files: [RomFSExtractor.File]
        var digest: String
    }

    struct Result {
        var fileCount: Int
        var entryCount: Int
        var totalBytes: Int64
        var imageBytes: Int64
        var indexBytes: Int64
        var verifiedBytes: Int64
        var identity: String
        var imagePath: String
        var manifestPath: String
        /// True when a matching, verified image already existed and nothing was
        /// written.
        var alreadyComplete: Bool
        var steps: [Step]
    }

    enum Error: LocalizedError {
        case noFiles
        case tooManyEntries(Int, Int)
        case duplicatePath(String)
        case invalidPath(String)
        case sourceMissing(String)
        case sourceChanged(path: String, expectedBytes: Int, foundBytes: Int)
        case sourceHashMismatch(path: String, expected: String, found: String)
        case writeFailed(String, String)
        case notAnImage(String)
        case imageTruncated(String)
        case indexInvalid(String)
        case archiveInvalid(String)
        case verifyMismatch(path: String, expected: String, found: String)
        case verifySize(path: String, expected: UInt64, found: UInt64)
        case cancelled(Int, Int)
        case publishFailed(String)

        var errorDescription: String? {
            switch self {
            case .noFiles:
                return "The extracted RomFS lists no files, so there is no game data to image."
            case .tooManyEntries(let needed, let limit):
                return "This game needs \(needed) entries in the image's index and an image may hold \(limit), "
                    + "so nothing was written."
            case .duplicatePath(let path):
                return "The RomFS lists \(path) more than once, or as both a file and a directory, and an "
                    + "image cannot hold both. Nothing was published."
            case .invalidPath(let path):
                return "The RomFS lists the path \"\(path)\", which cannot be stored safely: it is empty, "
                    + "absolute or contains a parent reference."
            case .sourceMissing(let path):
                return "\(path) is in the extraction manifest but not in the extracted folder, so the image "
                    + "would be incomplete. Nothing was published."
            case .sourceChanged(let path, let expected, let found):
                return "\(path) is \(found) bytes on disk and \(expected) in the extraction manifest, so the "
                    + "extracted folder is not the one that was verified. Nothing was published."
            case .sourceHashMismatch(let path, let expected, let found):
                return "\(path) hashes to \(found.prefix(16))… and the extraction manifest says "
                    + "\(expected.prefix(16))…, so the extracted folder has been changed since it was "
                    + "verified. Nothing was published."
            case .writeFailed(let path, let why):
                return "Writing \(path) failed: \(why)"
            case .notAnImage(let why):
                return "This is not a RomFS image: \(why)"
            case .imageTruncated(let why):
                return "The image is incomplete, so its index is not usable: \(why)"
            case .indexInvalid(let why):
                return "The image's index is not usable: \(why)"
            case .archiveInvalid(let why):
                return "The archive manifest does not describe this image: \(why)"
            case .verifyMismatch(let path, let expected, let found):
                return "\(path) reads back as SHA-256 \(found.prefix(16))… instead of \(expected.prefix(16))…, "
                    + "so the image does not hold the bytes that were written. Nothing was published."
            case .verifySize(let path, let expected, let found):
                return "\(path) reads back as \(found) bytes instead of \(expected), so the image is not what "
                    + "it claims. Nothing was published."
            case .cancelled(let done, let total):
                return "Imaging was stopped after \(done) of \(total) file(s). What was written is kept in the "
                    + "staging folder; nothing was published."
            case .publishFailed(let why):
                return "The verified image could not be moved into place: \(why)"
            }
        }
    }

    // MARK: - Paths

    /// The staging folder a run writes into, next to the published one.
    static func stagingFolder(for output: URL) -> URL {
        output.deletingLastPathComponent()
            .appendingPathComponent(output.lastPathComponent + ".partial", isDirectory: true)
    }

    static func previousFolder(for output: URL) -> URL {
        output.deletingLastPathComponent()
            .appendingPathComponent(output.lastPathComponent + ".previous", isDirectory: true)
    }

    static func imageURL(in folder: URL) -> URL {
        folder.appendingPathComponent(imageName)
    }

    static func manifestURL(in folder: URL) -> URL {
        folder.appendingPathComponent(manifestName)
    }

    // MARK: - Writing

    /// Turns a published RomFS extraction into an image.
    ///
    /// The extraction's own manifest is the source of truth for which files exist
    /// and what they should hash to, and every file is hashed as it is copied. The
    /// image is written into a staging folder, read back in full, and only then
    /// published, so a run that stops part-way leaves any previous image exactly as
    /// it was.
    static func write(
        romFS: URL,
        extraction: RomFSExtractor.Manifest,
        output: URL,
        isCancelled: () -> Bool = { false }
    ) throws -> Result {
        guard !extraction.files.isEmpty else { throw Error.noFiles }
        let manager = FileManager.default
        let filesRoot = romFS.appendingPathComponent(RomFSExtractor.filesFolderName, isDirectory: true)

        for file in extraction.files { try check(path: file.path) }
        let tree = try Tree(extraction.files)
        guard tree.fileCount > 0 else { throw Error.noFiles }
        guard tree.nodes.count <= maxEntries else {
            throw Error.tooManyEntries(tree.nodes.count, maxEntries)
        }

        let identity = sourceIdentity(extraction: extraction, entryCount: tree.nodes.count)

        // A complete image of exactly this source is already published: re-check it
        // rather than writing gigabytes a second time. The extracted folder is stat-ed
        // first, because an image is a claim about the bytes it was made from and a
        // folder that has since lost or changed one of them is not that source any
        // more. Reading every file to prove it would cost what writing the image costs,
        // which is the thing this avoids.
        if let existing = try? loadManifest(at: output),
           existing.format == format,
           existing.sourceIdentity == identity,
           sourceUnchanged(
               filesRoot: filesRoot,
               files: extraction.files,
               olderThan: imageURL(in: output)
           ),
           (try? verify(at: output, manifest: existing)) != nil {
            return Result(
                fileCount: existing.fileCount,
                entryCount: existing.entryCount,
                totalBytes: existing.totalBytes,
                imageBytes: existing.imageBytes,
                indexBytes: existing.indexSize,
                verifiedBytes: existing.totalBytes,
                identity: existing.identity,
                imagePath: imageURL(in: output).path,
                manifestPath: manifestURL(in: output).path,
                alreadyComplete: true,
                steps: [Step(
                    title: "Already imaged",
                    detail: "the published image matches this extraction, so its \(existing.fileCount) file(s) "
                        + "were re-checked and nothing was rewritten"
                )]
            )
        }

        let staging = stagingFolder(for: output)
        var steps: [Step] = []
        do {
            try? manager.removeItem(at: staging)
            try manager.createDirectory(at: staging, withIntermediateDirectories: true)
        } catch {
            throw Error.writeFailed(output.lastPathComponent + ".partial", error.localizedDescription)
        }

        // 1. The image: room for the header, every file's bytes in entry order, then
        //    the index and name pool, then the header itself.
        let part = staging.appendingPathComponent(imageName + partialSuffix)
        guard manager.createFile(atPath: part.path, contents: nil) else {
            throw Error.writeFailed(imageName + partialSuffix, "the image file could not be created")
        }
        let handle: FileHandle
        do { handle = try FileHandle(forWritingTo: part) }
        catch { throw Error.writeFailed(imageName + partialSuffix, error.localizedDescription) }

        var written: [RomFSExtractor.File] = []
        written.reserveCapacity(tree.fileCount)
        var dataOffsets: [UInt64] = []
        dataOffsets.reserveCapacity(tree.fileCount)
        var offset: UInt64 = UInt64(headerSize)
        var done = 0

        do {
            try handle.seek(toOffset: UInt64(headerSize))
            for node in tree.nodes where !node.isDirectory {
                if isCancelled() {
                    throw Error.cancelled(done, tree.fileCount)
                }
                let source = filesRoot.appendingPathComponent(node.path)
                let record = try copy(
                    file: node.file,
                    from: source,
                    into: handle,
                    done: done,
                    of: tree.fileCount,
                    isCancelled: isCancelled
                )
                dataOffsets.append(offset)
                offset += UInt64(record.bytes)
                written.append(record)
                done += 1
            }

            var pool: [UInt8] = []
            var index: [UInt8] = []
            index.reserveCapacity(tree.nodes.count * entrySize)
            var fileIndex = 0
            for node in tree.nodes {
                // `Node.name` is already the UTF-8 bytes of the component, which is what
                // the name pool stores: an index's name offset and length are byte counts.
                let name = node.name
                if node.isDirectory {
                    appendEntry(&index, a: node.firstChild, b: node.childCount,
                                nameOffset: pool.count, nameLength: name.count, type: typeDirectory)
                } else {
                    appendEntry(&index, a: dataOffsets[fileIndex], b: UInt64(node.file.bytes),
                                nameOffset: pool.count, nameLength: name.count, type: typeFile)
                    fileIndex += 1
                }
                pool.append(contentsOf: name)
            }
            let indexOffset = offset
            let indexSize = UInt64(index.count + pool.count)
            try handle.write(contentsOf: Data(index))
            try handle.write(contentsOf: Data(pool))

            // The header last: a run that stopped before this left an image whose
            // index pointer is zero, which `open` refuses.
            var header = [UInt8](repeating: 0, count: headerSize)
            replace(&header, 0, magic)
            putU64(&header, 8, indexOffset)
            putU64(&header, 16, indexSize)
            putU64(&header, 24, UInt64(tree.nodes.count))
            try handle.seek(toOffset: 0)
            try handle.write(contentsOf: Data(header))
            try handle.synchronize()
            try handle.close()

            steps.append(Step(
                title: "Image written",
                detail: "\(tree.fileCount) file(s), \(ByteText.string(Int64(offset) - Int64(headerSize))), in "
                    + "one image with a \(ByteText.string(Int64(indexSize))) index over \(tree.nodes.count) entries"
            ))

            // 2. Read the whole image back before publishing it. This is the standard
            //    the extraction is held to, and the only thing that proves the image
            //    holds what its index says.
            let image = try openImage(at: part)
            let verified = try verify(image: image, expecting: written, isCancelled: isCancelled)
            steps.append(Step(
                title: "Image verified",
                detail: "every one of the \(written.count) file(s) was read back out of the image in "
                    + "\(ByteText.string(Int64(chunkSize))) pieces and its SHA-256 matched"
            ))

            // 3. The manifest, and its own digest, before anything is published.
            let indexHash = try hashRange(of: part, offset: indexOffset, length: indexSize)
            var manifest = Manifest(
                format: format,
                tool: toolName,
                sourceIdentity: identity,
                sourcePackage: extraction.packageName,
                programID: extraction.programID,
                imageName: imageName,
                imageBytes: Int64(indexOffset + indexSize),
                indexOffset: Int64(indexOffset),
                indexSize: Int64(indexSize),
                entryCount: tree.nodes.count,
                fileCount: written.count,
                totalBytes: Int64(offset) - Int64(headerSize),
                indexSHA256: indexHash,
                identity: try identityLine(of: part),
                files: written.sorted { $0.path < $1.path },
                digest: ""
            )
            manifest.digest = digest(of: manifest)
            try writeManifest(manifest, to: staging)
            do { _ = try loadManifest(at: staging) }
            catch { throw Error.archiveInvalid(error.localizedDescription) }
            steps.append(Step(
                title: "Manifest written",
                detail: "\(manifest.files.count) file(s), digest \(manifest.digest.prefix(16))…, and the image's "
                    + "identity \(manifest.identity)"
            ))

            // The image takes its published name only now, so nothing that looks for
            // that name can pick up a half-written file.
            try manager.moveItem(at: part, to: imageURL(in: staging))

            // 4. Publish by rename, keeping the old image until the new one is in place.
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
                detail: "\(output.lastPathComponent)/\(imageName) is in place with the manifest that covers it"
            ))

            return Result(
                fileCount: manifest.fileCount,
                entryCount: manifest.entryCount,
                totalBytes: manifest.totalBytes,
                imageBytes: manifest.imageBytes,
                indexBytes: manifest.indexSize,
                verifiedBytes: verified,
                identity: manifest.identity,
                imagePath: imageURL(in: output).path,
                manifestPath: manifestURL(in: output).path,
                alreadyComplete: false,
                steps: steps
            )
        } catch let error as Error {
            try? handle.close()
            // A stopped run leaves no staging folder behind. The image writer does not
            // resume, so a partial copy is only dead weight — for a large game, tens of
            // gigabytes of it. Any image a previous run published is in a different
            // folder and is untouched.
            if case .cancelled = error { try? manager.removeItem(at: staging) }
            throw error
        } catch {
            try? handle.close()
            throw error
        }
    }

    /// Streams one file into the image, hashing it as it goes, and refuses it if the
    /// bytes on disk are not the bytes the extraction manifest promised.
    ///
    /// `isCancelled` is asked between pieces, not only between files: a game's single
    /// largest file can be gigabytes, so a checkpoint at the file boundary would leave
    /// a stop unobserved for minutes. The count of files already finished is carried in
    /// so the refusal says how far the image got.
    private static func copy(
        file: RomFSExtractor.File,
        from source: URL,
        into image: FileHandle,
        done: Int,
        of total: Int,
        isCancelled: () -> Bool
    ) throws -> RomFSExtractor.File {
        guard FileManager.default.fileExists(atPath: source.path) else {
            throw Error.sourceMissing(file.path)
        }
        let input: FileHandle
        do { input = try FileHandle(forReadingFrom: source) }
        catch { throw Error.sourceMissing(file.path) }
        defer { try? input.close() }

        var hasher = SHA256()
        var written = 0
        do {
            while true {
                if isCancelled() { throw Error.cancelled(done, total) }
                let piece = try input.read(upToCount: chunkSize) ?? Data()
                if piece.isEmpty { break }
                hasher.update(data: piece)
                try image.write(contentsOf: piece)
                written += piece.count
            }
        } catch let error as Error {
            // A stop is not a write failure, and saying so would send the user looking
            // for a damaged file.
            throw error
        } catch {
            throw Error.writeFailed(file.path, error.localizedDescription)
        }

        guard written == file.bytes else {
            throw Error.sourceChanged(path: file.path, expectedBytes: file.bytes, foundBytes: written)
        }
        let hash = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard hash == file.sha256 else {
            throw Error.sourceHashMismatch(path: file.path, expected: file.sha256, found: hash)
        }
        return RomFSExtractor.File(path: file.path, bytes: written, sha256: hash)
    }

    /// Whether the extracted folder is still the one the published image was made
    /// from, decided from `stat` alone.
    ///
    /// Two cheap conditions, and no reads: every file the extraction manifest lists is
    /// still there at the size it recorded, and every one of them is older than the
    /// image. The second is what catches an edit that kept the length — a same-size
    /// change moves the modification time to the image's own or past it, so the image
    /// is not reused, and the file is then copied and hashed, which is where the real
    /// comparison happens. A tie counts as changed, so a filesystem too coarse to tell
    /// the two apart costs a rebuild rather than a wrong reuse. Re-hashing the tree
    /// here would cost what writing the image costs, which is the thing this avoids.
    private static func sourceUnchanged(
        filesRoot: URL,
        files: [RomFSExtractor.File],
        olderThan image: URL
    ) -> Bool {
        let manager = FileManager.default
        guard let published = try? manager.attributesOfItem(atPath: image.path),
              let imageDate = published[.modificationDate] as? Date else { return false }

        for file in files {
            let url = filesRoot.appendingPathComponent(file.path)
            guard let attributes = try? manager.attributesOfItem(atPath: url.path),
                  let size = (attributes[.size] as? NSNumber)?.intValue, size == file.bytes,
                  let written = attributes[.modificationDate] as? Date,
                  written < imageDate else { return false }
        }
        return true
    }

    // MARK: - The tree

    /// The extraction's paths as image entries, in the order the format needs:
    /// breadth-first, each directory's children consecutive and sorted by name bytes.
    private struct Tree {

        final class Node {
            let name: [UInt8]
            let isDirectory: Bool
            let file: RomFSExtractor.File
            let path: String
            var children: [Node] = []
            /// Every child by its own name, so a path component is found without
            /// scanning the run and a repeated one is caught rather than written twice.
            var byName: [String: Node] = [:]
            var firstChild: UInt64 = 0
            var childCount: UInt64 = 0

            init(name: [UInt8], isDirectory: Bool, file: RomFSExtractor.File, path: String) {
                self.name = name
                self.isDirectory = isDirectory
                self.file = file
                self.path = path
            }

            func add(_ child: Node, named name: String) {
                children.append(child)
                byName[name] = child
            }
        }

        private(set) var nodes: [Node] = []
        private(set) var fileCount = 0

        init(_ files: [RomFSExtractor.File]) throws {
            let empty = RomFSExtractor.File(path: "", bytes: 0, sha256: "")
            let root = Node(name: [], isDirectory: true, file: empty, path: "")

            for file in files {
                let components = file.path.split(separator: "/").map(String.init)
                var parent = root
                var path = ""
                for (position, component) in components.enumerated() {
                    path = path.isEmpty ? component : path + "/" + component
                    let isLast = position == components.count - 1
                    if let existing = parent.byName[component] {
                        // Two files with one path, or a file and a directory with one
                        // name, cannot both be an entry of the same directory: the
                        // host refuses a child run that is not strictly sorted, so such
                        // an image would never mount.
                        if isLast || !existing.isDirectory { throw Error.duplicatePath(path) }
                        parent = existing
                        continue
                    }
                    if isLast {
                        parent.add(
                            Node(name: Array(component.utf8), isDirectory: false, file: file, path: path),
                            named: component
                        )
                    } else {
                        let created = Node(name: Array(component.utf8), isDirectory: true, file: empty, path: path)
                        parent.add(created, named: component)
                        parent = created
                    }
                }
            }

            // Breadth-first, so each directory's children land as one contiguous run.
            nodes = [root]
            var cursor = 0
            while cursor < nodes.count {
                let node = nodes[cursor]
                if node.isDirectory {
                    node.children.sort { $0.name.lexicographicallyPrecedes($1.name) }
                    node.firstChild = UInt64(nodes.count)
                    node.childCount = UInt64(node.children.count)
                    nodes.append(contentsOf: node.children)
                } else {
                    fileCount += 1
                }
                cursor += 1
            }
        }
    }

    // MARK: - Reading

    /// An image opened for reading: its index and every entry's path in memory, its
    /// bytes on disk.
    struct Image {
        var url: URL
        var entries: [Entry]
        var indexOffset: UInt64
        var indexSize: UInt64
        var fileBytes: UInt64

        /// A path's entry, by binary search per component over the directory runs —
        /// the lookup the host does.
        func entry(_ path: String) -> Entry? {
            var index = 0
            let components = path.split(separator: "/").map(String.init)
            guard !components.isEmpty else { return entries.first }
            for component in components {
                guard index < entries.count else { return nil }
                let directory = entries[index]
                guard directory.isDirectory else { return nil }
                let wanted = Array(component.utf8)
                var low = directory.a
                var high = directory.a + directory.b
                var found: Int?
                while low < high {
                    let middle = low + (high - low) / 2
                    guard middle < UInt64(entries.count) else { return nil }
                    let candidate = Array(entries[Int(middle)].name.utf8)
                    if candidate == wanted {
                        found = Int(middle)
                        break
                    }
                    if candidate.lexicographicallyPrecedes(wanted) {
                        low = middle + 1
                    } else {
                        high = middle
                    }
                }
                guard let next = found else { return nil }
                index = next
            }
            return entries[index]
        }

        /// Every entry under a directory path, in index order. An empty path is the
        /// root's own children.
        func children(of directory: String) -> [Entry] {
            guard let entry = self.entry(directory), entry.isDirectory else { return [] }
            let start = Int(entry.a)
            let end = start + Int(entry.b)
            guard start >= 0, end <= entries.count, start <= end else { return [] }
            return Array(entries[start..<end])
        }

        /// Streams one file's bytes out of the image in bounded pieces.
        func stream(_ entry: Entry, _ body: (Data) throws -> Void) throws {
            guard let start = entry.dataOffset, let size = entry.size else {
                throw Error.indexInvalid("\(entry.path) is a directory, not a file")
            }
            let handle: FileHandle
            do { handle = try FileHandle(forReadingFrom: url) }
            catch { throw Error.writeFailed(url.lastPathComponent, error.localizedDescription) }
            defer { try? handle.close() }
            do { try handle.seek(toOffset: start) }
            catch { throw Error.indexInvalid("\(entry.path) points past the end of the image") }

            var done: UInt64 = 0
            while done < size {
                let want = Int(min(UInt64(GameDataArchive.chunkSize), size - done))
                let piece = try handle.read(upToCount: want) ?? Data()
                if piece.isEmpty {
                    throw Error.verifySize(path: entry.path, expected: size, found: done)
                }
                try body(piece)
                done += UInt64(piece.count)
            }
        }
    }

    /// Opens the image a published archive holds.
    static func open(at folder: URL) throws -> Image {
        try openImage(at: imageURL(in: folder))
    }

    /// Opens an image: its header, its whole index, and every entry's path.
    ///
    /// The index is read whole because a lookup needs it; the file data never is.
    private static func openImage(at url: URL) throws -> Image {
        let attributes = (try? FileManager.default.attributesOfItem(atPath: url.path)) ?? [:]
        guard let fileBytes = (attributes[.size] as? NSNumber)?.int64Value else {
            throw Error.notAnImage("there is no image at \(url.path)")
        }
        let length = UInt64(max(0, fileBytes))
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
        let indexOffset = readU64(header, 8)
        let indexSize = readU64(header, 16)
        let entryCount = readU64(header, 24)

        guard indexOffset >= UInt64(headerSize), indexOffset <= length else {
            throw Error.imageTruncated("its index starts at \(indexOffset) and the file is \(length) bytes")
        }
        // The host requires the index to end at the end of the file, which is also what
        // makes a copy cut off part way unusable rather than mountable.
        guard indexSize == length - indexOffset else {
            throw Error.imageTruncated(
                "its index is \(indexSize) bytes at \(indexOffset) and the file is \(length) bytes, so the "
                    + "index does not end at the end of the file"
            )
        }
        guard entryCount > 0, entryCount <= UInt64(maxEntries) else {
            throw Error.indexInvalid("it claims \(entryCount) entries")
        }
        guard let entryCountInt = count(entryCount), indexSize <= UInt64(Int.max) else {
            throw Error.indexInvalid("its index does not fit an address")
        }
        guard indexSize >= UInt64(entryCountInt) * UInt64(entrySize) else {
            throw Error.indexInvalid("its index is too small for \(entryCountInt) entries")
        }

        try handle.seek(toOffset: indexOffset)
        let indexData = try handle.read(upToCount: Int(indexSize)) ?? Data()
        guard indexData.count == Int(indexSize) else {
            throw Error.imageTruncated("its index could not be read whole")
        }
        let bytes = [UInt8](indexData)
        let poolStart = entryCountInt * entrySize
        let poolSize = bytes.count - poolStart

        var entries: [Entry] = []
        entries.reserveCapacity(entryCountInt)
        for index in 0..<entryCountInt {
            let at = index * entrySize
            let a = readU64(bytes, at)
            let b = readU64(bytes, at + 8)
            let nameOffset = Int(readU32(bytes, at + 16))
            let nameLength = Int(readU16(bytes, at + 20))
            let type = bytes[at + 22]
            let flags = bytes[at + 23]

            guard type == typeDirectory || type == typeFile else {
                throw Error.indexInvalid("entry \(index) has type \(type)")
            }
            // A flag means the file failed the NCA's hash check when it was extracted
            // and was written as read. This writer only images what it verified, so a
            // flag is a damaged image rather than something to mount.
            guard flags == 0 else {
                throw Error.indexInvalid("entry \(index) is marked damaged (flags \(flags))")
            }
            guard nameOffset >= 0, nameLength >= 0, nameOffset <= poolSize,
                  nameLength <= poolSize - nameOffset else {
                throw Error.indexInvalid("entry \(index) names bytes outside the name pool")
            }
            let start = poolStart + nameOffset
            guard let name = String(bytes: bytes[start..<(start + nameLength)], encoding: .utf8) else {
                throw Error.indexInvalid("entry \(index) has a name that is not UTF-8")
            }
            if index == 0 {
                guard name.isEmpty, type == typeDirectory else {
                    throw Error.indexInvalid("entry 0 is not the root directory")
                }
            } else {
                guard !name.isEmpty, !name.contains("/"), name != ".", name != "..",
                      !name.contains("\0"), name.utf8.count <= maxNameLength else {
                    throw Error.indexInvalid("entry \(index) has a name the host would refuse")
                }
            }
            entries.append(Entry(name: name, a: a, b: b, isDirectory: type == typeDirectory, path: ""))
        }

        // Every entry must stay inside the file and inside the entry table, and the
        // directory runs must partition entries 1..n-1 in order. That is the host's own
        // rule (`romfs_image.h`): it rejects cycles, aliases and entries no directory
        // reaches, and it is what makes the walk below terminate on a damaged index.
        var fileBytesTotal: UInt64 = 0
        var nextChild: UInt64 = 1
        for (index, entry) in entries.enumerated() {
            let end = entry.a.addingReportingOverflow(entry.b)
            if entry.isDirectory {
                guard !end.overflow, entry.a == nextChild, entry.a > UInt64(index),
                      end.partialValue <= UInt64(entryCountInt) else {
                    throw Error.indexInvalid(
                        "directory \(index) starts its children at \(entry.a) where the previous run ended at "
                            + "\(nextChild)"
                    )
                }
                nextChild = end.partialValue
            } else {
                guard !end.overflow, entry.a >= UInt64(headerSize), end.partialValue <= indexOffset else {
                    throw Error.indexInvalid("file \(index) names bytes outside the image's data")
                }
                fileBytesTotal += entry.b
            }
        }
        guard nextChild == UInt64(entryCountInt) else {
            throw Error.indexInvalid(
                "the index holds \(entryCountInt) entries and its directories own only \(nextChild)"
            )
        }

        // A directory's children must be strictly increasing in name bytes, or the
        // binary search `entry` does would miss a path the image holds.
        for (index, entry) in entries.enumerated() where entry.isDirectory {
            var previous: [UInt8]?
            for child in Int(entry.a)..<Int(entry.a + entry.b) {
                let name = Array(entries[child].name.utf8)
                if let previous, !previous.lexicographicallyPrecedes(name) {
                    throw Error.indexInvalid(
                        "directory \(index) does not list its children in name order at entry \(child)"
                    )
                }
                previous = name
            }
        }

        // Every entry's path, from the root outwards. The format is breadth-first, so
        // one pass in index order reaches each directory before its children, and a
        // child's index is always greater than its parent's — which is also what
        // makes the walk terminate on a damaged index.
        var paths = [String](repeating: "", count: entryCountInt)
        var cursor = 0
        while cursor < entryCountInt {
            let directory = entries[cursor]
            if directory.isDirectory {
                let start = directory.a
                let end = directory.a + directory.b
                guard start >= UInt64(cursor + 1), end <= UInt64(entryCountInt) else {
                    throw Error.indexInvalid("directory \(cursor) names children outside the entry table")
                }
                for child in Int(start)..<Int(end) {
                    let name = entries[child].name
                    paths[child] = paths[cursor].isEmpty ? name : paths[cursor] + "/" + name
                }
            }
            cursor += 1
        }
        for index in 1..<entryCountInt where paths[index].isEmpty {
            throw Error.indexInvalid("entry \(index) is not a child of any directory")
        }
        for index in entries.indices { entries[index].path = paths[index] }

        return Image(
            url: url,
            entries: entries,
            indexOffset: indexOffset,
            indexSize: indexSize,
            fileBytes: fileBytesTotal
        )
    }

    /// Re-checks an image against its manifest and its own bytes.
    ///
    /// Returns the number of file bytes verified. This reads every file out of the
    /// image, which is the point: it is the only way to know the image holds what it
    /// says.
    @discardableResult
    static func verify(at folder: URL, manifest given: Manifest? = nil) throws -> Int64 {
        let manifest = try given ?? loadManifest(at: folder)
        let image = try open(at: folder)
        let length = image.indexOffset + image.indexSize
        guard Int64(length) == manifest.imageBytes else {
            throw Error.archiveInvalid(
                "the image is \(length) bytes and the manifest says \(manifest.imageBytes)"
            )
        }
        guard image.entries.count == manifest.entryCount else {
            throw Error.archiveInvalid(
                "the image lists \(image.entries.count) entries and the manifest says \(manifest.entryCount)"
            )
        }
        // A manifest read from disk has already been digest-checked, but this is also
        // called with one a caller built, and a negative number would trap the `UInt64`
        // conversion rather than being refused.
        guard manifest.indexOffset >= 0, manifest.indexSize >= 0, manifest.totalBytes >= 0,
              image.indexOffset == UInt64(manifest.indexOffset),
              image.indexSize == UInt64(manifest.indexSize) else {
            throw Error.archiveInvalid("the image's index is not where the manifest says it is")
        }
        let indexHash = try hashRange(of: image.url, offset: image.indexOffset, length: image.indexSize)
        guard indexHash == manifest.indexSHA256 else {
            throw Error.archiveInvalid("the image's index does not hash to the digest the manifest records")
        }
        guard try identityLine(of: image.url) == manifest.identity else {
            throw Error.archiveInvalid("the image's identity is not the one the manifest records")
        }
        guard image.fileBytes == UInt64(manifest.totalBytes) else {
            throw Error.archiveInvalid(
                "the image's files add up to \(image.fileBytes) bytes and the manifest says \(manifest.totalBytes)"
            )
        }
        return try verify(image: image, expecting: manifest.files)
    }

    /// Reads every file out of an open image and compares it with the hashes it must
    /// have.
    ///
    /// `isCancelled` is asked between files **and between pieces**, because reading a
    /// multi-gigabyte file back takes minutes on its own and a stop that only landed at
    /// the file boundary would leave the user waiting for it.
    private static func verify(
        image: Image,
        expecting files: [RomFSExtractor.File],
        isCancelled: () -> Bool = { false }
    ) throws -> Int64 {
        var expected: [String: RomFSExtractor.File] = [:]
        expected.reserveCapacity(files.count)
        for file in files { expected[file.path] = file }

        var total: Int64 = 0
        var seen = 0
        for entry in image.entries where !entry.isDirectory {
            if isCancelled() { throw Error.cancelled(seen, files.count) }
            guard let record = expected[entry.path] else {
                throw Error.archiveInvalid("the image holds \(entry.path), which the manifest does not describe")
            }
            var hasher = SHA256()
            var read: UInt64 = 0
            try image.stream(entry) { piece in
                if isCancelled() { throw Error.cancelled(seen, files.count) }
                hasher.update(data: piece)
                read += UInt64(piece.count)
            }
            guard read == UInt64(record.bytes) else {
                throw Error.verifySize(path: entry.path, expected: UInt64(record.bytes), found: read)
            }
            let hash = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            guard hash == record.sha256 else {
                throw Error.verifyMismatch(path: entry.path, expected: record.sha256, found: hash)
            }
            total += Int64(read)
            seen += 1
        }
        guard seen == files.count else {
            throw Error.archiveInvalid(
                "the image holds \(seen) file(s) and the manifest describes \(files.count)"
            )
        }
        return total
    }

    // MARK: - The manifest

    /// What makes one image different from another. It names the extraction, not any
    /// key: the RomFS manifest's identity is already a digest of the source
    /// description, and no key material is in it.
    static func sourceIdentity(extraction: RomFSExtractor.Manifest, entryCount: Int) -> String {
        let description = [
            "format \(format)",
            "tool \(toolName)",
            "extraction \(extraction.identity)",
            "entries \(entryCount)",
            "files \(extraction.files.count)",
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
            "image \(manifest.imageName) \(manifest.imageBytes)",
            "index \(manifest.indexOffset) \(manifest.indexSize) \(manifest.entryCount)",
            "files \(manifest.fileCount)",
            "total \(manifest.totalBytes)",
            "sha \(manifest.indexSHA256)",
            "identity \(manifest.identity)"
        ].joined(separator: "\n")
        for file in manifest.files.sorted(by: { $0.path < $1.path }) {
            text += "\n\(file.sha256) \(file.bytes) \(file.path)"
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
        encoder.outputFormatting = [.sortedKeys]
        let data: Data
        do { data = try encoder.encode(manifest) }
        catch { throw Error.archiveInvalid("it could not be encoded: \(error.localizedDescription)") }

        let destination = manifestURL(in: folder)
        let temporary = destination.deletingLastPathComponent()
            .appendingPathComponent("." + manifestName + partialSuffix)
        do {
            try data.write(to: temporary, options: .atomic)
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: temporary, to: destination)
        } catch {
            throw Error.publishFailed("the manifest could not be written: \(error.localizedDescription)")
        }
    }

    // MARK: - The identity line

    /// `DMROMFSID1 size=… index=…`: the line the host compares before it mounts an
    /// image. `index` is FNV-1a 64 over the image's 32-byte header and its whole
    /// index, taken as little-endian 64-bit words with the last one zero-padded. The
    /// file data is not read, so a 26 GB image takes a moment.
    static func identityLine(of url: URL) throws -> String {
        let attributes = (try? FileManager.default.attributesOfItem(atPath: url.path)) ?? [:]
        guard let size = (attributes[.size] as? NSNumber)?.int64Value else {
            throw Error.notAnImage("there is no image at \(url.path)")
        }
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: url) }
        catch { throw Error.notAnImage(error.localizedDescription) }
        defer { try? handle.close() }

        let head = try handle.read(upToCount: headerSize) ?? Data()
        let header = [UInt8](head)
        guard header.count == headerSize, Array(header[0..<8]) == magic else {
            throw Error.notAnImage("its magic is not \(String(decoding: magic, as: UTF8.self))")
        }
        let indexOffset = readU64(header, 8)
        let indexSize = readU64(header, 16)
        guard indexOffset >= UInt64(headerSize), indexOffset <= UInt64(size),
              indexSize == UInt64(size) - indexOffset else {
            throw Error.imageTruncated("its index does not end at the end of the file")
        }

        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        func mix(_ word: UInt64) {
            hash = (hash ^ word) &* 0x0000_0100_0000_01b3
        }
        func mixWholeWords(_ bytes: [UInt8]) -> [UInt8] {
            var at = 0
            while at + 8 <= bytes.count {
                var word: UInt64 = 0
                for index in (0..<8).reversed() { word = (word << 8) | UInt64(bytes[at + index]) }
                mix(word)
                at += 8
            }
            return Array(bytes[at...])
        }

        // The header is 32 bytes, so it mixes as four whole words.
        var carry = mixWholeWords(header)
        try handle.seek(toOffset: indexOffset)
        var left = indexSize
        while left > 0 {
            let want = Int(min(UInt64(chunkSize), left))
            let piece = try handle.read(upToCount: want) ?? Data()
            if piece.isEmpty { throw Error.imageTruncated("its index ends early") }
            carry = mixWholeWords(carry + [UInt8](piece))
            left -= UInt64(piece.count)
        }
        if !carry.isEmpty {
            var word: UInt64 = 0
            for index in (0..<carry.count).reversed() { word = (word << 8) | UInt64(carry[index]) }
            mix(word)
        }

        return String(format: "%@ size=%lld index=%016llx", identityMagic, size, hash)
    }

    // MARK: - Paths that may be stored

    /// A path is stored as it will be read, so it must be a plain relative path with
    /// components the host will take.
    private static func check(path: String) throws {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\0") else {
            throw Error.invalidPath(path)
        }
        for component in path.split(separator: "/", omittingEmptySubsequences: false) {
            if component.isEmpty || component == "." || component == ".." {
                throw Error.invalidPath(path)
            }
            // The host refuses a name longer than 0x300 bytes, so an image carrying one
            // would never mount. A backslash is allowed: it is legal in a RomFS name
            // and legal on the volume the extraction was written to.
            guard component.utf8.count <= maxNameLength else { throw Error.invalidPath(path) }
        }
    }

    // MARK: - Small helpers

    /// A count or offset from a file, as an `Int`, or nil when it cannot be one.
    /// `Int(_:)` on a `UInt64` traps above `Int.max`, which a damaged index could
    /// reach, so nothing read out of an image is converted without this.
    private static func count(_ value: UInt64) -> Int? {
        guard value <= UInt64(Int.max) else { return nil }
        return Int(value)
    }

    private static func hashRange(of url: URL, offset: UInt64, length: UInt64) throws -> String {
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: url) }
        catch { throw Error.writeFailed(url.lastPathComponent, error.localizedDescription) }
        defer { try? handle.close() }
        do { try handle.seek(toOffset: offset) }
        catch { throw Error.writeFailed(url.lastPathComponent, error.localizedDescription) }

        var hasher = SHA256()
        var left = length
        while left > 0 {
            let want = Int(min(UInt64(chunkSize), left))
            let piece = try handle.read(upToCount: want) ?? Data()
            if piece.isEmpty { throw Error.imageTruncated("its index ends early") }
            hasher.update(data: piece)
            left -= UInt64(piece.count)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func appendEntry(
        _ index: inout [UInt8],
        a: UInt64,
        b: UInt64,
        nameOffset: Int,
        nameLength: Int,
        type: UInt8
    ) {
        index.append(contentsOf: (0..<8).map { UInt8(truncatingIfNeeded: a >> (8 * UInt64($0))) })
        index.append(contentsOf: (0..<8).map { UInt8(truncatingIfNeeded: b >> (8 * UInt64($0))) })
        index.append(contentsOf: (0..<4).map { UInt8(truncatingIfNeeded: UInt32(truncatingIfNeeded: nameOffset) >> (8 * UInt64($0))) })
        index.append(contentsOf: (0..<2).map { UInt8(truncatingIfNeeded: UInt16(truncatingIfNeeded: nameLength) >> (8 * UInt64($0))) })
        index.append(type)
        index.append(0)
    }

    private static func readU16(_ bytes: [UInt8], _ at: Int) -> UInt16 {
        guard at >= 0, at + 2 <= bytes.count else { return 0 }
        return UInt16(bytes[at]) | UInt16(bytes[at + 1]) << 8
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

    private static func putU64(_ bytes: inout [UInt8], _ at: Int, _ value: UInt64) {
        replace(&bytes, at, (0..<8).map { UInt8(truncatingIfNeeded: value >> (8 * UInt64($0))) })
    }

    private static func replace(_ bytes: inout [UInt8], _ at: Int, _ value: [UInt8]) {
        guard at >= 0, at + value.count <= bytes.count else { return }
        bytes.replaceSubrange(at..<(at + value.count), with: value)
    }
}
