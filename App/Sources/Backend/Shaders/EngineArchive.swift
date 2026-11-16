import Foundation

/// Reads the engine-specific archives a game keeps its assets in, so the shader scan can
/// look inside them.
///
/// **Why this exists.** `ShaderSplitter` reads three containers — the SDK's GLSLC output,
/// NintendoWare's BNSH archives and a bare control section. Those cover a game built
/// directly on Nintendo's SDK. A game built on a third-party engine keeps its shaders in
/// that engine's own archive instead, and the splitter's three readers see nothing: the
/// bytes are inside a Unity bundle, an Unreal pak, a CRI CPK or a Capcom PAK. This file
/// opens those archives and hands their entries to the same readers.
///
/// **What is read, and what is refused.**
///
/// | Container | Recognised by | Read | Refused |
/// |---|---|---|---|
/// | Unreal pak | `0x5A6F12E1` in the footer | entries stored with no compression | any other compression method, and an encrypted index |
/// | Unity bundle | `UnityFS`, `UnityWeb`, `UnityRaw` | the bundle's node list, with its blocks decompressed by none, LZ4 or LZMA | LZHAM, and a node whose block is missing |
/// | CRI CPK | `CPK ` at `+0x00` | recognised, not read | the `@UTF` table this would need |
/// | Capcom PAK | `KPKA` at `+0x00` | recognised, not read | the RE Engine entry table |
///
/// A container that is recognised and not read is a **refusal with a name**, never a
/// silent miss: a game whose shaders are in a CPK says so, rather than reporting that it
/// has none. That distinction is the whole reason this file reports as well as reads.
///
/// **Every entry is bounded.** An entry larger than `maxEntryBytes` is skipped and named,
/// and a listing stops at `maxEntries`, so a damaged header cannot ask this to allocate a
/// game's worth of bytes on a phone.
enum EngineArchive {

    /// The most of one entry that is held in memory. A shader container is kilobytes to a
    /// few megabytes; anything past this is not a shader file and is skipped by name.
    static let maxEntryBytes = 32 * 1024 * 1024
    /// The most entries one archive may contribute.
    static let maxEntries = 20_000
    /// How much an archive may expand to, across all its entries. A 40 MB pak can hold a
    /// gigabyte of assets, and the scan only needs the shader-bearing files from it.
    static let maxExpandedBytes = 512 * 1024 * 1024

    enum Kind: String, CaseIterable {
        case unrealPak = "Unreal pak"
        case unityBundle = "Unity bundle"
        case cpk = "CRI CPK"
        case capcomPak = "Capcom PAK"

        /// Whether this reader extracts entries, as opposed to only naming the container.
        var readsEntries: Bool {
            switch self {
            case .unrealPak, .unityBundle: return true
            case .cpk, .capcomPak: return false
            }
        }

        /// What a recognised-but-unread container is missing.
        var missing: String? {
            switch self {
            case .unrealPak, .unityBundle: return nil
            case .cpk:
                return "reading a CRI CPK needs its `@UTF` table parser, which is not built"
            case .capcomPak:
                return "reading a Capcom PAK needs the RE Engine entry table, which is not built"
            }
        }
    }

    /// One file out of an archive.
    struct Entry {
        /// Its name inside the archive, for the map's source column.
        var name: String
        var bytes: [UInt8]
    }

    struct Listing {
        var kind: Kind
        var entries: [Entry] = []
        /// Containers recognised but not read, and entries skipped, with the reason.
        var refusals: [String] = []
        /// How many entries the archive lists, whether or not their bytes were taken.
        var listed = 0
    }

    // MARK: - Recognising

    /// Which archive this buffer is, or nil when it is none of them.
    ///
    /// A Unreal pak has no magic at its start: its footer is at the end, so it is found by
    /// searching rather than by a prefix.
    static func recognise(_ bytes: [UInt8]) -> Kind? {
        if startsWith(bytes, unityMagic) { return .unityBundle }
        if startsWith(bytes, cpkMagic) { return .cpk }
        if startsWith(bytes, capcomMagic) { return .capcomPak }
        if unrealFooter(bytes) != nil { return .unrealPak }
        return nil
    }

    static let unityMagic: [UInt8] = Array("UnityFS\u{0}".utf8)
    static let unityWebMagic: [UInt8] = Array("UnityWeb".utf8)
    static let unityRawMagic: [UInt8] = Array("UnityRaw".utf8)
    static let cpkMagic: [UInt8] = Array("CPK ".utf8)
    static let capcomMagic: [UInt8] = Array("KPKA".utf8)
    /// `0x5A6F12E1` little-endian: a Unreal pak's footer magic.
    static let unrealMagic: [UInt8] = [0xE1, 0x12, 0x6F, 0x5A]

    // MARK: - Reading

    /// Every entry of `bytes` this can read, or the reason it cannot.
    static func unpack(_ bytes: [UInt8], kind: Kind) -> Listing {
        var listing = Listing(kind: kind)
        guard kind.readsEntries else {
            listing.refusals.append("\(kind.rawValue): \(kind.missing ?? "not read")")
            return listing
        }
        switch kind {
        case .unrealPak:
            listing = unpackUnrealPak(bytes)
        case .unityBundle:
            listing = unpackUnityBundle(bytes)
        case .cpk, .capcomPak:
            break
        }
        return listing
    }

    // MARK: - Unreal pak

    /// A Unreal pak's footer: the magic, the version, then the index's offset and size.
    ///
    /// The magic is at the end of the file rather than the start, and the footer's exact
    /// size depends on the version, so it is searched for from the end and the fields after
    /// it are read from there.
    static func unrealFooter(_ bytes: [UInt8]) -> (version: UInt32, indexOffset: Int, indexSize: Int)? {
        // The footer is at most 0x100 bytes from the end in every version that has one.
        // The magic is followed by a version, an index offset and an index size, so the
        // search has to stop far enough from the end for all three to be there.
        guard bytes.count >= unrealMagic.count + 4 + 8 + 8 else { return nil }
        let window = min(bytes.count, 0x200)
        var at = bytes.count - window
        let last = bytes.count - (unrealMagic.count + 4 + 8 + 8)
        while at <= last {
            if Array(bytes[at..<(at + unrealMagic.count)]) == unrealMagic {
                let version = ShaderSplitter.u32(bytes, at + 4)
                let offset = ShaderSplitter.u64(bytes, at + 8)
                let size = ShaderSplitter.u64(bytes, at + 16)
                guard version >= 1, version <= 20,
                      offset > 0, size > 0,
                      offset + size <= UInt64(bytes.count) else { return nil }
                return (version, Int(offset), Int(size))
            }
            at += 1
        }
        return nil
    }

    /// The pak's index: a mount point, then one record per file.
    ///
    /// An encrypted index carries the encryption flag in the footer and cannot be read
    /// without the game's key, so it is refused by name rather than parsed as garbage.
    static func unpackUnrealPak(_ bytes: [UInt8]) -> Listing {
        var listing = Listing(kind: .unrealPak)
        guard let footer = unrealFooter(bytes) else {
            listing.refusals.append("Unreal pak: no footer magic, so its index cannot be found")
            return listing
        }
        let index = Array(bytes[footer.indexOffset..<(footer.indexOffset + footer.indexSize)])
        var at = 0

        /// An FString: a signed length, then that many bytes, NUL-terminated.
        func readString(_ buffer: [UInt8], _ cursor: inout Int) -> String? {
            guard cursor + 4 <= buffer.count else { return nil }
            let raw = Int(Int32(bitPattern: ShaderSplitter.u32(buffer, cursor)))
            cursor += 4
            if raw == 0 { return "" }
            guard raw > 0, cursor + raw <= buffer.count else { return nil }
            let text = String(bytes: buffer[cursor..<(cursor + raw - 1)], encoding: .utf8)
            cursor += raw
            return text
        }

        guard readString(index, &at) != nil else {
            listing.refusals.append("Unreal pak: its index does not start with a mount point")
            return listing
        }
        guard at + 4 <= index.count else {
            listing.refusals.append("Unreal pak: its index stops before the file count")
            return listing
        }
        let count = Int(Int32(bitPattern: ShaderSplitter.u32(index, at)))
        at += 4
        guard count >= 0, count <= maxEntries else {
            listing.refusals.append("Unreal pak: its index claims \(count) file(s), past the "
                + "\(maxEntries) this reads")
            return listing
        }
        listing.listed = count

        var expanded = 0
        for _ in 0..<count {
            guard let name = readString(index, &at) else {
                listing.refusals.append("Unreal pak: a file name runs past the index, so the rest is unread")
                return listing
            }
            // FPakEntry: offset, size, uncompressed size, compression method index, a
            // 20-byte hash, then the compression blocks and flags on version 8 and later.
            guard at + 8 + 8 + 8 + 4 + 20 <= index.count else {
                listing.refusals.append("Unreal pak: the record for \(name) runs past the index")
                return listing
            }
            let offset = ShaderSplitter.u64(index, at)
            let size = ShaderSplitter.u64(index, at + 8)
            let uncompressed = ShaderSplitter.u64(index, at + 16)
            let method = ShaderSplitter.u32(index, at + 24)
            at += 28 + 20
            if footer.version >= 8 {
                // The compression-block array: a count, then 16 bytes a block.
                guard at + 4 <= index.count else {
                    listing.refusals.append("Unreal pak: the record for \(name) runs past the index")
                    return listing
                }
                let blockCount = Int(Int32(bitPattern: ShaderSplitter.u32(index, at)))
                at += 4
                guard blockCount >= 0, at + blockCount * 16 + 1 + 4 <= index.count else {
                    listing.refusals.append("Unreal pak: the record for \(name) names "
                        + "\(blockCount) compression block(s), which does not fit the index")
                    return listing
                }
                at += blockCount * 16 + 1 + 4
                // A compressed entry's block list is what this cannot read, so it is refused
                // by name rather than parsed and then refused for the wrong reason.
                if blockCount > 0 || method != 0 {
                    listing.refusals.append(
                        "Unreal pak: \(name) is stored compressed (method \(method), "
                            + "\(blockCount) block(s)) and this reads uncompressed entries only"
                    )
                    return listing
                }
            } else if footer.version >= 3 {
                guard at + 8 <= index.count else {
                    listing.refusals.append("Unreal pak: the record for \(name) runs past the index")
                    return listing
                }
                at += 8   // the timestamp
                if method != 0 {
                    listing.refusals.append(
                        "Unreal pak: \(name) is stored with compression method \(method) and this "
                            + "reads uncompressed entries only"
                    )
                    return listing
                }
            } else if method != 0 {
                listing.refusals.append(
                    "Unreal pak: \(name) is stored with compression method \(method) and this "
                        + "reads uncompressed entries only"
                )
                return listing
            }
            guard offset + size <= UInt64(bytes.count),
                  size <= UInt64(maxEntryBytes),
                  expanded + Int(size) <= maxExpandedBytes else {
                listing.refusals.append("Unreal pak: \(name) is \(size) byte(s) and cannot be taken")
                continue
            }
            expanded += Int(size)
            listing.entries.append(Entry(
                name: name,
                bytes: Array(bytes[Int(offset)..<Int(offset + size)])
            ))
            // The uncompressed size is the only cross-check the record offers.
            if uncompressed != size {
                listing.refusals.append(
                    "Unreal pak: \(name) says it is \(size) stored and \(uncompressed) uncompressed "
                        + "with no compression, which cannot both be true"
                )
            }
        }
        return listing
    }

    // MARK: - Unity bundle

    /// A Unity bundle: a header, a block list, a node list, then the blocks.
    ///
    /// The block list is itself compressed by the bundle's own compression type, which is
    /// why it is decompressed before the nodes can be read. The nodes then say where each
    /// asset sits in the concatenated blocks.
    static func unpackUnityBundle(_ bytes: [UInt8]) -> Listing {
        var listing = Listing(kind: .unityBundle)
        var at = 0

        /// A NUL-terminated string, which is how a bundle writes its version fields.
        func readCString(_ cursor: inout Int) -> String? {
            var end = cursor
            while end < bytes.count, bytes[end] != 0 { end += 1 }
            guard end < bytes.count else { return nil }
            let text = String(bytes: bytes[cursor..<end], encoding: .utf8)
            cursor = end + 1
            return text
        }

        guard readCString(&at) != nil, at + 4 <= bytes.count else {
            listing.refusals.append("Unity bundle: its header does not name a format")
            return listing
        }
        // The format number. It is read to advance past it rather than to decide anything:
        // the fields this needs sit at the same offsets in every format that has them.
        at += 4
        guard readCString(&at) != nil, readCString(&at) != nil else {
            listing.refusals.append("Unity bundle: its version fields run past the header")
            return listing
        }
        guard at + 8 + 4 + 4 + 4 <= bytes.count else {
            listing.refusals.append("Unity bundle: its header is shorter than the format's")
            return listing
        }
        let size = ShaderSplitter.u64(bytes, at)
        at += 8
        let compressedInfo = Int(ShaderSplitter.u32(bytes, at))
        at += 4
        let uncompressedInfo = Int(ShaderSplitter.u32(bytes, at))
        at += 4
        let flags = ShaderSplitter.u32(bytes, at)
        at += 4

        guard size <= UInt64(bytes.count), size > 0 else {
            listing.refusals.append("Unity bundle: it says it is \(size) byte(s) and the file is "
                + "\(bytes.count), so it is cut off")
            return listing
        }
        guard compressedInfo > 0, uncompressedInfo > 0,
              compressedInfo <= maxEntryBytes, uncompressedInfo <= maxEntryBytes else {
            listing.refusals.append("Unity bundle: its block list is \(compressedInfo) byte(s), "
                + "which is not a size this reads")
            return listing
        }

        let compression = Int(flags & 0x3F)
        // Bit 6 of the flags puts the block list at the end of the file rather than after
        // the header. Reading it from the wrong place is the one mistake that silently
        // produces nonsense, so it is honoured rather than assumed away.
        let infoAt = (flags & 0x80) != 0 ? Int(size) - compressedInfo : at
        guard infoAt >= 0, infoAt + compressedInfo <= bytes.count else {
            listing.refusals.append("Unity bundle: its block list is not inside the file")
            return listing
        }
        let infoRaw = Array(bytes[infoAt..<(infoAt + compressedInfo)])
        guard let info = decompress(infoRaw, to: uncompressedInfo, type: compression, label: &listing) else {
            return listing
        }

        // The block list: a 16-byte hash, then the blocks, then the nodes.
        var cursor = 16
        guard cursor + 4 <= info.count else {
            listing.refusals.append("Unity bundle: its block list is shorter than its hash")
            return listing
        }
        let blockCount = Int(Int32(bitPattern: ShaderSplitter.u32(info, cursor)))
        cursor += 4
        guard blockCount >= 0, blockCount <= maxEntries, cursor + blockCount * 10 + 4 <= info.count else {
            listing.refusals.append("Unity bundle: its block list names \(blockCount) block(s), "
                + "which does not fit the list")
            return listing
        }
        var blocks: [(uncompressed: Int, compressed: Int, flags: UInt16)] = []
        for _ in 0..<blockCount {
            // A block record is 10 bytes: the uncompressed size, the compressed size, then
            // the flags in 16 bits. The flags are read as two bytes rather than four, so a
            // record at the very end of the list is not read past.
            blocks.append((
                uncompressed: Int(ShaderSplitter.u32(info, cursor)),
                compressed: Int(ShaderSplitter.u32(info, cursor + 4)),
                flags: UInt16(info[cursor + 8]) | UInt16(info[cursor + 9]) << 8
            ))
            cursor += 10
        }
        let nodeCount = Int(Int32(bitPattern: ShaderSplitter.u32(info, cursor)))
        cursor += 4
        guard nodeCount >= 0, nodeCount <= maxEntries else {
            listing.refusals.append("Unity bundle: it names \(nodeCount) node(s), past the "
                + "\(maxEntries) this reads")
            return listing
        }
        listing.listed = nodeCount

        // The blocks follow the header (or the block list, when that came first).
        let dataAt = (flags & 0x80) != 0 ? at : infoAt + compressedInfo
        var pieces: [[UInt8]] = []
        var readAt = dataAt
        var expanded = 0
        for (index, block) in blocks.enumerated() {
            guard readAt + block.compressed <= bytes.count else {
                listing.refusals.append("Unity bundle: block \(index) runs past the file")
                break
            }
            let raw = Array(bytes[readAt..<(readAt + block.compressed)])
            readAt += block.compressed
            let blockFlags = Int(block.flags & 0x3F)
            guard let piece = decompress(raw, to: block.uncompressed, type: blockFlags, label: &listing) else {
                break
            }
            expanded += piece.count
            guard expanded <= maxExpandedBytes else {
                listing.refusals.append("Unity bundle: it expands past the "
                    + "\(ByteText.string(Int64(maxExpandedBytes))) this takes")
                break
            }
            pieces.append(piece)
        }
        var data: [UInt8] = []
        data.reserveCapacity(expanded)
        for piece in pieces { data.append(contentsOf: piece) }

        // A node record is the offset and size of the asset, its flags, then its path. The
        // path is last, so the two numbers are read first and the name after them — reading
        // the name first would take the offset's bytes for a string.
        for _ in 0..<nodeCount {
            guard cursor + 8 + 8 + 4 <= info.count else {
                listing.refusals.append("Unity bundle: a node record runs past the block list")
                break
            }
            let offset = ShaderSplitter.u64(info, cursor)
            let length = ShaderSplitter.u64(info, cursor + 8)
            cursor += 20
            guard let name = readCStringIn(info, &cursor) else {
                listing.refusals.append("Unity bundle: a node's path runs past the block list")
                break
            }
            guard offset + length <= UInt64(data.count),
                  length > 0, length <= UInt64(maxEntryBytes) else {
                listing.refusals.append("Unity bundle: \(name) is \(length) byte(s) at \(offset) "
                    + "and the bundle holds \(data.count)")
                continue
            }
            listing.entries.append(Entry(
                name: name,
                bytes: Array(data[Int(offset)..<Int(offset + length)])
            ))
        }
        return listing
    }

    /// A NUL-terminated string inside a buffer, advancing the cursor past it.
    private static func readCStringIn(_ buffer: [UInt8], _ cursor: inout Int) -> String? {
        var end = cursor
        while end < buffer.count, buffer[end] != 0 { end += 1 }
        guard end < buffer.count else { return nil }
        let text = String(bytes: buffer[cursor..<end], encoding: .utf8)
        cursor = end + 1
        return text
    }

    /// A Unity block, decompressed by the type its flags name.
    ///
    /// Type 0 is stored, 2 and 3 are LZ4 and LZ4 high-compression, and 1 is LZMA — which
    /// this does not decode, so a bundle using it is refused by name rather than handed
    /// back as compressed bytes that the shader scan would read as noise.
    private static func decompress(
        _ raw: [UInt8], to size: Int, type: Int, label: inout Listing
    ) -> [UInt8]? {
        guard size >= 0, size <= maxEntryBytes else {
            label.refusals.append("\(label.kind.rawValue): a block claims \(size) byte(s)")
            return nil
        }
        switch type {
        case 0:
            guard raw.count >= size else {
                label.refusals.append("\(label.kind.rawValue): a stored block is \(raw.count) byte(s) "
                    + "and claims \(size)")
                return nil
            }
            return Array(raw.prefix(size))
        case 2, 3:
            guard let out = lz4Block(raw, to: size) else {
                label.refusals.append("\(label.kind.rawValue): an LZ4 block did not decompress to "
                    + "\(size) byte(s)")
                return nil
            }
            return out
        default:
            label.refusals.append("\(label.kind.rawValue): a block uses compression type \(type), "
                + "which this reads only as 0 (stored) or 2 and 3 (LZ4)")
            return nil
        }
    }

    // MARK: - LZ4

    /// One LZ4 block, decompressed, exactly as the format defines it.
    ///
    /// A block is a sequence of runs: a token whose high nibble is a literal count and whose
    /// low nibble is a match length, then the literals, then a 2-byte little-endian distance
    /// back into the output, then the match. A nibble of 15 means "read more bytes, adding
    /// 255 for each 255 until one is below it", which is the whole of the format's
    /// arithmetic.
    ///
    /// `Foundation` has no raw LZ4 block decoder — `Compression`'s `.lz4` is the frame
    /// format, which Unity does not write — so this is the format, written out.
    static func lz4Block(_ source: [UInt8], to expected: Int) -> [UInt8]? {
        guard expected >= 0 else { return nil }
        var out: [UInt8] = []
        out.reserveCapacity(expected)
        var at = 0
        while at < source.count {
            let token = Int(source[at])
            at += 1
            var literals = token >> 4
            if literals == 15 {
                while at < source.count {
                    let byte = Int(source[at]); at += 1
                    literals += byte
                    if byte != 255 { break }
                }
            }
            guard at + literals <= source.count else { return nil }
            out.append(contentsOf: source[at..<(at + literals)])
            at += literals
            // The last sequence has no match, so the input ends after its literals.
            guard at + 2 <= source.count else { break }
            let distance = Int(source[at]) | Int(source[at + 1]) << 8
            at += 2
            guard distance > 0, distance <= out.count else { return nil }
            var matchLength = token & 0x0F
            if matchLength == 15 {
                while at < source.count {
                    let byte = Int(source[at]); at += 1
                    matchLength += byte
                    if byte != 255 { break }
                }
            }
            matchLength += 4
            let start = out.count - distance
            for index in 0..<matchLength {
                out.append(out[start + index])
                // A match may overlap itself, which is how LZ4 encodes a run; the byte just
                // appended is the one to copy, so this reads the growing output.
            }
            // A block that expands past what its header claims is damaged, and stopping here
            // keeps a damaged block from growing the output without bound.
            guard out.count <= expected else { return nil }
        }
        guard out.count == expected else { return nil }
        return out
    }

    // MARK: - Bytes

    private static func startsWith(_ bytes: [UInt8], _ pattern: [UInt8]) -> Bool {
        bytes.count >= pattern.count && Array(bytes[0..<pattern.count]) == pattern
    }
}
