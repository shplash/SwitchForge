import Foundation

/// A Mach-O executable's header, load commands and segments, parsed and checked.
///
/// This is the piece of the executable-generation design that can be proven
/// without a device: the *structure*. It answers the questions the design has to
/// answer before any byte is appended —
///
/// - does this executable parse at all, and do its load commands add up?
/// - how much room is left in the header for another command?
/// - where does each segment and section live, in the file and in memory?
/// - does anything overlap anything else?
/// - is a section's own `segname` the name of the segment that holds it?
/// - where is the code signature, and does the layout keep it intact?
///
/// What it does **not** answer is whether iOS will load an executable whose load
/// commands were written after linking. That needs a device. See
/// `docs/executable-generation.md`.
///
/// The layout rules are Apple's, from `EXTERNAL_HEADERS/mach-o/loader.h` and
/// `nlist.h` in `apple-oss-distributions/xnu`, and `getsectiondata`'s own
/// semantics: a section is found by the exact pair (segment name, section name).
/// Each name is a `char[16]` field holding at most 16 bytes. A name of exactly 16
/// fills the field and so has no terminator, which is legal and is what dyld
/// compares — the Swift linker emits `__swift5_typeref`, exactly 16 characters,
/// into every Swift app, so refusing that length would refuse real executables.
enum MachO {

    static let headerSize = 0x20
    static let segmentCommand: UInt32 = 0x19
    static let codeSignatureCommand: UInt32 = 0x1D
    static let symtabCommand: UInt32 = 0x2
    static let dysymtabCommand: UInt32 = 0xB
    static let loadDylibCommand: UInt32 = 0xC
    static let idDylibCommand: UInt32 = 0xD
    static let uuidCommand: UInt32 = 0x1B
    static let segmentSplitInfoCommand: UInt32 = 0x1E
    static let dyldInfoCommand: UInt32 = 0x22
    static let functionStartsCommand: UInt32 = 0x26
    static let dataInCodeCommand: UInt32 = 0x29
    static let twoLevelHintsCommand: UInt32 = 0x2A
    static let dylibCodeSignDrsCommand: UInt32 = 0x2B
    static let linkerOptimizationHintCommand: UInt32 = 0x2E
    static let buildVersionCommand: UInt32 = 0x32
    static let atomInfoCommand: UInt32 = 0x36
    static let dyldInfoOnlyCommand: UInt32 = 0x8000_0022
    static let mainCommand: UInt32 = 0x8000_0028
    static let dyldExportsTrieCommand: UInt32 = 0x8000_0033
    static let dyldChainedFixupsCommand: UInt32 = 0x8000_0034

    /// `LC_SEGMENT_64` up to and including `nsects`: the per-section records follow.
    static let segmentCommandHeaderSize = 0x48
    static let sectionRecordSize = 0x50

    static let magic64: UInt32 = 0xFEED_FACF
    static let cpuTypeARM64: UInt32 = 0x0100_000C
    static let fileTypeExecute: UInt32 = 0x2
    /// `MH_DYLIB`. An app's main binary is never this, but the executable of an app that a
    /// sideloading tool runs as a library is: the tool takes the app apart and loads its main
    /// binary into its own process. `Bundle.main.executableURL` then points at a dylib, which
    /// is neither launchable nor a template the game's code can be placed in.
    static let fileTypeDylib: UInt32 = 0x6
    static let noReexportedDylibsFlag: UInt32 = 0x0010_0000
    static let pieFlag: UInt32 = 0x0020_0000

    /// The name fields are `char[16]`: a name may be up to 16 bytes, and one that
    /// fills the field simply has no terminator. It is still matchable, because
    /// dyld compares the field, not a C string.
    static let maxNameBytes = 16

    /// A segment's file offset and address are page aligned. The page size differs
    /// between platforms (16 KB on Apple silicon iOS); this is the weaker check the
    /// format itself makes, and `checkGameSectionLayout` makes the stronger one.
    static let pageAlignment: UInt64 = 0x1000
    /// What `loader.c` demands of an embedded game section: 16 KB, everywhere.
    static let gameSectionAlignment: UInt64 = 0x4000

    // Section type, in the low byte of `flags`.
    static let sectionTypeMask: UInt32 = 0xFF
    static let zerofillTypes: Set<UInt32> = [0x1, 0xC, 0x12]   // S_ZEROFILL, S_GB_ZEROFILL, S_THREAD_LOCAL_ZEROFILL
    static let attributePureInstructions: UInt32 = 0x8000_0000

    // MARK: - What was parsed

    struct Section {
        var name: String
        /// The `segname` written in the section record. It must be the name of the
        /// segment command that contains this record.
        var segmentName: String
        var address: UInt64
        var size: UInt64
        /// File offset of the section's bytes. Meaningless for a zerofill section.
        var offset: UInt64
        /// log2 of the required alignment.
        var align: UInt32
        var flags: UInt32

        var type: UInt32 { flags & MachO.sectionTypeMask }
        var isZeroFill: Bool { MachO.zerofillTypes.contains(type) }
        var holdsInstructions: Bool { flags & MachO.attributePureInstructions != 0 }
        /// The alignment the section asks for, or nil when the field is not usable.
        var alignment: UInt64? {
            guard align < 31 else { return nil }
            return UInt64(1) << UInt64(align)
        }
        var end: UInt64 { address &+ size }
        var fileEnd: UInt64 { offset &+ size }
    }

    struct Segment {
        var name: String
        var vmAddress: UInt64
        var vmSize: UInt64
        var fileOffset: UInt64
        var fileSize: UInt64
        var maxProtection: UInt32
        var initialProtection: UInt32
        var flags: UInt32
        var sections: [Section]

        var vmEnd: UInt64 { vmAddress &+ vmSize }
        var fileEnd: UInt64 { fileOffset &+ fileSize }
        var isExecutable: Bool { initialProtection & 0x4 != 0 }
        var isWritable: Bool { initialProtection & 0x2 != 0 }
    }

    struct LoadCommand {
        var command: UInt32
        var size: UInt32
        /// Where the command starts, relative to the beginning of the file.
        var offset: Int
    }

    struct Image {
        var cpuType: UInt32
        var cpuSubtype: UInt32
        var fileType: UInt32
        var ncmds: UInt32
        var sizeofcmds: UInt32
        var flags: UInt32
        var commands: [LoadCommand]
        var segments: [Segment]
        var codeSignature: (dataOffset: UInt64, dataSize: UInt64)?

        /// The end of the load commands: where the header stops and content may begin.
        var commandEnd: UInt64 { UInt64(MachO.headerSize) + UInt64(sizeofcmds) }

        var sections: [Section] { segments.flatMap { $0.sections } }

        /// How many more bytes of load commands fit before the first content byte.
        ///
        /// A template that wants to have a segment appended needs this to be large
        /// enough for the new `LC_SEGMENT_64` and its `section_64` records, so the
        /// appending code can check before it writes rather than corrupt a header.
        var spareCommandBytes: UInt64 {
            guard let first = firstContentOffset, first > commandEnd else { return 0 }
            return first - commandEnd
        }

        /// Where the first byte of real content is: the lowest file offset of any
        /// section that has file content.
        var firstContentOffset: UInt64? {
            sections.filter { !$0.isZeroFill && $0.size > 0 }.map { $0.offset }.min()
        }

        /// The segment that holds the header, which is the one starting at offset 0.
        var headerSegment: Segment? { segments.first { $0.fileOffset == 0 } }

        /// A section by the exact pair `getsectiondata` matches.
        func section(_ segment: String, _ name: String) -> Section? {
            sections.first { $0.segmentName == segment && $0.name == name }
        }
    }

    // MARK: - Errors

    enum Error: LocalizedError {
        case tooShort(Int)
        case badMagic(UInt32)
        case unsupportedCPUType(UInt32)
        case notAnExecutable(UInt32)
        case commandsOverrunFile(needed: UInt64, have: UInt64)
        case commandTooSmall(index: Int, size: UInt32)
        case commandNotAligned(index: Int, size: UInt32)
        case commandOverrunsCommands(index: Int, end: Int, limit: Int)
        case commandCountMismatch(declared: UInt32, found: Int)
        case segmentNameTooLong(String)
        case sectionNameTooLong(String)
        case segmentOutsideFile(String, end: UInt64, fileLength: UInt64)
        case segmentMisaligned(String, UInt64)
        case segmentsOverlapInFile(String, UInt64, String, UInt64)
        case segmentsOverlapInMemory(String, UInt64, String, UInt64)
        /// dyld's own rule, in `validSemanticsSegments`: a segment whose `fileoff` is
        /// below the one listed before it is refused outright.
        case segmentFileOrderOutOfOrder(String, UInt64, String, UInt64)
        /// The same rule for addresses, in the same loop.
        case segmentAddressOrderOutOfOrder(String, UInt64, String, UInt64)
        case sectionSegmentMismatch(section: String, says: String, holds: String)
        case sectionOutsideSegment(String, String)
        case sectionOutsideSegmentFile(String, String)
        case sectionMisaligned(String, UInt64, UInt64)
        case sectionHasNoAlignment(String)
        case codeSignatureOutsideFile(dataOffset: UInt64, dataSize: UInt64, fileLength: UInt64)
        case codeSignatureOverlapsContent(dataOffset: UInt64)
        case gameSectionMisaligned(String, UInt64)
        case gameSectionInWrongSegment(section: String, segment: String, executable: Bool)
        case missingGameSection(String)

        var errorDescription: String? {
            switch self {
            case .tooShort(let n):
                return "The file is \(n) bytes, shorter than a Mach-O header."
            case .badMagic(let magic):
                return "Not a 64-bit Mach-O: the header magic is 0x\(String(magic, radix: 16))."
            case .unsupportedCPUType(let type):
                return "This executable is for CPU type 0x\(String(type, radix: 16)), not arm64."
            case .notAnExecutable(let type):
                let what = "This Mach-O is \(MachO.fileTypeName(type)), not MH_EXECUTE, so it is not a program "
                    + "that can be launched."
                guard type == MachO.fileTypeDylib else {
                    return what + " A template has to be MH_EXECUTE."
                }
                return what + " A sideloading tool that runs an app as a library — LiveContainer and the other "
                    + "dylib-converting installers — turns the app's own executable into one, and this copy of "
                    + "the app was installed that way, so there is no executable here to write the game's code "
                    + "into. Install SwitchForge as an ordinary app to get one."
            case .commandsOverrunFile(let needed, let have):
                return "The load commands need \(needed) bytes and the file is \(have)."
            case .commandTooSmall(let index, let size):
                return "Load command \(index) says it is \(size) bytes; the smallest command is 8."
            case .commandNotAligned(let index, let size):
                return "Load command \(index) is \(size) bytes, which is not a multiple of 8."
            case .commandOverrunsCommands(let index, let end, let limit):
                return "Load command \(index) ends at \(end) but the commands end at \(limit)."
            case .commandCountMismatch(let declared, let found):
                return "The header says \(declared) load command(s); \(found) were read."
            case .segmentNameTooLong(let name):
                return "The segment name \"\(name)\" is longer than the 16 bytes the field holds."
            case .sectionNameTooLong(let name):
                return "The section name \"\(name)\" is longer than the 16 bytes the field holds."
            case .segmentOutsideFile(let name, let end, let fileLength):
                return "Segment \(name) ends at file offset \(end) but the file is \(fileLength) bytes."
            case .segmentMisaligned(let name, let offset):
                return "Segment \(name) starts at file offset \(offset), which is not page aligned."
            case .segmentsOverlapInFile(let a, let end, let b, let start):
                return "Segments \(a) and \(b) overlap in the file: \(a) ends at \(end) and \(b) starts at \(start)."
            case .segmentsOverlapInMemory(let a, let end, let b, let start):
                return "Segments \(a) and \(b) overlap in memory: \(a) ends at 0x\(String(end, radix: 16)) and \(b) "
                    + "starts at 0x\(String(start, radix: 16))."
            case .segmentFileOrderOutOfOrder(let a, let aOffset, let b, let bOffset):
                return "The load commands list \(a) at file offset \(aOffset) and then \(b) at \(bOffset), which "
                    + "is lower. dyld refuses this with \"segment '\(a)' file offset out of order\": a Mach-O's "
                    + "segments must appear in the load commands in the same order as their bytes in the file."
            case .segmentAddressOrderOutOfOrder(let a, let aAddress, let b, let bAddress):
                return "The load commands list \(a) at address 0x\(String(aAddress, radix: 16)) and then \(b) at "
                    + "0x\(String(bAddress, radix: 16)), which is lower. dyld refuses this with \"segment '\(b)' "
                    + "vm address out of order\": a Mach-O's segments must appear in the load commands in the same "
                    + "order as their addresses."
            case .sectionSegmentMismatch(let section, let says, let holds):
                return "The section \"\(section)\" says its segment is \"\(says)\" but it is listed under "
                    + "\"\(holds)\". A Mach-O section's segname must be its containing segment's name."
            case .sectionOutsideSegment(let section, let segment):
                return "The section \(section) does not lie inside segment \(segment)'s memory range."
            case .sectionOutsideSegmentFile(let section, let segment):
                return "The section \(section) does not lie inside segment \(segment)'s file range."
            case .sectionMisaligned(let section, let address, let alignment):
                return "The section \(section) is at 0x\(String(address, radix: 16)), which is not a multiple of "
                    + "its own alignment \(alignment)."
            case .sectionHasNoAlignment(let section):
                return "The section \(section) has an alignment field that cannot describe one."
            case .codeSignatureOutsideFile(let dataOffset, let dataSize, let fileLength):
                return "The code signature is at \(dataOffset) for \(dataSize) bytes but the file is \(fileLength)."
            case .codeSignatureOverlapsContent(let dataOffset):
                return "The code signature at \(dataOffset) overlaps section content, so appending before it would "
                    + "invalidate it."
            case .gameSectionMisaligned(let section, let address):
                return "The embedded game section \(section) is at 0x\(String(address, radix: 16)), and "
                    + "loader.c requires 16 KB alignment."
            case .gameSectionInWrongSegment(let section, let segment, let executable):
                return "The embedded game section \(section) is in \(segment), which is "
                    + (executable ? "executable" : "not executable")
                    + ", and that is the wrong kind of segment for it."
            case .missingGameSection(let section):
                return "The executable has no section \(section), so the game's code is not in it."
            }
        }
    }

    // MARK: - Parsing

    /// Parses the header and every load command.
    ///
    /// `fileLength` is the length of the whole file. It is needed because a load
    /// command describes content far past the commands themselves, and a truncated
    /// file is exactly the kind of damage this has to catch.
    static func parse(_ bytes: [UInt8], fileLength: UInt64) throws -> Image {
        guard bytes.count >= headerSize else { throw Error.tooShort(bytes.count) }
        let magic = readU32(bytes, 0)
        guard magic == magic64 else { throw Error.badMagic(magic) }

        let cpuType = readU32(bytes, 4)
        let cpuSubtype = readU32(bytes, 8)
        let fileType = readU32(bytes, 12)
        let ncmds = readU32(bytes, 16)
        let sizeofcmds = readU32(bytes, 20)
        let flags = readU32(bytes, 24)

        guard cpuType == cpuTypeARM64 else { throw Error.unsupportedCPUType(cpuType) }
        guard fileType == fileTypeExecute else { throw Error.notAnExecutable(fileType) }

        let commandEnd = UInt64(headerSize) + UInt64(sizeofcmds)
        guard commandEnd <= fileLength else {
            throw Error.commandsOverrunFile(needed: commandEnd, have: fileLength)
        }
        guard UInt64(bytes.count) >= commandEnd else { throw Error.tooShort(bytes.count) }

        var commands: [LoadCommand] = []
        var segments: [Segment] = []
        var codeSignature: (dataOffset: UInt64, dataSize: UInt64)?

        var cursor = headerSize
        let limit = Int(commandEnd)
        while cursor < limit {
            guard cursor + 8 <= limit else {
                throw Error.commandOverrunsCommands(index: commands.count, end: cursor + 8, limit: limit)
            }
            let command = readU32(bytes, cursor)
            let size = readU32(bytes, cursor + 4)
            guard size >= 8 else { throw Error.commandTooSmall(index: commands.count, size: size) }
            guard size % 8 == 0 else { throw Error.commandNotAligned(index: commands.count, size: size) }
            guard cursor + Int(size) <= limit else {
                throw Error.commandOverrunsCommands(
                    index: commands.count, end: cursor + Int(size), limit: limit
                )
            }
            commands.append(LoadCommand(command: command, size: size, offset: cursor))

            if command == segmentCommand {
                segments.append(try parseSegment(bytes, at: cursor, size: Int(size)))
            } else if command == codeSignatureCommand {
                guard size >= 16 else {
                    throw Error.commandTooSmall(index: commands.count - 1, size: size)
                }
                codeSignature = (
                    readU32(bytes, cursor + 8).u64,
                    readU32(bytes, cursor + 12).u64
                )
            }

            cursor += Int(size)
        }
        guard commands.count == Int(ncmds) else {
            throw Error.commandCountMismatch(declared: ncmds, found: commands.count)
        }

        return Image(
            cpuType: cpuType,
            cpuSubtype: cpuSubtype,
            fileType: fileType,
            ncmds: ncmds,
            sizeofcmds: sizeofcmds,
            flags: flags,
            commands: commands,
            segments: segments,
            codeSignature: codeSignature
        )
    }

    private static func parseSegment(_ bytes: [UInt8], at base: Int, size: Int) throws -> Segment {
        guard size >= segmentCommandHeaderSize else {
            throw Error.commandTooSmall(index: 0, size: UInt32(size))
        }
        let segmentName = try readName(bytes, base + 8)
        let vmAddress = readU64(bytes, base + 0x18)
        let vmSize = readU64(bytes, base + 0x20)
        let fileOffset = readU64(bytes, base + 0x28)
        let fileSize = readU64(bytes, base + 0x30)
        let maxProtection = readU32(bytes, base + 0x38)
        let initialProtection = readU32(bytes, base + 0x3C)
        let nsects = Int(readU32(bytes, base + 0x40))
        let segmentFlags = readU32(bytes, base + 0x44)

        let needed = segmentCommandHeaderSize + nsects * sectionRecordSize
        guard size >= needed else { throw Error.commandTooSmall(index: 0, size: UInt32(size)) }

        var sections: [Section] = []
        sections.reserveCapacity(nsects)
        for index in 0..<nsects {
            let at = base + segmentCommandHeaderSize + index * sectionRecordSize
            sections.append(Section(
                name: try readName(bytes, at),
                segmentName: try readName(bytes, at + 16),
                address: readU64(bytes, at + 0x20),
                size: readU64(bytes, at + 0x28),
                offset: readU32(bytes, at + 0x30).u64,
                align: readU32(bytes, at + 0x34),
                flags: readU32(bytes, at + 0x40)
            ))
        }

        return Segment(
            name: segmentName,
            vmAddress: vmAddress,
            vmSize: vmSize,
            fileOffset: fileOffset,
            fileSize: fileSize,
            maxProtection: maxProtection,
            initialProtection: initialProtection,
            flags: segmentFlags,
            sections: sections
        )
    }

    /// A 16-byte `char[]` field, read up to its terminator.
    private static func readName(_ bytes: [UInt8], _ at: Int) throws -> String {
        guard at + maxNameBytes <= bytes.count else { throw Error.tooShort(bytes.count) }
        var end = at
        while end < at + maxNameBytes, bytes[end] != 0 { end += 1 }
        let raw = Array(bytes[at..<end])
        guard let text = String(bytes: raw, encoding: .utf8) else {
            throw Error.sectionNameTooLong("<not UTF-8>")
        }
        return text
    }

    // MARK: - Checking

    /// Checks everything that can be checked without running the executable.
    ///
    /// This is the independent check the design needs: after any byte is appended
    /// or any command written, the result is parsed again from scratch and put
    /// through all of this.
    static func validate(_ image: Image, fileLength: UInt64) throws {
        for segment in image.segments {
            guard segment.name.utf8.count <= maxNameBytes else {
                throw Error.segmentNameTooLong(segment.name)
            }
            guard segment.fileOffset % pageAlignment == 0 else {
                throw Error.segmentMisaligned(segment.name, segment.fileOffset)
            }
            // __PAGEZERO has no file content at all, which is how the first page is
            // made unreadable.
            guard segment.fileSize == 0 || segment.fileEnd <= fileLength else {
                throw Error.segmentOutsideFile(segment.name, end: segment.fileEnd, fileLength: fileLength)
            }

            for section in segment.sections {
                guard section.name.utf8.count <= maxNameBytes else {
                    throw Error.sectionNameTooLong(section.name)
                }
                // The rule the design got wrong once: a section's segname is the
                // name of the segment that holds it, not a label it chooses.
                guard section.segmentName == segment.name else {
                    throw Error.sectionSegmentMismatch(
                        section: section.name, says: section.segmentName, holds: segment.name
                    )
                }
                guard let alignment = section.alignment else {
                    throw Error.sectionHasNoAlignment(section.name)
                }
                guard section.address % alignment == 0 else {
                    throw Error.sectionMisaligned(section.name, section.address, alignment)
                }
                guard section.address >= segment.vmAddress,
                      section.end <= segment.vmEnd else {
                    throw Error.sectionOutsideSegment(section.name, segment.name)
                }
                if section.isZeroFill || section.size == 0 { continue }
                guard section.offset % alignment == 0 else {
                    throw Error.sectionMisaligned(section.name, section.offset, alignment)
                }
                guard section.offset >= segment.fileOffset,
                      section.fileEnd <= segment.fileEnd else {
                    throw Error.sectionOutsideSegmentFile(section.name, segment.name)
                }
            }
        }

        try checkSegmentsDoNotOverlap(image)
        try checkSegmentOrder(image)
        try checkCodeSignature(image)
    }

    private static func checkSegmentsDoNotOverlap(_ image: Image) throws {
        let inFile = image.segments.filter { $0.fileSize > 0 }.sorted { $0.fileOffset < $1.fileOffset }
        for (a, b) in zip(inFile, inFile.dropFirst()) where a.fileEnd > b.fileOffset {
            throw Error.segmentsOverlapInFile(a.name, a.fileEnd, b.name, b.fileOffset)
        }
        // __PAGEZERO is deliberately unmapped-but-reserved, so it takes part in the
        // memory ordering like any other segment; nothing may sit inside it.
        let inMemory = image.segments.sorted { $0.vmAddress < $1.vmAddress }
        for (a, b) in zip(inMemory, inMemory.dropFirst()) where a.vmEnd > b.vmAddress {
            throw Error.segmentsOverlapInMemory(a.name, a.vmEnd, b.name, b.vmAddress)
        }
    }

    /// The order dyld requires: the load commands must list segments in the same
    /// order as their bytes in the file, and in the same order as their addresses.
    ///
    /// **This is a rule `codesign` does not check, and this project had none.**
    /// `dyld3::UnsafeHeader::validSemanticsSegments` walks the segment commands in
    /// order and compares each one with the one before it:
    ///
    ///     if ( (b.file.start < a.file.start) && (b.file.start != b.file.end) )
    ///         return Error("segment '%s' file offset out of order", a.name.c_str());
    ///     if ( b.vm.start < a.vm.start )
    ///         return Error("segment '%s' vm address out of order", b.name.c_str());
    ///
    /// Note which segment each message names: the file-offset refusal names `a`, the
    /// **earlier** one, and the address refusal names `b`, the later one. So
    /// `segment '__LINKEDIT' file offset out of order` means a segment listed *after*
    /// `__LINKEDIT` sits at a lower file offset.
    ///
    /// Overlap alone does not catch it: a gap between the ranges is legal, being out of
    /// order is not. That is why this is a check of its own rather than part of
    /// `checkSegmentsDoNotOverlap`.
    ///
    /// An empty file range is exempt as the later segment, which is how `__PAGEZERO`
    /// survives at offset 0. The address comparison has no such exemption, so a segment
    /// moved above another has to be moved in both.
    private static func checkSegmentOrder(_ image: Image) throws {
        guard image.segments.count > 1 else { return }
        for (a, b) in zip(image.segments, image.segments.dropFirst()) {
            if b.fileSize != 0, b.fileOffset < a.fileOffset {
                throw Error.segmentFileOrderOutOfOrder(a.name, a.fileOffset, b.name, b.fileOffset)
            }
            if b.vmAddress < a.vmAddress {
                throw Error.segmentAddressOrderOutOfOrder(a.name, a.vmAddress, b.name, b.vmAddress)
            }
        }
    }

    /// A code signature that overlaps a section cannot survive content being
    /// written over it, which is exactly what appending into a reserved region in
    /// `__TEXT` would do if the signature were placed there.
    private static func checkCodeSignature(_ image: Image) throws {
        guard let signature = image.codeSignature, signature.dataSize > 0 else { return }
        let end = signature.dataOffset.addingReportingOverflow(signature.dataSize)
        guard !end.overflow else {
            throw Error.codeSignatureOverlapsContent(dataOffset: signature.dataOffset)
        }
        for section in image.sections where !section.isZeroFill && section.size > 0 {
            if section.offset < end.partialValue && signature.dataOffset < section.fileEnd {
                throw Error.codeSignatureOverlapsContent(dataOffset: signature.dataOffset)
            }
        }
    }

    static func checkCodeSignatureInsideFile(_ image: Image, fileLength: UInt64) throws {
        guard let signature = image.codeSignature, signature.dataSize > 0 else { return }
        let end = signature.dataOffset.addingReportingOverflow(signature.dataSize)
        guard !end.overflow, end.partialValue <= fileLength else {
            throw Error.codeSignatureOutsideFile(
                dataOffset: signature.dataOffset, dataSize: signature.dataSize, fileLength: fileLength
            )
        }
    }

    // MARK: - What loader.c demands of the game's sections

    /// Checks the sections upstream's `loader.c` will look for.
    ///
    /// `loader.c` calls `getsectiondata` for `__TEXT,__dm<name>x0`,
    /// `__TEXT,__dm<name>x1` and, when there is a back patch area,
    /// `__TEXT,__dm<name>x2`, and for `__DM<name>W,__img`. It then requires every
    /// piece to be 16 KB aligned in both size and address, so the whole module
    /// image can be rebuilt by `vm_remap`. The code sections must be in an
    /// executable segment and `__img` in a read/write one, which is why the text
    /// sections cannot share a segment with `__img`.
    static func checkGameSectionLayout(
        _ image: Image,
        textSections: [String],
        writableSegment: String,
        writableSection: String = "__img"
    ) throws {
        for name in textSections {
            guard let section = image.section("__TEXT", name) else {
                throw Error.missingGameSection("__TEXT,\(name)")
            }
            try checkGameSection(section, executable: true)
        }
        guard let image_ = image.section(writableSegment, writableSection) else {
            throw Error.missingGameSection("\(writableSegment),\(writableSection)")
        }
        try checkGameSection(image_, executable: false)
    }

    private static func checkGameSection(_ section: Section, executable: Bool) throws {
        guard section.address % gameSectionAlignment == 0 else {
            throw Error.gameSectionMisaligned(section.name, section.address)
        }
        let inExecutable = section.segmentName == "__TEXT" || section.holdsInstructions
        guard inExecutable == executable else {
            throw Error.gameSectionInWrongSegment(
                section: section.name, segment: section.segmentName, executable: executable
            )
        }
    }

    // MARK: - What kind of file is this

    /// What a Mach-O header's `filetype` field calls itself.
    ///
    /// A refusal that says "file type 6" tells nobody anything, and the number matters here: an
    /// install that runs the app as a library hands out `MH_DYLIB` instead of `MH_EXECUTE`, and
    /// that one word is the whole diagnosis.
    static func fileTypeName(_ type: UInt32) -> String {
        switch type {
        case 0x1: return "MH_OBJECT"
        case 0x2: return "MH_EXECUTE"
        case 0x3: return "MH_FVMLIB"
        case 0x4: return "MH_CORE"
        case 0x5: return "MH_PRELOAD"
        case 0x6: return "MH_DYLIB"
        case 0x7: return "MH_DYLINKER"
        case 0x8: return "MH_BUNDLE"
        case 0x9: return "MH_DYLIB_STUB"
        case 0xA: return "MH_DSYM"
        case 0xB: return "MH_KEXT_BUNDLE"
        case 0xC: return "MH_FILESET"
        default: return "file type \(type)"
        }
    }

    /// The `filetype` field of a header already in memory, or nil when it is not a 64-bit Mach-O.
    ///
    /// This reads the header and nothing else: no load commands, no validation. A caller that
    /// only needs to say what kind of file it is looking at should not have to parse it first,
    /// and must still get an answer when the parse would refuse it.
    static func headerFileType(_ bytes: [UInt8]) -> UInt32? {
        guard bytes.count >= headerSize, readU32(bytes, 0) == magic64 else { return nil }
        return readU32(bytes, 12)
    }

    /// The `filetype` field of a file's header, read from its first 32 bytes.
    static func fileType(ofFileAt url: URL) -> UInt32? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: headerSize) else { return nil }
        return headerFileType([UInt8](header))
    }

    /// Whether a header's load commands hold `LC_MAIN`, the entry point a linker writes for a
    /// program and not for a library.
    ///
    /// **This is the question that separates a launchable file from one that merely has the
    /// wrong header type.** An install that runs an app as a library takes the app's
    /// `MH_EXECUTE` and turns it into `MH_DYLIB` — one field in the header — so the file still
    /// holds its `LC_MAIN`, its `__TEXT` and its reservation. `LC_MAIN` is what an executable
    /// has and a real dylib does not, so its presence is evidence the bytes are a program's.
    /// It is not proof that iOS will launch the result, and nothing here claims it is.
    static func hasMainEntry(_ bytes: [UInt8]) -> Bool {
        guard bytes.count >= headerSize, readU32(bytes, 0) == magic64 else { return false }
        let ncmds = Int(readU32(bytes, 16))
        let sizeofcmds = Int(readU32(bytes, 20))
        guard sizeofcmds > 0 else { return false }
        let limit = min(bytes.count, headerSize + sizeofcmds)
        var cursor = headerSize
        var seen = 0
        while cursor + 8 <= limit, seen < ncmds {
            let command = readU32(bytes, cursor)
            let size = Int(readU32(bytes, cursor + 4))
            if command == mainCommand { return true }
            guard size >= 8 else { return false }
            cursor += size
            seen += 1
        }
        return false
    }

    /// Whether a dylibified app still carries mutations made by a container loader.
    ///
    /// Changing only `MH_DYLIB` back to `MH_EXECUTE` is not a recovery: LiveContainer
    /// also changes `__PAGEZERO`, flags, and load commands. An executable with the
    /// loader's `LC_ID_DYLIB` or injected TweakLoader dependency is malformed for a
    /// normal app launch, so it must not become an exported IPA.
    static func hasSideloadPatchBeyondFileType(_ bytes: [UInt8]) -> Bool {
        guard bytes.count >= headerSize, readU32(bytes, 0) == magic64 else { return true }
        let ncmds = Int(readU32(bytes, 16))
        let sizeofcmds = Int(readU32(bytes, 20))
        guard ncmds > 0, sizeofcmds >= 8,
              headerSize + sizeofcmds <= bytes.count else { return true }

        let flags = readU32(bytes, 24)
        var cursor = headerSize
        for _ in 0..<ncmds {
            guard cursor + 8 <= headerSize + sizeofcmds else { return true }
            let command = readU32(bytes, cursor)
            let size = Int(readU32(bytes, cursor + 4))
            guard size >= 8, cursor + size <= headerSize + sizeofcmds else { return true }

            if command == idDylibCommand {
                return true
            }
            if command == loadDylibCommand {
                let nameOffset = Int(readU32(bytes, cursor + 8))
                guard nameOffset >= 8, nameOffset < size else { return true }
                let start = cursor + nameOffset
                let commandEnd = cursor + size
                let nameBytes = bytes[start..<commandEnd]
                let end = nameBytes.firstIndex(of: 0) ?? commandEnd
                let name = String(bytes: bytes[start..<end], encoding: .utf8) ?? ""
                if name.localizedCaseInsensitiveContains("TweakLoader") {
                    return true
                }
            }
            if command == segmentCommand, size >= segmentCommandHeaderSize {
                let nameEnd = min(cursor + 24, bytes.count)
                let segmentName = String(bytes: bytes[(cursor + 8)..<nameEnd].prefix { $0 != 0 }, encoding: .utf8) ?? ""
                if segmentName == "__PAGEZERO",
                   readU64(bytes, cursor + 0x18) == 0xFFFF_C000,
                   readU64(bytes, cursor + 0x20) == 0x4000 {
                    return true
                }
            }
            cursor += size
        }

        return flags & noReexportedDylibsFlag != 0 && flags & pieFlag == 0
    }

    /// The same bytes with the header's `filetype` field set to `MH_EXECUTE`.
    ///
    /// Nothing else changes: not a load command, not an offset, not a byte of content. What it
    /// recovers is a file whose *shape* is a program's, from one an installer relabelled.
    static func asExecutable(_ bytes: [UInt8]) -> [UInt8] {
        guard bytes.count >= headerSize else { return bytes }
        var out = bytes
        out[12] = UInt8(truncatingIfNeeded: fileTypeExecute)
        out[13] = UInt8(truncatingIfNeeded: fileTypeExecute >> 8)
        out[14] = UInt8(truncatingIfNeeded: fileTypeExecute >> 16)
        out[15] = UInt8(truncatingIfNeeded: fileTypeExecute >> 24)
        return out
    }

    // MARK: - Little-endian reads

    static func readU32(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        guard at >= 0, at + 4 <= bytes.count else { return 0 }
        return UInt32(bytes[at])
            | UInt32(bytes[at + 1]) << 8
            | UInt32(bytes[at + 2]) << 16
            | UInt32(bytes[at + 3]) << 24
    }

    static func readU64(_ bytes: [UInt8], _ at: Int) -> UInt64 {
        guard at >= 0, at + 8 <= bytes.count else { return 0 }
        var value: UInt64 = 0
        for i in (0..<8).reversed() { value = (value << 8) | UInt64(bytes[at + i]) }
        return value
    }
}

private extension UInt32 {
    var u64: UInt64 { UInt64(self) }
}
