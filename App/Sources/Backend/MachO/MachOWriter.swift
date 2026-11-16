import Foundation

/// Appends sections to an already-linked 64-bit executable.
///
/// `MachO` reads and checks a Mach-O; this writes one. What it does is narrow on
/// purpose, because every rule it breaks is a rule that only shows up when dyld
/// loads the result:
///
/// - **`__LINKEDIT` stays last in the file, and last in the load commands.** The
///   signer appends its signature at the end of the file and extends `__LINKEDIT` to
///   cover it, so content placed after `__LINKEDIT` would end up inside that segment's
///   file range and a strict verification rejects the result. The new content
///   therefore goes into a gap opened just before `__LINKEDIT`, whose bytes move up by
///   that gap and whose internal offsets are all patched. Nothing else in the file
///   moves.
/// - **The commands are listed in the same order as the file and the memory.** dyld's
///   `validSemanticsSegments` refuses a segment whose `fileoff`, or whose `vmaddr`, is
///   below the segment listed before it — and `codesign` does not check that at all. So
///   the new segments' commands go **before** `__LINKEDIT`'s rather than at the end of
///   the list, and `__LINKEDIT`'s address moves up with its bytes. Moving only the file
///   offset would trade one dyld refusal for the other.
/// - **The stale signature goes.** `LC_CODE_SIGNATURE` is removed and the file is
///   truncated where the blob started, because a signature describes the pages it
///   was made for and those pages are about to change. The sideloader signs the
///   bundle afterwards; starting from a file with no signature is the only way to
///   avoid handing it a blob that contradicts the file.
/// - **Each section's `segname` is the segment that holds it.** A `__TEXT` section
///   cannot be put inside an arbitrary segment, so the code sections get a new
///   executable segment of their own and `__img` gets a new read/write one.
/// - **16 KB everywhere.** Each section's size and address are multiples of 16 KB,
///   which is what `loader.c` checks and what `vm_remap` takes.
/// - **The result is checked before it is returned.** It is parsed again from
///   scratch, put through every rule in `MachO.validate`, and each new section is
///   looked up by its exact `(segment, section)` pair and compared with where it
///   was meant to go.
///
/// What it cannot prove is that iOS will load such a file. That is the experiment
/// `Scripts/macho-poc` runs in CI and the device test `MachOSelfTest` sets up.
enum MachOWriter {

    /// One section to add: its name, its bytes and how it must be aligned.
    struct SectionPlan {
        var name: String
        var bytes: [UInt8]
        /// The alignment of both the section's address and its file offset. 16 KB
        /// is what an embedded game module needs; it is also the default because a
        /// smaller value would not satisfy `loader.c`.
        var alignment: UInt64 = MachO.gameSectionAlignment
        var flags: UInt32 = 0
    }

    /// One segment to add, holding sections whose `segname` is this segment's name.
    struct SegmentPlan {
        var name: String
        var initialProtection: UInt32
        var maxProtection: UInt32
        var sections: [SectionPlan]

        /// Read and execute: where the module's code has to live.
        static func executable(_ name: String, sections: [SectionPlan]) -> SegmentPlan {
            SegmentPlan(name: name, initialProtection: 0x5, maxProtection: 0x5, sections: sections)
        }

        /// Read and write, not executable: where `__img` has to live.
        static func writable(_ name: String, sections: [SectionPlan]) -> SegmentPlan {
            SegmentPlan(name: name, initialProtection: 0x3, maxProtection: 0x3, sections: sections)
        }
    }

    /// Room kept in the header for the `LC_CODE_SIGNATURE` that whoever signs the
    /// result has to add. Filling the padding completely would leave a structurally
    /// perfect file that `codesign` refuses, which is a failure this project would
    /// otherwise only discover on the phone.
    static let signatureReserve: UInt64 = 0x10

    /// The room left between `__LINKEDIT`'s virtual range and the first appended
    /// segment. The signer grows `__LINKEDIT`'s virtual size when it appends its
    /// signature, and a segment that grew into an appended one would be a memory
    /// overlap. One megabyte is far more than a signature blob needs.
    static let vmGapAfterLinkedit: UInt64 = 0x10_0000

    /// Where a new section ended up.
    struct Placed {
        var segment: String
        var section: String
        var fileOffset: UInt64
        var address: UInt64
        var size: UInt64
    }

    struct Result {
        var bytes: [UInt8]
        var image: MachO.Image
        var placed: [Placed]
        var removedCodeSignature: Bool
        /// The first byte of the appended content, which is also the new end of the
        /// file the writer produced.
        var contentOffset: UInt64
    }

    enum Failure: LocalizedError {
        case notEnoughCommandSpace(needed: UInt64, available: UInt64)
        case noContentInImage
        case signatureBeforeLinkedit(dataOffset: UInt64, linkeditStart: UInt64)
        case signatureBeforeContent(dataOffset: UInt64, section: String, sectionEnd: UInt64)
        case sectionOffsetTooLarge(String, UInt64)
        case nameTooLong(String)
        case arithmeticOverflow
        case placementMismatch(String)
        case contentAfterLinkedit(segment: String, linkeditStart: UInt64, segmentStart: UInt64)
        case linkeditOutsideFile(offset: UInt64, fileLength: UInt64)

        var errorDescription: String? {
            switch self {
            case .notEnoughCommandSpace(let needed, let available):
                return "The executable has \(available) spare byte(s) after its load commands and the new "
                    + "commands need \(needed). The template must be linked with a larger header pad."
            case .noContentInImage:
                return "The executable has no section with file content, so there is nowhere to add a command."
            case .signatureBeforeLinkedit(let dataOffset, let linkeditStart):
                return "The code signature at \(dataOffset) is before __LINKEDIT's start (\(linkeditStart)), "
                    + "so it is not a __LINKEDIT blob and cannot be removed by truncation."
            case .signatureBeforeContent(let dataOffset, let section, let sectionEnd):
                return "Removing the code signature at \(dataOffset) would cut into \(section), which ends at "
                    + "\(sectionEnd). The executable is damaged, not merely stale."
            case .sectionOffsetTooLarge(let name, let offset):
                return "The section \(name) would start at file offset \(offset), and a section record holds "
                    + "that in 32 bits."
            case .nameTooLong(let name):
                return "The name \"\(name)\" does not fit the 16-byte field a load command gives it."
            case .arithmeticOverflow:
                return "The layout arithmetic overflowed, which means the executable is far larger than one "
                    + "this can be laid out in."
            case .placementMismatch(let name):
                return "After writing, the section \(name) is not where it was meant to go."
            case .contentAfterLinkedit(let segment, let linkeditStart, let segmentStart):
                return "\(segment) starts at file offset \(segmentStart), after __LINKEDIT at "
                    + "\(linkeditStart). The signer extends __LINKEDIT to the end of the file, so "
                    + "content after it would be inside its range."
            case .linkeditOutsideFile(let offset, let fileLength):
                return "__LINKEDIT starts at file offset \(offset) and the file is \(fileLength) bytes, "
                    + "so there is no segment to move out of the way."
            }
        }
    }

    // MARK: - Appending

    /// Appends `plans` to `bytes` and returns the new file.
    ///
    /// `fileLength` is the length the file really has, which can be less than
    /// `bytes.count` when a caller read more than it was told about.
    static func append(
        _ plans: [SegmentPlan],
        to bytes: [UInt8],
        fileLength: UInt64? = nil
    ) throws -> Result {
        let length = fileLength ?? UInt64(bytes.count)
        let image = try MachO.parse(bytes, fileLength: length)
        try MachO.validate(image, fileLength: length)

        guard let firstContent = image.firstContentOffset else { throw Failure.noContentInImage }
        guard !plans.isEmpty else {
            return Result(
                bytes: bytes, image: image, placed: [], removedCodeSignature: false, contentOffset: firstContent
            )
        }
        for plan in plans {
            guard plan.name.utf8.count <= MachO.maxNameBytes else { throw Failure.nameTooLong(plan.name) }
            for section in plan.sections where section.name.utf8.count > MachO.maxNameBytes {
                throw Failure.nameTooLong(section.name)
            }
        }

        // 1. Take the stale signature off, and shorten __LINKEDIT to what is left.
        var trimmed = bytes
        var trimLength = length
        var removedSignature = false
        var linkeditFileSize: UInt64?

        if let signature = image.codeSignature, signature.dataSize > 0 {
            guard signature.dataOffset > 0, signature.dataOffset <= length else {
                throw Failure.signatureBeforeLinkedit(
                    dataOffset: signature.dataOffset,
                    linkeditStart: image.segments.first { $0.name == "__LINKEDIT" }?.fileOffset ?? 0
                )
            }
            if let linkedit = image.segments.first(where: { $0.name == "__LINKEDIT" }) {
                guard signature.dataOffset >= linkedit.fileOffset else {
                    throw Failure.signatureBeforeLinkedit(
                        dataOffset: signature.dataOffset, linkeditStart: linkedit.fileOffset
                    )
                }
                if linkedit.fileEnd > signature.dataOffset {
                    linkeditFileSize = signature.dataOffset - linkedit.fileOffset
                }
            }
            // Truncating at the signature must not cut a section's bytes, or the file
            // was already inconsistent and nothing here should paper over that.
            for section in image.sections where !section.isZeroFill && section.size > 0 {
                guard section.fileEnd <= signature.dataOffset else {
                    throw Failure.signatureBeforeContent(
                        dataOffset: signature.dataOffset,
                        section: section.name,
                        sectionEnd: section.fileEnd
                    )
                }
            }
            trimLength = min(signature.dataOffset, UInt64(bytes.count))
            removedSignature = true
        }
        // The file the writer works from is exactly `trimLength` bytes, whatever the
        // caller passed in. Content placed past a shorter `fileLength` would land on
        // bytes that are not part of the file.
        trimmed = Array(bytes.prefix(Int(trimLength)))

        // 2. Does the room the linker left for extra commands cover these?
        //
        //    The bytes are measured from the commands actually being kept, not from
        //    an assumed size, because `LC_CODE_SIGNATURE` is 16 bytes and guessing
        //    it wrong would put the new commands on top of the first section.
        //
        //    A further 16 bytes are held back: whoever signs the result adds an
        //    `LC_CODE_SIGNATURE` of its own, and it needs somewhere to put it. If
        //    this filled the padding completely, `codesign` would fail on a file
        //    that is otherwise perfect.
        let keptCommands = image.commands.filter { $0.command != MachO.codeSignatureCommand }
        let keptCommandBytes = keptCommands.reduce(UInt64(0)) { $0 + UInt64($1.size) }
        let addedCommandBytes = plans.reduce(UInt64(0)) { sum, plan in
            sum + UInt64(MachO.segmentCommandHeaderSize + plan.sections.count * MachO.sectionRecordSize)
        }
        let commandBase = UInt64(MachO.headerSize) + keptCommandBytes
        let available = firstContent > commandBase ? firstContent - commandBase : 0
        guard addedCommandBytes + signatureReserve <= available else {
            throw Failure.notEnoughCommandSpace(
                needed: addedCommandBytes + signatureReserve, available: available
            )
        }

        // 3. Lay the new content out: in a gap opened just before __LINKEDIT in the
        //    file, and above every existing segment in memory.
        //
        //    __LINKEDIT has to stay the last thing in the file. The signer puts its
        //    signature at the end of the file and extends __LINKEDIT to cover it, so
        //    content placed after __LINKEDIT ends up inside that segment's file range
        //    and a strict verification rejects the result. Its bytes therefore move up
        //    by the gap, and every load-command offset into them is patched below.
        let linkedit = image.segments.first { $0.name == "__LINKEDIT" }
        let insertAt = linkedit?.fileOffset ?? trimLength
        guard insertAt <= trimLength else {
            throw Failure.linkeditOutsideFile(offset: insertAt, fileLength: trimLength)
        }
        // Everything from __LINKEDIT's start to the end of the trimmed file is its own
        // data. It keeps its bytes; only where they live changes.
        let tail = Array(trimmed[Int(insertAt)..<Int(trimLength)])

        var cursor = insertAt
        var vmCursor = try roundUp(
            (image.segments.map { $0.vmEnd }.max() ?? 0) + vmGapAfterLinkedit,
            MachO.gameSectionAlignment
        )

        struct LaidSection {
            var plan: SectionPlan
            var fileOffset: UInt64
            var address: UInt64
            var size: UInt64
            var alignLog2: UInt32
        }
        struct LaidSegment {
            var plan: SegmentPlan
            var fileOffset: UInt64
            var address: UInt64
            var size: UInt64
            var sections: [LaidSection]
        }

        var laid: [LaidSegment] = []
        for plan in plans {
            // A segment's file offset is page aligned in its own right, whatever the
            // end of the previous content was.
            cursor = try roundUp(cursor, MachO.gameSectionAlignment)
            let segmentOffset = cursor
            let segmentAddress = vmCursor
            var sections: [LaidSection] = []
            for section in plan.sections {
                let alignment = max(section.alignment, MachO.gameSectionAlignment)
                cursor = try roundUp(cursor, alignment)
                let size = try roundUp(UInt64(section.bytes.count), alignment)
                guard cursor <= UInt64(UInt32.max) else {
                    throw Failure.sectionOffsetTooLarge(section.name, cursor)
                }
                sections.append(LaidSection(
                    plan: section,
                    fileOffset: cursor,
                    address: segmentAddress + (cursor - segmentOffset),
                    size: size,
                    alignLog2: UInt32(alignment.trailingZeroBitCount)
                ))
                cursor += size
            }
            let size = cursor - segmentOffset
            laid.append(LaidSegment(
                plan: plan, fileOffset: segmentOffset, address: segmentAddress, size: size, sections: sections
            ))
            vmCursor += size
        }
        // The move has to leave __LINKEDIT page aligned, so the gap is rounded up.
        let gap = try roundUp(cursor - insertAt, MachO.pageAlignment)
        let shift = linkedit == nil ? 0 : gap
        let fileEnd = insertAt + gap + UInt64(tail.count)
        let contentOffset = laid.first?.sections.first?.fileOffset ?? insertAt

        // __LINKEDIT moves above the new segments in memory as well as in the file.
        //
        // dyld checks **both** orders in one loop: a segment the load commands list
        // after another may not have a lower `fileoff` and may not have a lower
        // `vmaddr`. Moving only the file offset trades "segment '__LINKEDIT' file
        // offset out of order" for "segment '__LINKEDIT' vm address out of order", so
        // its address has to move with it — above the appended segments, with the same
        // gap the file layout keeps, because the signer grows its vmsize when it adds
        // its blob.
        let appendedVMEnd = laid.map { $0.address + $0.size }.max() ?? 0
        let linkeditAddress = try roundUp(appendedVMEnd + vmGapAfterLinkedit, MachO.pageAlignment)

        // 4. Write the file: everything before __LINKEDIT, the gap the new segments
        //    occupy, then __LINKEDIT's own bytes where they now live.
        var output = Array(trimmed[0..<Int(insertAt)])
        output.append(contentsOf: [UInt8](repeating: 0, count: Int(gap)))
        output.append(contentsOf: tail)
        guard UInt64(output.count) == fileEnd else { throw Failure.arithmeticOverflow }
        for segment in laid {
            for section in segment.sections where !section.plan.bytes.isEmpty {
                let start = Int(section.fileOffset)
                output.replaceSubrange(start..<(start + section.plan.bytes.count), with: section.plan.bytes)
            }
        }

        // 5. Write the load commands: every existing one, in order, minus the
        //    signature, with __LINKEDIT shortened; then one per new segment; then
        //    __LINKEDIT's own command last.
        //
        //    __LINKEDIT goes last because the load commands must list the segments in
        //    the same order as their bytes in the file. Its bytes now sit after the new
        //    segments', so its command has to as well. Appending the new commands at the
        //    end instead — which is what this did first — produced a file that signed
        //    cleanly and that dyld then refused with "segment '__LINKEDIT' file offset
        //    out of order".
        var commands: [UInt8] = []
        commands.reserveCapacity(Int(keptCommandBytes + addedCommandBytes))
        var linkeditRecord: [UInt8]?
        for command in image.commands {
            if command.command == MachO.codeSignatureCommand { continue }
            var record = Array(bytes[command.offset..<(command.offset + Int(command.size))])
            if command.command == MachO.segmentCommand,
               name(in: record, at: 0x08) == "__LINKEDIT" {
                // The file size shrinks to what is left after the stale signature came
                // off, and the offset moves past the gap the new segments occupy. The
                // virtual size is left alone — a segment whose vmsize exceeds its
                // filesize is ordinary and is how __bss already works — but the address
                // moves up with the bytes, so the two orders agree.
                if let shrunk = linkeditFileSize { writeU64(&record, 0x30, shrunk) }
                writeU64(&record, 0x28, insertAt + gap)
                writeU64(&record, 0x18, linkeditAddress)
                linkeditRecord = record
                continue
            } else if shift > 0 {
                try shiftLinkeditOffsets(&record, command: command.command, by: shift)
            }
            commands.append(contentsOf: record)
        }

        for segment in laid {
            var record = [UInt8](
                repeating: 0,
                count: MachO.segmentCommandHeaderSize + segment.sections.count * MachO.sectionRecordSize
            )
            writeU32(&record, 0x00, MachO.segmentCommand)
            writeU32(&record, 0x04, UInt32(record.count))
            writeName(&record, 0x08, segment.plan.name)
            writeU64(&record, 0x18, segment.address)
            writeU64(&record, 0x20, segment.size)
            writeU64(&record, 0x28, segment.fileOffset)
            writeU64(&record, 0x30, segment.size)
            writeU32(&record, 0x38, segment.plan.maxProtection)
            writeU32(&record, 0x3C, segment.plan.initialProtection)
            writeU32(&record, 0x40, UInt32(segment.sections.count))
            writeU32(&record, 0x44, 0)
            for (index, section) in segment.sections.enumerated() {
                let base = MachO.segmentCommandHeaderSize + index * MachO.sectionRecordSize
                writeName(&record, base + 0x00, section.plan.name)
                writeName(&record, base + 0x10, segment.plan.name)
                writeU64(&record, base + 0x20, section.address)
                writeU64(&record, base + 0x28, section.size)
                writeU32(&record, base + 0x30, UInt32(section.fileOffset))
                writeU32(&record, base + 0x34, section.alignLog2)
                writeU32(&record, base + 0x38, 0)                 // reloff
                writeU32(&record, base + 0x3C, 0)                 // nreloc
                writeU32(&record, base + 0x40, section.plan.flags)
                writeU32(&record, base + 0x44, 0)                 // reserved1
                writeU32(&record, base + 0x48, 0)                 // reserved2
                writeU32(&record, base + 0x4C, 0)                 // reserved3
            }
            commands.append(contentsOf: record)
        }

        // __LINKEDIT's own command last, so the list ends where the file does.
        if let linkeditRecord { commands.append(contentsOf: linkeditRecord) }

        guard UInt64(commands.count) == keptCommandBytes + addedCommandBytes else {
            throw Failure.arithmeticOverflow
        }
        let newCount = image.commands.filter { $0.command != MachO.codeSignatureCommand }.count + laid.count
        writeU32(&output, 0x10, UInt32(newCount))
        writeU32(&output, 0x14, UInt32(commands.count))

        let commandEnd = MachO.headerSize + commands.count
        if commandEnd < Int(firstContent) {
            for index in commandEnd..<Int(firstContent) { output[index] = 0 }
        }
        for (index, byte) in commands.enumerated() { output[MachO.headerSize + index] = byte }

        // 6. Check the result rather than trust it: parse again, run every rule, and
        //    look each new section up the way getsectiondata will.
        let result = try MachO.parse(output, fileLength: UInt64(output.count))
        try MachO.validate(result, fileLength: UInt64(output.count))
        try MachO.checkCodeSignatureInsideFile(result, fileLength: UInt64(output.count))

        // The property the signer depends on, checked rather than assumed: nothing
        // with file content starts after __LINKEDIT, so the signature it appends is
        // the only thing at the end of the file.
        if let linkedit = result.segments.first(where: { $0.name == "__LINKEDIT" }) {
            for segment in result.segments where segment.fileSize > 0 {
                guard segment.fileOffset <= linkedit.fileOffset else {
                    throw Failure.contentAfterLinkedit(
                        segment: segment.name,
                        linkeditStart: linkedit.fileOffset,
                        segmentStart: segment.fileOffset
                    )
                }
            }
        }

        var placed: [Placed] = []
        for segment in laid {
            for section in segment.sections {
                guard let found = result.section(segment.plan.name, section.plan.name),
                      found.offset == section.fileOffset,
                      found.address == section.address,
                      found.size == section.size else {
                    throw Failure.placementMismatch("\(segment.plan.name),\(section.plan.name)")
                }
                placed.append(Placed(
                    segment: segment.plan.name,
                    section: section.plan.name,
                    fileOffset: section.fileOffset,
                    address: section.address,
                    size: section.size
                ))
            }
        }

        return Result(
            bytes: output,
            image: result,
            placed: placed,
            removedCodeSignature: removedSignature,
            contentOffset: contentOffset
        )
    }

    // MARK: - Writing into a reserved section

    /// Where a written-in-place section ended up.
    struct Written {
        var segment: String
        var section: String
        var fileOffset: UInt64
        var address: UInt64
        /// How many bytes the section reserves, which is the most `write` can place.
        var capacity: UInt64
        var bytesWritten: Int
        var removedCodeSignature: Bool
    }

    enum WriteFailure: LocalizedError {
        case noSuchSection(segment: String, section: String)
        case sectionHasNoFileContent(String)
        case doesNotFit(section: String, wanted: Int, capacity: UInt64)
        case readBackMismatch(section: String)
        /// `LC_CODE_SIGNATURE` was still in the result after the rewrite. A stale blob
        /// describes pages that have just changed, so it has to go before anyone signs
        /// the bundle again.
        case staleCodeSignature(section: String)

        var errorDescription: String? {
            switch self {
            case .noSuchSection(let segment, let section):
                return "This executable has no \(segment),\(section) section. The template must reserve it at "
                    + "link time, because a section cannot be created after linking without adding a load "
                    + "command — and the whole point of this route is that it adds none."
            case .sectionHasNoFileContent(let name):
                return "The section \(name) is zero-filled, so it has no bytes in the file to write over."
            case .doesNotFit(let section, let wanted, let capacity):
                return "\(wanted) byte(s) do not fit \(section), which reserves \(capacity). The template's "
                    + "reservation is bigger than the section it was linked with."
            case .readBackMismatch(let section):
                return "The bytes written into \(section) are not the bytes read back, so the file is not what "
                    + "was intended."
            case .staleCodeSignature(let section):
                return "The rewrite of \(section) left LC_CODE_SIGNATURE in the load commands. A signature that "
                    + "describes pages which have just changed would be handed to whoever signs the bundle next."
            }
        }
    }

    /// Writes `bytes` into a section that already exists, changing **no load command** and
    /// moving nothing.
    ///
    /// **Why this route and not `append`.** `loader.c` records Apple's rule in its own
    /// words: "Apple allows an executable only one segment with execute permission
    /// (ITMS-90999)". `append` adds a second executable segment for the game's code, which
    /// is what that rule forbids — and `codesign --verify --strict` refused the result
    /// twice, for reasons that were never established. This writes into space the linker
    /// already reserved inside `__TEXT` (`ExecutableReservation.c`), so the executable
    /// keeps the one executable segment it started with.
    ///
    /// The one load command that does change is `LC_CODE_SIGNATURE`, which is **removed**:
    /// the pages it described have just been overwritten, and the sideloader signs the
    /// bundle afterwards. Removing it is what `append` does too, for the same reason.
    static func write(
        _ bytes: [UInt8],
        toSectionIn segmentName: String,
        section sectionName: String,
        of executable: [UInt8],
        fileLength: UInt64? = nil
    ) throws -> (bytes: [UInt8], written: Written, image: MachO.Image) {
        let length = fileLength ?? UInt64(executable.count)
        let image = try MachO.parse(executable, fileLength: length)
        try MachO.validate(image, fileLength: length)

        guard let section = image.section(segmentName, sectionName) else {
            throw WriteFailure.noSuchSection(segment: segmentName, section: sectionName)
        }
        guard !section.isZeroFill, section.size > 0 else {
            throw WriteFailure.sectionHasNoFileContent("\(segmentName),\(sectionName)")
        }
        guard UInt64(bytes.count) <= section.size else {
            throw WriteFailure.doesNotFit(
                section: "\(segmentName),\(sectionName)",
                wanted: bytes.count,
                capacity: section.size
            )
        }

        // 1. Take the stale signature off by truncating where it began, exactly as
        //    `append` does, and shorten `__LINKEDIT`'s file size to match so the result
        //    still describes a file that exists.
        var keptLength = length
        var removedSignature = false
        var linkeditFileSize: UInt64?
        if let signature = image.codeSignature, signature.dataSize > 0 {
            guard signature.dataOffset > 0, signature.dataOffset <= length else {
                throw Failure.signatureBeforeLinkedit(
                    dataOffset: signature.dataOffset,
                    linkeditStart: image.segments.first { $0.name == "__LINKEDIT" }?.fileOffset ?? 0
                )
            }
            if let linkedit = image.segments.first(where: { $0.name == "__LINKEDIT" }) {
                guard signature.dataOffset >= linkedit.fileOffset else {
                    throw Failure.signatureBeforeLinkedit(
                        dataOffset: signature.dataOffset, linkeditStart: linkedit.fileOffset
                    )
                }
                if linkedit.fileEnd > signature.dataOffset {
                    linkeditFileSize = signature.dataOffset - linkedit.fileOffset
                }
            }
            for candidate in image.sections where !candidate.isZeroFill && candidate.size > 0 {
                guard candidate.fileEnd <= signature.dataOffset else {
                    throw Failure.signatureBeforeContent(
                        dataOffset: signature.dataOffset,
                        section: candidate.name,
                        sectionEnd: candidate.fileEnd
                    )
                }
            }
            keptLength = min(signature.dataOffset, UInt64(executable.count))
            removedSignature = true
        }
        var output = Array(executable.prefix(Int(keptLength)))

        // 2. The reserved bytes go in, in place. Nothing else moves.
        guard let firstContent = image.firstContentOffset, image.commandEnd <= firstContent else {
            throw Failure.noContentInImage
        }
        let start = Int(section.offset)
        guard start + bytes.count <= output.count else {
            throw WriteFailure.doesNotFit(
                section: "\(segmentName),\(sectionName)", wanted: bytes.count, capacity: section.size
            )
        }
        if !bytes.isEmpty {
            output.replaceSubrange(start..<(start + bytes.count), with: bytes)
        }

        // 3. The load commands, with `LC_CODE_SIGNATURE` gone and `__LINKEDIT` sized to
        //    the file that is actually there. Everything else is copied byte for byte:
        //    no offset moves, so nothing that points into `__LINKEDIT` needs patching.
        let keptCommands = image.commands.filter { $0.command != MachO.codeSignatureCommand }
        var commands: [UInt8] = []
        commands.reserveCapacity(Int(image.sizeofcmds))
        for command in keptCommands {
            var record = Array(executable[command.offset..<(command.offset + Int(command.size))])
            if command.command == MachO.segmentCommand,
               name(in: record, at: 0x08) == "__LINKEDIT" {
                if let shrunk = linkeditFileSize { writeU64(&record, 0x30, shrunk) }
            }
            commands.append(contentsOf: record)
        }
        writeU32(&output, 0x10, UInt32(keptCommands.count))
        writeU32(&output, 0x14, UInt32(commands.count))
        // The room the removed command left, zeroed the way `append` zeroes it, so a
        // reader cannot mistake stale bytes for a load command.
        let commandEnd = MachO.headerSize + commands.count
        if commandEnd < Int(firstContent) {
            for index in commandEnd..<Int(firstContent) { output[index] = 0 }
        }
        for (index, byte) in commands.enumerated() { output[MachO.headerSize + index] = byte }

        // 4. Check the result rather than trust it.
        let result = try MachO.parse(output, fileLength: UInt64(output.count))
        try MachO.validate(result, fileLength: UInt64(output.count))
        guard let placed = result.section(segmentName, sectionName) else {
            throw WriteFailure.noSuchSection(segment: segmentName, section: sectionName)
        }
        let at = Int(placed.offset)
        guard at + bytes.count <= output.count,
              Array(output[at..<(at + bytes.count)]) == bytes else {
            throw WriteFailure.readBackMismatch(section: "\(segmentName),\(sectionName)")
        }
        // The command that described the old signature must be gone. A stale one would
        // hand whoever signs the result a blob describing pages that have changed.
        guard result.codeSignature == nil else {
            throw WriteFailure.staleCodeSignature(section: "\(segmentName),\(sectionName)")
        }

        return (
            output,
            Written(
                segment: segmentName,
                section: sectionName,
                fileOffset: placed.offset,
                address: placed.address,
                capacity: section.size,
                bytesWritten: bytes.count,
                removedCodeSignature: removedSignature
            ),
            result
        )
    }

    // MARK: - Arithmetic

    /// Adds `delta` to every load-command field that is a file offset into
    /// `__LINKEDIT`, which is how the segment's contents keep pointing at themselves
    /// after it moves.
    ///
    /// Each of these fields is an absolute file offset, so a missed one gives a binary
    /// that signs cleanly and then fails at run time — which is why the whole list is
    /// written out rather than a subset that happens to cover the fixture. A field of
    /// zero means "absent" and is left alone.
    private static func shiftLinkeditOffsets(
        _ record: inout [UInt8],
        command: UInt32,
        by delta: UInt64
    ) throws {
        guard delta > 0 else { return }
        let fields: [Int]
        switch command {
        case MachO.symtabCommand:
            // symoff, stroff
            fields = [0x08, 0x10]
        case MachO.dysymtabCommand:
            // tocoff, modtaboff, extrefsymoff, indirectsymoff, extreloff, locreloff
            fields = [0x20, 0x28, 0x30, 0x38, 0x40, 0x48]
        case MachO.dyldInfoCommand, MachO.dyldInfoOnlyCommand:
            // rebase_off, bind_off, weak_bind_off, lazy_bind_off, export_off
            fields = [0x08, 0x10, 0x18, 0x20, 0x28]
        case MachO.segmentSplitInfoCommand, MachO.functionStartsCommand,
             MachO.dataInCodeCommand, MachO.twoLevelHintsCommand,
             MachO.dylibCodeSignDrsCommand, MachO.linkerOptimizationHintCommand,
             MachO.dyldExportsTrieCommand, MachO.dyldChainedFixupsCommand,
             MachO.atomInfoCommand:
            // linkedit_data_command: dataoff
            fields = [0x08]
        default:
            fields = []
        }
        for field in fields where field + 4 <= record.count {
            let value = MachO.readU32(record, field)
            guard value != 0 else { continue }
            let moved = UInt64(value) + delta
            guard moved <= UInt64(UInt32.max) else { throw Failure.arithmeticOverflow }
            writeU32(&record, field, UInt32(moved))
        }
    }

    /// Rounds up to a multiple of `alignment`, refusing to wrap.
    static func roundUp(_ value: UInt64, _ alignment: UInt64) throws -> UInt64 {
        guard alignment > 1 else { return value }
        let remainder = value % alignment
        guard remainder != 0 else { return value }
        let (sum, overflow) = value.addingReportingOverflow(alignment - remainder)
        guard !overflow else { throw Failure.arithmeticOverflow }
        return sum
    }

    // MARK: - Writing

    private static func name(in record: [UInt8], at offset: Int) -> String? {
        guard offset + MachO.maxNameBytes <= record.count else { return nil }
        var end = offset
        while end < offset + MachO.maxNameBytes, record[end] != 0 { end += 1 }
        return String(bytes: record[offset..<end], encoding: .utf8)
    }

    private static func writeName(_ record: inout [UInt8], _ at: Int, _ name: String) {
        var field = [UInt8](repeating: 0, count: MachO.maxNameBytes)
        // A name of exactly 16 bytes fills the field and is left unterminated,
        // which is what the linker itself does. Longer names are refused before
        // this point, so nothing is silently cut here.
        for (index, byte) in name.utf8.prefix(MachO.maxNameBytes).enumerated() {
            field[index] = byte
        }
        write(&record, at, field)
    }

    private static func writeU32(_ record: inout [UInt8], _ at: Int, _ value: UInt32) {
        write(&record, at, [
            UInt8(truncatingIfNeeded: value),
            UInt8(truncatingIfNeeded: value >> 8),
            UInt8(truncatingIfNeeded: value >> 16),
            UInt8(truncatingIfNeeded: value >> 24)
        ])
    }

    private static func writeU64(_ record: inout [UInt8], _ at: Int, _ value: UInt64) {
        write(&record, at, (0..<8).map { UInt8(truncatingIfNeeded: value >> (8 * UInt64($0))) })
    }

    private static func write(_ record: inout [UInt8], _ at: Int, _ value: [UInt8]) {
        guard at >= 0, at + value.count <= record.count else { return }
        record.replaceSubrange(at..<(at + value.count), with: value)
    }
}
