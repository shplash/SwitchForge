import Foundation

/// A game's shaders as the package stage 7 consumes and stage 8 reads, in the format
/// nxnative's `dm/gfx/tools/shader_split.py` writes and `dmsh_build.py` reads.
///
/// The format is not this project's invention and is not guessed at: it is stated in
/// `shader_split.py`'s own header and read back in `dmsh_build.py`'s `record_index`.
///
///     record   'BTCDBTCD' + header, padded to 0x38, + the code area + the control section
///     header   +0x08 the key's 8 bytes, +0x28 control length (u32), +0x2c code length (u32)
///
/// A package is one file per stage and source group — `<stage>_<group>.bin` — holding one
/// record per key. A record is found **by its key, never by its index**: `dmsh_build.py`
/// refuses a package whose records do not carry the map's keys, so that a package from a
/// different split stops the build instead of translating a neighbour's bytes
/// (`shader_split.py`, upstream issue #1841).
///
/// The key is `sha256(first 0x880 bytes of the control section + the code area)[:16]`,
/// which is the same value the host's `prog_get` computes. Many shaders share a control
/// section and differ only in their code, so a key taken from the control section alone
/// would select the wrong library.
///
/// **What this file does and does not do.** It parses and indexes the container; it does
/// not produce one. Splitting a game's shaders is stage 7's extraction half and needs the
/// per-engine scanners in `shader_split.py` (3,540 lines over two dozen engines), which is
/// not ported here. Everything downstream of the container — indexing, lookup, validation,
/// the library image, the IPA — is what this file and its neighbours implement.
enum ShaderPackage {

    /// `BTCDBTCD`, the marker `shader_split.py` writes and `dmsh_build.py` searches for.
    static let recordMagic = Array("BTCDBTCD".utf8)
    /// A record's header, from the marker to the start of the code area.
    static let headerSize = 0x38
    static let keyOffset = 0x08
    static let keyLength = 8
    static let controlLengthOffset = 0x28
    static let codeLengthOffset = 0x2c
    /// The most a record's header may claim, so a damaged length cannot ask for gigabytes.
    static let maxRecordBytes = 512 * 1024 * 1024

    /// `shader_split.py`'s `STAGES`, in the order its package names use.
    static let stages = ["vs", "hs", "ds", "gs", "ps", "cs"]
    /// `STAGE_NAME`, the words `shader_map.tsv`'s stage column uses.
    static let stageNames: [String: String] = [
        "vs": "vertex", "hs": "hull", "ds": "domain",
        "gs": "geometry", "ps": "pixel", "cs": "compute",
        "ts": "task", "ms": "mesh"
    ]

    /// One record, with its two halves kept apart.
    ///
    /// The code area is the NVN program (a 0x30 header, the 0x50 SPH and the instructions;
    /// magic `0x12345678` for graphics and `0x12345679` for compute). The control section is
    /// the NVN control information, which starts with `0x98761234`. The translator needs
    /// both, in this order, exactly as they sit in the record.
    struct Record {
        /// The key as lower-case hex, 16 characters: what a map row names and what a
        /// library file is called.
        var key: String
        /// Where the record's marker sits in the package, so a second read can find it.
        var offset: UInt64
        var code: [UInt8]
        var control: [UInt8]

        var length: UInt64 { UInt64(headerSize) + UInt64(code.count) + UInt64(control.count) }
    }

    /// A record's place in a package, without its bytes: what an index holds, so a 4 GB
    /// package is never read whole. `dmsh_build.py` maps the file and keeps the same
    /// `{key: (start, end)}` for the same reason.
    struct Located {
        var key: String
        var offset: UInt64
        var length: UInt64
    }

    enum Error: LocalizedError {
        case noMagic(at: Int)
        case headerPastEnd(offset: Int, needed: Int, available: Int)
        case recordPastEnd(offset: Int, claimed: Int, available: Int)
        case recordTooLarge(offset: Int, claimed: Int, limit: Int)
        case emptyRecord(offset: Int)
        case duplicateKey(key: String, first: Int, again: Int)
        case unreadable(String)

        var errorDescription: String? {
            switch self {
            case .noMagic(let at):
                return "A shader record at 0x\(String(at, radix: 16)) does not start with BTCDBTCD."
            case .headerPastEnd(let offset, let needed, let available):
                return "A shader record at 0x\(String(offset, radix: 16)) needs \(needed) header bytes "
                    + "and only \(available) are left, so the package is cut off."
            case .recordPastEnd(let offset, let claimed, let available):
                return "A shader record at 0x\(String(offset, radix: 16)) says it is \(claimed) bytes "
                    + "and only \(available) are left, so the package is cut off or damaged."
            case .recordTooLarge(let offset, let claimed, let limit):
                return "A shader record at 0x\(String(offset, radix: 16)) claims \(claimed) bytes, "
                    + "past the \(limit)-byte limit, so the package is damaged."
            case .emptyRecord(let offset):
                return "A shader record at 0x\(String(offset, radix: 16)) has neither a code area nor a "
                    + "control section, so it holds no shader."
            case .duplicateKey(let key, let first, let again):
                return "The package holds the key \(key) twice, at 0x\(String(first, radix: 16)) and "
                    + "0x\(String(again, radix: 16)). A package holds one record per key, so this one "
                    + "would translate one of them at random."
            case .unreadable(let why):
                return "The shader package could not be read: \(why)"
            }
        }
    }

    // MARK: - Reading a package held in memory

    /// Every record in a package, in the order the file holds them.
    ///
    /// Each record's length comes from its own header, not from where the next marker
    /// happens to be, so a record whose header disagrees with the file is reported rather
    /// than silently swallowing its neighbour.
    static func records(in bytes: [UInt8]) throws -> [Record] {
        var out: [Record] = []
        var seen: [String: Int] = [:]
        var at = 0
        while at + headerSize <= bytes.count {
            guard bytes[at] == recordMagic[0],
                  Array(bytes[at..<(at + recordMagic.count)]) == recordMagic else {
                // Not a marker: step one byte. A package's records follow each other, so
                // this only happens at the start of a damaged file, which the caller sees
                // as a missing record rather than a wrong one.
                at += 1
                continue
            }
            let record = try parse(bytes: bytes, at: at)
            if let first = seen[record.key] {
                throw Error.duplicateKey(key: record.key, first: first, again: at)
            }
            seen[record.key] = at
            out.append(record)
            at += Int(record.length)
        }
        guard !out.isEmpty else {
            // A file that starts with a marker and holds fewer bytes than a header is a
            // package that was cut off, not one that was never a package, and the two
            // want different messages.
            if bytes.count >= recordMagic.count,
               Array(bytes[0..<recordMagic.count]) == recordMagic {
                throw Error.headerPastEnd(offset: 0, needed: headerSize, available: bytes.count)
            }
            throw Error.noMagic(at: 0)
        }
        return out
    }

    /// One record at a known marker.
    static func parse(bytes: [UInt8], at: Int) throws -> Record {
        guard at + recordMagic.count <= bytes.count,
              Array(bytes[at..<(at + recordMagic.count)]) == recordMagic else {
            throw Error.noMagic(at: at)
        }
        guard at + headerSize <= bytes.count else {
            throw Error.headerPastEnd(offset: at, needed: headerSize, available: bytes.count - at)
        }
        let key = bytes[(at + keyOffset)..<(at + keyOffset + keyLength)]
            .map { String(format: "%02x", $0) }.joined()
        let controlLength = Int(u32(bytes, at + controlLengthOffset))
        let codeLength = Int(u32(bytes, at + codeLengthOffset))
        let claimed = headerSize + codeLength + controlLength
        guard claimed > headerSize else { throw Error.emptyRecord(offset: at) }
        guard claimed <= maxRecordBytes else {
            throw Error.recordTooLarge(offset: at, claimed: claimed, limit: maxRecordBytes)
        }
        guard at + claimed <= bytes.count else {
            throw Error.recordPastEnd(offset: at, claimed: claimed, available: bytes.count - at)
        }
        let codeStart = at + headerSize
        return Record(
            key: key,
            offset: UInt64(at),
            // The code area first, then the control section: `shader_split.py`'s record
            // layout, and the order the translator is handed them in.
            code: Array(bytes[codeStart..<(codeStart + codeLength)]),
            control: Array(bytes[(codeStart + codeLength)..<(at + claimed)])
        )
    }

    // MARK: - Indexing a package on disk

    /// Every record's key and place in a package file, without holding its bytes.
    ///
    /// The scan is bounded: one chunk at a time with seven bytes carried over, because a
    /// marker can straddle a chunk boundary. A 4.25 GB package (Pokopia's `ps_rdb.bin` has
    /// 105,118 records) must not be read whole on a phone.
    static func index(at url: URL, chunkSize: Int = 1 << 20) throws -> [String: Located] {
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: url) }
        catch { throw Error.unreadable(error.localizedDescription) }
        defer { try? handle.close() }

        let total: UInt64
        do { total = try handle.seekToEnd() }
        catch { throw Error.unreadable(error.localizedDescription) }

        var out: [String: Located] = [:]
        var offsets: [UInt64] = []
        var carry: [UInt8] = []
        var position: UInt64 = 0
        do { try handle.seek(toOffset: 0) }
        catch { throw Error.unreadable(error.localizedDescription) }

        while position < total {
            let piece = try handle.read(upToCount: chunkSize) ?? Data()
            if piece.isEmpty { break }
            var window = carry
            window.append(contentsOf: piece)
            let base = position &- UInt64(carry.count)
            var at = 0
            while at + recordMagic.count <= window.count {
                if window[at] == recordMagic[0],
                   Array(window[at..<(at + recordMagic.count)]) == recordMagic {
                    offsets.append(base &+ UInt64(at))
                }
                at += 1
            }
            carry = Array(window.suffix(recordMagic.count - 1))
            position &+= UInt64(piece.count)
        }

        // A marker's bytes can occur inside a record's payload, which is shader machine
        // code. The search itself is kept, because it is how `dmsh_build.py` finds
        // records; what is added is that a candidate inside a record already accepted is
        // not one. Without that, one coincidence of eight bytes would make a whole
        // package unreadable, since the phantom's "header" would be the next bytes of a
        // shader and its lengths would be nonsense.
        var consumed: UInt64 = 0
        for offset in offsets where offset >= consumed {
            do { try handle.seek(toOffset: offset) }
            catch { throw Error.unreadable(error.localizedDescription) }
            let head = try handle.read(upToCount: headerSize) ?? Data()
            let header = [UInt8](head)
            guard header.count == headerSize else {
                throw Error.headerPastEnd(offset: Int(offset), needed: headerSize, available: header.count)
            }
            let key = header[keyOffset..<(keyOffset + keyLength)]
                .map { String(format: "%02x", $0) }.joined()
            let controlLength = Int(u32(header, controlLengthOffset))
            let codeLength = Int(u32(header, codeLengthOffset))
            let claimed = headerSize + codeLength + controlLength
            guard claimed > headerSize else { throw Error.emptyRecord(offset: Int(offset)) }
            guard claimed <= maxRecordBytes else {
                throw Error.recordTooLarge(offset: Int(offset), claimed: claimed, limit: maxRecordBytes)
            }
            guard offset &+ UInt64(claimed) <= total else {
                throw Error.recordPastEnd(
                    offset: Int(offset), claimed: claimed, available: Int(total &- offset)
                )
            }
            if let first = out[key] {
                throw Error.duplicateKey(key: key, first: Int(first.offset), again: Int(offset))
            }
            out[key] = Located(key: key, offset: offset, length: UInt64(claimed))
            consumed = offset &+ UInt64(claimed)
        }
        guard !out.isEmpty else { throw Error.noMagic(at: 0) }
        return out
    }

    /// One record's bytes, found by its key: the lookup `dmsh_build.py` performs.
    static func record(at url: URL, key: String, index: [String: Located]) throws -> Record {
        guard let located = index[key] else {
            throw Error.unreadable("the package holds no record with the key \(key)")
        }
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: url) }
        catch { throw Error.unreadable(error.localizedDescription) }
        defer { try? handle.close() }
        do { try handle.seek(toOffset: located.offset) }
        catch { throw Error.unreadable(error.localizedDescription) }
        let piece = try handle.read(upToCount: Int(located.length)) ?? Data()
        let bytes = [UInt8](piece)
        guard bytes.count == Int(located.length) else {
            throw Error.recordPastEnd(
                offset: Int(located.offset), claimed: Int(located.length), available: bytes.count
            )
        }
        var record = try parse(bytes: bytes, at: 0)
        // The parse saw the record at the start of the slice it was given, so its
        // offset is this record's place in the package, not 0.
        record.offset = located.offset
        return record
    }

    // MARK: - The shader map

    /// A row of `shader_map.tsv`, the table that says which package holds which key.
    ///
    /// **The columns are now taken from the code that writes them, not inferred.**
    /// `shader_split.py` writes the table with
    ///
    ///     f.write('package\tindex\tstage\tdm_ctl_sha16\tsource\n')
    ///     for r in rows: f.write('\t'.join(map(str, r)) + '\n')
    ///
    /// where each row is `rows.append((name, len(recs[name]), STAGE_NAME[st], key, where))`.
    /// So, one-based:
    ///
    /// | Column | Meaning |
    /// |---|---|
    /// | 1 | the package file the record is in, `<stage>_<group>.bin` |
    /// | 2 | the record's index within that package, 0-based — informational only, because a record is found by its key |
    /// | 3 | the stage, as `STAGE_NAME` spells it: `vertex`, `pixel`, `compute`, … |
    /// | 4 | the key, `dm_ctl_sha16`, 16 hex digits |
    /// | 5 | where the key first appeared in the game's files |
    ///
    /// Column 3 is the **long** word, not the two-letter code. An earlier version of this
    /// file accepted only the codes and would have refused every real map; the fixture in
    /// the tests now states the header row and the long words, which is what upstream
    /// writes.
    struct MapRow {
        /// The package file the record is in, `<stage>_<group>.bin`.
        var package: String
        /// The record's index in that package, 0-based. Not used to find a record.
        var index: Int?
        /// The stage as a two-letter code, from column 3's long word.
        var stage: String
        /// The key, 16 lower-case hex digits.
        var key: String
        /// Every column, so nothing a caller needs is lost.
        var fields: [String]

        /// The word `shader_map.tsv` uses for the stage, from `shader_split.py`'s
        /// `STAGE_NAME` — which is what column 3 holds.
        var stageName: String { ShaderPackage.stageNames[stage] ?? stage }
    }

    /// The rows of a shader map.
    ///
    /// Skipped: blank lines, `#` comments, and the one column-header line upstream writes
    /// before the rows (`package index stage dm_ctl_sha16 source`). That header is not a
    /// comment, so a reader that only skipped `#` would read it as a row and refuse the
    /// table.
    static func map(from text: String) throws -> [MapRow] {
        var out: [MapRow] = []
        for (number, raw) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            if isMapHeader(fields) { continue }
            guard fields.count >= 4 else {
                throw Error.unreadable(
                    "shader_map.tsv line \(number + 1) has \(fields.count) field(s) and a row has at "
                        + "least 4: the stage is column 3 and the key is column 4"
                )
            }
            let word = fields[2], key = fields[3]
            let stage = try stageCode(for: word, line: number + 1)
            guard key.count == 16, key.allSatisfy({ $0.isHexDigit }) else {
                throw Error.unreadable(
                    "shader_map.tsv line \(number + 1) has the key \"\(key)\", which is not 16 hex digits"
                )
            }
            out.append(MapRow(
                package: fields[0],
                index: Int(fields[1]),
                stage: stage,
                key: key.lowercased(),
                fields: fields
            ))
        }
        return out
    }

    /// Whether a row is the column header `shader_split.py` writes before the rows.
    ///
    /// Matched on the two fields that name themselves, so a table with an extra column, or
    /// the header's spacing, still reads as a header.
    static func isMapHeader(_ fields: [String]) -> Bool {
        guard fields.count >= 4 else { return false }
        return fields[0] == "package" && fields[2] == "stage" && fields[3] == "dm_ctl_sha16"
    }

    /// The two-letter code for a stage, from either the long word `STAGE_NAME` writes or
    /// the code itself.
    ///
    /// `ts` and `ms` are accepted: they are in `STAGE_NAME` but not in `shader_split.py`'s
    /// package list, so a map naming one has no package to match — refusing the row would
    /// be a claim about upstream this project cannot support. A word outside the set is
    /// still refused, which is what catches a mangled line.
    static func stageCode(for word: String, line: Int) throws -> String {
        if stageNames[word] != nil { return word }
        if let code = stageNames.first(where: { $0.value == word })?.key { return code }
        throw Error.unreadable(
            "shader_map.tsv line \(line) names the stage \"\(word)\", and the stages are "
                + stageNames.values.sorted().joined(separator: ", ")
        )
    }

    // MARK: - Small helpers

    static func u32(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        guard at >= 0, at + 4 <= bytes.count else { return 0 }
        return UInt32(bytes[at])
            | UInt32(bytes[at + 1]) << 8
            | UInt32(bytes[at + 2]) << 16
            | UInt32(bytes[at + 3]) << 24
    }
}
