import Foundation
import Darwin

// Runs the Mach-O writer against a real executable and reports what it did.
//
// The unit tests prove the writer on synthetic fixtures, which cannot disagree with
// a mistake the fixtures were built to match. This runs the same writer on the
// executable the same CI run produced, and CI then reads the result with Apple's own
// `otool` and `codesign`, so the proof does not rest on this project's own parser.
//
// Two routes are exercised, and they answer different questions:
//
//   inplace  writes the marker into `__TEXT,__dmcode`, a section the template reserves
//            at link time (`ExecutableReservation.c`). **No load command is added and
//            nothing in the file moves.** This is the route that matches Apple's rule
//            that an executable may have only one segment with execute permission
//            (`loader.c`: ITMS-90999), so it is the one the product can use.
//   append   adds a whole new executable segment, which is what the project used to do
//            and what `codesign --verify --strict` refused twice. It is kept so the
//            difference between the two routes stays measurable rather than remembered.
//
// Usage: machopoc <executable> <output> [inplace|append|nopayload|harmless|dataonly]
//
// What it does not prove: that iOS loads the result, or that `getsectiondata`
// returns the bytes written. That needs a sideloaded build on a device.

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("machopoc: \(message)\n".utf8))
    exit(1)
}

/// The section `ExecutableReservation.c` reserves inside `__TEXT`.
let reservedSegment = "__TEXT"
let reservedSection = "__dmcode"
let marker = Array("SWFORGE".utf8)

let arguments = CommandLine.arguments
guard arguments.count >= 3 else {
    fail("usage: machopoc <executable> <output> [inplace|append|nopayload|harmless|dataonly]")
}

let input = URL(fileURLWithPath: arguments[1])
let output = URL(fileURLWithPath: arguments[2])
/// Which route to take, or which set of segments to append.
let mode = arguments.count >= 4 ? arguments[3] : "inplace"

let data: Data
do {
    data = try Data(contentsOf: input)
} catch {
    fail("cannot read \(input.path): \(error.localizedDescription)")
}

let bytes = [UInt8](data)
let length = UInt64(bytes.count)
print("input: \(input.lastPathComponent), \(length) bytes, mode \(mode)")

let result: [UInt8]

if mode == "inplace" {
    // The product's route: overwrite bytes the linker reserved, inside the one
    // executable segment the executable already has.
    do {
        let before = try MachO.parse(bytes, fileLength: length)
        try MachO.validate(before, fileLength: length)
        print("before: \(before.segments.count) segments, \(before.sections.count) sections, "
            + "\(before.commands.count) load commands, \(before.spareCommandBytes) spare command bytes, "
            + "code signature \(before.codeSignature == nil ? "absent" : "present")")
        if let reserved = before.section(reservedSegment, reservedSection) {
            print("reserved: \(reservedSegment),\(reservedSection) holds \(reserved.size) byte(s) at "
                + "file \(reserved.offset), address 0x\(String(reserved.address, radix: 16))")
        } else {
            print("reserved: \(reservedSegment),\(reservedSection) is absent")
        }

        let written = try MachOWriter.write(
            marker,
            toSectionIn: reservedSegment,
            section: reservedSection,
            of: bytes,
            fileLength: length
        )
        result = written.bytes
        print("after:  \(written.image.segments.count) segments, \(written.image.sections.count) sections, "
            + "\(written.image.commands.count) load commands, \(result.count) bytes, "
            + "signature \(written.written.removedCodeSignature ? "removed" : "was already absent")")
        print("wrote:  \(written.written.bytesWritten) byte(s) into \(written.written.segment),"
            + "\(written.written.section) at file \(written.written.fileOffset) "
            + "address 0x\(String(written.written.address, radix: 16)), "
            + "capacity \(written.written.capacity)")
        // The number that matters for Apple's rule: how many segments ask to execute.
        let executable = written.image.segments.filter { $0.initialProtection & 0x4 != 0 }
        print("executable segments: \(executable.count) — "
            + executable.map { $0.name }.joined(separator: ", "))
        if executable.count != 1 {
            fail("the result has \(executable.count) executable segment(s); Apple allows one")
        }
    } catch {
        fail("the writer refused: \(error.localizedDescription)")
    }
} else {
    // The append route and its variations, kept so the two can be compared.
    let textSegment = "__DMPOCT"
    let writableSegment = "__DMPOCW"
    let codeFlags: UInt32 = 0x8000_0400

    let plans: [MachOWriter.SegmentPlan]
    switch mode {
    case "append":
        plans = [
            MachOWriter.SegmentPlan.executable(textSegment, sections: [
                MachOWriter.SectionPlan(name: "__dmpocx0", bytes: marker, flags: codeFlags),
                MachOWriter.SectionPlan(name: "__dmpocx1", bytes: [0xAA, 0xBB, 0xCC])
            ]),
            MachOWriter.SegmentPlan.writable(writableSegment, sections: [
                MachOWriter.SectionPlan(name: "__img", bytes: [0x01, 0x02, 0x03, 0x04])
            ])
        ]
    case "nopayload":
        plans = [
            MachOWriter.SegmentPlan.executable(textSegment, sections: [
                MachOWriter.SectionPlan(name: "__dmpocx0", bytes: [], flags: codeFlags),
                MachOWriter.SectionPlan(name: "__dmpocx1", bytes: [], flags: codeFlags)
            ]),
            MachOWriter.SegmentPlan.writable(writableSegment, sections: [
                MachOWriter.SectionPlan(name: "__img", bytes: [])
            ])
        ]
    case "harmless":
        plans = [
            MachOWriter.SegmentPlan.executable(textSegment, sections: [
                MachOWriter.SectionPlan(name: "__dmpocx0", bytes: marker, flags: 0)
            ])
        ]
    case "dataonly":
        plans = [
            MachOWriter.SegmentPlan.writable(writableSegment, sections: [
                MachOWriter.SectionPlan(name: "__img", bytes: [0x01, 0x02, 0x03, 0x04])
            ])
        ]
    default:
        fail("unknown mode \(mode); expected inplace, append, nopayload, harmless or dataonly")
    }

    do {
        let before = try MachO.parse(bytes, fileLength: length)
        try MachO.validate(before, fileLength: length)
        print("before: \(before.segments.count) segments, \(before.sections.count) sections, "
            + "\(before.commands.count) load commands, \(before.spareCommandBytes) spare command bytes, "
            + "code signature \(before.codeSignature == nil ? "absent" : "present")")
        let appended = try MachOWriter.append(plans, to: bytes, fileLength: length)
        result = appended.bytes
        print("after:  \(appended.image.segments.count) segments, \(appended.image.sections.count) sections, "
            + "\(appended.image.commands.count) load commands, \(result.count) bytes, "
            + "signature \(appended.removedCodeSignature ? "removed" : "was already absent")")
        for placed in appended.placed {
            print("placed: \(placed.segment),\(placed.section) at file \(placed.fileOffset) "
                + "address 0x\(String(placed.address, radix: 16)) size \(placed.size)")
        }
        let executable = appended.image.segments.filter { $0.initialProtection & 0x4 != 0 }
        print("executable segments: \(executable.count) — "
            + executable.map { $0.name }.joined(separator: ", "))
    } catch {
        fail("the writer refused: \(error.localizedDescription)")
    }
}

// The lookup `getsectiondata` makes, done again here so a placement that changed
// after validation cannot slip through. Only the in-place route writes into the
// reserved section, so only it is held to the marker.
if mode == "inplace" {
    do {
        let image = try MachO.parse(result, fileLength: UInt64(result.count))
        try MachO.validate(image, fileLength: UInt64(result.count))
        guard let section = image.section(reservedSegment, reservedSection) else {
            fail("\(reservedSegment),\(reservedSection) is not in the rewritten executable")
        }
        let start = Int(section.offset)
        guard start + marker.count <= result.count,
              Array(result[start..<(start + marker.count)]) == marker else {
            fail("the bytes at \(reservedSegment),\(reservedSection) are not the marker; they are "
                + "\(Array(result[start..<min(start + marker.count, result.count)]))")
        }
        guard image.codeSignature == nil else {
            fail("a code signature survived the rewrite")
        }
    } catch {
        fail("the rewritten executable does not validate: \(error.localizedDescription)")
    }
}

do {
    try Data(result).write(to: output)
} catch {
    fail("cannot write \(output.path): \(error.localizedDescription)")
}

print("wrote \(output.path)")
print("ok: the writer produced a structurally valid executable with the marker in "
    + "\(reservedSegment),\(reservedSection)")
