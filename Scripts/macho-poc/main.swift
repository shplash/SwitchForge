import Foundation
import Darwin

// Runs the Mach-O writer against a real executable and reports what it did.
//
// The unit tests prove the writer on synthetic fixtures, which cannot disagree with
// a mistake the fixtures were built to match. This runs the same writer on the
// executable the same CI run produced, and CI then reads the result with Apple's own
// `otool` and `codesign`, so the proof does not rest on this project's own parser.
//
// Usage: machopoc <executable> <output>
//
// What it does not prove: that iOS loads the result, or that `getsectiondata`
// returns the bytes written. That needs a sideloaded build on a device.

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("machopoc: \(message)\n".utf8))
    exit(1)
}

let arguments = CommandLine.arguments
guard arguments.count >= 3 else {
    fail("usage: machopoc <executable> <output>")
}

let input = URL(fileURLWithPath: arguments[1])
let output = URL(fileURLWithPath: arguments[2])

let data: Data
do {
    data = try Data(contentsOf: input)
} catch {
    fail("cannot read \(input.path): \(error.localizedDescription)")
}

let bytes = [UInt8](data)
let length = UInt64(bytes.count)
print("input: \(input.lastPathComponent), \(length) bytes")

// The marker the design uses: recognisable, and not machine code. Nothing executes
// it; the experiment is about whether the bytes come back, not about running them.
let marker = Array("SWFORGE".utf8)
let textSegment = "__DMPOCT"
let writableSegment = "__DMPOCW"

let plans = [
    MachOWriter.SegmentPlan.executable(textSegment, sections: [
        MachOWriter.SectionPlan(name: "__dmpocx0", bytes: marker, flags: 0x8000_0400),
        MachOWriter.SectionPlan(name: "__dmpocx1", bytes: [0xAA, 0xBB, 0xCC])
    ]),
    MachOWriter.SegmentPlan.writable(writableSegment, sections: [
        MachOWriter.SectionPlan(name: "__img", bytes: [0x01, 0x02, 0x03, 0x04])
    ])
]

let result: MachOWriter.Result
do {
    let before = try MachO.parse(bytes, fileLength: length)
    try MachO.validate(before, fileLength: length)
    print("before: \(before.segments.count) segments, \(before.sections.count) sections, "
        + "\(before.commands.count) load commands, \(before.spareCommandBytes) spare command bytes, "
        + "code signature \(before.codeSignature == nil ? "absent" : "present")")

    result = try MachOWriter.append(plans, to: bytes, fileLength: length)
} catch {
    fail("the writer refused: \(error.localizedDescription)")
}

print("after:  \(result.image.segments.count) segments, \(result.image.sections.count) sections, "
    + "\(result.image.commands.count) load commands, \(result.bytes.count) bytes, "
    + "signature \(result.removedCodeSignature ? "removed" : "was already absent")")
for placed in result.placed {
    print("placed: \(placed.segment),\(placed.section) at file \(placed.fileOffset) "
        + "address 0x\(String(placed.address, radix: 16)) size \(placed.size)")
}

// The lookup `getsectiondata` makes, done again here so a placement that changed
// after validation cannot slip through.
do {
    let image = try MachO.parse(result.bytes, fileLength: UInt64(result.bytes.count))
    try MachO.validate(image, fileLength: UInt64(result.bytes.count))
    guard let section = image.section(textSegment, "__dmpocx0") else {
        fail("\(textSegment),__dmpocx0 is not in the rewritten executable")
    }
    let start = Int(section.offset)
    guard start + marker.count <= result.bytes.count,
          Array(result.bytes[start..<(start + marker.count)]) == marker else {
        fail("the bytes at \(textSegment),__dmpocx0 are not the marker")
    }
    guard image.section(writableSegment, "__img") != nil else {
        fail("\(writableSegment),__img is not in the rewritten executable")
    }
    guard image.codeSignature == nil else {
        fail("a code signature survived the rewrite")
    }
} catch {
    fail("the rewritten executable does not validate: \(error.localizedDescription)")
}

do {
    try Data(result.bytes).write(to: output)
} catch {
    fail("cannot write \(output.path): \(error.localizedDescription)")
}

print("wrote \(output.path)")
print("ok: the writer produced a structurally valid executable with the marker section in it")
