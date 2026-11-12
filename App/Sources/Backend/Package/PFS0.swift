import Foundation

/// A PFS0 container: the layout of an NSP, of ExeFS, and of the Logo section.
///
/// Reading this needs no keys at all — it is plaintext. It turns "one 601 MB
/// file" into the list of NCAs, tickets and certificates it actually holds,
/// which is the first thing every later stage depends on.
struct PFS0 {

    struct Entry {
        var name: String
        var offset: UInt64      // relative to the start of the file data
        var size: UInt64
        var absoluteOffset: UInt64
        /// Why this entry cannot be read as a member of the container, or nil when
        /// its whole declared range lies inside it.
        ///
        /// A damaged or hostile header can claim any offset and size. An entry that
        /// says it is 4 GB long in a 600 MB file must never be allowed to become a
        /// read that walks past the end of the member — even if the file happens to
        /// have those bytes for the next member. Everything downstream checks this
        /// before touching the entry's range.
        var boundsProblem: String?
    }

    var entries: [Entry]
    /// Offset of the file data area within the container.
    var dataOffset: UInt64

    enum Error: LocalizedError {
        case notPFS0
        case truncated(String)
        case tooManyEntries(UInt32)

        var errorDescription: String? {
            switch self {
            case .notPFS0:
                return "This is not a PFS0 container (an NSP's header is missing)."
            case .truncated(let what):
                return "The PFS0 header is damaged: \(what)."
            case .tooManyEntries(let n):
                return "The PFS0 header claims \(n) entries, which no real package holds."
            }
        }
    }

    /// Parses the header and entry table. `reader` supplies bytes at an offset so
    /// this works on a file of any size without loading it.
    ///
    /// `fileSize` is the length of the container, when the caller knows it. Every
    /// entry is then checked against it, and an entry whose declared range does
    /// not fit is kept but marked with `boundsProblem` rather than dropped: the
    /// caller needs to report *which* member is broken, and one bad entry must not
    /// stop the others from being read. What matters is that nothing downstream
    /// can read that entry's range.
    static func read(reader: (UInt64, Int) throws -> [UInt8], fileSize: UInt64? = nil) throws -> PFS0 {
        let header = try reader(0, 0x10)
        guard header.count >= 0x10 else { throw Error.truncated("shorter than a PFS0 header") }
        guard header[0] == 0x50, header[1] == 0x46, header[2] == 0x53, header[3] == 0x30 else {
            throw Error.notPFS0
        }

        let entryCount = readU32(header, 4)
        let stringTableSize = readU32(header, 8)
        // A real package has a handful of entries; a corrupt header can claim
        // hundreds of millions, and allocating for that would be a denial of
        // service on the user's own device.
        guard entryCount <= 100_000 else { throw Error.tooManyEntries(entryCount) }
        // The name table is allocated from a length in the file, so a corrupt
        // header could ask for gigabytes on the user's own device. Real
        // containers have a table of a few hundred bytes.
        guard stringTableSize <= 0x0100_0000 else {
            throw Error.truncated("its name table claims \(stringTableSize) bytes")
        }

        let entryTableSize = Int(entryCount) * 0x18
        let table = try reader(0x10, entryTableSize + Int(stringTableSize))
        guard table.count >= entryTableSize + Int(stringTableSize) else {
            throw Error.truncated("its entry and name tables run past the end of the file")
        }

        let stringTable = Array(table[entryTableSize..<(entryTableSize + Int(stringTableSize))])
        let dataStart = UInt64(0x10 + entryTableSize + Int(stringTableSize))

        var entries: [Entry] = []
        entries.reserveCapacity(Int(entryCount))
        for i in 0..<Int(entryCount) {
            let base = i * 0x18
            let offset = readU64(table, base)
            let size = readU64(table, base + 8)
            let nameOffset = readU32(table, base + 0x10)

            guard Int(nameOffset) < stringTable.count else {
                throw Error.truncated("entry \(i)'s name lies outside the name table")
            }
            var name = ""
            var p = Int(nameOffset)
            while p < stringTable.count, stringTable[p] != 0 {
                name.append(Character(UnicodeScalar(stringTable[p])))
                p += 1
            }

            // The declared range, checked without ever wrapping. An NSP's offsets
            // are 64-bit fields straight out of the file, so both the addition and
            // the comparison have to survive absurd values.
            let start = dataStart.addingReportingOverflow(offset)
            var problem: String?
            if start.overflow {
                problem = "its offset \(offset) plus the \(dataStart)-byte table area overflows"
            } else if let fileSize {
                let end = start.partialValue.addingReportingOverflow(size)
                if end.overflow {
                    problem = "its offset and its \(size)-byte length overflow"
                } else if end.partialValue > fileSize {
                    problem = "it ends at \(end.partialValue) but the container is \(fileSize) bytes"
                }
            }
            entries.append(Entry(
                name: name,
                offset: offset,
                size: size,
                absoluteOffset: start.overflow ? dataStart : start.partialValue,
                boundsProblem: problem
            ))
        }

        return PFS0(entries: entries, dataOffset: dataStart)
    }

    // MARK: - Little-endian helpers

    static func readU32(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        guard at + 4 <= bytes.count else { return 0 }
        return UInt32(bytes[at])
            | UInt32(bytes[at + 1]) << 8
            | UInt32(bytes[at + 2]) << 16
            | UInt32(bytes[at + 3]) << 24
    }

    static func readU64(_ bytes: [UInt8], _ at: Int) -> UInt64 {
        guard at + 8 <= bytes.count else { return 0 }
        var value: UInt64 = 0
        for i in (0..<8).reversed() { value = (value << 8) | UInt64(bytes[at + i]) }
        return value
    }

    /// The names in a PFS0 container, used to classify an NSP's members.
    var summary: String {
        let ncas = entries.filter { $0.name.lowercased().hasSuffix(".nca") }.count
        let tickets = entries.filter { $0.name.lowercased().hasSuffix(".tik") }.count
        let certs = entries.filter { $0.name.lowercased().hasSuffix(".cert") }.count
        let other = entries.count - ncas - tickets - certs
        var parts = ["\(entries.count) file\(entries.count == 1 ? "" : "s")"]
        if ncas > 0 { parts.append("\(ncas) NCA") }
        if tickets > 0 { parts.append("\(tickets) ticket") }
        if certs > 0 { parts.append("\(certs) certificate") }
        if other > 0 { parts.append("\(other) other") }
        return parts.joined(separator: ", ")
    }
}
