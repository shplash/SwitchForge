import Foundation

/// Reads a decrypted NCA section on demand, in aligned chunks.
///
/// A Program NCA's RomFS section is the whole game and can be many gigabytes, and
/// the phone this runs on has 8 GB of RAM shared with everything else. So nothing
/// here ever holds a whole section: each read is widened to the cipher's own
/// alignment, decrypted, and sliced.
///
/// The alignment rules are the ones hactool uses in `nca_section_fseek` and
/// `nca_section_fread` (`nca.c`):
///
/// - AES-XTS works in 0x200-byte data units, and the tweak counts them from the
///   section's own start, so data unit 0 is the section's first sector.
/// - AES-CTR works in 16-byte blocks, and the counter's low half is the block's
///   **absolute** offset in the file, so where the section sits is part of it.
///
/// Getting either wrong produces bytes that look plausible and are not, which is
/// why the IVFC hash chain, not this reader, decides whether a section was read
/// correctly.
struct SectionReader {
    enum Error: LocalizedError {
        case unsupportedEncryption(UInt8)
        case badKeyLength(Int)
        case outOfRange(offset: UInt64, length: Int, sectionLength: UInt64)
        case shortRead(offset: UInt64, expected: Int, got: Int)

        var errorDescription: String? {
            switch self {
            case .unsupportedEncryption(let type):
                return "Section encryption type \(type) is not one this reader decrypts. Only no encryption "
                    + "(1), AES-XTS (2) and AES-CTR (3) are supported; 4 and above are the patched update "
                    + "formats, which are not built yet."
            case .badKeyLength(let n):
                return "A section key is 32 bytes for AES-XTS or 16 for AES-CTR; this one is \(n)."
            case .outOfRange(let offset, let length, let sectionLength):
                return "A read of \(length) bytes at 0x\(String(offset, radix: 16)) lies outside the "
                    + "\(sectionLength)-byte section."
            case .shortRead(let offset, let expected, let got):
                return "Reading 0x\(String(offset, radix: 16)) returned \(got) bytes instead of \(expected), "
                    + "so the section is shorter than its own header says."
            }
        }
    }

    let reader: FileRangeReader
    /// Where the section begins in the file.
    let sectionOffset: UInt64
    /// Where the section begins **within its NCA**, which is not the same number.
    ///
    /// An NCA inside an NSP starts at some package offset, and the Switch encrypts
    /// the NCA as a unit: a CTR section's counter counts from the section's place in
    /// the NCA, never from its place in the container. hactool does exactly this —
    /// `nca_section_fseek` calls `nca_update_ctr(ctx->ctr, ctx->offset + offset)`
    /// where `ctx->offset` is `media_to_real(media_start_offset)`, an NCA-relative
    /// number.
    ///
    /// Using the package offset here instead is a real bug that shipped: for an NCA
    /// at package offset 0xB90 every counter was 0xB9 blocks wrong, so no CTR section
    /// decrypted and the master hash blamed the key.
    let counterBaseOffset: UInt64
    let sectionLength: UInt64
    let key: [UInt8]
    /// The FS header's 8 bytes at +0x140, used as a CTR section's counter high half.
    let ctrValue: UInt64
    let encryptionType: UInt8

    var cipher: String {
        switch encryptionType {
        case 1: return "no encryption"
        case 3: return "AES-CTR"
        default: return key.count == 32 ? "AES-XTS" : "AES-CTR"
        }
    }

    init(
        reader: FileRangeReader,
        sectionOffset: UInt64,
        sectionLength: UInt64,
        key: [UInt8],
        ctrValue: UInt64,
        encryptionType: UInt8,
        counterBaseOffset: UInt64? = nil
    ) throws {
        guard encryptionType == 1 || encryptionType == 2 || encryptionType == 3 else {
            throw Error.unsupportedEncryption(encryptionType)
        }
        if encryptionType != 1 {
            guard key.count == 32 || key.count == 16 else { throw Error.badKeyLength(key.count) }
        }
        self.reader = reader
        self.sectionOffset = sectionOffset
        self.counterBaseOffset = counterBaseOffset ?? sectionOffset
        self.sectionLength = sectionLength
        self.key = key
        self.ctrValue = ctrValue
        self.encryptionType = encryptionType

        // The parameters, never the key: its length says which cipher it is for, and
        // that is all a log may carry.
        Diagnostics.debug(.crypto, "Section reader", [
            "file offset 0x\(String(sectionOffset, radix: 16))",
            "offset in the NCA 0x\(String(self.counterBaseOffset, radix: 16))"
                + (self.counterBaseOffset == sectionOffset ? " (same: the NCA starts at 0)" : ""),
            "length \(sectionLength)",
            "encryption type \(encryptionType)",
            "key \(key.count) byte(s), value not logged",
            "ctr value 0x\(String(ctrValue, radix: 16))"
        ])
    }

    /// `length` decrypted bytes starting `offset` bytes into the section.
    func read(offset: UInt64, length: Int) throws -> [UInt8] {
        guard length > 0 else { return [] }
        guard offset <= sectionLength, UInt64(length) <= sectionLength - offset else {
            throw Error.outOfRange(offset: offset, length: length, sectionLength: sectionLength)
        }
        switch encryptionType {
        case 1:
            let bytes = try reader.read(sectionOffset + offset, length)
            guard bytes.count == length else {
                throw Error.shortRead(offset: offset, expected: length, got: bytes.count)
            }
            return bytes
        case 3:
            return try readCTR(offset: offset, length: length)
        default:
            return key.count == 32
                ? try readXTS(offset: offset, length: length)
                : try readCTR(offset: offset, length: length)
        }
    }

    // MARK: - AES-XTS

    private func readXTS(offset: UInt64, length: Int) throws -> [UInt8] {
        let unit = UInt64(AESXTS.dataUnitSize)
        let firstUnit = offset / unit
        let lastByte = offset + UInt64(length) - 1
        let lastUnit = lastByte / unit
        let units = lastUnit - firstUnit + 1
        let skip = Int(offset - firstUnit * unit)
        let needed = skip + length

        // Never read past the end of the section, and never hand the cipher a
        // partial data unit: it would be decrypted with a tweak that does not
        // describe it.
        var wanted = Int(units * unit)
        let available = Int(min(UInt64(wanted), sectionLength - firstUnit * unit))
        if available < wanted { wanted = available }
        wanted = (wanted / 16) * 16
        guard wanted >= needed else {
            throw Error.shortRead(offset: offset, expected: needed, got: wanted)
        }

        let start = sectionOffset + firstUnit * unit
        let encrypted = try reader.read(start, wanted)
        guard encrypted.count == wanted else {
            throw Error.shortRead(offset: offset, expected: wanted, got: encrypted.count)
        }
        let plain = try AESXTS.decrypt(encrypted, key: key, startSector: firstUnit)
        return Array(plain[skip..<needed])
    }

    // MARK: - AES-CTR

    private func readCTR(offset: UInt64, length: Int) throws -> [UInt8] {
        let alignedStart = offset & ~0xF
        let skip = Int(offset - alignedStart)
        let wanted = ((skip + length) + 0xF) & ~0xF
        guard UInt64(wanted) <= sectionLength - alignedStart else {
            throw Error.outOfRange(offset: offset, length: length, sectionLength: sectionLength)
        }

        let absolute = sectionOffset + alignedStart
        let encrypted = try reader.read(absolute, wanted)
        guard encrypted.count == wanted else {
            throw Error.shortRead(offset: offset, expected: wanted, got: encrypted.count)
        }
        // The counter counts from the section's place in the *NCA*, not in the
        // container it happens to be stored in. See `counterBaseOffset`.
        let counter = Self.ctrCounter(value: ctrValue, absoluteOffset: counterBaseOffset + alignedStart)
        let plain = try AESCTR.decrypt(encrypted, key: key, counter: counter)
        return Array(plain[skip..<(skip + length)])
    }

    /// The CTR block a chunk uses: the FS header's 8 bytes over the block's
    /// absolute offset in the file, big-endian. hactool's `nca_update_ctr` does
    /// the same thing to the counter's low half.
    static func ctrCounter(value: UInt64, absoluteOffset: UInt64) -> [UInt8] {
        var counter = [UInt8](repeating: 0, count: 16)
        for i in 0..<8 { counter[i] = UInt8(truncatingIfNeeded: value >> (8 * UInt64(7 - i))) }
        let block = absoluteOffset / 16
        for i in 0..<8 { counter[8 + i] = UInt8(truncatingIfNeeded: block >> (8 * UInt64(7 - i))) }
        return counter
    }
}
