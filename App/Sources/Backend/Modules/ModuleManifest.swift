import Foundation

/// The index that says where each of the game's modules lives inside the reserved
/// `__TEXT,__dmcode` section.
///
/// **Why a manifest exists.** `MachOWriter` writes the game's code into space the linker
/// reserved, so nothing new can be declared to the loader: no load command, no section
/// header, no symbol. Upstream reads its modules from segments `gen_embed.py` declared
/// (`__dm<name>x0`, `__DM<name>W,__img`, `__dm<name>x1`); this project cannot declare any
/// of them, so the same information is written as bytes at the start of the section, and
/// `loader.c` finds it by reading the section rather than by naming a segment.
///
/// **The layout**, all little-endian, fixed-size records so a reader can validate before it
/// trusts a single offset:
///
///     header   32 bytes   magic, version, flags, module count, piece count, header size
///     module   72 bytes   name[16], build id[16], first piece, pieces, base, size,
///                         text end, patch offset        — repeated, in load order
///     piece    40 bytes   section[16], offset, length, flags   — repeated
///
/// Offsets and lengths are absolute positions inside `__dmcode`, so the loader never has to
/// reconstruct an address: a module image is the concatenation of its pieces, and every one
/// of them is checked against the section's real length before it is mapped.
enum ModuleManifest {

    static let magicText = "DMMODIDX"
    static let version: UInt32 = 1
    static let headerBytes = 32
    static let moduleRecordBytes = 72
    static let pieceRecordBytes = 40
    static let maxModules = 64
    static let maxPieces = 512
    /// `EmbedPlanner.page`: every module image starts on a whole page, which is what
    /// `vm_remap` and the executable mapping need.
    static let pageAlignment: UInt64 = 0x4000
    /// ARM64 instructions are four bytes, so a piece that is not a multiple of four has
    /// been written through the wrong offset.
    static let pieceAlignment: UInt64 = 4
    static let flagExecutable: UInt32 = 1
    static let nameBytes = 16
    static let buildIDBytes = 16

    struct Piece: Equatable {
        var section: String
        var offset: UInt64
        var length: UInt64
        var executable: Bool

        var end: UInt64 { offset &+ length }
    }

    struct Module: Equatable {
        var name: String
        var buildID: String
        var imageBase: UInt64
        var imageSize: UInt64
        var textEnd: UInt64
        var patchOffset: UInt64
        var pieces: [Piece]

        var isExecutable: Bool { pieces.contains { $0.executable } }
    }

    struct Image: Equatable {
        var modules: [Module]

        var names: [String] { modules.map(\.name) }

        func module(named name: String) -> Module? { modules.first { $0.name == name } }

        /// The bytes of one module, as the loader would assemble them: its pieces in order.
        func bytes(of module: Module, in section: [UInt8]) -> [UInt8] {
            var out: [UInt8] = []
            out.reserveCapacity(Int(module.imageSize))
            for piece in module.pieces {
                let start = Int(piece.offset)
                let stop = min(Int(piece.end), section.count)
                guard start < stop else { continue }
                out.append(contentsOf: section[start..<stop])
            }
            return out
        }
    }

    enum Failure: LocalizedError, Equatable {
        case tooShort(Int)
        case badMagic(String)
        case badVersion(UInt32)
        case badCounts(modules: Int, pieces: Int)
        case headerSizeMismatch(expected: Int, found: UInt32)
        case headerOutsideSection(expected: Int, section: UInt64)
        case emptyName(Int)
        case nameTooLong(Int)
        case duplicateName(String)
        case badBuildID(String)
        case pieceIndexOutOfRange(module: String, first: UInt32, count: UInt32, pieces: Int)
        case emptySection(module: String, piece: Int)
        case misalignedImage(name: String, base: UInt64)
        case misalignedPiece(module: String, section: String, offset: UInt64)
        case pieceOutsideSection(module: String, section: String, offset: UInt64, length: UInt64, sectionLength: UInt64)
        case overlappingPieces(String)
        case imageSizeMismatch(name: String, recorded: UInt64, pieces: UInt64)
        case imageOutsideSection(name: String, base: UInt64, size: UInt64, sectionLength: UInt64)
        case textAfterPatch(name: String, textEnd: UInt64, patchOffset: UInt64)
        case patchBeyondImage(name: String, patchOffset: UInt64, imageSize: UInt64)

        var errorDescription: String? {
            switch self {
            case .tooShort(let count):
                return "The module manifest is \(count) bytes, too short to hold its header."
            case .badMagic(let found):
                return "This is not a module manifest: it starts with \"\(found)\", not \"\(ModuleManifest.magicText)\"."
            case .badVersion(let found):
                return "The module manifest is version \(found); this build reads version \(ModuleManifest.version)."
            case .badCounts(let modules, let pieces):
                return "The module manifest claims \(modules) modules and \(pieces) pieces, beyond the \(ModuleManifest.maxModules) and \(ModuleManifest.maxPieces) a section can hold."
            case .headerSizeMismatch(let expected, let found):
                return "The module manifest's header is \(found) bytes; \(expected) is the size its own counts give."
            case .headerOutsideSection(let expected, let section):
                return "The module manifest's header takes \(expected) bytes of a \(section)-byte section."
            case .emptyName(let index):
                return "Module \(index) has no name."
            case .nameTooLong(let index):
                return "Module \(index)'s name fills all \(ModuleManifest.nameBytes) bytes, so it is not terminated."
            case .duplicateName(let name):
                return "Two modules are called \"\(name)\", so the loader could not tell them apart."
            case .badBuildID(let name):
                return "Module \"\(name)\" has no build ID of \(ModuleManifest.buildIDBytes) bytes."
            case .pieceIndexOutOfRange(let name, let first, let count, let pieces):
                return "Module \"\(name)\" says its pieces start at \(first) and there are \(count) of them, of \(pieces) in the manifest."
            case .emptySection(let name, let index):
                return "Module \"\(name)\" piece \(index) names no section."
            case .misalignedImage(let name, let base):
                return "Module \"\(name)\" starts at 0x\(String(base, radix: 16)), which is not a whole \(ModuleManifest.pageAlignment)-byte page."
            case .misalignedPiece(let name, let section, let offset):
                return "Module \"\(name)\"'s \(section) starts at 0x\(String(offset, radix: 16)), which is not a whole instruction."
            case .pieceOutsideSection(let name, let section, let offset, let length, let sectionLength):
                return "Module \"\(name)\"'s \(section) covers 0x\(String(offset, radix: 16)) to 0x\(String(offset &+ length, radix: 16)), past the section's \(sectionLength) bytes."
            case .overlappingPieces(let where_):
                return "Two pieces overlap at \(where_), so one module's bytes would be read as another's."
            case .imageSizeMismatch(let name, let recorded, let pieces):
                return "Module \"\(name)\" records \(recorded) bytes and its pieces add up to \(pieces)."
            case .imageOutsideSection(let name, let base, let size, let sectionLength):
                return "Module \"\(name)\" spans 0x\(String(base, radix: 16)) to 0x\(String(base &+ size, radix: 16)), past the section's \(sectionLength) bytes."
            case .textAfterPatch(let name, let textEnd, let patchOffset):
                return "Module \"\(name)\" ends its text at 0x\(String(textEnd, radix: 16)) and starts its patch area at 0x\(String(patchOffset, radix: 16)), before it."
            case .patchBeyondImage(let name, let patchOffset, let imageSize):
                return "Module \"\(name)\"'s patch area starts at 0x\(String(patchOffset, radix: 16)), past its \(imageSize)-byte image."
            }
        }
    }

    // MARK: - Writing

    static func write(_ image: Image) throws -> [UInt8] {
        let pieces = image.modules.reduce(0) { $0 + $1.pieces.count }
        _ = try validate(image, sectionLength: UInt64.max)
        guard image.modules.count <= maxModules, pieces <= maxPieces else {
            throw Failure.badCounts(modules: image.modules.count, pieces: pieces)
        }

        var out: [UInt8] = []
        out.reserveCapacity(headerBytes + image.modules.count * moduleRecordBytes + pieces * pieceRecordBytes)
        out.append(contentsOf: Array(magicText.utf8))
        append(UInt32(version), to: &out)
        append(UInt32(0), to: &out)
        append(UInt32(image.modules.count), to: &out)
        append(UInt32(pieces), to: &out)
        append(UInt32(headerBytes + image.modules.count * moduleRecordBytes + pieces * pieceRecordBytes), to: &out)
        append(UInt32(0), to: &out)

        var first = 0
        for module in image.modules {
            out.append(contentsOf: fixed(module.name, nameBytes))
            out.append(contentsOf: rawBuildID(module.buildID))
            append(UInt32(first), to: &out)
            append(UInt32(module.pieces.count), to: &out)
            append(module.imageBase, to: &out)
            append(module.imageSize, to: &out)
            append(module.textEnd, to: &out)
            append(module.patchOffset, to: &out)
            first += module.pieces.count
        }
        for module in image.modules {
            for piece in module.pieces {
                out.append(contentsOf: fixed(piece.section, nameBytes))
                append(piece.offset, to: &out)
                append(piece.length, to: &out)
                append(piece.executable ? flagExecutable : 0, to: &out)
                append(UInt32(0), to: &out)
            }
        }
        return out
    }

    // MARK: - Reading

    static func read(_ bytes: [UInt8], sectionLength: UInt64) throws -> Image {
        let section = min(sectionLength, UInt64(bytes.count))
        guard bytes.count >= headerBytes else { throw Failure.tooShort(bytes.count) }
        let magic = String(decoding: bytes[0..<8], as: UTF8.self)
        guard magic == magicText else { throw Failure.badMagic(magic) }
        let fileVersion = uint32(bytes, 8)
        guard fileVersion == version else { throw Failure.badVersion(fileVersion) }
        let moduleCount = Int(uint32(bytes, 16))
        let pieceCount = Int(uint32(bytes, 20))
        let declaredHeader = uint32(bytes, 24)
        guard moduleCount <= maxModules, pieceCount <= maxPieces else {
            throw Failure.badCounts(modules: moduleCount, pieces: pieceCount)
        }
        let expectedHeader = headerBytes + moduleCount * moduleRecordBytes + pieceCount * pieceRecordBytes
        guard Int(declaredHeader) == expectedHeader else {
            throw Failure.headerSizeMismatch(expected: expectedHeader, found: declaredHeader)
        }
        guard bytes.count >= expectedHeader, section >= UInt64(expectedHeader) else {
            throw Failure.headerOutsideSection(expected: expectedHeader, section: section)
        }

        var modules: [Module] = []
        modules.reserveCapacity(moduleCount)
        var seen = Set<String>()
        for index in 0..<moduleCount {
            let base = headerBytes + index * moduleRecordBytes
            let name = try name(bytes, at: base, index: index)
            guard seen.insert(name).inserted else { throw Failure.duplicateName(name) }
            let buildID = hex(bytes[(base + 16)..<(base + 32)])
            guard buildID.count == buildIDBytes * 2 else { throw Failure.badBuildID(name) }
            let firstPiece = uint32(bytes, base + 32)
            let pieces = Int(uint32(bytes, base + 36))
            guard Int(firstPiece) + pieces <= pieceCount else {
                throw Failure.pieceIndexOutOfRange(module: name, first: firstPiece, count: UInt32(pieces), pieces: pieceCount)
            }
            modules.append(Module(
                name: name,
                buildID: buildID,
                imageBase: uint64(bytes, base + 40),
                imageSize: uint64(bytes, base + 48),
                textEnd: uint64(bytes, base + 56),
                patchOffset: uint64(bytes, base + 64),
                pieces: []
            ))
            let pieceBase = headerBytes + moduleCount * moduleRecordBytes + Int(firstPiece) * pieceRecordBytes
            for offset in 0..<pieces {
                let at = pieceBase + offset * pieceRecordBytes
                let section0 = fixedString(bytes, at: at)
                guard !section0.isEmpty else { throw Failure.emptySection(module: name, index: offset) }
                modules[modules.count - 1].pieces.append(Piece(
                    section: section0,
                    offset: uint64(bytes, at + 16),
                    length: uint64(bytes, at + 24),
                    executable: uint32(bytes, at + 32) & flagExecutable != 0
                ))
            }
        }
        let image = Image(modules: modules)
        try validate(image, sectionLength: section)
        return image
    }

    // MARK: - Validation

    static func validate(_ image: Image, sectionLength: UInt64) throws {
        guard image.modules.count <= maxModules,
              image.modules.reduce(0, { $0 + $1.pieces.count }) <= maxPieces else {
            throw Failure.badCounts(
                modules: image.modules.count,
                pieces: image.modules.reduce(0) { $0 + $1.pieces.count }
            )
        }
        var ranges: [(low: UInt64, high: UInt64, owner: String)] = []
        for module in image.modules {
            guard !module.name.isEmpty else { throw Failure.emptyName(0) }
            guard module.name.utf8.count <= nameBytes else { throw Failure.nameTooLong(0) }
            guard module.buildID.count == buildIDBytes * 2 else { throw Failure.badBuildID(module.name) }
            guard module.imageBase % pageAlignment == 0 else {
                throw Failure.misalignedImage(name: module.name, base: module.imageBase)
            }
            let (imageEnd, overflow) = module.imageBase.addingReportingOverflow(module.imageSize)
            guard !overflow, imageEnd <= sectionLength else {
                throw Failure.imageOutsideSection(
                    name: module.name, base: module.imageBase,
                    size: module.imageSize, sectionLength: sectionLength
                )
            }
            guard module.textEnd <= module.patchOffset else {
                throw Failure.textAfterPatch(name: module.name, textEnd: module.textEnd, patchOffset: module.patchOffset)
            }
            guard module.patchOffset <= module.imageSize else {
                throw Failure.patchBeyondImage(name: module.name, patchOffset: module.patchOffset, imageSize: module.imageSize)
            }
            var total: UInt64 = 0
            for piece in module.pieces {
                guard !piece.section.isEmpty else { throw Failure.emptySection(module: module.name, index: 0) }
                guard piece.offset % pieceAlignment == 0 else {
                    throw Failure.misalignedPiece(module: module.name, section: piece.section, offset: piece.offset)
                }
                let (end, pieceOverflow) = piece.offset.addingReportingOverflow(piece.length)
                guard !pieceOverflow, end <= sectionLength else {
                    throw Failure.pieceOutsideSection(
                        module: module.name, section: piece.section,
                        offset: piece.offset, length: piece.length, sectionLength: sectionLength
                    )
                }
                if piece.length > 0 {
                    ranges.append((piece.offset, end, "\(module.name) \(piece.section)"))
                }
                let (next, sumOverflow) = total.addingReportingOverflow(piece.length)
                guard !sumOverflow else {
                    throw Failure.imageSizeMismatch(name: module.name, recorded: module.imageSize, pieces: UInt64.max)
                }
                total = next
            }
            guard total == module.imageSize else {
                throw Failure.imageSizeMismatch(name: module.name, recorded: module.imageSize, pieces: total)
            }
        }

        let ordered = ranges.sorted { $0.low < $1.low }
        for index in 1..<max(ordered.count, 1) where ordered.count > 1 {
            let previous = ordered[index - 1], current = ordered[index]
            guard current.low < previous.high else { continue }
            throw Failure.overlappingPieces("\(previous.owner) and \(current.owner), at 0x\(String(current.low, radix: 16))")
        }
    }

    // MARK: - Bytes

    private static func append(_ value: UInt32, to out: inout [UInt8]) {
        out.append(UInt8(truncatingIfNeeded: value))
        out.append(UInt8(truncatingIfNeeded: value >> 8))
        out.append(UInt8(truncatingIfNeeded: value >> 16))
        out.append(UInt8(truncatingIfNeeded: value >> 24))
    }

    private static func append(_ value: UInt64, to out: inout [UInt8]) {
        for shift in stride(from: 0, through: 56, by: 8) {
            out.append(UInt8(truncatingIfNeeded: value >> UInt64(shift)))
        }
    }

    private static func uint32(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        guard at + 4 <= bytes.count else { return 0 }
        return UInt32(bytes[at]) | UInt32(bytes[at + 1]) << 8 | UInt32(bytes[at + 2]) << 16 | UInt32(bytes[at + 3]) << 24
    }

    private static func uint64(_ bytes: [UInt8], _ at: Int) -> UInt64 {
        guard at + 8 <= bytes.count else { return 0 }
        var value: UInt64 = 0
        for index in 0..<8 {
            value |= UInt64(bytes[at + index]) << UInt64(8 * index)
        }
        return value
    }

    private static func fixed(_ text: String, _ count: Int) -> [UInt8] {
        var out = Array(text.utf8.prefix(count))
        if out.count < count { out.append(contentsOf: [UInt8](repeating: 0, count: count - out.count)) }
        return out
    }

    private static func fixedString(_ bytes: [UInt8], at: Int) -> String {
        guard at + nameBytes <= bytes.count else { return "" }
        let field = bytes[at..<(at + nameBytes)]
        let end = field.firstIndex(of: 0) ?? field.endIndex
        return String(decoding: field[field.startIndex..<end], as: UTF8.self)
    }

    private static func name(_ bytes: [UInt8], at: Int, index: Int) throws -> String {
        let text = fixedString(bytes, at: at)
        guard !text.isEmpty else { throw Failure.emptyName(index) }
        guard bytes[at..<(at + nameBytes)].contains(0) else { throw Failure.nameTooLong(index) }
        return text
    }

    private static func rawBuildID(_ hexText: String) -> [UInt8] {
        var out: [UInt8] = []
        var digits = Array(hexText.utf8)
        if digits.count > buildIDBytes * 2 { digits = Array(digits.prefix(buildIDBytes * 2)) }
        var index = 0
        while index + 1 < digits.count {
            let high = nibble(digits[index]), low = nibble(digits[index + 1])
            out.append(high << 4 | low)
            index += 2
        }
        while out.count < buildIDBytes { out.append(0) }
        return out
    }

    private static func nibble(_ character: UInt8) -> UInt8 {
        switch character {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return character - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return character - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return character - UInt8(ascii: "A") + 10
        default: return 0
        }
    }

    private static func hex(_ bytes: ArraySlice<UInt8>) -> String {
        let digits = Array("0123456789abcdef".utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count * 2)
        for byte in bytes {
            out.append(digits[Int(byte >> 4)])
            out.append(digits[Int(byte & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }
}
