import XCTest
import Foundation
import CryptoKit

// MARK: - The host's loader, transcribed

/// nxnative's `romfs_image_open` (`dm/host/romfs_image.h`), in Swift, over an
/// image's bytes.
///
/// This is a **transcription, not a wrapper**: it shares no code with
/// `GameDataArchive`, and that is the whole point. The writer in this project and
/// the host in nxnative were both written from the same one-page description of
/// `DMROMFS1`, so a test that round-trips the writer through SwitchForge's own
/// reader would pass just as happily if both sides had the same rule wrong — which
/// is exactly what happened to the NCA counter in `85f3c84`, where a fixture built
/// to match the reader proved the reader's own mistake.
///
/// So the host's checks are re-implemented here, condition for condition, from the
/// C, in the same order and with the same integer types. The comments quote the C
/// so the two can be read side by side. Nothing in this type is used by the app.
struct HostImage {

    /// `typedef struct { uint64_t a, b; uint32_t name; uint16_t nlen; uint8_t type, flags; } img_ent`
    struct Entry {
        /// A directory's first child, or a file's data offset.
        var a: UInt64
        /// A directory's child count, or a file's size.
        var b: UInt64
        var name: [UInt8]
        var isDirectory: Bool
        var flags: UInt8
    }

    /// Why the host would refuse the image. The strings are for a failing assertion,
    /// not for the user.
    enum Refusal: Error, CustomStringConvertible {
        case header(String)
        case entry(Int, String)
        case tree(String)
        case order(directory: Int, child: Int)

        var description: String {
            switch self {
            case .header(let why):
                return "the header: \(why)"
            case .entry(let index, let why):
                return "entry \(index): \(why)"
            case .tree(let why):
                return "the entry tree: \(why)"
            case .order(let directory, let child):
                return "directory \(directory): child \(child) does not sort after the one before it"
            }
        }
    }

    static let headerSize = 32
    static let entrySize = 24
    /// `#define IMG_ENT_DAMAGED 1` — the host takes it on a file and never on a directory.
    static let damagedFlag: UInt8 = 1
    /// `x->nlen > 0x300` is refused, so 0x300 itself is allowed.
    static let maxNameLength = 0x300

    let size: UInt64
    let indexOffset: UInt64
    let indexSize: UInt64
    let entries: [Entry]
    let damaged: UInt64

    /// `romfs_image_open`, from `fstat` and the 32-byte header to the sort check.
    init(bytes: [UInt8]) throws {
        let fileSize = UInt64(bytes.count)
        guard fileSize >= UInt64(Self.headerSize) else {
            throw Refusal.header("it is \(fileSize) bytes, shorter than the 32-byte header")
        }
        // if (memcmp(h, "DMROMFS1", 8) || st.st_size < (off_t)sizeof h) goto bad;
        guard Array(bytes[0..<8]) == Array("DMROMFS1".utf8) else {
            throw Refusal.header("its magic is not DMROMFS1")
        }
        let ioff = Self.u64(bytes, 8)
        let isz = Self.u64(bytes, 16)
        let n = Self.u64(bytes, 24)
        // if (!n || n > UINT32_MAX || ioff < sizeof h || ioff > (uint64_t)st.st_size
        //     || isz != (uint64_t)st.st_size - ioff || isz > SIZE_MAX
        //     || n > isz / sizeof(img_ent)) goto bad;
        guard n != 0 else { throw Refusal.header("it claims no entries") }
        guard n <= UInt64(UInt32.max) else {
            throw Refusal.header("it claims \(n) entries, more than a uint32 holds")
        }
        guard ioff >= UInt64(Self.headerSize) else {
            throw Refusal.header("its index starts at \(ioff), inside the header")
        }
        guard ioff <= fileSize else {
            throw Refusal.header("its index starts at \(ioff) and the file is \(fileSize) bytes")
        }
        guard isz == fileSize - ioff else {
            throw Refusal.header(
                "its index is \(isz) bytes at \(ioff) and the file is \(fileSize) bytes, so the index does "
                    + "not end at the end of the file"
            )
        }
        guard n <= isz / UInt64(Self.entrySize) else {
            throw Refusal.header(
                "its index holds \(isz / UInt64(Self.entrySize)) entries of 24 bytes and it claims \(n)"
            )
        }
        guard n <= UInt64(Int.max), isz <= UInt64(Int.max) else {
            throw Refusal.header("it is too large for this test to address")
        }

        let index = Array(bytes[Int(ioff)...])
        let count = Int(n)
        let poolStart = count * Self.entrySize
        let poolSize = Int(isz) - poolStart

        // if (m->e[0].type || m->e[0].nlen) goto bad;
        guard index[22] == 0 else { throw Refusal.entry(0, "the root is not a directory") }
        guard Self.u16(index, 20) == 0 else { throw Refusal.entry(0, "the root has a name") }

        var entries: [Entry] = []
        entries.reserveCapacity(count)
        var nextChild: UInt64 = 1
        var damagedCount: UInt64 = 0

        for k in 0..<count {
            let at = k * Self.entrySize
            let a = Self.u64(index, at)
            let b = Self.u64(index, at + 8)
            let nameOffset = Int(Self.u32(index, at + 16))
            let nameLength = Int(Self.u16(index, at + 20))
            let type = index[at + 22]
            let flags = index[at + 23]

            // if ((uint64_t)x->name + x->nlen > pool || x->type > 1
            //     || x->flags > (x->type ? IMG_ENT_DAMAGED : 0)) goto bad;
            guard UInt64(nameOffset) + UInt64(nameLength) <= UInt64(poolSize) else {
                throw Refusal.entry(k, "its name runs past the name pool")
            }
            guard type <= 1 else { throw Refusal.entry(k, "it has type \(type), and 0 and 1 are the only ones") }
            guard flags <= (type != 0 ? Self.damagedFlag : 0) else {
                throw Refusal.entry(k, "it is a \(type == 0 ? "directory" : "file") carrying flags \(flags)")
            }
            damagedCount += UInt64(flags)

            let name = Array(index[(poolStart + nameOffset)..<(poolStart + nameOffset + nameLength)])
            // if (k && (!x->nlen || x->nlen > 0x300 || memchr(name, 0, x->nlen)
            //     || memchr(name, '/', x->nlen) || (x->nlen == 1 && name[0] == '.')
            //     || (x->nlen == 2 && !memcmp(name, "..", 2)))) goto bad;
            if k != 0 {
                guard !name.isEmpty else { throw Refusal.entry(k, "its name is empty") }
                guard nameLength <= Self.maxNameLength else {
                    throw Refusal.entry(k, "its name is \(nameLength) bytes and the host takes 0x300")
                }
                guard !name.contains(0) else { throw Refusal.entry(k, "its name holds a NUL byte") }
                guard !name.contains(0x2F) else { throw Refusal.entry(k, "its name holds a '/'") }
                guard !(nameLength == 1 && name[0] == 0x2E) else {
                    throw Refusal.entry(k, "its name is \".\"")
                }
                guard !(nameLength == 2 && name[0] == 0x2E && name[1] == 0x2E) else {
                    throw Refusal.entry(k, "its name is \"..\"")
                }
            }

            if type != 0 {
                // if (x->a < sizeof h || x->a > ioff || x->b > ioff - x->a) goto bad;
                guard a >= UInt64(Self.headerSize) else {
                    throw Refusal.entry(k, "its data starts at \(a), inside the header")
                }
                guard a <= ioff else {
                    throw Refusal.entry(k, "its data starts at \(a) and the index starts at \(ioff)")
                }
                guard b <= ioff - a else {
                    throw Refusal.entry(k, "its \(b) bytes at \(a) run past the index at \(ioff)")
                }
            } else {
                // if (x->a != next_child || x->a <= k || x->a > n || x->b > n - x->a) goto bad;
                guard a == nextChild else {
                    throw Refusal.tree(
                        "directory \(k) starts its children at \(a) and the run before it ended at \(nextChild)"
                    )
                }
                guard a > UInt64(k) else {
                    throw Refusal.tree("directory \(k) starts its children at \(a), at or before itself")
                }
                guard a <= n, b <= n - a else {
                    throw Refusal.tree("directory \(k) names \(b) children from \(a) of \(n) entries")
                }
                nextChild += b
            }

            entries.append(Entry(a: a, b: b, name: name, isDirectory: type == 0, flags: flags))
        }
        // if (next_child != n) goto bad;
        guard nextChild == n else {
            throw Refusal.tree(
                "the index holds \(n) entries and its directories own only \(nextChild), so "
                    + "\(n - nextChild) are reachable from no directory"
            )
        }

        // for (j = 1; j < d->b; j++) { memcmp(min length); if (c > 0 || (!c && a->nlen >= b->nlen)) goto bad; }
        for (k, directory) in entries.enumerated() where directory.isDirectory {
            var j: UInt64 = 1
            while j < directory.b {
                let previous = entries[Int(directory.a + j - 1)].name
                let current = entries[Int(directory.a + j)].name
                let length = min(previous.count, current.count)
                var comparison = 0
                for byte in 0..<length where previous[byte] != current[byte] {
                    comparison = previous[byte] < current[byte] ? -1 : 1
                    break
                }
                if comparison > 0 || (comparison == 0 && previous.count >= current.count) {
                    throw Refusal.order(directory: k, child: Int(directory.a + j))
                }
                j += 1
            }
        }

        self.size = fileSize
        self.indexOffset = ioff
        self.indexSize = isz
        self.entries = entries
        self.damaged = damagedCount
    }

    /// The entry a path names, by the binary search each directory's sorted run
    /// exists for. `nil` when the path is not in the image.
    func entry(_ path: String) -> Entry? {
        var at = 0
        let components = path.split(separator: "/")
        guard !components.isEmpty else { return entries.first }
        for component in components {
            let directory = entries[at]
            guard directory.isDirectory else { return nil }
            let wanted = Array(component.utf8)
            var low = Int(directory.a)
            var high = Int(directory.a + directory.b)
            var found: Int?
            while low < high {
                let middle = low + (high - low) / 2
                let candidate = entries[middle].name
                if candidate == wanted {
                    found = middle
                    break
                }
                if Self.sortsBefore(candidate, wanted) {
                    low = middle + 1
                } else {
                    high = middle
                }
            }
            guard let next = found else { return nil }
            at = next
        }
        return entries[at]
    }

    /// Byte-wise, with a proper prefix first: the order the host's sort check enforces.
    static func sortsBefore(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        let length = min(a.count, b.count)
        for index in 0..<length where a[index] != b[index] {
            return a[index] < b[index]
        }
        return a.count < b.count
    }

    private static func u16(_ bytes: [UInt8], _ at: Int) -> UInt16 {
        UInt16(bytes[at]) | UInt16(bytes[at + 1]) << 8
    }

    private static func u32(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        UInt32(bytes[at])
            | UInt32(bytes[at + 1]) << 8
            | UInt32(bytes[at + 2]) << 16
            | UInt32(bytes[at + 3]) << 24
    }

    private static func u64(_ bytes: [UInt8], _ at: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in 0..<8 { value |= UInt64(bytes[at + index]) << (8 * UInt64(index)) }
        return value
    }
}

// MARK: - An image built from the documented layout, without the writer

/// Packs a `DMROMFS1` image from an explicit entry list, following the layout
/// `dm/tools/romfs_image.py` describes rather than calling `GameDataArchive.write`.
///
/// A test that reads its own writer's output can only prove the writer is
/// self-consistent. This builder states the bytes a test wants — including each
/// directory's child run, which is the one field a writer derives — so the reader
/// can be checked against the format instead of against its sibling.
private struct HandBuiltImage {

    struct Entry {
        var name: [UInt8]
        var isDirectory: Bool = false
        /// A directory's first child and child count. Ignored for a file, whose
        /// offset and size come from where its bytes land.
        var firstChild: UInt64 = 0
        var childCount: UInt64 = 0
        /// A file's bytes. Empty for a directory.
        var data: [UInt8] = []
        var flags: UInt8 = 0
    }

    var entries: [Entry]

    func packed() -> [UInt8] {
        var data: [UInt8] = []
        var offsets: [UInt64] = []
        for entry in entries {
            if entry.isDirectory {
                offsets.append(0)
                continue
            }
            offsets.append(UInt64(HostImage.headerSize + data.count))
            data.append(contentsOf: entry.data)
        }

        let indexOffset = UInt64(HostImage.headerSize + data.count)
        var index: [UInt8] = []
        var pool: [UInt8] = []
        for (at, entry) in entries.enumerated() {
            let a = entry.isDirectory ? entry.firstChild : offsets[at]
            let b = entry.isDirectory ? entry.childCount : UInt64(entry.data.count)
            index.append(contentsOf: (0..<8).map { UInt8(truncatingIfNeeded: a >> (8 * UInt64($0))) })
            index.append(contentsOf: (0..<8).map { UInt8(truncatingIfNeeded: b >> (8 * UInt64($0))) })
            let nameOffset = UInt32(pool.count)
            index.append(contentsOf: (0..<4).map { UInt8(truncatingIfNeeded: nameOffset >> (8 * UInt64($0))) })
            let nameLength = UInt16(entry.name.count)
            index.append(contentsOf: (0..<2).map { UInt8(truncatingIfNeeded: nameLength >> (8 * UInt64($0))) })
            index.append(entry.isDirectory ? 0 : 1)
            index.append(entry.flags)
            pool.append(contentsOf: entry.name)
        }

        let indexSize = UInt64(index.count + pool.count)
        var header = [UInt8](repeating: 0, count: HostImage.headerSize)
        header.replaceSubrange(0..<8, with: Array("DMROMFS1".utf8))
        for (at, value) in [(8, indexOffset), (16, indexSize), (24, UInt64(entries.count))] {
            for byte in 0..<8 { header[at + byte] = UInt8(truncatingIfNeeded: value >> (8 * UInt64(byte))) }
        }
        return header + data + index + pool
    }
}

// MARK: - The tests

/// SwitchForge's `DMROMFS1` writer against nxnative's own reader.
///
/// The question these answer is not "does the writer produce an image its own
/// reader likes" — that is already covered in `GameDataArchiveTests` — but "would
/// the host in `dm/host/romfs_image.h` mount it", decided by running the host's
/// checks over the writer's output.
///
/// No game, key or device is involved: the fixtures are extracted RomFS trees built
/// in a temporary folder, which is exactly the input the image stage gets in a real
/// build.
final class HostImageCompatibilityTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("hostimage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    // MARK: - The writer's output, through the host's loader

    /// The trees the writer is held to. Every one of these is a shape a real RomFS
    /// has, or a shape whose handling the format's rules decide rather than a
    /// judgement call.
    private func trees() -> [(name: String, contents: [String: [UInt8]])] {
        [
            ("one file", ["a.txt": Array("hello".utf8)]),
            ("a one-byte file", ["a": [0x42]]),
            ("an empty file", ["empty": []]),
            ("an empty file last, so its offset is the end of the data region",
             ["a": Array("x".utf8), "z": []]),
            ("two empty files", ["a": [], "b": []]),
            ("nested directories", [
                "data/sub/deeper/c.bin": [1, 2, 3],
                "data/b.bin": [4],
                "top.txt": Array("top".utf8)
            ]),
            // Prefixes of one another, so the sort has to order a shorter name before
            // the longer one it prefixes rather than stopping at the common bytes.
            // "Zz" sorts before "aa" because the comparison is on bytes: 0x5A < 0x61.
            ("names that are prefixes of one another", [
                "a": [1], "ab": [2], "a.b": [3], "aa": [5], "Zz": [6], "b/c": [7]
            ]),
            // Names that differ only in case are *not* in this list: the fixture
            // writes a real folder, and iOS's volume is case-insensitive, so two such
            // files would be one file. The format's rule for them is covered on a
            // hand-built image in `testNamesThatDifferOnlyInCaseAreDistinctEntries`.
            ("unicode names", [
                "día/日本語.bin": [1, 2],
                "emoji😀.txt": [3],
                "ü": [4]
            ]),
            ("a deep path", ["1/2/3/4/5/6/7/8/9/10/leaf.bin": [9]]),
            ("many files in one directory",
             Dictionary(uniqueKeysWithValues: (0..<300).map { index -> (String, [UInt8]) in
                 ("f\(String(format: "%04d", index))", [UInt8(index % 251)])
             })),
            ("a file larger than the 1 MiB copy chunk", [
                "big.bin": [UInt8](repeating: 0xA5, count: (1 << 20) + 4096)
            ])
        ]
    }

    /// Every image the writer produces must be one the host would mount, and the
    /// host must find every path in it with the bytes that went in.
    func testEveryImageTheWriterProducesIsOneTheHostWouldMount() throws {
        for tree in trees() {
            // Each tree is written from scratch: a published image from the tree
            // before it would otherwise be a candidate for reuse, and this test is
            // about what the writer produces, not about when it decides to reuse.
            try? FileManager.default.removeItem(at: output())
            let romfs = try makeExtraction(tree.contents)
            _ = try GameDataArchive.write(
                romFS: romfs, extraction: try published(romfs), output: output()
            )
            let bytes = try imageBytes()

            let image: HostImage
            do {
                image = try HostImage(bytes: bytes)
            } catch {
                XCTFail("the host would refuse the image for \"\(tree.name)\": \(error)")
                continue
            }

            XCTAssertEqual(image.damaged, 0, "\"\(tree.name)\": no file may be marked damaged")
            XCTAssertEqual(Int(image.size), bytes.count)

            // The host's own path lookup, over the run each directory's sort order
            // exists to make searchable.
            for (path, expected) in tree.contents {
                guard let entry = image.entry(path) else {
                    XCTFail("\"\(tree.name)\": the host cannot find \(path)")
                    continue
                }
                XCTAssertFalse(entry.isDirectory, "\"\(tree.name)\": \(path) came back as a directory")
                XCTAssertEqual(Int(entry.b), expected.count, "\"\(tree.name)\": \(path) has the wrong size")
                let start = Int(entry.a)
                guard start >= 0, start + expected.count <= bytes.count else {
                    XCTFail("\"\(tree.name)\": \(path) names bytes outside the file")
                    continue
                }
                XCTAssertEqual(
                    Array(bytes[start..<(start + expected.count)]), expected,
                    "\"\(tree.name)\": \(path) does not hold its bytes at the offset the index gives"
                )
            }

            // And every directory on the way is a directory, so the walk above could
            // not have stopped early.
            for path in tree.contents.keys {
                var prefix = ""
                let components = path.split(separator: "/").map(String.init)
                for component in components.dropLast() {
                    prefix = prefix.isEmpty ? component : prefix + "/" + component
                    XCTAssertEqual(
                        image.entry(prefix)?.isDirectory ?? false, true,
                        "\"\(tree.name)\": \(prefix) is not a directory in the image"
                    )
                }
            }
        }
    }

    /// The index must end at the end of the file, which is what makes a copy cut off
    /// part way unmountable rather than a game missing its last files.
    func testTheIndexAlwaysEndsAtTheEndOfTheFile() throws {
        // The multi-megabyte tree is skipped here: it is already covered above, and
        // this test is about where the header's two offsets point, not about volume.
        for tree in trees() where tree.contents.values.reduce(0, { $0 + $1.count }) < (1 << 20) {
            try? FileManager.default.removeItem(at: output())
            let romfs = try makeExtraction(tree.contents)
            _ = try GameDataArchive.write(
                romFS: romfs, extraction: try published(romfs), output: output()
            )
            let bytes = try imageBytes()
            let indexOffset = Self.u64(bytes, 8)
            let indexSize = Self.u64(bytes, 16)
            XCTAssertEqual(
                Int(indexOffset + indexSize), bytes.count,
                "\"\(tree.name)\": the index does not end at the end of the file"
            )
            XCTAssertGreaterThanOrEqual(indexOffset, UInt64(HostImage.headerSize))
        }
    }

    // MARK: - The validator is not a rubber stamp

    /// If the transcription accepted everything, the test above would prove nothing.
    /// Each of these is a mutation of an image the host would otherwise mount, and
    /// each is a rule `romfs_image_open` states explicitly.
    func testTheValidatorRefusesWhatTheHostRefuses() throws {
        let romfs = try makeExtraction(["a.txt": [1], "b.txt": [2]])
        _ = try GameDataArchive.write(romFS: romfs, extraction: try published(romfs), output: output())
        let good = try imageBytes()
        XCTAssertNoThrow(try HostImage(bytes: good), "the fixture itself must be mountable")

        let indexOffsetValue = Self.u64(good, 8)
        let indexOffset = Int(indexOffsetValue)
        let indexSize = Self.u64(good, 16)
        let count = Self.u64(good, 24)
        let poolStart = indexOffset + Int(count) * HostImage.entrySize

        func entry(_ k: Int) -> Int { indexOffset + k * HostImage.entrySize }
        func mutated(_ body: (inout [UInt8]) -> Void) -> [UInt8] {
            var bytes = good
            body(&bytes)
            return bytes
        }

        let cases: [(String, [UInt8])] = [
            ("a magic that is not DMROMFS1", mutated { bytes in
                bytes[0] = UInt8(ascii: "X")
            }),
            ("an index that does not end at the end of the file", mutated { bytes in
                Self.put64(&bytes, 16, indexSize - 1)
            }),
            ("an index inside the header", mutated { bytes in
                Self.put64(&bytes, 8, 8)
            }),
            ("an index past the end of the file", mutated { bytes in
                Self.put64(&bytes, 8, indexOffsetValue + 1)
            }),
            ("no entries at all", mutated { bytes in
                Self.put64(&bytes, 24, 0)
            }),
            ("more entries than the index holds", mutated { bytes in
                Self.put64(&bytes, 24, indexSize / UInt64(HostImage.entrySize) + 1)
            }),
            ("a root that is a file", mutated { bytes in
                bytes[entry(0) + 22] = 1
            }),
            ("a root with a name", mutated { bytes in
                bytes[entry(0) + 20] = 1
            }),
            ("a file whose data starts inside the header", mutated { bytes in
                Self.put64(&bytes, entry(1), 0)
            }),
            ("a file whose bytes run past the index", mutated { bytes in
                Self.put64(&bytes, entry(1) + 8, indexSize)
            }),
            ("a directory carrying a damaged flag", mutated { bytes in
                bytes[entry(0) + 23] = 1
            }),
            ("a child run that does not start where the last ended", mutated { bytes in
                Self.put64(&bytes, entry(0), 2)
            }),
            ("children that do not sort", mutated { bytes in
                // Both names are five bytes, so swapping their offsets in the pool
                // reverses the run without making either unreadable.
                let first = entry(1) + 16
                let second = entry(2) + 16
                let wasFirst = Array(bytes[first..<(first + 4)])
                let wasSecond = Array(bytes[second..<(second + 4)])
                bytes.replaceSubrange(first..<(first + 4), with: wasSecond)
                bytes.replaceSubrange(second..<(second + 4), with: wasFirst)
            }),
            ("a name holding a separator", mutated { bytes in
                // "a.txt" becomes "a/txt": still five bytes, so the pool stays legible.
                bytes[poolStart + 1] = 0x2F
            }),
            ("a name longer than 0x300", mutated { bytes in
                Self.put16(&bytes, entry(1) + 20, 0x301)
            }),
            ("a name that points outside the pool", mutated { bytes in
                Self.put32(&bytes, entry(1) + 16, UInt32(indexSize))
            }),
            ("a truncated file", Array(good.dropLast()))
        ]

        for (why, bytes) in cases {
            XCTAssertThrowsError(try HostImage(bytes: bytes), "the host must refuse \(why)")
        }
    }

    /// The same mutations, checked against SwitchForge's own reader where its rules
    /// overlap the host's, so a reader that drifted from the host shows up here too.
    func testSwitchForgeRefusesTheSameDamageTheHostRefuses() throws {
        let romfs = try makeExtraction(["a.txt": [1], "b.txt": [2]])
        _ = try GameDataArchive.write(romFS: romfs, extraction: try published(romfs), output: output())
        let good = try imageBytes()
        let indexOffsetValue = Self.u64(good, 8)
        let indexSizeValue = Self.u64(good, 16)
        let count = Self.u64(good, 24)
        let indexOffset = Int(indexOffsetValue)
        func entry(_ k: Int) -> Int { indexOffset + k * HostImage.entrySize }

        let cases: [(String, [UInt8])] = [
            ("a magic that is not DMROMFS1", { var b = good; b[0] = UInt8(ascii: "X"); return b }()),
            ("an index that does not end at the end of the file",
             { var b = good; Self.put64(&b, 16, indexSizeValue - 1); return b }()),
            ("a child run that does not start where the last ended",
             { var b = good; Self.put64(&b, entry(0), 2); return b }()),
            ("a file whose data starts inside the header",
             { var b = good; Self.put64(&b, entry(1), 0); return b }()),
            ("more entries than the index holds",
             { var b = good; Self.put64(&b, 24, indexSizeValue / UInt64(HostImage.entrySize) + 1); return b }()),
            ("a truncated file", Array(good.dropLast()))
        ]

        for (why, bytes) in cases {
            XCTAssertThrowsError(try HostImage(bytes: bytes), "the host must refuse \(why)")
            let folder = output()
            try? FileManager.default.removeItem(at: folder)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(bytes).write(to: GameDataArchive.imageURL(in: folder))
            XCTAssertThrowsError(
                try GameDataArchive.open(at: folder),
                "SwitchForge must refuse \(why) too, or its own verification proves less than the host's"
            )
        }
        XCTAssertEqual(count, 3, "the fixture should be a root and two files")
    }

    // MARK: - Images SwitchForge did not write

    /// A reader that only accepts what its own writer makes is not a reader of the
    /// format. This builds the bytes by hand from the documented layout — including
    /// a directory, an empty file whose offset is exactly the end of the data
    /// region, and an index size that is not a multiple of eight — and reads it.
    func testAnImageBuiltByHandFromTheLayoutIsReadBySwitchForge() throws {
        let packed = HandBuiltImage(entries: [
            // The root's two children are entries 1 and 2, in name order: "a.bin"
            // before "sub".
            HandBuiltImage.Entry(name: [], isDirectory: true, firstChild: 1, childCount: 2),
            HandBuiltImage.Entry(name: Array("a.bin".utf8), data: [0xDE, 0xAD, 0xBE, 0xEF]),
            // "sub" has one child, "z.txt", which is empty and therefore sits exactly
            // where the index begins.
            HandBuiltImage.Entry(name: Array("sub".utf8), isDirectory: true, firstChild: 3, childCount: 1),
            HandBuiltImage.Entry(name: Array("z.txt".utf8), data: [])
        ]).packed()

        let image = try HostImage(bytes: packed)
        XCTAssertEqual(image.entries.count, 4)
        XCTAssertEqual(image.entry("a.bin")?.a, 32)
        XCTAssertEqual(image.entry("a.bin")?.b, 4)
        XCTAssertEqual(image.indexOffset, 36)
        // The empty file sits at the end of the data region: `a == ioff`, `b == 0`,
        // which the host accepts and a reader must not treat as a missing file.
        XCTAssertEqual(image.entry("sub/z.txt")?.a, 36)
        XCTAssertEqual(image.entry("sub/z.txt")?.b, 0)

        let folder = output()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(packed).write(to: GameDataArchive.imageURL(in: folder))

        let opened = try GameDataArchive.open(at: folder)
        XCTAssertEqual(opened.entries.map { $0.path }, ["", "a.bin", "sub", "sub/z.txt"])
        XCTAssertEqual(opened.entry("a.bin")?.size, 4)
        XCTAssertEqual(opened.entry("sub/z.txt")?.size, 0)
        XCTAssertNil(opened.entry("sub/missing"))

        var read: [UInt8] = []
        try opened.stream(try XCTUnwrap(opened.entry("a.bin"))) { read.append(contentsOf: $0) }
        XCTAssertEqual(read, [0xDE, 0xAD, 0xBE, 0xEF])

        var nothing: [UInt8] = []
        try opened.stream(try XCTUnwrap(opened.entry("sub/z.txt"))) { nothing.append(contentsOf: $0) }
        XCTAssertTrue(nothing.isEmpty, "an empty file must stream no bytes rather than fail")
    }

    /// Two names that differ only in case are two entries with two names, and a
    /// lookup by either finds its own. The host compares name bytes, so this is the
    /// format's rule; a folder on the phone cannot hold both, which is why the image
    /// is built by hand.
    func testNamesThatDifferOnlyInCaseAreDistinctEntries() throws {
        let packed = HandBuiltImage(entries: [
            HandBuiltImage.Entry(name: [], isDirectory: true, firstChild: 1, childCount: 2),
            // "Foo.txt" (0x46…) sorts before "foo.txt" (0x66…) in bytes.
            HandBuiltImage.Entry(name: Array("Foo.txt".utf8), data: [0x11]),
            HandBuiltImage.Entry(name: Array("foo.txt".utf8), data: [0x22])
        ]).packed()

        XCTAssertNoThrow(try HostImage(bytes: packed))

        let folder = output()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(packed).write(to: GameDataArchive.imageURL(in: folder))

        let opened = try GameDataArchive.open(at: folder)
        XCTAssertEqual(opened.entries.map { $0.name }, ["", "Foo.txt", "foo.txt"])
        XCTAssertEqual(opened.entry("Foo.txt")?.a, 32)
        XCTAssertEqual(opened.entry("foo.txt")?.a, 33)
        XCTAssertNil(opened.entry("FOO.TXT"), "the lookup is byte-exact, not case-folded")
    }

    /// A name of exactly the host's limit is mountable; one byte more is not. Neither
    /// can be written to a phone's volume (255 bytes is its limit), so the image is
    /// built by hand.
    func testANameOfExactlyTheHostsMaximumIsMountable() throws {
        let longest = [UInt8](repeating: 0x6E, count: HostImage.maxNameLength)
        let packed = HandBuiltImage(entries: [
            HandBuiltImage.Entry(name: [], isDirectory: true, firstChild: 1, childCount: 1),
            HandBuiltImage.Entry(name: longest, data: [1])
        ]).packed()

        XCTAssertNoThrow(try HostImage(bytes: packed))

        let folder = output()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(packed).write(to: GameDataArchive.imageURL(in: folder))
        let opened = try GameDataArchive.open(at: folder)
        XCTAssertEqual(opened.entries[1].name.utf8.count, HostImage.maxNameLength)

        let oneTooLong = HandBuiltImage(entries: [
            HandBuiltImage.Entry(name: [], isDirectory: true, firstChild: 1, childCount: 1),
            HandBuiltImage.Entry(name: longest + [0x6E], data: [1])
        ]).packed()
        XCTAssertThrowsError(try HostImage(bytes: oneTooLong))

        try Data(oneTooLong).write(to: GameDataArchive.imageURL(in: folder))
        XCTAssertThrowsError(try GameDataArchive.open(at: folder))
    }

    /// A damaged file is one the host mounts and names in its log. This writer only
    /// images bytes it verified, so it refuses such an image — a deliberate
    /// divergence, and the reason `flags` never appears in what SwitchForge writes.
    func testADamagedFileIsRefusedHereEvenThoughTheHostWouldMountIt() throws {
        let packed = HandBuiltImage(entries: [
            HandBuiltImage.Entry(name: [], isDirectory: true, firstChild: 1, childCount: 1),
            HandBuiltImage.Entry(name: Array("a.txt".utf8), data: [1], flags: HostImage.damagedFlag)
        ]).packed()

        let image = try HostImage(bytes: packed)
        XCTAssertEqual(image.damaged, 1, "the host counts a flagged file and still mounts the image")

        let folder = output()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(packed).write(to: GameDataArchive.imageURL(in: folder))
        XCTAssertThrowsError(try GameDataArchive.open(at: folder)) { error in
            guard case GameDataArchive.Error.indexInvalid = error else {
                return XCTFail("expected indexInvalid, got \(error)")
            }
        }
    }

    // MARK: - The identity line

    /// The identity is FNV-1a 64 over the image's header and index only, as
    /// little-endian words with the last one zero-padded. It is computed here from
    /// the description in `dm/host/romfs_identity.h` and
    /// `dm/tools/romfs_image.py`, by a different formulation from the one in
    /// `GameDataArchive`, over an image neither of them wrote.
    func testTheIdentityOfAHandBuiltImageMatchesAnIndependentHash() throws {
        let packed = HandBuiltImage(entries: [
            HandBuiltImage.Entry(name: [], isDirectory: true, firstChild: 1, childCount: 1),
            // Five bytes of name, so the index is 48 + 5 = 53 bytes: not a multiple
            // of eight, which is what exercises the zero-padded final word.
            HandBuiltImage.Entry(name: Array("a.bin".utf8), data: [1, 2, 3])
        ]).packed()

        let folder = output()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(packed).write(to: GameDataArchive.imageURL(in: folder))

        let indexOffset = Int(Self.u64(packed, 8))
        let indexSize = Int(Self.u64(packed, 16))
        XCTAssertEqual(indexSize % 8, 5, "the fixture must not be a whole number of words")

        let covered = Array(packed[0..<HostImage.headerSize])
            + Array(packed[indexOffset..<(indexOffset + indexSize)])
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        var at = 0
        while at < covered.count {
            var word: UInt64 = 0
            let take = min(8, covered.count - at)
            for byte in 0..<take { word |= UInt64(covered[at + byte]) << (8 * UInt64(byte)) }
            hash = (hash ^ word) &* 0x0000_0100_0000_01B3
            at += 8
        }

        let expected = String(
            format: "DMROMFSID1 size=%lld index=%016llx", Int64(packed.count), hash
        )
        XCTAssertEqual(
            try GameDataArchive.identityLine(of: GameDataArchive.imageURL(in: folder)), expected
        )
    }

    /// The identity covers the header and the index, never the file data — which is
    /// what makes it cheap enough to check at every launch of a 14 GB image, and
    /// also why it is not evidence that a file's bytes are intact. `archive.json`
    /// beside the image is what carries that.
    func testTheIdentityDoesNotCoverTheFileData() throws {
        let first = try makeExtraction(["a.bin": [1, 2, 3, 4]])
        let firstResult = try GameDataArchive.write(
            romFS: first, extraction: try published(first), output: output()
        )
        try FileManager.default.removeItem(at: output())

        let second = try makeExtraction(["a.bin": [9, 9, 9, 9]])
        let secondResult = try GameDataArchive.write(
            romFS: second, extraction: try published(second), output: output()
        )

        XCTAssertEqual(firstResult.identity, secondResult.identity)
        XCTAssertEqual(firstResult.indexBytes, secondResult.indexBytes)
    }

    // MARK: - An index that cannot be what its header claims

    /// A header whose entry count cannot fit in the index it points at is refused
    /// before the index is parsed. The host states the same rule
    /// (`n > isz / sizeof(img_ent)`) and for the same reason: the count decides how
    /// much is read.
    func testAnEntryCountTooLargeForItsIndexIsRefused() throws {
        let packed = HandBuiltImage(entries: [
            HandBuiltImage.Entry(name: [], isDirectory: true, firstChild: 1, childCount: 1),
            HandBuiltImage.Entry(name: Array("a".utf8), data: [1])
        ]).packed()
        var bytes = packed
        let indexSize = Self.u64(bytes, 16)
        XCTAssertEqual(indexSize, 49, "two 24-byte entries and the one-byte name")

        // Three entries need 72 bytes of entry table and there are 49.
        Self.put64(&bytes, 24, 3)
        XCTAssertThrowsError(try HostImage(bytes: bytes))

        let folder = output()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(bytes).write(to: GameDataArchive.imageURL(in: folder))
        XCTAssertThrowsError(try GameDataArchive.open(at: folder)) { error in
            guard case GameDataArchive.Error.indexInvalid = error else {
                return XCTFail("expected indexInvalid, got \(error)")
            }
        }
    }

    // MARK: - Fixtures and helpers

    @discardableResult
    private func makeExtraction(_ contents: [String: [UInt8]]) throws -> URL {
        let romfs = directory.appendingPathComponent("RomFS", isDirectory: true)
        let root = romfs.appendingPathComponent(RomFSExtractor.filesFolderName, isDirectory: true)
        try? FileManager.default.removeItem(at: romfs)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        var files: [RomFSExtractor.File] = []
        for (path, bytes) in contents.sorted(by: { $0.key < $1.key }) {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try Data(bytes).write(to: url)
            files.append(RomFSExtractor.File(
                path: path,
                bytes: bytes.count,
                sha256: SHA256.hash(data: Data(bytes)).map { String(format: "%02x", $0) }.joined()
            ))
        }

        var manifest = RomFSExtractor.Manifest(
            format: RomFSExtractor.manifestFormat,
            tool: RomFSExtractor.toolName,
            identity: "compatibility-fixture",
            packageName: "Synthetic.nsp",
            programID: "0100F2B023A26000",
            sectionIndex: 1,
            sectionOffset: 0x4000,
            sectionLength: 0x10000,
            keyLabel: "key_area_key_application_00, CTR entry 2",
            cipher: "AES-CTR",
            romfsOffset: 0x200,
            imageLength: 0x8000,
            chunkSize: RomFSExtractor.chunkSize,
            ivfcBlocks: 4,
            ivfcBytes: 0x9000,
            files: files.sorted { $0.path < $1.path },
            totalBytes: files.reduce(0) { $0 + $1.bytes },
            digest: ""
        )
        manifest.digest = RomFSExtractor.digest(of: manifest)
        try JSONEncoder().encode(manifest)
            .write(to: romfs.appendingPathComponent(RomFSExtractor.manifestName))
        return romfs
    }

    private func published(_ romfs: URL) throws -> RomFSExtractor.Manifest {
        try RomFSExtractor.loadManifest(at: romfs)
    }

    private func output() -> URL {
        directory.appendingPathComponent("GameData", isDirectory: true)
    }

    private func imageBytes() throws -> [UInt8] {
        [UInt8](try Data(contentsOf: GameDataArchive.imageURL(in: output())))
    }

    private static func u64(_ bytes: [UInt8], _ at: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in 0..<8 { value |= UInt64(bytes[at + index]) << (8 * UInt64(index)) }
        return value
    }

    private static func put64(_ bytes: inout [UInt8], _ at: Int, _ value: UInt64) {
        for index in 0..<8 { bytes[at + index] = UInt8(truncatingIfNeeded: value >> (8 * UInt64(index))) }
    }

    private static func put32(_ bytes: inout [UInt8], _ at: Int, _ value: UInt32) {
        for index in 0..<4 { bytes[at + index] = UInt8(truncatingIfNeeded: value >> (8 * UInt64(index))) }
    }

    private static func put16(_ bytes: inout [UInt8], _ at: Int, _ value: UInt16) {
        for index in 0..<2 { bytes[at + index] = UInt8(truncatingIfNeeded: value >> (8 * UInt64(index))) }
    }
}
