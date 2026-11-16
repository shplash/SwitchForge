import Foundation
import CryptoKit

/// Finds a game's shader programs and writes them in the container stage 8 reads.
///
/// **What this is.** The extraction half of stage 7: the work `dm/gfx/tools/shader_split.py`
/// does before anything is translated. It scans the game's own bytes for the shader
/// programs a Switch title carries, pairs each one's control section with its code area,
/// and writes the `BTCDBTCD` packages, the `shader_map.tsv` table and the compute-shader
/// answer table `shader_facts.tsv` that `dmsh_build.py` consumes.
///
/// **What this is not.** It does not translate anything. NVN machine code in, MSL out is
/// the translator's job (`dmsh_xlate`, built from Ryujinx's shader compiler), and that is
/// not here. This file produces the input to translation; it does not perform it.
///
/// **Where each rule comes from.** Not from this project's guesses: every offset and every
/// check below is transcribed from `shader_split.py`, and each is named so it can be
/// checked against that file.
///
/// The control section is the NVN control information, and it is where a shader's shape is
/// readable:
///
/// | Offset | Field |
/// |---|---|
/// | `+0x00` | `0x98761234`, the control magic |
/// | `+0x20` | the section's own length, when it is `0x760..<0x880` |
/// | `+0x700` | where the c1 constant segment starts in the code area |
/// | `+0x704` | the code area's length, which must equal the area actually paired |
/// | `+0x748` | a compute shader's thread group, three `u32`s |
/// | `+0x754` | a compute shader's shared memory, in bytes |
///
/// The code area is the program itself:
///
/// | Offset | Field |
/// |---|---|
/// | `+0x00` | `0x12345678` graphics, `0x12345679` compute |
/// | `+0x30` | the SPH's first word; bits 10–13 are the stage (1 vertex, 2 hull, 3 domain, 4 geometry, 5 pixel) |
///
/// **A shader is identified by its content, not its address.** The key is
/// `sha256(first 0x880 control bytes + the code area)[:16]`, the same value the host's
/// `prog_get` computes, which is why a package written here is found by a map written here
/// and by nothing else. Many shaders share one control section and differ only in code, so
/// a key taken from the control section alone would select the wrong library.
///
/// **Three containers are read, because three cover most of what ships.** In order of how
/// much they find:
///
/// - **GLSLC output**, magic `0x19866891`: the Switch SDK's own shader compiler output.
///   One stage each, or several stages compiled together as one program. This is the most
///   common container by a wide margin, and it is what a title using the SDK's own toolchain
///   emits even when nothing else in this list applies.
/// - **BNSH**, magic `BNSH\0\0\0\0`: NintendoWare's shader archive, carried inside `bfsha`
///   files, effects, UI layouts and sometimes `main`. Its records are found through the
///   file's own pointer table rather than by scanning.
/// - **A bare control section**, paired with the code area immediately after or immediately
///   before it. This is the fallback for a shader whose container none of the above
///   recognises, and it is deliberate that it is last: it is the only reader that can pair
///   the wrong two things, so everything with a known container is taken first and a
///   control section already accounted for is never re-paired.
///
/// What is not read, and is named rather than silently missed: the engine-specific archives
/// (`casc`, `cpk`, `pkz`, `trpfs`, `gfpak`, Unity's bundles and serialized files, Unreal's
/// paks, and the rest of `shader_split.py`'s two dozen). Those need each engine's own
/// container reader, and a title whose shaders live only in one of them is reported as
/// having none rather than as having been split.
enum ShaderSplitter {

    // MARK: - The format's own constants

    /// The control section's magic, `0x98761234` little-endian.
    static let controlMagic: [UInt8] = [0x34, 0x12, 0x76, 0x98]
    /// A graphics code area's magic, `0x12345678` little-endian.
    static let graphicsCodeMagic: [UInt8] = [0x78, 0x56, 0x34, 0x12]
    /// A compute code area's magic, `0x12345679` little-endian.
    static let computeCodeMagic: [UInt8] = [0x79, 0x56, 0x34, 0x12]
    /// A GLSLC compiler output, `0x19866891` little-endian.
    static let glslcMagic: [UInt8] = [0x91, 0x68, 0x86, 0x19]
    /// A NintendoWare shader archive.
    static let bnshMagic: [UInt8] = Array("BNSH\u{0}\u{0}\u{0}\u{0}".utf8)

    /// The most control bytes a key hashes, which is also the shortest a control section is
    /// expected to be. `ctl_len` in `shader_split.py` reads `+0x20` and only trusts it when
    /// it lands in `0x760..<0x880`; anything else means `0x880`.
    static let controlKeyBytes = 0x880
    /// The shortest control section `+0x20` is allowed to name.
    static let controlShortest = 0x760
    /// An NVN2 control section hashes this much, with `+0x30` zeroed (the host's `keys_hash`).
    static let controlKeyBytesNVN2 = 0x48

    /// The most a single shader's code area may be. A code area is instructions for one
    /// stage and is kilobytes in every sample upstream records; this bound stops a damaged
    /// control section asking for a slice of the whole game.
    static let maxCodeBytes = 16 * 1024 * 1024
    /// The most control bytes a section may claim.
    static let maxControlBytes = 0x10000

    /// The most of one file this will scan. A RomFS of a large game holds files far bigger
    /// than any shader container, and reading them whole would be the allocation that gets
    /// the app killed. A file past this is reported, not silently skipped.
    static let maxScannedBytes = 512 * 1024 * 1024

    // MARK: - What was found

    enum Stage: String, CaseIterable {
        case vertex = "vs"
        case hull = "hs"
        case domain = "ds"
        case geometry = "gs"
        case pixel = "ps"
        case compute = "cs"

        /// `STAGE_NAME`, the long word `shader_map.tsv`'s third column holds.
        var mapWord: String {
            switch self {
            case .vertex: return "vertex"
            case .hull: return "hull"
            case .domain: return "domain"
            case .geometry: return "geometry"
            case .pixel: return "pixel"
            case .compute: return "compute"
            }
        }

        var label: String {
            switch self {
            case .vertex: return "vertex"
            case .hull: return "hull"
            case .domain: return "domain"
            case .geometry: return "geometry"
            case .pixel: return "pixel"
            case .compute: return "compute"
            }
        }
    }

    /// One shader, with both halves the translator needs.
    struct Found {
        var key: String
        var stage: Stage
        var control: [UInt8]
        var code: [UInt8]
        /// Where it was found, in the shape a map row's fifth column takes.
        var source: String
    }

    /// A compute shader's answer, the only fact the machine code does not carry.
    struct Fact: Equatable {
        var local: [UInt32]
        var shared: UInt32
    }

    /// What one file to scan is called and what it holds.
    struct Input {
        /// The label a map row's source column uses, e.g. `main` or `RomFS/engine/x.bin`.
        var label: String
        var bytes: [UInt8]
    }

    struct Scan {
        var shaders: [Found] = []
        var facts: [String: Fact] = [:]
        /// A shader found twice with different bytes, which is a refusal rather than a choice.
        var conflicts: [String] = []
        /// Container hits that could not be paired, with the reason. Reported, not hidden.
        var refusals: [String] = []
        /// Files too large to scan, so the count is never read as "this game has none".
        var skipped: [String] = []
        var perStage: [Stage: Int] {
            var out: [Stage: Int] = [:]
            for shader in shaders { out[shader.stage, default: 0] += 1 }
            return out
        }
    }

    /// The files a split produces, ready to be written.
    struct Output {
        /// `<stage>_<group>.bin` and its bytes.
        var packages: [(name: String, bytes: [UInt8])]
        /// `shader_map.tsv`, exactly as `shader_split.py` writes it.
        var map: String
        /// `shader_facts.tsv`: one row per compute shader.
        var facts: String
        var count: Int
        var perStage: [Stage: Int]
        var conflicts: [String]
        var refusals: [String]
        var skipped: [String]
    }

    // MARK: - Reading the two halves

    /// The number of control bytes a key hashes: `ctl_len` in `shader_split.py`.
    ///
    /// `+0x20` holds the section's own length, but only when it lands in `0x760..<0x880`:
    /// SDK 10's *Super Mario 3D World + Bowser's Fury* has 2,888 control sections of
    /// `0x850` bytes with other data right after them, so a rule that always read
    /// `0x880` would hash a neighbour's bytes into the key and every one of them would miss.
    static func controlKeyLength(_ control: [UInt8]) -> Int {
        if isNVN2(control) { return controlKeyBytesNVN2 }
        guard control.count >= 0x24 else { return controlKeyBytes }
        let named = Int(u32(control, 0x20))
        return (named >= controlShortest && named < controlKeyBytes) ? named : controlKeyBytes
    }

    /// Whether this is an NVN2 (Switch 2) control section: version `0xc9` at `+4`.
    static func isNVN2(_ control: [UInt8]) -> Bool {
        control.count >= controlKeyBytesNVN2
            && Array(control[0..<4]) == controlMagic
            && control[4] == 0xc9 && control[5] == 0 && control[6] == 0 && control[7] == 0
    }

    /// The control bytes the key hashes, which for NVN2 zeroes `+0x30` as the host does.
    static func keyControl(_ control: [UInt8]) -> [UInt8] {
        var bytes = Array(control.prefix(controlKeyLength(control)))
        if isNVN2(control), bytes.count >= 0x34 {
            for index in 0x30..<0x34 { bytes[index] = 0 }
        }
        return bytes
    }

    /// A shader's key: `sha256(control bytes + code area)` cut to 16 hex digits.
    static func key(control: [UInt8], code: [UInt8]) -> String {
        var hasher = SHA256()
        hasher.update(data: Data(keyControl(control)))
        hasher.update(data: Data(code))
        return hasher.finalize().prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// A graphics code area's stage, from its SPH word: `sph_stage` in `shader_split.py`.
    ///
    /// Bits 10–13 hold the shader type. A zero there with type 1 is also a vertex shader,
    /// because *Catherine: Full Body*'s GLSLC writes 0 in every vertex shader where other
    /// games write 1, and Ryujinx reads a graphics header's 0 as a vertex shader too.
    static func graphicsStage(_ code: [UInt8]) -> Stage? {
        guard code.count >= 0x34 else { return nil }
        let word = u32(code, 0x30)
        let bits = (word >> 10) & 0xf
        if bits == 0 && word & 0x1f == 1 { return .vertex }
        switch bits {
        case 1: return .vertex
        case 2: return .hull
        case 3: return .domain
        case 4: return .geometry
        case 5: return .pixel
        default: return nil
        }
    }

    /// A shader's stage from its control section and code area: `glslc_stage`.
    ///
    /// Compute is decided first and from two signals, because SDK 6 and SDK 10 both write
    /// compute code areas with **no** `0x12345679` header — the instructions start at `+0`,
    /// and only a compute control section fills the thread group at `+0x748`. A stage that
    /// relied on the header alone would find no compute shader in either SDK.
    static func stage(control: [UInt8], code: [UInt8]) -> Stage? {
        if isNVN2(control) {
            if control.count > 0x56 {
                switch control[0x56] {
                case 5: return .compute
                case 6, 7: return nil   // task and mesh: no package name, so nothing to write
                default: break
                }
            }
            return graphicsStage([UInt8](repeating: 0, count: 0x30) + code.prefix(4))
        }
        let magic = Array(code.prefix(4))
        let headerlessCompute = magic != computeCodeMagic
            && magic != graphicsCodeMagic
            && control.count >= 0x754
            && threadGroup(control).map { $0.contains(where: { $0 != 0 }) } == true
        if magic == computeCodeMagic || headerlessCompute { return .compute }
        if magic == graphicsCodeMagic { return graphicsStage(code) }
        return nil
    }

    /// A compute shader's thread group: three `u32` at `+0x748` (NVN2: `+0x58`).
    static func threadGroup(_ control: [UInt8]) -> [UInt32]? {
        let at = isNVN2(control) ? 0x58 : 0x748
        guard control.count >= at + 12 else { return nil }
        return [u32(control, at), u32(control, at + 4), u32(control, at + 8)]
    }

    /// A compute shader's shared memory in bytes: `+0x754` (NVN2: `+0x64`).
    static func sharedMemory(_ control: [UInt8]) -> UInt32? {
        let at = isNVN2(control) ? 0x64 : 0x754
        guard control.count >= at + 4 else { return nil }
        return u32(control, at)
    }

    /// Why a control section and code area do not belong together, or nil when they do.
    ///
    /// The agreement between `+0x704` and the code area's real length is the check that
    /// matters: it is what stops a control section being paired with a neighbour's code,
    /// which would produce a valid-looking record that translates to nonsense.
    static func disagreement(stage: Stage, control: [UInt8], code: [UInt8]) -> String? {
        guard Array(control.prefix(4)) == controlMagic, control.count >= 0x24 else {
            return "it does not start with the control magic"
        }
        guard control.count >= controlKeyLength(control) || isNVN2(control) else {
            return "it is \(control.count) bytes and claims \(controlKeyLength(control))"
        }
        if isNVN2(control) {
            guard control.count >= 0x48 else { return "the NVN2 control section is too short" }
            guard Int(u32(control, 0x44)) == code.count else {
                return "control +0x44 is \(u32(control, 0x44)) and the code area is \(code.count) bytes"
            }
            return nil
        }
        let magic = Array(code.prefix(4))
        if stage == .compute {
            // Compute code may legitimately carry no header at all, which is why only a
            // graphics magic is refused here.
            if magic == graphicsCodeMagic {
                return "a compute shader's code area carries the graphics magic"
            }
        } else if magic != graphicsCodeMagic {
            return "a graphics shader's code area does not carry the graphics magic"
        }
        guard control.count >= 0x708 else { return "the control section is too short to name a code length" }
        let named = u32(control, 0x704)
        guard Int(named) == code.count else {
            return "control +0x704 is \(named) and the code area is \(code.count) bytes"
        }
        return nil
    }

    // MARK: - The containers

    /// The most files an archive may be opened through. A Unity bundle holding a bundle is
    /// ordinary; a chain of them is not, and an unbounded descent through a damaged header
    /// would never end.
    static let maxArchiveDepth = 3

    /// Every shader in one buffer, from all three containers — and from inside any engine
    /// archive the buffer turns out to be.
    ///
    /// **Why an archive is opened first.** A game built on Unity or Unreal keeps its shaders
    /// inside that engine's archive, and the archive's bytes are compressed: the three
    /// readers below see nothing in them. So a recognised archive is unpacked, each entry is
    /// scanned as if it were its own file, and the archive's own refusals are carried into
    /// the scan. A container that is recognised and cannot be read is reported by name, which
    /// is the difference between "this game has no shaders" and "this game's shaders are in a
    /// CPK, and that reader is not built".
    static func scan(_ input: Input, into out: inout Scan, depth: Int = 0) {
        if input.bytes.count > maxScannedBytes {
            out.skipped.append("\(input.label): \(ByteText.string(Int64(input.bytes.count))), past the "
                + "\(ByteText.string(Int64(maxScannedBytes))) this scans")
            return
        }
        if let kind = EngineArchive.recognise(input.bytes) {
            guard depth < maxArchiveDepth else {
                out.refusals.append("\(input.label): it is a \(kind.rawValue) nested more than "
                    + "\(maxArchiveDepth) deep, which is not a shape this opens")
                return
            }
            let listing = EngineArchive.unpack(input.bytes, kind: kind)
            out.refusals.append(contentsOf: listing.refusals)
            for entry in listing.entries {
                scan(
                    Input(label: "\(input.label)/\(entry.name)", bytes: entry.bytes),
                    into: &out,
                    depth: depth + 1
                )
            }
            return
        }
        var taken = Set<Int>()
        scanBNSH(input, into: &out, taken: &taken)
        scanGLSLCOutputs(input, into: &out, taken: &taken)
        scanBareControlSections(input, into: &out, taken: &taken)
    }

    /// The GLSLC compiler's own outputs: `glslc_shaders` in `shader_split.py`.
    ///
    /// The header is `+0x44` = the whole output's length, `+0x4c` = how many sections it
    /// holds, and the first section header at `+0x90`, `0x90` apart. A section header is
    /// `{u32 size, u32 data offset, u32 type}`, type 0 meaning GPU code, and a GPU code
    /// section names its two halves at `+0x30` and `+0x34` from the section's own data.
    ///
    /// An output holding one stage keeps its control section where the output's own bytes
    /// put it and its code area directly after; an output holding several was compiled as
    /// one program and is read through the section headers, because only they say where
    /// each stage starts.
    ///
    /// The magic is four bytes, so false hits are certain and only outputs that pass the
    /// whole triple check are kept: the control magic, a control length that is a multiple
    /// of four and at least `0x760`, and `+0x704` agreeing with the code area's length.
    static func scanGLSLCOutputs(_ input: Input, into out: inout Scan, taken: inout Set<Int>) {
        let bytes = input.bytes
        var search = 0
        while search < bytes.count - 4 {
            guard let start = find(glslcMagic, in: bytes, from: search, to: bytes.count) else { break }
            search = start + 4
            let layout = glslcLayout(bytes, at: start)
            guard layout.count > 0, layout.count <= 16 else { continue }
            guard layout.size > controlShortest, layout.size <= bytes.count - start else { continue }
            let end = start + layout.size

            // Several stages compiled as one program: every GPU code section is read
            // through the header, and they must all be distinguishable.
            if count(of: controlMagic, in: bytes, from: start, to: end) > 1 {
                for section in glslcSections(bytes, at: start, size: layout.size) ?? [] {
                    guard let stage = stage(control: section.control, code: section.code),
                          disagreement(stage: stage, control: section.control, code: section.code) == nil
                    else { continue }
                    record(stage: stage, control: section.control, code: section.code,
                           source: "\(input.label)#GLSLC@0x\(String(start, radix: 16))#var",
                           controlOffset: section.controlOffset, into: &out, taken: &taken)
                }
                continue
            }

            // One stage: the control section is wherever the output put it.
            guard let controlAt = find(controlMagic, in: bytes, from: start, to: end) else { continue }
            var control: [UInt8] = []
            var code: [UInt8] = []
            // Named `readStage`, not `stage`: a local called `stage` would shadow the
            // `stage(control:code:)` function this block has to call.
            var readStage: Stage?
            var usedControlOffset = controlAt
            if controlAt + 0x708 <= end {
                let controlLength = Int(u32(bytes, controlAt + 0x20))
                let codeLength = Int(u32(bytes, controlAt + 0x704))
                if controlLength >= controlShortest, controlLength % 4 == 0,
                   controlLength <= maxControlBytes, codeLength <= maxCodeBytes,
                   controlAt + controlLength + codeLength <= end {
                    control = Array(bytes[controlAt..<(controlAt + controlLength)])
                    let codeStart = controlAt + controlLength
                    code = Array(bytes[codeStart..<(codeStart + codeLength)])
                    if let found = stage(control: control, code: code),
                       disagreement(stage: found, control: control, code: code) == nil {
                        readStage = found
                    }
                }
            }
            // SDK 4's GLSLC writes control sections whose `+0x20` runs twelve bytes short,
            // so the code area is not right after them; the output's own section header
            // says where both are. Only an output the rule above rejected is read this way.
            if readStage == nil {
                let sections = glslcSections(bytes, at: start, size: layout.size) ?? []
                guard sections.count == 1 else { continue }
                control = sections[0].control
                code = sections[0].code
                usedControlOffset = sections[0].controlOffset
                guard let found = stage(control: control, code: code),
                      disagreement(stage: found, control: control, code: code) == nil else { continue }
                readStage = found
            }
            guard let readStage else { continue }
            record(stage: readStage, control: control, code: code,
                   source: "\(input.label)#GLSLC@0x\(String(start, radix: 16))",
                   controlOffset: usedControlOffset, into: &out, taken: &taken)
        }
    }

    /// A GLSLC output's header: the whole length, the section count, the first section
    /// header's offset and the distance between headers.
    static func glslcLayout(_ bytes: [UInt8], at start: Int) -> (size: Int, count: Int, first: Int, stride: Int) {
        guard start >= 0, start + 0x50 <= bytes.count else { return (0, 0, 0x90, 0x90) }
        // An NVN2 output keeps the same section-header fields, further along.
        if start + 0x68 <= bytes.count, u32(bytes, start + 0x30) == 0xc9, u32(bytes, start + 0x44) == 0 {
            return (Int(u32(bytes, start + 0x5c)), Int(u32(bytes, start + 0x64)), 0xa8, 0x98)
        }
        return (Int(u32(bytes, start + 0x44)), Int(u32(bytes, start + 0x4c)), 0x90, 0x90)
    }

    /// Every GPU code section of a GLSLC output, from its section headers.
    ///
    /// `controlOffset` is where the section's control bytes sit in the whole file, so the
    /// bare reader knows this control section is already accounted for.
    static func glslcSections(
        _ bytes: [UInt8], at start: Int, size: Int
    ) -> [(control: [UInt8], code: [UInt8], controlOffset: Int)]? {
        let layout = glslcLayout(bytes, at: start)
        guard layout.count > 0, layout.count <= 16 else { return nil }
        guard start + layout.first + layout.stride * layout.count <= bytes.count else { return nil }
        var out: [(control: [UInt8], code: [UInt8], controlOffset: Int)] = []
        for index in 0..<layout.count {
            let header = start + layout.first + layout.stride * index
            guard header + 0x40 <= bytes.count else { return nil }
            let sectionSize = Int(u32(bytes, header))
            let sectionOffset = Int(u32(bytes, header + 4))
            let type = u32(bytes, header + 8)
            if type != 0 { continue }
            let controlOffset = Int(u32(bytes, header + 0x30))
            let codeOffset = Int(u32(bytes, header + 0x34))
            let codeLength = Int(u32(bytes, header + 0x38))
            let controlLength = Int(u32(bytes, header + 0x3c))
            guard sectionOffset + sectionSize <= size,
                  controlOffset + controlLength <= sectionSize,
                  codeOffset + codeLength <= sectionSize,
                  controlLength <= maxControlBytes, codeLength <= maxCodeBytes else { return nil }
            let controlStart = start + sectionOffset + controlOffset
            let codeStart = start + sectionOffset + codeOffset
            guard controlStart + controlLength <= bytes.count,
                  codeStart + codeLength <= bytes.count else { return nil }
            out.append((
                control: Array(bytes[controlStart..<(controlStart + controlLength)]),
                code: Array(bytes[codeStart..<(codeStart + codeLength)]),
                controlOffset: controlStart
            ))
        }
        return out
    }

    /// NintendoWare's shader archive: `bnsh_shaders` in `shader_split.py`.
    ///
    /// The file holds a pointer table, not a sequence, so its records are reached through
    /// its own offsets rather than by scanning for magic:
    ///
    ///     +0x60  'grsc'
    ///     +0x7c  the variation count (u32)
    ///     +0x80  the variation table's offset, relative to the archive
    ///     a variation, +0x10 into each 0x40-byte record, points at its program
    ///     a program holds six stage pointers from +0x08: vertex, hull, domain, geometry, pixel, compute
    ///     a stage descriptor: +0x08 control offset, +0x10 code offset, +0x18 code length, +0x1c control length
    ///
    /// Every offset is relative to the archive's start, which is why a BNSH embedded in a
    /// larger file needs no unpacking: the archive is read where it lies.
    static func scanBNSH(_ input: Input, into out: inout Scan, taken: inout Set<Int>) {
        let bytes = input.bytes
        var search = 0
        while search < bytes.count - 8 {
            guard let base = find(bnshMagic, in: bytes, from: search, to: bytes.count) else { break }
            search = base + 8
            guard base + 0x88 <= bytes.count else { continue }
            guard Array(bytes[(base + 0x60)..<(base + 0x64)]) == Array("grsc".utf8) else {
                out.refusals.append("\(input.label) BNSH @0x\(String(base, radix: 16)): no grsc block")
                continue
            }
            let variations = Int(u32(bytes, base + 0x7c))
            guard variations > 0, variations <= 0x10000 else { continue }
            let variationsAt = Int(u64(bytes, base + 0x80))
            for index in 0..<variations {
                let entry = base + variationsAt + 0x40 * index + 0x10
                guard entry + 8 <= bytes.count else { break }
                let program = Int(u64(bytes, entry))
                guard program != 0 else { continue }
                for (slot, stage) in Stage.allCases.enumerated() {
                    let descriptorAt = base + program + 8 + 8 * slot
                    guard descriptorAt + 8 <= bytes.count else { continue }
                    let descriptor = Int(u64(bytes, descriptorAt))
                    guard descriptor != 0 else { continue }
                    if let pair = bnshPair(bytes, base: base, descriptor: descriptor) {
                        record(stage: stage, control: pair.control, code: pair.code,
                               source: "\(input.label)#BNSH@0x\(String(base, radix: 16))#var\(index)",
                               controlOffset: pair.controlOffset, into: &out, taken: &taken)
                    } else {
                        out.refusals.append(
                            "\(input.label) BNSH @0x\(String(base, radix: 16)) variation \(index) \(stage.rawValue): "
                                + "its descriptor does not name a control section and code area inside the file"
                        )
                    }
                }
            }
        }
    }

    /// One BNSH stage descriptor's two halves, or nil when its offsets leave the file.
    private static func bnshPair(
        _ bytes: [UInt8], base: Int, descriptor: Int
    ) -> (control: [UInt8], code: [UInt8], controlOffset: Int)? {
        guard descriptor + 0x20 <= bytes.count else { return nil }
        let controlAt = Int(u64(bytes, base + descriptor + 8))
        let codeAt = Int(u64(bytes, base + descriptor + 0x10))
        let codeLength = Int(u32(bytes, base + descriptor + 0x18))
        let controlLength = Int(u32(bytes, base + descriptor + 0x1c))
        guard controlLength >= 0x24, controlLength <= maxControlBytes else { return nil }
        guard codeLength > 0, codeLength <= maxCodeBytes else { return nil }
        let controlStart = base + controlAt
        let codeStart = base + codeAt
        guard controlStart + controlLength <= bytes.count, codeStart + codeLength <= bytes.count else {
            return nil
        }
        let control = Array(bytes[controlStart..<(controlStart + controlLength)])
        let code = Array(bytes[codeStart..<(codeStart + codeLength)])
        guard Array(control.prefix(4)) == controlMagic else { return nil }
        return (control, code, controlStart)
    }

    /// Control sections in no known container: `raw_shaders` in `shader_split.py`.
    ///
    /// A shader compiled offline has its control section and its code area sitting next to
    /// each other with nothing naming them. The code area is either right after the control
    /// section's own length, rounded up to 16 bytes, or right before it.
    ///
    /// **Both neighbours can look right**, which is why this reader runs last and takes no
    /// control section an earlier reader already used: a code area that passes every check
    /// can still be the neighbour's, and pairing it here would produce a record that is
    /// internally consistent and translated from the wrong bytes.
    static func scanBareControlSections(_ input: Input, into out: inout Scan, taken: inout Set<Int>) {
        let bytes = input.bytes
        var search = 0
        while search < bytes.count - 4 {
            guard let at = find(controlMagic, in: bytes, from: search, to: bytes.count) else { break }
            search = at + 4
            // A control section a container reader already paired is not paired again: its
            // neighbour would pass the same checks and produce a second shader that is not
            // one. This is the check the comment above promises, and it needs the offset,
            // which is why `taken` holds offsets and not keys.
            guard !taken.contains(at) else { continue }
            guard at % 4 == 0 else { continue }
            guard at + 0x708 <= bytes.count else { continue }
            let controlLength = Int(u32(bytes, at + 0x20))
            let codeLength = Int(u32(bytes, at + 0x704))
            guard controlLength >= 0x24, controlLength <= maxControlBytes else { continue }
            guard codeLength > 0, codeLength <= maxCodeBytes else { continue }
            guard at + controlLength <= bytes.count else { continue }
            let control = Array(bytes[at..<(at + controlLength)])

            // After the control section, at 16-byte alignment; then before it.
            var candidates: [Int] = []
            let after = (at + controlLength + 15) & ~15
            if after + codeLength <= bytes.count { candidates.append(after) }
            if at - codeLength >= 0 { candidates.append(at - codeLength) }

            var placed = false
            for codeAt in candidates {
                let code = Array(bytes[codeAt..<(codeAt + codeLength)])
                // A code area that holds a control magic is another shader's, not this one's.
                guard find(controlMagic, in: code, from: 0, to: code.count) == nil else { continue }
                guard let stage = stage(control: control, code: code),
                      disagreement(stage: stage, control: control, code: code) == nil else { continue }
                record(stage: stage, control: control, code: code,
                       source: "\(input.label)#RAW@0x\(String(at, radix: 16))",
                       controlOffset: at, into: &out, taken: &taken)
                placed = true
                break
            }
            if !placed {
                out.refusals.append(
                    "\(input.label) control section @0x\(String(at, radix: 16)): no code area of "
                        + "\(codeLength) bytes either side of it passes the check"
                )
            }
        }
    }

    // MARK: - Recording

    /// Files one shader, or notes that the same key was found with different bytes.
    ///
    /// `controlOffset` is where the control section sits in the file being scanned. It is
    /// recorded in `taken` so the bare reader, which runs last, does not pair a control
    /// section a container reader already accounted for: re-pairing one with a different
    /// neighbour's code area would produce a second, internally consistent shader that is
    /// not one.
    private static func record(
        stage: Stage,
        control: [UInt8],
        code: [UInt8],
        source: String,
        controlOffset: Int,
        into out: inout Scan,
        taken: inout Set<Int>
    ) {
        let key = key(control: control, code: code)
        taken.insert(controlOffset)
        if let existing = out.shaders.firstIndex(where: { $0.key == key }) {
            // The key hashes the control section's first bytes and the whole code area, so
            // two shaders share a key only when those bytes are identical — which is what
            // makes a key an identity rather than a label. Code that differs under one key
            // means the hash collided, and writing both would give one package two records
            // under one key, which `ShaderPackage.records` refuses to read at all.
            if out.shaders[existing].code != code {
                out.conflicts.append(
                    "the key \(key) is at \(out.shaders[existing].source) and at \(source), and the "
                        + "two hold different code under it"
                )
            }
            return
        }
        out.shaders.append(Found(key: key, stage: stage, control: control, code: code, source: source))
        if stage == .compute {
            if let group = threadGroup(control), group.allSatisfy({ $0 > 0 }) {
                let shared = sharedMemory(control) ?? 0
                out.facts[key] = Fact(local: group, shared: (shared + 15) / 16 * 16)
            } else {
                out.refusals.append(
                    "compute shader \(key) at \(source): its control section names no thread group, "
                        + "so the translator would have no answer for it"
                )
            }
        }
    }

    // MARK: - Writing the files

    /// The group a shader's package is named for: the file it came from, reduced to a name a
    /// package can carry.
    ///
    /// A source is `main#GLSLC@0x1234`, so everything from the `#` is dropped first; then the
    /// last path component, then its extension, then anything outside `[A-Za-z0-9_]`.
    /// `main` stays `main`, and `RomFS/engine/node.lua` becomes `node`. Two files whose names
    /// reduce to the same group share a package, which is what `<stage>_<group>.bin` means:
    /// one file per stage and group, holding one record per key.
    static func groupName(for source: String) -> String {
        let beforeMarker = source.split(separator: "#", maxSplits: 1).first.map(String.init) ?? source
        let last = beforeMarker.split(separator: "/").last.map(String.init) ?? beforeMarker
        let stem = last.split(separator: ".", maxSplits: 1).first.map(String.init) ?? last
        let cleaned = stem.map { character -> Character in
            guard character.isASCII,
                  character.isLetter || character.isNumber || character == "_" else { return "_" }
            return character
        }
        let text = String(cleaned)
        return text.isEmpty ? "x" : text
    }

    /// The packages, the map and the answer table, from the shaders found.
    ///
    /// Each record is `BTCDBTCD` + the key's 8 bytes + zeros to `0x38` + the code area + the
    /// control section, with the two lengths at `+0x28` and `+0x2c`. A record is found by
    /// its key, never by its index, which is why the map's second column is informational.
    static func output(from scan: Scan, groupOf: (String) -> String) throws -> Output {
        guard scan.conflicts.isEmpty else {
            throw Failure.conflictingCopies(scan.conflicts)
        }
        guard !scan.shaders.isEmpty else { throw Failure.noShaders(scan.refusals, scan.skipped) }

        // Sorted by group, then source, then key, so the same input gives byte-identical
        // files: a map whose row order moved between two runs would name different indices.
        let ordered = scan.shaders.sorted {
            let a = (groupOf($0.source), $0.source, $0.key)
            let b = (groupOf($1.source), $1.source, $1.key)
            if a.0 != b.0 { return a.0 < b.0 }
            if a.1 != b.1 { return a.1 < b.1 }
            return a.2 < b.2
        }

        var packages: [(name: String, bytes: [UInt8])] = []
        var index: [String: Int] = [:]
        var position: [String: Int] = [:]
        var rows: [(name: String, index: Int, stage: String, key: String, source: String)] = []
        for shader in ordered {
            let name = "\(shader.stage.rawValue)_\(groupOf(shader.source)).bin"

            // A record is `BTCDBTCD`, the key's 8 bytes, zeros to 0x38, the code area, then the
            // control section: `shader_split.py`'s layout, and the one `ShaderPackage.parse`
            // reads back. The two lengths at +0x28 and +0x2c are what it splits on.
            guard let keyBytes = hexBytes(shader.key, count: ShaderPackage.keyLength) else {
                throw Failure.badKey(shader.key)
            }
            var record = ShaderPackage.recordMagic
            record.append(contentsOf: keyBytes)
            record.append(contentsOf: [UInt8](
                repeating: 0,
                count: ShaderPackage.headerSize - ShaderPackage.recordMagic.count - keyBytes.count
            ))
            writeU32(&record, ShaderPackage.controlLengthOffset, UInt32(shader.control.count))
            writeU32(&record, ShaderPackage.codeLengthOffset, UInt32(shader.code.count))
            record.append(contentsOf: shader.code)
            record.append(contentsOf: shader.control)

            // A record is split at its header's offsets, so a marker inside either half would
            // make the package unreadable. `shader_split.py` refuses the same two shapes.
            guard find(ShaderPackage.recordMagic, in: record, from: ShaderPackage.headerSize, to: record.count) == nil else {
                throw Failure.markerInsideRecord(shader.key, shader.source)
            }
            guard find(controlMagic, in: shader.code, from: 0, to: shader.code.count) == nil else {
                throw Failure.controlMagicInsideCode(shader.key, shader.source)
            }

            let slot: Int
            if let existing = index[name] {
                slot = existing
            } else {
                slot = packages.count
                index[name] = slot
                packages.append((name: name, bytes: []))
            }
            let at = position[name] ?? 0
            position[name] = at + 1
            packages[slot].bytes.append(contentsOf: record)
            rows.append((name, at, shader.stage.mapWord, shader.key, shader.source))
        }

        var map = [
            "# kind: evidence  control section + code area keys found in the game's own files",
            "# column 5 records where each key first appears; no PC shader pairing supplied",
            "package\tindex\tstage\tdm_ctl_sha16\tsource"
        ]
        for row in rows {
            map.append("\(row.name)\t\(row.index)\t\(row.stage)\t\(row.key)\t\(row.source)")
        }

        var facts = [
            "# Answer table for translation queries (generated on the device): key <TAB> fact JSON.",
            "# Only the thread group and shared memory of compute shaders, taken from the control",
            "# section; every other query gets the translator's default."
        ]
        for key in scan.facts.keys.sorted() {
            guard let fact = scan.facts[key] else { continue }
            let local = fact.local.map(String.init).joined(separator: ",")
            facts.append("\(key)\t{\"local\":[\(local)],\"shared\":\(fact.shared)}")
        }

        return Output(
            packages: packages,
            map: map.joined(separator: "\n") + "\n",
            facts: facts.joined(separator: "\n") + "\n",
            count: scan.shaders.count,
            perStage: scan.perStage,
            conflicts: scan.conflicts,
            refusals: scan.refusals,
            skipped: scan.skipped
        )
    }

    enum Failure: LocalizedError {
        case noShaders([String], [String])
        case conflictingCopies([String])
        case markerInsideRecord(String, String)
        case controlMagicInsideCode(String, String)
        case badKey(String)

        var errorDescription: String? {
            switch self {
            case .noShaders(let refusals, let skipped):
                var text = "No shader program was found in this game's files. The readers for the "
                    + "SDK's own shader compiler output, NintendoWare's BNSH archives and a bare "
                    + "control section all came back empty, and so did the engine archives that "
                    + "were opened: Unity bundles and uncompressed Unreal paks."
                if !skipped.isEmpty {
                    text += " Files too large to scan: " + skipped.joined(separator: "; ") + "."
                }
                if !refusals.isEmpty {
                    text += " Candidates that did not pass the check: "
                        + refusals.prefix(8).joined(separator: "; ") + "."
                }
                text += " What is still not read: a CRI CPK and a Capcom PAK are recognised and "
                    + "named, but their entry tables are not parsed, and a Unreal pak whose entries "
                    + "are compressed is refused by name rather than unpacked. A game whose shaders "
                    + "are in one of those needs that container's own reader."
                return text
            case .conflictingCopies(let conflicts):
                return "Two shaders were found with the same key and different bytes: "
                    + conflicts.joined(separator: "; ")
                    + ". Writing either would translate the wrong bytes for whoever asks for the other."
            case .markerInsideRecord(let key, let source):
                return "The shader \(key) from \(source) holds the record marker inside itself, so a "
                    + "package holding it would be split at the wrong place."
            case .controlMagicInsideCode(let key, let source):
                return "The shader \(key) from \(source) holds a control magic inside its code area, so "
                    + "the translator would read the record wrongly."
            case .badKey(let key):
                return "\"\(key)\" is not a shader key: a key is \(ShaderPackage.keyLength) bytes of "
                    + "SHA-256 as \(ShaderPackage.keyLength * 2) lower-case hex digits, and a record "
                    + "whose header cannot carry it would be found by nothing."
            }
        }
    }

    // MARK: - Bytes

    static func u32(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        guard at >= 0, at + 4 <= bytes.count else { return 0 }
        return UInt32(bytes[at])
            | UInt32(bytes[at + 1]) << 8
            | UInt32(bytes[at + 2]) << 16
            | UInt32(bytes[at + 3]) << 24
    }

    static func u64(_ bytes: [UInt8], _ at: Int) -> UInt64 {
        guard at >= 0, at + 8 <= bytes.count else { return 0 }
        var value: UInt64 = 0
        for index in (0..<8).reversed() { value = value << 8 | UInt64(bytes[at + index]) }
        return value
    }

    /// A hex string as bytes, or nil when it is not exactly `count` bytes of hex.
    ///
    /// A record's header carries the key as raw bytes at `+0x08`, so a key that is not
    /// sixteen hex digits has no header it can be written into — and a record whose key is
    /// wrong is found by nothing, which is the one failure the format cannot express.
    static func hexBytes(_ text: String, count: Int) -> [UInt8]? {
        guard text.count == count * 2 else { return nil }
        var out: [UInt8] = []
        out.reserveCapacity(count)
        var index = text.startIndex
        for _ in 0..<count {
            let next = text.index(index, offsetBy: 2)
            guard let byte = UInt8(text[index..<next], radix: 16) else { return nil }
            out.append(byte)
            index = next
        }
        return out
    }

    private static func writeU32(_ bytes: inout [UInt8], _ at: Int, _ value: UInt32) {
        guard at >= 0, at + 4 <= bytes.count else { return }
        for index in 0..<4 { bytes[at + index] = UInt8(truncatingIfNeeded: value >> (8 * UInt32(index))) }
    }

    /// The first place `pattern` appears in `bytes` at or after `from` and before `to`.
    static func find(_ pattern: [UInt8], in bytes: [UInt8], from: Int, to: Int) -> Int? {
        guard !pattern.isEmpty else { return nil }
        let limit = min(to, bytes.count)
        let last = limit - pattern.count
        guard from >= 0, from <= last else { return nil }
        let first = pattern[0]
        var at = from
        while at <= last {
            if bytes[at] == first {
                var matched = true
                for index in 1..<pattern.count where bytes[at + index] != pattern[index] {
                    matched = false
                    break
                }
                if matched { return at }
            }
            at += 1
        }
        return nil
    }

    private static func count(of pattern: [UInt8], in bytes: [UInt8], from: Int, to: Int) -> Int {
        var found = 0
        var at = from
        while let hit = find(pattern, in: bytes, from: at, to: to) {
            found += 1
            at = hit + 1
        }
        return found
    }
}
