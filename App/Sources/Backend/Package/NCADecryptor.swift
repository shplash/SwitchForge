import Foundation
import CryptoKit

/// The chain that turns an encrypted NCA section into readable files.
///
/// Nothing here assumes it got a step right. Each way of deriving a section key is
/// offered as a *candidate*, and the section itself decides which one is true: a
/// PartitionFS section carries a SHA-256 master hash over its own hash table
/// (switchbrew, NCA § HierarchicalSha256Data; hactool checks the same thing in
/// `nca_section_check_external_hash_table`), so only the correct key, cipher and
/// counter can reproduce it. A wrong guess produces a mismatch, never
/// plausible-looking rubbish — which is the difference between "recognised" and
/// "extracted" that this project has to keep visible.
enum NCADecryptor {

    enum Error: LocalizedError {
        case noTicket(String)
        case unsupportedTitleKeyType(UInt8)
        case missingKeys([String])
        case unsupported(String)
        case sectionMissing(Int)
        case sectionTooLarge(UInt64, UInt64)
        case noCandidateVerified(tried: [String], sectionIndex: Int)
        case notAPFS0(String)
        case masterHashMismatch
        case blockHashMismatch(index: Int, offset: UInt64, blocks: Int)

        var errorDescription: String? {
            switch self {
            case .noTicket(let why):
                return "The title key cannot be derived: \(why)"
            case .unsupportedTitleKeyType(let type):
                return "The ticket's title key type is \(type). Only common tickets (type 0) can be read "
                    + "without console-unique keys, and this project does not hold those."
            case .missingKeys(let names):
                return "The keys this NCA needs are not in the key file: \(names.joined(separator: ", "))."
            case .unsupported(let why):
                return why
            case .sectionMissing(let index):
                return "This NCA has no section \(index), so there is nothing there to read."
            case .sectionTooLarge(let size, let cap):
                return "The section is \(ByteText.string(Int64(clamping: size))) and this reader holds at most "
                    + "\(ByteText.string(Int64(clamping: cap))) in memory at once. Nothing was written."
            case .noCandidateVerified(let tried, let index):
                let shown = tried.prefix(6).joined(separator: "; ")
                return "Section \(index) did not decrypt: none of \(tried.count) key, cipher and tweak "
                    + "combination(s) reproduced the section's own SHA-256 master hash, so nothing was written. "
                    + "Tried \(shown)\(tried.count > 6 ? "; …" : "")."
            case .notAPFS0(let why):
                return "The decrypted section is not the filesystem it claimed to hold: \(why)"
            case .masterHashMismatch:
                return "The section's hash table does not match the SHA-256 master hash in its FS header, so the "
                    + "section is damaged. Nothing was written."
            case .blockHashMismatch(let index, let offset, let blocks):
                return "Data block \(index + 1) of \(blocks) at 0x\(String(offset, radix: 16)) does not match its "
                    + "SHA-256 in the section's hash table, so the content is damaged. Nothing was written."
            }
        }
    }

    /// A ticket's rights ID and its still-encrypted title key.
    struct Ticket {
        var rightsID: String
        var encryptedTitleKey: [UInt8]
        var masterKeyRevision: Int
    }

    /// One way of deriving a section key, with a label for the build log.
    ///
    /// The key length decides the cipher: 32 bytes is an AES-XTS key, 16 bytes is
    /// an AES-CTR key. Labels name keys, never values.
    struct KeyCandidate {
        var label: String
        var key: [UInt8]
    }

    /// The parts of a section's FS header (switchbrew, NCA § FsHeader) this reader
    /// uses. A section header starts at 0x400 + index × 0x200 in the decrypted
    /// NCA header.
    struct SectionHeader {
        var fsType: UInt8           // +0x2: 0 = RomFS, 1 = PartitionFS
        var hashType: UInt8         // +0x3
        var encryptionType: UInt8   // +0x4: 0 Auto, 1 None, 2 AesXts, 3 AesCtr, 4 AesCtrEx
        var ctrValue: UInt64        // +0x140, the top half of a CTR section's counter
        // HierarchicalSha256Data begins at +0x8, so its own offsets shift by 8:
        // MasterHash at +0x8, BlockSize at +0x28, LayerCount at +0x2C, and the two
        // LayerRegions at +0x30 and +0x40 (switchbrew, NCA § HierarchicalSha256Data).
        var masterHash: [UInt8]     // HashData +0x00
        var blockSize: Int          // HashData +0x20
        var hashTableOffset: UInt64 // HashData +0x28, LayerRegions[0].Offset
        var hashTableSize: UInt64   // HashData +0x30, LayerRegions[0].Size
        var pfs0Offset: UInt64      // HashData +0x38, LayerRegions[1].Offset
        var pfs0Size: UInt64        // HashData +0x40, LayerRegions[1].Size

        var fsTypeLabel: String {
            switch fsType {
            case 0: return "RomFS"
            case 1: return "PartitionFS"
            default: return "filesystem type \(fsType)"
            }
        }

        var encryptionLabel: String {
            switch encryptionType {
            case 0: return "Auto"
            case 1: return "no encryption"
            case 2: return "AES-XTS"
            case 3: return "AES-CTR"
            case 4: return "AES-CTR-EX"
            case 5: return "AES-CTR skip-layer-hash"
            case 6: return "AES-CTR-EX skip-layer-hash"
            default: return "encryption type \(encryptionType)"
            }
        }
    }

    /// A section that decrypted and then proved itself.
    struct DecryptedSection {
        var bytes: [UInt8]
        var keyLabel: String
        var cipher: String
        var declaredEncryption: String
        var header: SectionHeader
    }

    // MARK: - The FS header

    /// Reads section `index`'s FS header out of the decrypted NCA header.
    static func sectionHeader(decryptedHeader: [UInt8], index: Int) -> SectionHeader {
        let base = 0x400 + index * 0x200
        guard decryptedHeader.count >= base + 0x200 else {
            return SectionHeader(fsType: 0, hashType: 0, encryptionType: 0, ctrValue: 0,
                                 masterHash: [], blockSize: 0, hashTableOffset: 0, hashTableSize: 0,
                                 pfs0Offset: 0, pfs0Size: 0)
        }
        return SectionHeader(
            fsType: decryptedHeader[base + 0x2],
            hashType: decryptedHeader[base + 0x3],
            encryptionType: decryptedHeader[base + 0x4],
            ctrValue: PFS0.readU64(decryptedHeader, base + 0x140),
            masterHash: Array(decryptedHeader[(base + 0x8)..<(base + 0x28)]),
            blockSize: Int(PFS0.readU32(decryptedHeader, base + 0x28)),
            hashTableOffset: PFS0.readU64(decryptedHeader, base + 0x30),
            hashTableSize: PFS0.readU64(decryptedHeader, base + 0x38),
            pfs0Offset: PFS0.readU64(decryptedHeader, base + 0x40),
            pfs0Size: PFS0.readU64(decryptedHeader, base + 0x48)
        )
    }

    // MARK: - Keys

    /// The 0x40-byte key area at header +0x300, decrypted with AES-ECB.
    ///
    /// It is four 16-byte entries. An NCA's XTS section uses entries 0 and 1 as
    /// its 32-byte key, and its CTR section uses entry 2 — the layout hactool's
    /// `nca.c` relies on, and the reason a Program NCA's 0x40-byte area is
    /// exactly enough for one RomFS section and one ExeFS section.
    static func keyArea(header: NCAHeader, decryptingWith key: [UInt8]) throws -> [UInt8] {
        guard header.raw.count >= 0x340 else {
            throw Error.missingKeys(["the NCA key area at 0x300"])
        }
        var out = [UInt8]()
        out.reserveCapacity(0x40)
        for i in 0..<4 {
            let start = 0x300 + i * 0x10
            out.append(contentsOf: try AESXTS.ECB.decryptBlock(Array(header.raw[start..<(start + 0x10)]), key: key))
        }
        return out
    }

    /// Parses a common ticket and recovers its still-encrypted title key.
    ///
    /// The ticket data does not start at a fixed offset: it follows a signature
    /// whose length depends on the signature type, padded to 0x40. Rather than
    /// trust a table that cannot be checked here, the offset is found by matching
    /// the 16-byte rights ID the NCA header already gave us — a 128-bit match that
    /// no wrong offset produces by accident.
    static func ticket(from bytes: [UInt8], expectedRightsID: [UInt8]) throws -> Ticket {
        guard expectedRightsID.count == 16, expectedRightsID.contains(where: { $0 != 0 }) else {
            throw Error.noTicket("this NCA has no rights ID to look a ticket up by")
        }
        let rightsID = expectedRightsID.map { String(format: "%02x", $0) }.joined()

        for dataOffset in ticketDataOffsets(signatureType: PFS0.readU32(bytes, 0)) {
            let rightsAt = dataOffset + 0x160
            guard rightsAt + 0x10 <= bytes.count else { continue }
            guard Array(bytes[rightsAt..<(rightsAt + 0x10)]) == expectedRightsID else { continue }

            let titleKeyType = bytes[dataOffset + 0x141]
            guard titleKeyType == 0 else { throw Error.unsupportedTitleKeyType(titleKeyType) }

            return Ticket(
                rightsID: rightsID,
                encryptedTitleKey: Array(bytes[(dataOffset + 0x40)..<(dataOffset + 0x50)]),
                masterKeyRevision: Int(bytes[dataOffset + 0x145])
            )
        }
        throw Error.noTicket("no ticket in this package carries rights ID \(rightsID)")
    }

    /// The signature a ticket's type names, as switchbrew's Ticket page gives it.
    ///
    /// The previous table here was wrong for five of the seven types: it treated
    /// `0x010001` and `0x010004` as 0x200 when they are 0x100, `0x010002` and `0x010005`
    /// as 0x100 when they are 0x3C, `0x010003` as 0x100 when it is 0x200, and `0x010006`
    /// as 0x3C when it is 0x14. The rights-ID match below is what actually decides, and
    /// the fallback list covered for the mistake — which is exactly why it went unnoticed
    /// — but a table that is wrong costs a read per wrong offset and would fail outright
    /// if the fallback list ever lost the right value.
    ///
    /// | Type | Method | Signature |
    /// |---|---|---|
    /// | 0x010000 | RSA-4096 PKCS#1 v1.5, SHA-1 | 0x200 |
    /// | 0x010001 | RSA-2048 PKCS#1 v1.5, SHA-1 | 0x100 |
    /// | 0x010002 | ECDSA, SHA-1 | 0x3C |
    /// | 0x010003 | RSA-4096 PKCS#1 v1.5, SHA-256 | 0x200 |
    /// | 0x010004 | RSA-2048 PKCS#1 v1.5, SHA-256 | 0x100 |
    /// | 0x010005 | ECDSA, SHA-256 | 0x3C |
    /// | 0x010006 | HMAC-SHA1-160 | 0x14 |
    static func ticketSignatureLength(_ signatureType: UInt32) -> Int? {
        switch signatureType {
        case 0x010000, 0x010003: return 0x200    // RSA-4096
        case 0x010001, 0x010004: return 0x100    // RSA-2048
        case 0x010002, 0x010005: return 0x3C     // ECDSA
        case 0x010006: return 0x14               // HMAC-SHA1-160
        default: return nil
        }
    }

    /// Where a ticket's data starts, given its signature type.
    ///
    /// The data follows the signature, aligned to 0x40 bytes (switchbrew, Ticket §
    /// Signature data). For ECDSA the signature plus its type field is exactly 0x40, so
    /// aligning changes nothing — but switchbrew gives those two types a 0x40 padding
    /// block of their own, which puts their data at 0x80. That case is handled
    /// explicitly rather than assumed away, because getting it wrong reads the issuer
    /// where the rights ID should be and finds nothing.
    ///
    /// Returns nil for a type this project does not know, so the caller can fall back
    /// instead of trusting a guessed length.
    static func ticketDataOffset(signatureType: UInt32) -> Int? {
        guard let signatureLength = ticketSignatureLength(signatureType) else { return nil }
        let aligned = (0x4 + signatureLength + 0x3F) & ~0x3F
        // ECDSA: 0x4 + 0x3C is already 0x40, and the format still pads a further 0x40.
        if signatureLength == 0x3C { return aligned + 0x40 }
        return aligned
    }

    /// Where a ticket's data can start, given its signature type.
    ///
    /// The type's own offset comes first; the others are offered because the rights-ID
    /// match decides, not this table. Keeping the fallbacks means a ticket whose type
    /// field this project has never seen is still found when its rights ID matches —
    /// the lookup never depends on the table being right.
    private static func ticketDataOffsets(signatureType: UInt32) -> [Int] {
        var offsets: [Int] = []
        if let exact = ticketDataOffset(signatureType: signatureType) { offsets.append(exact) }
        for other in [0x40, 0x80, 0x100, 0x140, 0x200, 0x240, 0x400] where !offsets.contains(other) {
            offsets.append(other)
        }
        return offsets
    }

    /// The title key, decrypted with `titlekek_<rev>` (AES-ECB).
    ///
    /// hactool uses the **NCA's** master key revision (`titlekeks[ctx->crypto_type]`)
    /// and ignores the ticket's own field, so that is tried first. The ticket's is
    /// kept as a second candidate because the two are not required to agree and the
    /// master hash decides — but the log names which revision produced the key.
    static func titleKeyCandidates(ticket: Ticket, header: NCAHeader, keys: KeySet) -> [KeyCandidate] {
        var seen = Set<Int>()
        var out: [KeyCandidate] = []
        for (order, revision) in [header.masterKeyRevision, ticket.masterKeyRevision].enumerated()
        where seen.insert(revision).inserted {
            let name = String(format: "titlekek_%02x", revision)
            guard let kek = keys.key(name) else { continue }
            guard let titleKey = try? AESXTS.ECB.decryptBlock(ticket.encryptedTitleKey, key: kek) else { continue }
            out.append(KeyCandidate(
                label: "the ticket's title key (via \(name), the "
                    + (order == 0 ? "NCA's" : "ticket's") + " revision)",
                key: titleKey
            ))
        }
        return out
    }

    /// Every way this NCA's section key can plausibly be derived.
    ///
    /// hactool's `nca_process` splits on one thing only — whether the header carries
    /// a rights ID — and the two branches do not overlap:
    ///
    /// - **Rights ID.** The section key is the ticket's title key, decrypted with
    ///   `titlekek_<master key revision>`, and the cipher is AES-CTR. The key area is
    ///   not looked at at all. The titlekek revision comes from the **NCA's** master
    ///   key revision, not the ticket's.
    /// - **No rights ID.** The section key comes from the key area, decrypted with
    ///   `key_area_key_<area>_<revision>`: entry 2 (16 bytes) for AES-CTR, entries 0+1
    ///   (32 bytes) for AES-XTS.
    ///
    /// An earlier version offered all of these at once and let the master hash pick,
    /// which made a wrong key and a wrong counter look identical in the log. The two
    /// branches are now separate so the failure names which one was searched.
    static func sectionKeyCandidates(
        header: NCAHeader,
        section: SectionHeader,
        ticket: Ticket?,
        keys: KeySet
    ) -> [KeyCandidate] {
        if header.hasRightsId {
            guard let ticket else { return [] }
            // A rights-ID section is CTR by construction: the key is 16 bytes and
            // hactool builds an AES-CTR context from it whatever the FS header says.
            // An XTS declaration here would be content this reader cannot open, and
            // `SectionReader` refuses type 2 with a 16-byte key by name.
            return titleKeyCandidates(ticket: ticket, header: header, keys: keys)
        }

        var out: [KeyCandidate] = []
        let areaName = ["application", "ocean", "system"][min(Int(header.keyAreaEncryptionKeyIndex), 2)]
        let revisionName = String(format: "%02x", header.masterKeyRevision)
        if let areaKey = keys.keyAreaKey(area: Int(header.keyAreaEncryptionKeyIndex), revision: header.masterKeyRevision),
           let area = try? keyArea(header: header, decryptingWith: areaKey), area.count >= 0x30 {
            out.append(KeyCandidate(
                label: "key_area_key_\(areaName)_\(revisionName), CTR entry 2",
                key: Array(area[0x20..<0x30])
            ))
            out.append(KeyCandidate(
                label: "key_area_key_\(areaName)_\(revisionName), XTS entries 0+1",
                key: Array(area[0x00..<0x20])
            ))
        }
        return out
    }

    // MARK: - Sections

    /// Decrypts a section and proves it against its own master hash.
    ///
    /// Each candidate is tried on a probe that covers the hash table, and only the
    /// winner is asked for the whole section, so a wrong candidate costs kilobytes
    /// rather than megabytes. Nothing is returned unless the hash matched.
    ///
    /// `ncaBaseOffset` is where this NCA begins in the file being read, and it has no
    /// default. It matters for AES-CTR and only for AES-CTR: a CTR section's counter
    /// counts from the section's place **in the NCA**, so the number the counter needs
    /// is `section.offset - ncaBaseOffset`. Passing 0 for an NCA that is not at the
    /// start of its container (every NCA in an NSP) makes the counter wrong, which is
    /// exactly how a real package once failed. A caller that really is reading a bare
    /// `.nca` file says `ncaBaseOffset: 0` out loud. A section that starts before its
    /// NCA is refused rather than corrected.
    static func decryptSection(
        reader: FileRangeReader,
        section: (index: Int, offset: UInt64, length: UInt64),
        sectionHeader: SectionHeader,
        candidates: [KeyCandidate],
        limit: Int,
        ncaBaseOffset: UInt64
    ) throws -> DecryptedSection {
        guard section.length > 0 else { throw Error.sectionMissing(section.index) }
        let cap = UInt64(max(limit, 0))
        guard section.length <= cap else { throw Error.sectionTooLarge(section.length, cap) }
        let length = Int(section.length)

        guard !candidates.isEmpty else {
            throw Error.missingKeys(["a key that opens section \(section.index)"])
        }

        // Where the section starts inside the NCA, which is what a CTR counter counts
        // from. It is the file offset minus the NCA's own place in the file, and an NCA
        // cannot contain a section that starts before it does.
        guard section.offset >= ncaBaseOffset else {
            throw Error.unsupported(
                "Section \(section.index) starts at 0x\(String(section.offset, radix: 16)), before the NCA "
                    + "that owns it begins at 0x\(String(ncaBaseOffset, radix: 16)); the geometry is wrong, so "
                    + "nothing was decrypted."
            )
        }
        let counterBase = section.offset - ncaBaseOffset

        Diagnostics.debug(.crypto, "Decrypting section \(section.index)", [
            "file offset 0x\(String(section.offset, radix: 16))",
            "offset in the NCA 0x\(String(counterBase, radix: 16))",
            "NCA starts at 0x\(String(ncaBaseOffset, radix: 16))",
            "length \(section.length)",
            "filesystem \(sectionHeader.fsTypeLabel), hash type \(sectionHeader.hashType), "
                + "declared \(sectionHeader.encryptionLabel)",
            "ctr value 0x\(String(sectionHeader.ctrValue, radix: 16))",
            "hash table 0x\(String(sectionHeader.hashTableOffset, radix: 16)) for "
                + "0x\(String(sectionHeader.hashTableSize, radix: 16)) bytes",
            "pfs0 at 0x\(String(sectionHeader.pfs0Offset, radix: 16)) for "
                + "0x\(String(sectionHeader.pfs0Size, radix: 16)) bytes",
            "block size 0x\(String(sectionHeader.blockSize, radix: 16))",
            "\(candidates.count) key candidate(s)"
        ])

        // The probe has to reach the end of the hash table, and AES-XTS needs whole
        // 0x200-byte sectors.
        let tableEnd = sectionHeader.hashTableOffset.addingReportingOverflow(sectionHeader.hashTableSize)
        let wanted = tableEnd.overflow ? UInt64(length) : tableEnd.partialValue
        let probeTarget = max(0x1000, Int(min(UInt64(length), wanted)))
        let probe = min(length, (probeTarget + 0x1FF) & ~0x1FF)

        let encryptedProbe = try reader.read(section.offset, probe)
        guard encryptedProbe.count == probe else {
            throw Error.unsupported("Section \(section.index) runs past the end of the file.")
        }

        var tried: [String] = []
        for candidate in candidates {
            // The declared cipher is not guessed at: a 32-byte key is an XTS key
            // and a 16-byte key is a CTR key, and the section's own FS header has
            // already said which it expects. There is one tweak layout, so there is
            // one attempt per candidate; the master hash is what accepts it.
            let cipher = candidate.key.count == 32 ? "AES-XTS" : "AES-CTR"
            tried.append("\(candidate.label) with \(cipher)")

            guard let plain = try? decrypt(
                encryptedProbe,
                key: candidate.key,
                header: sectionHeader,
                sectionStart: section.offset,
                chunkStart: section.offset,
                counterBase: counterBase
            ) else {
                Diagnostics.trace(.crypto, "candidate rejected: \(candidate.label) with \(cipher)",
                                  ["the cipher refused the bytes"])
                continue
            }
            guard verify(plain, header: sectionHeader) else {
                Diagnostics.trace(.crypto, "candidate rejected: \(candidate.label) with \(cipher)",
                                  ["the master hash did not match"])
                continue
            }
            Diagnostics.info(.crypto, "section \(section.index) accepted \(candidate.label) with \(cipher)")

            // Proven. Only now is the rest of the section worth decrypting.
            var bytes = plain
            if length > probe {
                let rest = try reader.read(section.offset + UInt64(probe), length - probe)
                guard rest.count == length - probe,
                      let restPlain = try? decrypt(
                        rest,
                        key: candidate.key,
                        header: sectionHeader,
                        sectionStart: section.offset,
                        chunkStart: section.offset + UInt64(probe),
                        counterBase: counterBase
                      )
                else {
                    throw Error.unsupported("Section \(section.index) could not be read past byte \(probe).")
                }
                bytes.append(contentsOf: restPlain)
            }

            return DecryptedSection(
                bytes: bytes,
                keyLabel: candidate.label,
                cipher: cipher,
                declaredEncryption: sectionHeader.encryptionLabel,
                header: sectionHeader
            )
        }

        throw Error.noCandidateVerified(tried: tried, sectionIndex: section.index)
    }

    /// Decrypts one chunk of a section.
    ///
    /// `counterBase` is the section's offset **within its NCA**, which is what a CTR
    /// counter counts from. `sectionStart` is its offset in the file being read, used
    /// only to turn `chunkStart` into a within-section offset for the XTS tweak.
    private static func decrypt(
        _ data: [UInt8],
        key: [UInt8],
        header: SectionHeader,
        sectionStart: UInt64,
        chunkStart: UInt64,
        counterBase: UInt64
    ) throws -> [UInt8] {
        let within = chunkStart - sectionStart
        if key.count == 32 {
            // AES-XTS: the tweak counts 0x200-byte data units from the section start.
            // hactool's `nca_section_fseek` sets `sector_num = offset / sector_size`
            // with `offset` the within-section one, so this is section-relative and
            // needs no NCA-relative correction.
            let sector = within / UInt64(AESXTS.dataUnitSize)
            return try AESXTS.decrypt(data, key: key, startSector: sector)
        }

        // AES-CTR: the counter's top half is the FS header's own 8 bytes and its
        // bottom half the block's offset in the NCA in 16-byte blocks. The sum is
        // checked: a section whose position plus length wrapped would otherwise be
        // decrypted with a counter that points somewhere else entirely.
        let (offsetInNCA, overflow) = counterBase.addingReportingOverflow(within)
        guard !overflow else {
            throw SectionReader.Error.badGeometry("the counter offset 0x\(String(counterBase, radix: 16)) + 0x\(String(within, radix: 16)) overflows")
        }
        let counter = SectionReader.ctrCounter(value: header.ctrValue, offsetInNCA: offsetInNCA)
        return try AESCTR.decrypt(data, key: key, counter: counter)
    }

    /// Whether a decrypted section reproduces its own master hash.
    ///
    /// For a PartitionFS section the FS header carries a HierarchicalSha256Data
    /// whose master hash is the SHA-256 of the hash-table region. A RomFS section
    /// carries an IVFC header instead and is not covered yet, so it reports `false`
    /// rather than claiming a match it did not make.
    private static func verify(_ plain: [UInt8], header: SectionHeader) -> Bool {
        guard header.fsType == 1 else { return false }
        // Only a HierarchicalSha256 section carries a master hash this reader can
        // check. Without one there is no way to tell a right key from a wrong one,
        // so no candidate can be accepted.
        guard header.hashType == 2 else { return false }
        guard header.masterHash.count == 0x20 else { return false }
        guard header.hashTableOffset < UInt64(plain.count),
              header.hashTableSize > 0,
              header.hashTableSize <= UInt64(plain.count) else { return false }
        let start = Int(header.hashTableOffset)
        let size = Int(header.hashTableSize)
        guard start + size <= plain.count else { return false }
        return Array(SHA256.hash(data: Data(plain[start..<(start + size)]))) == header.masterHash
    }

    // MARK: - Reading what a section holds

    /// Reads the PFS0 that lives inside a decrypted PartitionFS section.
    ///
    /// The section does not begin with the PFS0: it begins with the hash table the
    /// master hash covers, and the PFS0 starts at the offset its FS header gives
    /// (switchbrew, NCA § PFS0). Reading a container from offset 0 would take the
    /// hash table for a header.
    static func pfs0(in section: DecryptedSection) throws -> (container: PFS0, offset: Int) {
        let offset = section.header.pfs0Offset
        guard offset < UInt64(section.bytes.count) else {
            throw Error.notAPFS0(
                "its PFS0 offset \(offset) is past the end of the \(section.bytes.count)-byte section"
            )
        }
        let start = Int(offset)
        let container: PFS0
        do {
            container = try PFS0.read(reader: { relative, count in
                let begin = start + Int(relative)
                guard begin >= start, begin <= section.bytes.count else { return [] }
                let end = min(section.bytes.count, begin + count)
                return Array(section.bytes[begin..<end])
            }, fileSize: UInt64(section.bytes.count - start))
        } catch {
            throw Error.notAPFS0(error.localizedDescription)
        }
        return (container, start)
    }

    // MARK: - Verifying what a section holds

    /// The PFS0 inside a section, once it and every one of its data blocks have
    /// been checked.
    struct VerifiedPFS0 {
        var container: PFS0
        var dataOffset: Int
        var hashTableBytes: Int
        var blockSize: Int
        var blocksVerified: Int
        var bytesVerified: Int
    }

    /// Checks a decrypted PartitionFS section completely, then hands it back.
    ///
    /// A matching master hash proves the **hash table** is intact. It says nothing
    /// about the files: the hash table is what covers them, one SHA-256 per data
    /// block, and hactool checks those separately in
    /// `nca_section_check_hash_table`. Until they are checked, "the master hash
    /// matched" must never be reported as "the files are correct", so this is the
    /// call the extractor waits on before it writes anything.
    static func verifyPFS0(in section: DecryptedSection) throws -> VerifiedPFS0 {
        let h = section.header
        guard h.fsType == 1 else {
            throw Error.unsupported("The section holds \(h.fsTypeLabel), not the PartitionFS this reader opens.")
        }
        guard h.hashType == 2 else {
            throw Error.unsupported(
                "This section uses hash type \(h.hashType), and only HierarchicalSha256 (2) can be verified here, "
                    + "so its content cannot be proven correct. Nothing was written."
            )
        }
        guard h.masterHash.count == 0x20 else {
            throw Error.notAPFS0("its FS header carries no SHA-256 master hash")
        }

        let total = section.bytes.count

        guard let table = range(h.hashTableOffset, h.hashTableSize, within: total) else {
            throw Error.notAPFS0(
                "its hash table (0x\(String(h.hashTableOffset, radix: 16)) for "
                    + "0x\(String(h.hashTableSize, radix: 16)) bytes) lies outside the \(total)-byte section"
            )
        }
        // 1. The master hash covers the hash table.
        guard Array(SHA256.hash(data: Data(section.bytes[table]))) == h.masterHash else {
            throw Error.masterHashMismatch
        }

        // 4. The PFS0 region has to be inside the section, and its geometry sane.
        guard range(h.pfs0Offset, h.pfs0Size, within: total) != nil else {
            throw Error.notAPFS0(
                "its PFS0 (0x\(String(h.pfs0Offset, radix: 16)) for 0x\(String(h.pfs0Size, radix: 16)) bytes) "
                    + "lies outside the \(total)-byte section"
            )
        }
        guard h.blockSize >= 0x200, h.blockSize <= 0x10_0000, isPowerOfTwo(UInt64(h.blockSize)) else {
            throw Error.notAPFS0(
                "its block size is 0x\(String(h.blockSize, radix: 16)), which is not a usable power of two"
            )
        }
        guard h.pfs0Size > 0 else { throw Error.notAPFS0("its PFS0 is empty") }

        let blockSize = UInt64(h.blockSize)
        let blocks = (h.pfs0Size + blockSize - 1) / blockSize
        // 7. A hash table shorter than the data needs is rejected, not ignored.
        guard blocks * 0x20 <= h.hashTableSize else {
            throw Error.notAPFS0(
                "its hash table holds \(h.hashTableSize / 0x20) hash(es) for \(blocks) data block(s), so it is truncated"
            )
        }

        // 2 and 3. The container itself, and every entry inside it.
        let (container, pfs0Offset) = try pfs0(in: section)
        for entry in container.entries {
            guard entry.absoluteOffset <= h.pfs0Size, entry.size <= h.pfs0Size - entry.absoluteOffset else {
                throw Error.notAPFS0(
                    "the entry \(entry.name) (0x\(String(entry.absoluteOffset, radix: 16)) for "
                        + "0x\(String(entry.size, radix: 16)) bytes) lies outside the "
                        + "0x\(String(h.pfs0Size, radix: 16))-byte PFS0"
                )
            }
        }

        // 5 and 6. Each data block against its own hash, the last one short.
        var verified = 0
        var bytesVerified = 0
        for index in 0..<Int(blocks) {
            let start = h.pfs0Offset + UInt64(index) * blockSize
            let end = min(h.pfs0Offset + h.pfs0Size, start + blockSize)
            guard start < end, end <= UInt64(total) else {
                throw Error.notAPFS0("data block \(index + 1) lies outside the section")
            }
            let hashAt = table.lowerBound + index * 0x20
            guard hashAt + 0x20 <= table.upperBound else {
                throw Error.notAPFS0("its hash table is shorter than its data")
            }
            let digest = SHA256.hash(data: Data(section.bytes[Int(start)..<Int(end)]))
            guard Array(digest) == Array(section.bytes[hashAt..<(hashAt + 0x20)]) else {
                throw Error.blockHashMismatch(index: index, offset: start, blocks: Int(blocks))
            }
            verified += 1
            bytesVerified += Int(end - start)
        }

        return VerifiedPFS0(
            container: container,
            dataOffset: pfs0Offset,
            hashTableBytes: table.count,
            blockSize: h.blockSize,
            blocksVerified: verified,
            bytesVerified: bytesVerified
        )
    }

    /// `offset ..< offset+size`, or nil when it does not fit in `total` bytes.
    ///
    /// Written this way so a hostile or corrupt length cannot wrap around into a
    /// valid-looking range: `offset + size` is computed with overflow reporting.
    private static func range(_ offset: UInt64, _ size: UInt64, within total: Int) -> Range<Int>? {
        let end = offset.addingReportingOverflow(size)
        guard !end.overflow else { return nil }
        guard offset <= UInt64(total), end.partialValue <= UInt64(total) else { return nil }
        return Int(offset)..<Int(end.partialValue)
    }

    private static func isPowerOfTwo(_ value: UInt64) -> Bool {
        value > 0 && value & (value - 1) == 0
    }

    /// One PFS0 entry's bytes, from within the decrypted section.
    ///
    /// Both the offset and the size are bounded by the section's length *before*
    /// they are turned into `Int`, so a corrupt container claiming an 8-exabyte
    /// offset is refused rather than trapping the app on conversion.
    static func bytes(of entry: PFS0.Entry, in section: DecryptedSection, pfs0Offset: Int) throws -> [UInt8] {
        let limit = UInt64(section.bytes.count)
        guard entry.absoluteOffset <= limit, entry.size <= limit else {
            throw Error.notAPFS0(
                "the entry \(entry.name) (offset \(entry.absoluteOffset), size \(entry.size)) is not inside the "
                    + "\(section.bytes.count)-byte section"
            )
        }
        let start = pfs0Offset + Int(entry.absoluteOffset)
        let end = start + Int(entry.size)
        guard start <= section.bytes.count, end <= section.bytes.count, end >= start else {
            throw Error.notAPFS0("the entry \(entry.name) runs past the end of the section")
        }
        return Array(section.bytes[start..<end])
    }
}
