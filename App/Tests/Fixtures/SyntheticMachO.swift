import Foundation

/// Builds synthetic Mach-O executables, so the parser and the validator can be
/// tested without a compiler, a linker or a device.
///
/// These are not real executables and nothing loads them. Their purpose is to make
/// every structural rule in `MachO` testable in both directions: a layout that
/// follows Apple's format must pass, and each specific way of breaking it must be
/// caught by the check that claims to catch it.
///
/// The layout is a minimal arm64 `MH_EXECUTE`, one 16 KB page per segment:
///
///     __PAGEZERO   vm [0, 0x100000000)          no file content
///     __TEXT       vm 0x100000000, r-x          __text, then any game text sections
///     __DATA       vm after __TEXT, rw          __data
///     __DMTESTW    vm after __DATA, rw          __img, when the game layout is built
///     __LINKEDIT   vm after that, r--           the code signature
///
/// Every game section sits at the start of its own page, because `align` is a log2
/// power of two that applies to both the section's address and its file offset, and
/// `loader.c` requires 16 KB for the sections it reads.
enum SyntheticMachO {

    /// One page, as the page arithmetic below uses it.
    static let page: UInt64 = 0x4000
    static let textAddress: UInt64 = 0x1_0000_0000
    /// `MH_DYLIB`, which is what an install that runs the app as a library leaves in the header.
    static let dylibFileType: UInt32 = 0x6

    /// What a built fixture says about itself, so a test can compare.
    struct Built {
        var bytes: [UInt8]
        var fileLength: UInt64
        var commandEnd: UInt64
        var textOffset: UInt64
        var textSize: UInt64
        var textAddress: UInt64
        /// Where the reserved game sections' bytes are, when there are any.
        var gameOffsets: [UInt64]
        var gameAddresses: [UInt64]
        var signatureOffset: UInt64
    }

    /// A plain executable: `__TEXT,__text`, `__DATA,__data`, `__LINKEDIT` and a
    /// code signature.
    ///
    /// `headerPad` is where the first section's bytes begin, which is also the room
    /// available for load commands written after linking. The default is one page
    /// past the commands; a template that carries a whole game's sections needs far
    /// more, so a test that builds the real layout passes a larger value.
    static func build(headerPad: UInt64 = 0x400) -> Built {
        build(gameSections: [], writableSegment: nil, headerPad: headerPad)
    }

    /// An executable carrying the sections upstream's `loader.c` looks for: text
    /// sections under `__TEXT` and one `__img` under a read/write segment of its
    /// own, each at the start of a 16 KB page.
    static func buildWithGameSections(
        textSectionNames: [String] = ["__dmtestx0", "__dmtestx1"],
        writableSegment: String = "__DMTESTW",
        gameSectionSize: UInt64 = 0x100
    ) -> Built {
        build(gameSections: textSectionNames, writableSegment: writableSegment, gameSectionSize: gameSectionSize)
    }

    // MARK: - Building

    /// An executable whose `__LINKEDIT` holds something real before the signature:
    /// a symbol table at the segment's start and the signature after it.
    ///
    /// The plain fixture's `__LINKEDIT` contains only the signature, so trimming the
    /// signature leaves it empty and a writer could move it without ever proving it
    /// carried anything. This one has a table to carry across, and an `LC_SYMTAB`
    /// whose offset has to be patched when the segment moves.
    static func buildWithSymtab() -> Built {
        var built = build()
        var bytes = built.bytes

        let symtabOffset = built.signatureOffset
        let signatureOffset = symtabOffset + 0x40

        // LC_CODE_SIGNATURE is the last command and there is padding after it, so the
        // new command takes the signature command's place and the signature command
        // moves 0x18 bytes up into that padding. Nothing else shifts, and the file
        // keeps its length.
        let oldCommands = Int(MachO.readU32(bytes, 0x10))          // ncmds
        let oldCommandBytes = MachO.readU32(bytes, 0x14)           // sizeofcmds
        let signatureCommand = 0x20 + Int(oldCommandBytes) - 0x10
        let moved = Array(bytes[signatureCommand..<(signatureCommand + 0x10)])
        put(&bytes, signatureCommand, [UInt8](repeating: 0, count: 0x18))
        put(&bytes, signatureCommand + 0x18, moved)

        put(&bytes, signatureCommand + 0x00, u32(0x2))                   // LC_SYMTAB
        put(&bytes, signatureCommand + 0x04, u32(0x18))
        put(&bytes, signatureCommand + 0x08, u32(UInt32(symtabOffset)))   // symoff
        put(&bytes, signatureCommand + 0x0C, u32(1))                      // nsyms
        put(&bytes, signatureCommand + 0x10, u32(UInt32(symtabOffset + 0x20)))  // stroff
        put(&bytes, signatureCommand + 0x14, u32(0x20))                   // strsize

        put(&bytes, 0x10, u32(UInt32(oldCommands + 1)))
        put(&bytes, 0x14, u32(oldCommandBytes + 0x18))
        // The signature command now describes the signature's new place.
        put(&bytes, signatureCommand + 0x18 + 0x08, u32(UInt32(signatureOffset)))

        put(&bytes, Int(symtabOffset), Array("SYMBOLTABLEDATA".utf8))
        put(&bytes, Int(signatureOffset), [UInt8](repeating: 0xAB, count: 0x100))

        built.bytes = bytes
        built.signatureOffset = signatureOffset
        return built
    }

    private struct SectionSpec {
        var name: String
        var segment: String
        var address: UInt64
        var size: UInt64
        var offset: UInt64
        var alignLog2: UInt32
        var flags: UInt32
    }

    private static func build(
        gameSections: [String],
        writableSegment: String?,
        headerPad: UInt64 = 0x400,
        gameSectionSize: UInt64 = 0x100
    ) -> Built {
        // __TEXT: the real text at `headerPad`, then one page per game text section.
        var textSections: [SectionSpec] = [
            SectionSpec(
                name: "__text", segment: "__TEXT",
                address: textAddress + headerPad, size: 0x10, offset: headerPad,
                alignLog2: 4, flags: 0x8000_0400      // S_REGULAR | S_ATTR_PURE_INSTRUCTIONS
            )
        ]
        var gameOffsets: [UInt64] = []
        var gameAddresses: [UInt64] = []
        // Game sections sit at the start of a page, so the text ends on a page edge.
        var textEnd = ((max(page, headerPad + 0x10) + page - 1) / page) * page
        for name in gameSections {
            textSections.append(SectionSpec(
                name: name, segment: "__TEXT",
                address: textAddress + textEnd, size: gameSectionSize, offset: textEnd,
                alignLog2: 14, flags: 0x8000_0400
            ))
            gameOffsets.append(textEnd)
            gameAddresses.append(textAddress + textEnd)
            textEnd += ((gameSectionSize + page - 1) / page) * page
        }

        // __DATA holds __data; __img gets a segment of its own, because a section's
        // segname must be its containing segment's name and because __img must be
        // read/write while the game's code must be executable.
        var dataSection = SectionSpec(
            name: "__data", segment: "__DATA",
            address: 0, size: 0x10, offset: 0,
            alignLog2: 3, flags: 0
        )
        var writableSection: SectionSpec?
        if let writableSegment {
            writableSection = SectionSpec(
                name: "__img", segment: writableSegment,
                address: 0, size: 0x100, offset: 0,
                alignLog2: 14, flags: 0
            )
        }

        // Assign file offsets and addresses in order, one page each.
        dataSection.offset = textEnd
        dataSection.address = textAddress + textEnd
        let dataEnd = textEnd + page
        var writableEnd = dataEnd
        if var writable = writableSection {
            writable.offset = dataEnd
            writable.address = textAddress + dataEnd
            writableSection = writable
            writableEnd = dataEnd + page
        }
        let linkeditOffset = writableEnd
        let linkeditAddress = textAddress + writableEnd
        let signatureOffset = linkeditOffset
        let fileLength = writableEnd + page

        // Command sizes, so sizeofcmds is exact.
        let pageZeroSize = 0x48
        let textSize = 0x48 + textSections.count * 0x50
        let dataSize = 0x48 + 0x50
        let writableSize = writableSection == nil ? 0 : 0x48 + 0x50
        let linkeditSize = 0x48
        let signatureCommandSize = 0x10
        let sizeofcmds = pageZeroSize + textSize + dataSize + writableSize
            + linkeditSize + signatureCommandSize
        let ncmds = writableSection == nil ? 5 : 6

        var bytes = [UInt8](repeating: 0, count: Int(fileLength))

        // mach_header_64
        put(&bytes, 0x00, u32(0xFEED_FACF))
        put(&bytes, 0x04, u32(0x0100_000C))            // CPU_TYPE_ARM64
        put(&bytes, 0x08, u32(0))                      // CPU_SUBTYPE_ARM64_ALL
        put(&bytes, 0x0C, u32(0x2))                    // MH_EXECUTE
        put(&bytes, 0x10, u32(UInt32(ncmds)))
        put(&bytes, 0x14, u32(UInt32(sizeofcmds)))
        put(&bytes, 0x18, u32(0x0020_0085))            // NOUNDEFS | DYLDLINK | TWOLEVEL | PIE
        put(&bytes, 0x1C, u32(0))

        var at = 0x20
        at = writeSegment(&bytes, at: at, name: "__PAGEZERO", vmAddress: 0,
                          vmSize: 0x1_0000_0000, fileOffset: 0, fileSize: 0,
                          maxProtection: 0, initialProtection: 0, sections: [])
        at = writeSegment(&bytes, at: at, name: "__TEXT", vmAddress: textAddress,
                          vmSize: textEnd, fileOffset: 0, fileSize: textEnd,
                          maxProtection: 5, initialProtection: 5, sections: textSections)
        at = writeSegment(&bytes, at: at, name: "__DATA", vmAddress: dataSection.address,
                          vmSize: page, fileOffset: dataSection.offset, fileSize: page,
                          maxProtection: 3, initialProtection: 3, sections: [dataSection])
        if let writableSection, let writableSegment {
            at = writeSegment(&bytes, at: at, name: writableSegment,
                              vmAddress: writableSection.address, vmSize: page,
                              fileOffset: writableSection.offset, fileSize: page,
                              maxProtection: 3, initialProtection: 3,
                              sections: [writableSection])
        }
        at = writeSegment(&bytes, at: at, name: "__LINKEDIT", vmAddress: linkeditAddress,
                          vmSize: page, fileOffset: linkeditOffset, fileSize: page,
                          maxProtection: 1, initialProtection: 1, sections: [])

        // LC_CODE_SIGNATURE, last, as a linker writes it.
        put(&bytes, at + 0, u32(0x1D))
        put(&bytes, at + 4, u32(0x10))
        put(&bytes, at + 8, u32(UInt32(signatureOffset)))
        put(&bytes, at + 12, u32(0x100))
        at += 0x10
        precondition(at == 0x20 + sizeofcmds, "the fixture's command sizes must add up")

        // Content, so a section's bytes are recognisable.
        put(&bytes, Int(headerPad), Array("TEXTBYTES".utf8))
        put(&bytes, Int(dataSection.offset), Array("DATABYTES".utf8))
        if let writableSection {
            put(&bytes, Int(writableSection.offset), Array("IMAGE".utf8))
        }
        for (index, offset) in gameOffsets.enumerated() {
            put(&bytes, Int(offset), Array("SWFORGE\(index)".utf8))
        }
        put(&bytes, Int(signatureOffset), [UInt8](repeating: 0xAB, count: 0x40))

        return Built(
            bytes: bytes,
            fileLength: fileLength,
            commandEnd: 0x20 + UInt64(sizeofcmds),
            textOffset: headerPad,
            textSize: 0x10,
            textAddress: textAddress + headerPad,
            gameOffsets: gameOffsets,
            gameAddresses: gameAddresses,
            signatureOffset: signatureOffset
        )
    }

    private static func writeSegment(
        _ bytes: inout [UInt8],
        at: Int,
        name: String,
        vmAddress: UInt64,
        vmSize: UInt64,
        fileOffset: UInt64,
        fileSize: UInt64,
        maxProtection: UInt32,
        initialProtection: UInt32,
        sections: [SectionSpec]
    ) -> Int {
        let commandSize = 0x48 + sections.count * 0x50
        put(&bytes, at + 0x00, u32(0x19))               // LC_SEGMENT_64
        put(&bytes, at + 0x04, u32(UInt32(commandSize)))
        putName(&bytes, at + 0x08, name)
        put(&bytes, at + 0x18, u64(vmAddress))
        put(&bytes, at + 0x20, u64(vmSize))
        put(&bytes, at + 0x28, u64(fileOffset))
        put(&bytes, at + 0x30, u64(fileSize))
        put(&bytes, at + 0x38, u32(maxProtection))
        put(&bytes, at + 0x3C, u32(initialProtection))
        put(&bytes, at + 0x40, u32(UInt32(sections.count)))
        put(&bytes, at + 0x44, u32(0))

        for (index, section) in sections.enumerated() {
            let base = at + 0x48 + index * 0x50
            putName(&bytes, base + 0x00, section.name)
            putName(&bytes, base + 0x10, section.segment)
            put(&bytes, base + 0x20, u64(section.address))
            put(&bytes, base + 0x28, u64(section.size))
            put(&bytes, base + 0x30, u32(UInt32(section.offset)))
            put(&bytes, base + 0x34, u32(section.alignLog2))
            put(&bytes, base + 0x38, u32(0))            // reloff
            put(&bytes, base + 0x3C, u32(0))            // nreloc
            put(&bytes, base + 0x40, u32(section.flags))
            put(&bytes, base + 0x44, u32(0))            // reserved1
            put(&bytes, base + 0x48, u32(0))            // reserved2
            put(&bytes, base + 0x4C, u32(0))            // reserved3
        }
        return at + commandSize
    }

    // MARK: - Editing, for the broken cases

    /// The same executable with an `LC_MAIN` entry point, which is what a linker writes for a
    /// program and never for a library.
    ///
    /// Appended after the existing commands, which is structurally valid as long as there is
    /// header padding left — that is what `headerPad` is. Drawn on by the tests that check how a
    /// relabelled program is told apart from a real library: the only difference between them is
    /// this one command.
    static func withMainEntry(_ built: Built) -> Built {
        var out = built
        let commandsOffset = 0x20
        let oldCount = MachO.readU32(out.bytes, 0x10)
        let oldBytes = Int(MachO.readU32(out.bytes, 0x14))
        let at = commandsOffset + oldBytes
        // LC_MAIN: entryoff and stacksize, both 64-bit. The entry point is the first text byte,
        // which is what a linker would put there.
        put(&out.bytes, at + 0x00, u32(0x80_00_00_28))
        put(&out.bytes, at + 0x04, u32(0x18))
        put(&out.bytes, at + 0x08, u64(built.textOffset))
        put(&out.bytes, at + 0x10, u64(0))
        put(&out.bytes, 0x10, u32(oldCount + 1))
        put(&out.bytes, 0x14, u32(UInt32(oldBytes + 0x18)))
        out.commandEnd = 0x20 + UInt64(oldBytes + 0x18)
        return out
    }

    /// The same executable with its `filetype` field set to `MH_DYLIB`.
    ///
    /// This is what a sideloader that runs an app as a library produces: the app's own main
    /// binary, unchanged except for one header field. The load commands, the entry point and
    /// the reservation all remain, which is exactly what makes it recoverable and what a real
    /// library does not have.
    static func asDylib(_ built: Built) -> Built {
        var out = built
        put(&out.bytes, 0x0C, u32(MachO.fileTypeDylib))
        return out
    }

    /// The byte offset of a segment command, so a test can break one of its fields.
    static func segmentCommandOffset(_ bytes: [UInt8], named name: String) -> Int? {
        forEachSegment(bytes) { at, _ in
            var end = at + 8
            while end < at + 24, bytes[end] != 0 { end += 1 }
            return String(bytes: bytes[(at + 8)..<end], encoding: .utf8) == name ? at : nil
        }
    }

    /// The byte offset of a `section_64` record, by its section name.
    static func sectionRecordOffset(_ bytes: [UInt8], named name: String) -> Int? {
        forEachSegment(bytes) { at, count in
            for index in 0..<count {
                let base = at + 0x48 + index * 0x50
                var end = base
                while end < base + 16, bytes[end] != 0 { end += 1 }
                if String(bytes: bytes[base..<end], encoding: .utf8) == name { return base }
            }
            return nil
        }
    }

    /// The byte offset of `LC_CODE_SIGNATURE`, which is the last command here.
    static func codeSignatureCommandOffset(_ bytes: [UInt8]) -> Int {
        0x20 + Int(MachO.readU32(bytes, 0x14)) - 0x10
    }

    private static func forEachSegment(
        _ bytes: [UInt8],
        _ body: (Int, Int) -> Int?
    ) -> Int? {
        var at = 0x20
        let limit = 0x20 + Int(MachO.readU32(bytes, 0x14))
        while at < limit {
            let command = MachO.readU32(bytes, at)
            let size = Int(MachO.readU32(bytes, at + 4))
            if command == MachO.segmentCommand,
               let found = body(at, Int(MachO.readU32(bytes, at + 0x40))) {
                return found
            }
            at += max(size, 8)
        }
        return nil
    }

    // MARK: - Little-endian helpers

    static func u32(_ value: UInt32) -> [UInt8] {
        (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * UInt32($0))) }
    }

    static func u64(_ value: UInt64) -> [UInt8] {
        (0..<8).map { UInt8(truncatingIfNeeded: value >> (8 * UInt64($0))) }
    }

    static func put(_ bytes: inout [UInt8], _ at: Int, _ value: [UInt8]) {
        guard at >= 0, at + value.count <= bytes.count else { return }
        bytes.replaceSubrange(at..<(at + value.count), with: value)
    }

    /// A 16-byte `char[]` name field, zero filled after the name. A name of exactly
    /// 16 bytes fills the field with no terminator, which is what the linker does.
    static func putName(_ bytes: inout [UInt8], _ at: Int, _ name: String) {
        var field = [UInt8](repeating: 0, count: 16)
        let raw = Array(name.utf8)
        for i in 0..<min(raw.count, 16) { field[i] = raw[i] }
        put(&bytes, at, field)
    }

    /// A name that fills all 16 bytes of the field, with no terminator at all — the
    /// shape `__swift5_typeref` has in a real Swift executable.
    static func putFullWidthName(_ bytes: inout [UInt8], _ at: Int) {
        put(&bytes, at, Array("ABCDEFGHIJKLMNOP".utf8))
    }
}
