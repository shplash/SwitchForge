import Foundation
import CryptoKit
import Compression

/// Reads a Switch code module: the `NSO0` files an ExeFS holds as `main`, `sdk`,
/// `rtld` and `subsdk<N>`.
///
/// **Why this exists before any rewriting.** Upstream keys every per-game patch on a
/// build ID, and records it as `main=<32 hex digits>` in
/// `dm/games/<title>/game.tsv`. A `main` that has been read is therefore the only
/// thing that can say whether a patch exists for exactly this dump, and a build that
/// guessed would rewrite the wrong bytes. Reading the header is also the cheapest
/// proof that a dump's ExeFS is what it claims to be.
///
/// **The rules are upstream's, not this project's.** Each check below is taken from
/// `_research-nxnative/dm/tools/nso.py`, which follows Atmosphère's
/// `ldr_process_creation.cpp` (`ValidateNsoHeaders`, `LoadAutoLoadModuleSegment`,
/// `CheckSegmentHash`):
///
/// - memory offsets are page aligned and **text starts at 0**, because the loader
///   maps the image at the offsets the header gives;
/// - `ro` and `data` may not overlap the segment before them, and a gap is allowed;
/// - a size is read as `s32`, so one above 0x7FFFFFFF is a damaged header rather than
///   a large module;
/// - a compressed segment is no larger stored than it is loaded, and an LZ4 block
///   produces at most 255 bytes per stored byte — the bound that stops a small file
///   claiming gigabytes;
/// - a segment whose hash flag is set must match the SHA-256 in its header, which is
///   what catches damaged bytes of the right size.
///
/// The header is 0x100 bytes and everything after it is the segments' stored bytes:
///
/// | offset | field |
/// |---|---|
/// | `0x00` | `NSO0` |
/// | `0x0C` | flags: bits 0–2 compress text/ro/data, 3–5 hash them, bit 7 is zstd |
/// | `0x10`, `0x20`, `0x30` | per segment: file offset, memory offset, size |
/// | `0x3C` | bss size (a size only; those pages are never in the file) |
/// | `0x40` | the 0x20-byte module ID, whose first 0x10 bytes are the build ID |
/// | `0x60` | per segment: bytes stored, for a compressed one |
/// | `0xA0` | per segment: SHA-256, in 0x20-byte slots |
enum NSO {

    // MARK: - What the format fixes

    static let headerBytes = 0x100
    static let pageSize: UInt32 = 0x1000
    /// Horizon reads a segment's size as `s32`; above this the header is damaged.
    static let maxSegmentBytes: UInt32 = 0x7FFF_FFFF
    /// An LZ4 block yields at most 255 bytes per stored byte.
    static let maxLZ4Ratio = 255
    /// Flag bit 7: the segments are Nintendo's zstd variant, not LZ4.
    static let zstdFlag: UInt32 = 1 << 7
    static let moduleIDBytes = 0x20
    /// The part of the module ID the game tables key on: `main=294d920907e88881…`.
    static let buildIDBytes = 0x10
    /// The largest module `load` will hold in memory at once.
    ///
    /// A module is a few megabytes to a few tens, and the image `load` builds is the
    /// sum of the three segment sizes. This cap exists so a damaged or hostile header
    /// cannot ask for an allocation that gets the app killed instead of refused.
    static let maxLoadedBytes: UInt64 = 512 * 1024 * 1024
    /// The largest module whose segments the extract stage decodes on a phone.
    ///
    /// Decoding proves the module's bytes are what its header says, which is what a
    /// rewriter needs. It also costs the image twice over in memory for a moment, so a
    /// large module is read by its header alone and the log says which happened.
    static let decodeCheckBytes: UInt64 = 64 * 1024 * 1024
    static let segmentNames = ["text", "rodata", "data"]

    // MARK: - What was read

    struct Segment {
        var name: String
        /// Where the stored bytes begin in the file.
        var fileOffset: UInt32
        /// Where the bytes are mapped, as an offset into the module's image.
        var memoryOffset: UInt32
        /// The size once decompressed, which is what the loader allocates.
        var size: UInt32
        /// The bytes actually in the file: `size` for an uncompressed segment.
        var storedSize: UInt32
        var compressed: Bool
        /// Whether the header carries a SHA-256 for this segment and asks for it to
        /// be checked. Every retail module sets it.
        var hashed: Bool

        var storedEnd: UInt64 { UInt64(fileOffset) + UInt64(storedSize) }
        var memoryEnd: UInt64 { UInt64(memoryOffset) + UInt64(size) }
    }

    struct Header {
        var flags: UInt32
        var segments: [Segment]
        /// The size of the zero-filled tail the loader allocates past `data`. It is
        /// never in the file and never in `load`'s image.
        var bssSize: UInt32
        /// The 0x20 bytes at 0x40, verbatim.
        var moduleID: [UInt8]

        /// The first 0x10 bytes of the module ID, in the form the game tables use.
        var buildID: String {
            moduleID.prefix(NSO.buildIDBytes).map { String(format: "%02x", $0) }.joined()
        }

        var fullModuleID: String { moduleID.map { String(format: "%02x", $0) }.joined() }

        var usesZstd: Bool { (flags & NSO.zstdFlag) != 0 }

        var compressedSegments: [Segment] { segments.filter { $0.compressed } }

        /// The three sizes and the memory offsets, for a log line.
        var segmentSummary: String {
            segments.map { segment in
                let size = ByteText.string(Int64(segment.size))
                let at = "0x" + String(segment.memoryOffset, radix: 16)
                return segment.compressed
                    ? "\(segment.name) \(size) at \(at) from \(ByteText.string(Int64(segment.storedSize))) stored"
                    : "\(segment.name) \(size) at \(at)"
            }.joined(separator: ", ")
        }

        /// The sum of the three segment sizes, which is the image `load` allocates.
        var imageBytes: UInt64 {
            segments.reduce(UInt64(0)) { $0 + UInt64($1.size) }
        }
    }

    struct Module {
        var header: Header
        /// Text, then ro and data, at the offsets the header gives, with any gap
        /// between them zeroed. bss is **not** here: it is only a size.
        var image: [UInt8]
        /// The segments this call decompressed.
        var decompressed: [String]
        /// The segments whose SHA-256 was checked and matched.
        var hashesVerified: [String]
    }

    // MARK: - Refusals

    enum Error: LocalizedError {
        case tooShort(Int)
        case notAModule(String)
        case segmentMisaligned(String, UInt32)
        case textNotAtZero(UInt32)
        case segmentTooLarge(String, UInt32)
        case segmentOutsideFile(String, end: UInt64, fileLength: UInt64)
        case storedLargerThanLoaded(String, stored: UInt32, loaded: UInt32)
        case impossibleCompression(String, stored: UInt32, loaded: UInt32)
        case segmentsOverlap(String, at: UInt32, previous: String, previousEnd: UInt64)
        case spansBeyondWhatTheFileCouldFill(String, end: UInt64, fileLength: UInt64)
        case tooLargeToHold(UInt64)
        case zstdSegment(String)
        case shortRead(String, expected: Int, got: Int)
        case decompressedToTheWrongSize(String, expected: Int, got: Int)
        case hashMismatch(String)

        var errorDescription: String? {
            switch self {
            case .tooShort(let bytes):
                return "The module is \(bytes) bytes, shorter than an NSO header (0x100)."
            case .notAModule(let magic):
                return "This is not an NSO: its first four bytes are \"\(magic)\" and an NSO's are \"NSO0\"."
            case .segmentMisaligned(let name, let offset):
                return "The \(name) segment is loaded at 0x\(String(offset, radix: 16)), which is not page "
                    + "aligned. The loader maps each segment at the offset the header gives, so this is "
                    + "not a module Horizon would accept."
            case .textNotAtZero(let offset):
                return "The text segment is loaded at 0x\(String(offset, radix: 16)) rather than at 0, so "
                    + "the module's image does not start where the entry point expects it."
            case .segmentTooLarge(let name, let size):
                return "The \(name) segment claims 0x\(String(size, radix: 16)) bytes. Horizon reads that "
                    + "field as a signed 32-bit number, so anything above 0x7FFFFFFF is a damaged header."
            case .segmentOutsideFile(let name, let end, let fileLength):
                return "The \(name) segment is stored up to 0x\(String(end, radix: 16)) and the file is "
                    + "\(fileLength) bytes, so the module is cut short or damaged."
            case .storedLargerThanLoaded(let name, let stored, let loaded):
                return "The \(name) segment is \(stored) bytes stored against \(loaded) decompressed, and "
                    + "a compressed segment cannot be larger in the file than it is in memory."
            case .impossibleCompression(let name, let stored, let loaded):
                return "The \(name) segment claims \(loaded) bytes from \(stored) stored, which is more than "
                    + "LZ4 can produce (255 bytes per stored byte). The header is damaged."
            case .segmentsOverlap(let name, let at, let previous, let previousEnd):
                return "The \(name) segment is loaded at 0x\(String(at, radix: 16)), inside the \(previous) "
                    + "segment that ends at 0x\(String(previousEnd, radix: 16))."
            case .spansBeyondWhatTheFileCouldFill(let name, let end, let fileLength):
                return "The \(name) segment ends at 0x\(String(end, radix: 16)) and the file is only "
                    + "\(fileLength) bytes, so the module claims an image no file this size could hold."
            case .tooLargeToHold(let bytes):
                return "The module would be \(ByteText.string(Int64(clamping: bytes))) in memory, more than "
                    + "this reads at once. Its header is still readable; only the full check is skipped."
            case .zstdSegment(let name):
                return "The \(name) segment is compressed with Nintendo's zstd variant (NSO flag bit 7, system "
                    + "22.0.0 and later). That is not the LZ4 a retail module uses and this reader has no "
                    + "decoder for it, so the segment is refused rather than guessed at."
            case .shortRead(let name, let expected, let got):
                return "Reading the \(name) segment returned \(got) bytes of \(expected), so the file is "
                    + "shorter than its own header says."
            case .decompressedToTheWrongSize(let name, let expected, let got):
                return "The \(name) segment decompressed to \(got) bytes rather than the \(expected) its "
                    + "header claims. A short stream decodes without an error, so this check is the only "
                    + "thing that catches one."
            case .hashMismatch(let name):
                return "The \(name) segment does not match the SHA-256 in its header, so the module is "
                    + "damaged."
            }
        }
    }

    // MARK: - Reading

    /// The header, and nothing else.
    ///
    /// Cheap enough to run on every module: it reads 0x100 bytes and compares what
    /// they claim against the file's own length.
    static func readHeader(url: URL) throws -> Header {
        let reader = try FileRangeReader(url: url)
        defer { reader.close() }
        let length = reader.size
        let bytes = try reader.read(0, headerBytes)
        return try NSO.header(bytes, fileLength: length)
    }

    /// Parses a header from bytes that start at the module's first byte.
    ///
    /// `fileLength` is the length of the whole file, which every stored range is
    /// checked against: a header on its own describes content far past itself, and a
    /// truncated file is exactly the damage this has to catch.
    static func header(_ bytes: [UInt8], fileLength: UInt64) throws -> Header {
        guard bytes.count >= headerBytes else { throw Error.tooShort(bytes.count) }
        let magic = String(decoding: bytes[0..<4], as: UTF8.self)
        guard magic == "NSO0" else { throw Error.notAModule(magic) }

        let flags = readU32(bytes, 0x0C)
        var segments: [Segment] = []
        segments.reserveCapacity(3)
        for index in 0..<3 {
            let base = 0x10 + index * 0x10
            let compressed = (flags & (UInt32(1) << UInt32(index))) != 0
            let storedSize = compressed ? readU32(bytes, 0x60 + index * 4) : readU32(bytes, base + 8)
            segments.append(Segment(
                name: segmentNames[index],
                fileOffset: readU32(bytes, base),
                memoryOffset: readU32(bytes, base + 4),
                size: readU32(bytes, base + 8),
                storedSize: storedSize,
                compressed: compressed,
                hashed: (flags & (UInt32(1) << UInt32(3 + index))) != 0
            ))
        }

        let usesLZ4Ratio = (flags & zstdFlag) == 0
        for segment in segments {
            guard segment.memoryOffset % pageSize == 0 else {
                throw Error.segmentMisaligned(segment.name, segment.memoryOffset)
            }
            guard segment.size <= maxSegmentBytes else {
                throw Error.segmentTooLarge(segment.name, segment.size)
            }
            guard segment.storedEnd <= fileLength else {
                throw Error.segmentOutsideFile(
                    segment.name, end: segment.storedEnd, fileLength: fileLength
                )
            }
            guard segment.compressed else { continue }
            guard segment.storedSize <= segment.size else {
                throw Error.storedLargerThanLoaded(
                    segment.name, stored: segment.storedSize, loaded: segment.size
                )
            }
            // zstd has no such bound (a single stored byte can expand a long way), so
            // a module that declares bit 7 is held only to its own size. That is what
            // nso.py does, and for the same reason.
            if usesLZ4Ratio, segment.storedSize > 0,
               UInt64(segment.size) > UInt64(segment.storedSize) * UInt64(maxLZ4Ratio) {
                throw Error.impossibleCompression(
                    segment.name, stored: segment.storedSize, loaded: segment.size
                )
            }
        }

        guard segments[0].memoryOffset == 0 else { throw Error.textNotAtZero(segments[0].memoryOffset) }
        for index in 1..<3 {
            let previous = segments[index - 1]
            guard UInt64(segments[index].memoryOffset) >= previous.memoryEnd else {
                throw Error.segmentsOverlap(
                    segments[index].name,
                    at: segments[index].memoryOffset,
                    previous: previous.name,
                    previousEnd: previous.memoryEnd
                )
            }
        }

        let imageEnd = segments[2].memoryEnd
        guard imageEnd <= fileLength * UInt64(maxLZ4Ratio) else {
            throw Error.spansBeyondWhatTheFileCouldFill(
                segments[2].name, end: imageEnd, fileLength: fileLength
            )
        }

        return Header(
            flags: flags,
            segments: segments,
            bssSize: readU32(bytes, 0x3C),
            moduleID: Array(bytes[0x40..<(0x40 + moduleIDBytes)])
        )
    }

    /// The full module: every segment decompressed, checked against its hash, and
    /// placed in one image.
    ///
    /// The image is what a rewriter patches and what the host would map, and bss is
    /// left out of it because it is never in the file.
    static func load(url: URL) throws -> Module {
        let reader = try FileRangeReader(url: url)
        defer { reader.close() }
        let fileLength = reader.size
        let headerBytesRead = try reader.read(0, headerBytes)
        let header = try NSO.header(headerBytesRead, fileLength: fileLength)

        let imageBytes = header.segments[2].memoryEnd
        guard imageBytes <= maxLoadedBytes else { throw Error.tooLargeToHold(imageBytes) }

        var image = [UInt8](repeating: 0, count: Int(imageBytes))
        var decompressed: [String] = []
        var verified: [String] = []

        for (index, segment) in header.segments.enumerated() {
            let stored = try reader.read(UInt64(segment.fileOffset), Int(segment.storedSize))
            guard stored.count == Int(segment.storedSize) else {
                throw Error.shortRead(segment.name, expected: Int(segment.storedSize), got: stored.count)
            }

            var bytes: [UInt8]
            if segment.compressed {
                guard !header.usesZstd else { throw Error.zstdSegment(segment.name) }
                bytes = try decompressLZ4(stored, expected: Int(segment.size), name: segment.name)
                decompressed.append(segment.name)
            } else {
                bytes = stored
            }
            guard bytes.count == Int(segment.size) else {
                throw Error.decompressedToTheWrongSize(
                    segment.name, expected: Int(segment.size), got: bytes.count
                )
            }
            if segment.hashed {
                let digest = SHA256.hash(data: Data(bytes))
                let at = 0xA0 + index * 0x20
                let expected = Array(headerBytesRead[at..<(at + 0x20)])
                guard Array(digest) == expected else { throw Error.hashMismatch(segment.name) }
                verified.append(segment.name)
            }

            let start = Int(segment.memoryOffset)
            image.replaceSubrange(start..<(start + bytes.count), with: bytes)
            Diagnostics.debug(.exefs, "NSO \(segment.name) segment verified", [
                "stored \(segment.storedSize) byte(s), loaded \(segment.size)",
                segment.compressed ? "decompressed with LZ4" : "stored uncompressed",
                segment.hashed ? "SHA-256 matched the header" : "no hash to check"
            ])
        }

        return Module(
            header: header, image: image, decompressed: decompressed, hashesVerified: verified
        )
    }

    /// One raw LZ4 block, which is what a compressed segment holds.
    ///
    /// Apple's `Compression` framework is used rather than a decoder written here:
    /// `COMPRESSION_LZ4_RAW` is exactly the block format (as opposed to
    /// `COMPRESSION_LZ4`, which is the frame with a magic number and a checksum), and
    /// the block has no length of its own, which is why the size the header gives has
    /// to be passed in. nso.py's `lz4.block.decompress` is the same call in Python.
    private static func decompressLZ4(
        _ stored: [UInt8], expected: Int, name: String
    ) throws -> [UInt8] {
        guard expected > 0 else {
            return stored.isEmpty ? [] : [UInt8]()
        }
        guard !stored.isEmpty else {
            throw Error.decompressedToTheWrongSize(name, expected: expected, got: 0)
        }
        var output = [UInt8](repeating: 0, count: expected)
        let produced = compression_decode_buffer(
            &output, expected, stored, stored.count, nil, COMPRESSION_LZ4_RAW
        )
        guard produced == expected else {
            throw Error.decompressedToTheWrongSize(name, expected: expected, got: produced)
        }
        return output
    }

    // MARK: - Little-endian reads

    static func readU32(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        guard at >= 0, at + 4 <= bytes.count else { return 0 }
        return UInt32(bytes[at])
            | UInt32(bytes[at + 1]) << 8
            | UInt32(bytes[at + 2]) << 16
            | UInt32(bytes[at + 3]) << 24
    }
}
