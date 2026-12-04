import Foundation
#if canImport(SFX18Producer)
import SFX18Producer
#endif

enum EmbedPlanner {

    static let page: UInt64 = 0x4000
    /// The bytes `ExecutableReservation.c` reserves for `__TEXT,__dmmeta`: the gate table's
    /// 64-byte header plus 8,192 records of 32 bytes, rounded up.
    static let gateRegion: UInt64 = 0x44000

    struct Piece {
        var segment: String
        var section: String
        var bytes: [UInt8]
        var executable: Bool
    }

    struct GuestExtent {
        var initializedSize: UInt64
        var bssSize: UInt64
    }

    struct ModulePlan {
        var name: String
        var buildID: String
        var textEnd: UInt64
        var patchOffset: UInt64
        var pieces: [Piece]
        var guest: GuestExtent? = nil
        var layout: SourceLayout? = nil

        var reservedBytes: UInt64 { pieces.reduce(UInt64(0)) { $0 + UInt64($1.bytes.count) } }

        var sectionList: [String] { pieces.map { "\($0.segment),\($0.section)" } }
    }

    /// One row of `<name>.gates.tsv`: the return point and the site are guest-relative,
    /// counted from the module's base; the kinds are the vendored loader's own.
    struct Gate {
        var retOffset: Int64
        var origOffset: UInt64
        var kind: UInt32
        var argument: UInt32
    }

    /// The module's guest geometry as the rewrite's fixups table states it, which is what
    /// a v3 record needs and a v1/v2 record never carried.
    struct SourceLayout {
        var patchDelta: Int64
        var imageSize: UInt64
        var fileImageLength: UInt64
        var keyPageOffset: UInt64
        var readOnlyOffset: UInt64
        var dataOffset: UInt64
        var keyIndices: [UInt32]
        var gates: [Gate]
    }

    struct Plan {
        var modules: [ModulePlan]

        var reservedBytes: UInt64 { modules.reduce(UInt64(0)) { $0 + $1.reservedBytes } }

        var sectionList: [String] { modules.flatMap { $0.sectionList } }

        var buildIDs: [String: String] {
            var map: [String: String] = [:]
            for module in modules { map[module.name] = module.buildID }
            return map
        }
    }

    enum Failure: LocalizedError {
        case noFixups(String)
        case noPatchedFile(String)
        case missingField(String, String)
        case badValue(String, String, String)
        case patchAreaNotAligned(String, UInt64)
        case patchAreaBeforeText(String, UInt64, UInt64)
        case textEndNotAligned(String, UInt64)
        case imageLargerThanFile(String, UInt64, UInt64)
        case unreadable(String, String)
        case invalidEmbedding(String)
        case missingGates(String)
        case patchOutsideStoredImage(String, UInt64, UInt64)
        case unsupportedProducerLayout(String, String)
        case invalidGuestGeometry(String, String, UInt64, String)
        case frontPatchNotIndexed(String, Int64)
        case invalidGate(String, String)

        var errorDescription: String? {
            switch self {
            case .noFixups(let name):
                return "There is no \(name).fixups.tsv beside \(name).patched.bin, so the module's layout is "
                    + "not known and its sections cannot be planned."
            case .noPatchedFile(let name):
                return "There is no \(name).patched.bin, so there are no bytes to place in a section."
            case .missingField(let name, let field):
                return "\(name).fixups.tsv has no \(field) line. That field is where the module's layout comes "
                    + "from, so a rewrite without it cannot be embedded."
            case .badValue(let name, let field, let value):
                return "\(name).fixups.tsv gives \(field) as \"\(value)\", which is not a hexadecimal number."
            case .patchAreaNotAligned(let name, let offset):
                return "\(name) puts its patch area at 0x\(String(offset, radix: 16)), which is not a multiple of "
                    + "16 KB. loader.c maps every piece with vm_remap, which takes whole pages."
            case .patchAreaBeforeText(let name, let patch, let text):
                return "\(name) ends its text at 0x\(String(text, radix: 16)) and starts its patch area at "
                    + "0x\(String(patch, radix: 16)), so the patch area is inside the text it is meant to follow."
            case .textEndNotAligned(let name, let end):
                return "\(name) ends its text at 0x\(String(end, radix: 16)), which is not a whole number of "
                    + "instructions, so the image it describes is damaged."
            case .imageLargerThanFile(let name, let image, let file):
                return "\(name) describes an image of \(image) bytes and the file holding it is \(file) bytes, so "
                    + "the rewrite is shorter than its own fixups say."
            case .unreadable(let path, let why):
                return "\(path) could not be read: \(why)"
            case .invalidEmbedding(let name):
                return "The module index cannot represent the name or layout of \(name)."
            case .missingGates(let name):
                return "\(name) is rewritten into the NxNative shape but has no .gates.tsv beside it, so its "
                    + "rewritten stubs would not be registered. The module is left out rather than indexed with a "
                    + "table that is only apparently complete."
            case .patchOutsideStoredImage(let name, let patch, let size):
                return "\(name) starts its guest patch at \(patch), beyond its \(size)-byte stored image. "
                    + "The v1 module index cannot describe this layout without inflating the executable patch."
            case .unsupportedProducerLayout(let name, let field):
                return "\(name) cannot be described by the v3 signed index: \(field) is missing, malformed, or "
                    + "outside the limits the loader validates."
            case .invalidGuestGeometry(let name, let field, let value, let requirement):
                return "\(name) cannot be described by the v3 signed index: \(field)=0x\(String(value, radix: 16)) "
                    + "\(requirement)."
            case .frontPatchNotIndexed(let name, let patch):
                return "\(name) asks for a patch area before its base (\(patch)), which the v3 producer does not "
                    + "write yet. The module is left out rather than indexed with the wrong geometry."
            case .invalidGate(let name, let row):
                return "\(name).gates.tsv has a row the loader would refuse: \(row)"
            }
        }
    }

    static func parseFixups(_ text: String) -> [String: String] {
        var fields: [String: String] = [:]
        for line in text.split(separator: "\n") {
            let body = line.drop(while: { $0 == "#" || $0 == " " || $0 == "\t" })
            let parts = body.split(whereSeparator: { $0 == "\t" || $0 == " " })
            guard parts.count >= 2 else { continue }
            fields[String(parts[0])] = String(parts[1])
        }
        return fields
    }

    private static func number(
        _ fields: [String: String], _ field: String, _ name: String
    ) throws -> UInt64 {
        guard let raw = fields[field] else { throw Failure.missingField(name, field) }
        let digits = raw.hasPrefix("0x") || raw.hasPrefix("0X") ? String(raw.dropFirst(2)) : raw
        guard let value = UInt64(digits, radix: 16) else {
            throw Failure.badValue(name, field, raw)
        }
        return value
    }

    private static func decimal(
        _ fields: [String: String], _ field: String, _ name: String
    ) throws -> UInt64 {
        guard let raw = fields[field] else { throw Failure.missingField(name, field) }
        let hexadecimal = raw.hasPrefix("0x") || raw.hasPrefix("0X")
        let digits = hexadecimal ? String(raw.dropFirst(2)) : raw
        guard let value = UInt64(digits, radix: hexadecimal ? 16 : 10) else {
            throw Failure.badValue(name, field, raw)
        }
        return value
    }

    private static func guestExtent(
        in bytes: [UInt8], textLength: UInt64, patchOffset: UInt64, name: String
    ) throws -> GuestExtent? {
        let end = min(Int(patchOffset), bytes.count)
        guard end >= 16 else { return nil }
        let mod0 = Int(MachO.readU32(bytes, 4))
        guard mod0 >= 8, mod0 <= end - 16,
              bytes[mod0..<(mod0 + 4)].elementsEqual("MOD0".utf8) else { return nil }
        let initializedEnd = Int64(mod0) + Int64(Int32(bitPattern: MachO.readU32(bytes, mod0 + 8)))
        let bssEnd = Int64(mod0) + Int64(Int32(bitPattern: MachO.readU32(bytes, mod0 + 12)))
        guard initializedEnd >= Int64(textLength), bssEnd >= initializedEnd,
              bssEnd <= end, bytes[Int(initializedEnd)..<end].allSatisfy({ $0 == 0 }) else {
            throw Failure.invalidEmbedding(name)
        }
        return GuestExtent(initializedSize: UInt64(initializedEnd) - textLength,
                           bssSize: UInt64(bssEnd - initializedEnd))
    }

    static func plan(fixups: String, patched: [UInt8], name: String, gates: String? = nil) throws -> ModulePlan {
        var fields = parseFixups(fixups)
        let indexed = ["K18", "KTLS", "KTLR", "KGATE"].contains { fields["KEY_\($0)_IDX"] != nil }
        if indexed { fields = try indexedFields(fixups, name: name) }
        if fields["PATCH_OFF"]?.hasPrefix("-") == true {
            guard indexed else { throw Failure.unsupportedProducerLayout(name, "a front patch without thread-slot metadata") }
            return try frontPlan(fields, patched: patched, name: name, gates: gates)
        }
        if !indexed, let gates, !gates.allSatisfy(\.isWhitespace) {
            throw Failure.unsupportedProducerLayout(name, "gate rows without thread-slot metadata")
        }
        let textEnd = try number(fields, "TEXT_END", name)
        let patchOffset = try number(fields, "PATCH_OFF", name)
        let buildID = fields["BUILD_ID"] ?? ""

        guard textEnd % 4 == 0 else { throw Failure.textEndNotAligned(name, textEnd) }
        guard patchOffset % page == 0 else { throw Failure.patchAreaNotAligned(name, patchOffset) }

        let textPieceEnd = try MachOWriter.roundUp(textEnd, page)
        guard textPieceEnd <= patchOffset else {
            throw Failure.patchAreaBeforeText(name, patchOffset, textEnd)
        }

        let fileBytes = UInt64(patched.count)
        let imageEnd = try MachOWriter.roundUp(fileBytes, page)
        guard textEnd <= fileBytes, patchOffset <= imageEnd, imageEnd <= UInt64(Int.max) else {
            throw Failure.imageLargerThanFile(name, max(textEnd, patchOffset), fileBytes)
        }

        func slice(_ low: UInt64, _ high: UInt64) -> [UInt8] {
            let start = Int(low)
            let stop = min(Int(high), patched.count)
            guard start < stop else { return [UInt8](repeating: 0, count: Int(high - low)) }
            var piece = Array(patched[start..<stop])
            if piece.count < Int(high - low) {
                piece.append(contentsOf: [UInt8](repeating: 0, count: Int(high - low) - piece.count))
            }
            return piece
        }

        // The middle piece carries rodata and initialized data. With no MOD0 extent,
        // the legacy diagnostic layout omits only trailing zero words.
        let guest = try guestExtent(in: patched, textLength: textPieceEnd, patchOffset: patchOffset, name: name)
        let middleStart = Int(textPieceEnd)
        let middleStop = min(Int(patchOffset), patched.count)
        var middle: [UInt8] = []
        if let guest {
            middle = slice(textPieceEnd, textPieceEnd + guest.initializedSize)
        } else if middleStart < middleStop,
                  let last = patched[middleStart..<middleStop].lastIndex(where: { $0 != 0 }) {
            middle = slice(textPieceEnd, try MachOWriter.roundUp(UInt64(last) + 1, ModuleManifest.pieceAlignment))
        }

        let pieces = [
            Piece(segment: "__TEXT", section: "__dm\(name)x0", bytes: slice(0, textPieceEnd), executable: true),
            Piece(segment: "__DM\(name)W", section: "__img", bytes: middle, executable: false),
            Piece(segment: "__TEXT", section: "__dm\(name)x1", bytes: slice(patchOffset, imageEnd), executable: true)
        ]

        let layout: SourceLayout?
        if indexed {
            // The gate table is part of the record this module is indexed with. An
            // absent sidecar would leave its rewritten stubs unregistered, so it is a
            // refusal; a present, empty one states a module with no gates.
            guard let gates else { throw Failure.missingGates(name) }
            layout = try sourceLayout(fields, gates: gates, name: name, textPieceEnd: textPieceEnd,
                                      patchOffset: patchOffset, patchLength: UInt64(pieces[2].bytes.count),
                                      text: pieces[0].bytes, patch: pieces[2].bytes, guest: guest)
        } else {
            layout = nil
        }

        return ModulePlan(name: name, buildID: buildID, textEnd: textEnd, patchOffset: patchOffset,
                          pieces: pieces, guest: guest, layout: layout)
    }

    private static func indexedFields(_ text: String, name: String) throws -> [String: String] {
        let allowed: Set<String> = ["BUILD_ID", "TEXT_END", "PATCH_OFF", "KEY_PAGE_OFF", "KEY_PAGE_SIZE",
                                    "RO_OFF", "DATA_OFF", "IMAGE_SIZE", "FILE_IMAGE_LEN",
                                    "KEY_K18_IDX", "KEY_KTLS_IDX", "KEY_KTLR_IDX", "KEY_KGATE_IDX"]
        var fields: [String: String] = [:]
        for line in text.split(separator: "\n") where !line.allSatisfy(\.isWhitespace) {
            let body = String(line).trimmingCharacters(in: .whitespaces)
            guard body.hasPrefix("#") else {
                throw Failure.unsupportedProducerLayout(name, "non-header fixup rows")
            }
            let parts = body.dropFirst().split(whereSeparator: \.isWhitespace)
            guard parts.count == 2 else {
                throw Failure.unsupportedProducerLayout(name, "a malformed fixup row")
            }
            let key = String(parts[0])
            guard allowed.contains(key) else {
                throw Failure.unsupportedProducerLayout(name, "unsupported fixup field \(key)")
            }
            guard fields.updateValue(String(parts[1]), forKey: key) == nil else {
                throw Failure.unsupportedProducerLayout(name, "duplicate fixup field \(key)")
            }
        }
        return fields
    }

    private static func frontPlan(_ fields: [String: String], patched: [UInt8], name: String,
                                  gates: String?) throws -> ModulePlan {
        guard let gates else { throw Failure.missingGates(name) }
        guard let raw = fields["PATCH_OFF"], let delta = signedNumber(raw[...]),
              delta < 0, delta != Int64.min, delta % Int64(page) == 0 else {
            throw Failure.unsupportedProducerLayout(name, "PATCH_OFF")
        }
        let textEnd = try number(fields, "TEXT_END", name)
        let fileLength = try number(fields, "FILE_IMAGE_LEN", name)
        let imageSize = try number(fields, "IMAGE_SIZE", name)
        let keyPage = try number(fields, "KEY_PAGE_OFF", name)
        let keySize = try number(fields, "KEY_PAGE_SIZE", name)
        let readOnly = try number(fields, "RO_OFF", name)
        let data = try number(fields, "DATA_OFF", name)
        let textLength = try MachOWriter.roundUp(textEnd, page)
        let end = try MachOWriter.roundUp(UInt64(patched.count), page)
        guard textEnd > 0, textEnd % 4 == 0, fileLength % page == 0,
              textLength < fileLength, fileLength <= UInt64(patched.count),
              end <= UInt64(Int.max), end > fileLength,
              end - fileLength <= UInt64(-delta), imageSize > 0,
              imageSize <= UInt64(Int64.max) - UInt64(-delta),
              fileLength <= keyPage, keyPage % page == 0,
              keyPage <= imageSize, page <= imageSize - keyPage,
              readOnly >= textEnd, readOnly <= data, data >= textLength,
              data % 0x1000 == 0, data <= keyPage, keySize == page else {
            throw Failure.unsupportedProducerLayout(name, "front patch geometry")
        }
        let mod0 = Int(MachO.readU32(patched, 4))
        guard mod0 >= 8, mod0 % 4 == 0, mod0 <= Int(fileLength) - 16,
              patched[mod0..<(mod0 + 4)].elementsEqual("MOD0".utf8) else {
            throw Failure.unsupportedProducerLayout(name, "a MOD0 guest extent")
        }
        let initializedEnd = Int64(mod0) + Int64(Int32(bitPattern: MachO.readU32(patched, mod0 + 8)))
        let bssEnd = Int64(mod0) + Int64(Int32(bitPattern: MachO.readU32(patched, mod0 + 12)))
        guard initializedEnd >= Int64(textLength), initializedEnd >= Int64(mod0 + 16),
              initializedEnd <= Int64(fileLength), initializedEnd % 4 == 0,
              bssEnd >= initializedEnd, UInt64(bssEnd) <= keyPage,
              patched[Int(initializedEnd)..<Int(fileLength)].allSatisfy({ $0 == 0 }) else {
            throw Failure.unsupportedProducerLayout(name, "front patch initialized/BSS extent")
        }
        var indices: [UInt32] = []
        for slot in ["K18", "KTLS", "KTLR", "KGATE"] {
            let value = try decimal(fields, "KEY_\(slot)_IDX", name)
            guard value < 0x800, !indices.contains(UInt32(value)) else {
                throw Failure.unsupportedProducerLayout(name, "the \(slot) thread-slot index")
            }
            indices.append(UInt32(value))
        }
        let patchLength = end - fileLength
        let records = try signedGates(gates, name: name, patchOffset: delta,
                                     patchLength: patchLength, textEnd: textEnd)
        var patch = Array(patched[Int(fileLength)...])
        patch.append(contentsOf: repeatElement(0, count: Int(patchLength) - patch.count))
        let pieces = [
            Piece(segment: "__TEXT", section: "__dm\(name)x0", bytes: Array(patched[..<Int(textLength)]), executable: true),
            Piece(segment: "__DM\(name)W", section: "__img", bytes: Array(patched[Int(textLength)..<Int(fileLength)]), executable: false),
            Piece(segment: "__TEXT", section: "__dm\(name)x1", bytes: patch, executable: true)
        ]
        try validateCopiedGates(records, name: name, text: pieces[0].bytes, textEnd: textEnd,
                                patch: pieces[2].bytes, patchOffset: delta, keyPage: keyPage,
                                gateKeyIndex: indices[3])
        let layout = SourceLayout(patchDelta: delta, imageSize: imageSize, fileImageLength: fileLength,
                                  keyPageOffset: keyPage, readOnlyOffset: readOnly, dataOffset: data,
                                  keyIndices: indices, gates: records)
        return ModulePlan(name: name, buildID: fields["BUILD_ID"] ?? "", textEnd: textEnd,
                          patchOffset: UInt64(bitPattern: delta), pieces: pieces,
                          guest: GuestExtent(initializedSize: UInt64(initializedEnd) - textLength,
                                             bssSize: UInt64(bssEnd - initializedEnd)), layout: layout)
    }

    static func read(folder: URL, modules: [String]) throws -> Plan {
        let manager = FileManager.default
        var planned: [ModulePlan] = []
        for name in modules {
            let fixupsURL = folder.appendingPathComponent("\(name).fixups.tsv")
            let patchedURL = folder.appendingPathComponent("\(name).patched.bin")
            guard manager.fileExists(atPath: fixupsURL.path) else { throw Failure.noFixups(name) }
            guard manager.fileExists(atPath: patchedURL.path) else { throw Failure.noPatchedFile(name) }

            let fixups: String
            do { fixups = try String(contentsOf: fixupsURL, encoding: .utf8) }
            catch { throw Failure.unreadable(fixupsURL.lastPathComponent, error.localizedDescription) }

            let patched: [UInt8]
            do { patched = [UInt8](try Data(contentsOf: patchedURL)) }
            catch { throw Failure.unreadable(patchedURL.lastPathComponent, error.localizedDescription) }

            let gatesURL = folder.appendingPathComponent("\(name).gates.tsv")
            var gates: String?
            if manager.fileExists(atPath: gatesURL.path) {
                do { gates = try String(contentsOf: gatesURL, encoding: .utf8) }
                catch { throw Failure.unreadable(gatesURL.lastPathComponent, error.localizedDescription) }
            }

            planned.append(try plan(fixups: fixups, patched: patched, name: name, gates: gates))
        }
        return Plan(modules: planned)
    }

    static func plans(for plan: Plan) -> [MachOWriter.SegmentPlan] {
        var order: [String] = []
        var grouped: [String: [EmbedPlanner.Piece]] = [:]
        for module in plan.modules {
            for piece in module.pieces {
                if grouped[piece.segment] == nil {
                    grouped[piece.segment] = []
                    order.append(piece.segment)
                }
                grouped[piece.segment]?.append(piece)
            }
        }
        return order.compactMap { segment in
            guard let pieces = grouped[segment], !pieces.isEmpty else { return nil }
            let sections = pieces.map { MachOWriter.SectionPlan(name: $0.section, bytes: $0.bytes) }
            if pieces[0].executable {
                return MachOWriter.SegmentPlan.executable(segment, sections: sections)
            }
            return MachOWriter.SegmentPlan.writable(segment, sections: sections)
        }
    }

    private static func validIndexedName(_ name: String) -> Bool {
        (1...10).contains(name.utf8.count) && name.utf8.allSatisfy { byte in
            switch byte {
            case 45, 48...57, 65...90, 95, 97...122: return true
            default: return false
            }
        }
    }

    struct Embedding {
        /// The bytes for `__TEXT,__dmcode`: the manifest, then each module on its own page.
        var payload: [UInt8]
        var manifest: ModuleManifest.Image
        /// How many zero bytes were left at the end for the section's own reservation.
        var trimmedTail: Int
        /// The index version the payload carries: 1, 2, or 3.
        var version: UInt32 = 1
        /// The bytes for `__TEXT,__dmmeta`, when the index is v3.
        var gates: [UInt8] = []
        var gateCount: Int = 0
    }

    static func payloadFitsReservation(payloadBytes: UInt64, reservationBytes: UInt64) -> Bool {
        payloadBytes <= reservationBytes
    }

    /// The payload a section carries: the manifest first, then every module image on a page
    /// boundary, its pieces in the order the planner made them.
    ///
    /// Offsets in the manifest are positions in the section, so the manifest is written at
    /// byte 0 and a module may start no earlier than `ModuleManifest.manifestRegion`. Each
    /// module's image begins on a 16 KB page. Before a nonempty patch, the stored data is
    /// padded to the next page so the patch can be mapped without mapping initialized data.
    ///
    /// A tail of zeros is not carried: `__dmcode` is a zero-filled reservation, so the
    /// section already holds those bytes. The manifest still describes them, which is why a
    /// piece may extend past the last byte written.
    static func embed(for plan: Plan) throws -> Embedding {
        guard !plan.modules.isEmpty else { throw Failure.invalidEmbedding("an empty module list") }
        let indexed = plan.modules.filter { $0.layout != nil }.count
        guard indexed == 0 || indexed == plan.modules.count else {
            throw Failure.invalidEmbedding("a mix of indexed and legacy modules")
        }
        if indexed == plan.modules.count { return try embedV3(for: plan) }
        let guests = plan.modules.compactMap(\.guest)
        guard guests.isEmpty || guests.count == plan.modules.count else {
            throw Failure.invalidEmbedding("a mix of known and unknown guest extents")
        }
        let v2 = !guests.isEmpty
        let moduleLimit = v2 ? 18 : 21
        guard plan.modules.count <= moduleLimit else { throw Failure.invalidEmbedding("too many modules") }
        var body: [UInt8] = []
        var modules: [ModuleManifest.Module] = []
        for module in plan.modules {
            let name = module.name
            let textLength = try MachOWriter.roundUp(module.textEnd, page)
            guard validIndexedName(name), module.textEnd > 0, module.textEnd % 4 == 0,
                  module.patchOffset <= UInt64(Int.max), module.patchOffset % page == 0,
                  textLength <= module.patchOffset,
                  module.pieces.map(\.section) == ["__dm\(name)x0", "__img", "__dm\(name)x1"],
                  module.pieces.map(\.executable) == [true, false, true],
                  UInt64(module.pieces[0].bytes.count) == textLength else {
                throw Failure.invalidEmbedding(name)
            }
            let dataLength = UInt64(module.pieces[1].bytes.count)
            let patchLength = UInt64(module.pieces[2].bytes.count)
            let middleSpan = module.patchOffset - textLength
            guard dataLength <= middleSpan, patchLength % page == 0 else { throw Failure.invalidEmbedding(name) }
            if let guest = module.guest {
                guard guest.initializedSize == dataLength, guest.bssSize <= middleSpan - dataLength else {
                    throw Failure.invalidEmbedding(name)
                }
            } else if dataLength % ModuleManifest.pieceAlignment != 0 {
                throw Failure.invalidEmbedding(name)
            }
            let dataAlignment = patchLength != 0 ? page : ModuleManifest.pieceAlignment
            let storedDataLength = try MachOWriter.roundUp(dataLength, dataAlignment)
            let (prefix, prefixOverflow) = textLength.addingReportingOverflow(storedDataLength)
            let (storedSize, overflow) = prefix.addingReportingOverflow(patchLength)
            guard !prefixOverflow, !overflow else { throw Failure.invalidEmbedding(name) }
            if !v2 && patchLength > 0 && module.patchOffset > storedSize {
                throw Failure.patchOutsideStoredImage(name, module.patchOffset, storedSize)
            }
            let imageSize = v2 ? storedSize : max(storedSize, module.patchOffset)
            let base = try MachOWriter.roundUp(ModuleManifest.manifestRegion + UInt64(body.count), page)
            guard base <= UInt64(Int.max), imageSize <= UInt64(Int.max) - base else {
                throw Failure.invalidEmbedding(name)
            }
            body.append(contentsOf: repeatElement(0, count: Int(base - ModuleManifest.manifestRegion) - body.count))
            let lengths = [textLength, storedDataLength, patchLength + imageSize - storedSize]
            var pieces: [ModuleManifest.Piece] = []
            var offset = base
            for (index, piece) in module.pieces.enumerated() {
                let length = lengths[index]
                pieces.append(ModuleManifest.Piece(section: piece.section, offset: offset,
                                                   length: length, executable: piece.executable))
                body.append(contentsOf: piece.bytes)
                body.append(contentsOf: repeatElement(0, count: Int(length) - piece.bytes.count))
                offset += length
            }
            modules.append(ModuleManifest.Module(name: name, buildID: module.buildID, imageBase: base,
                                                 imageSize: imageSize, textEnd: module.textEnd,
                                                 patchOffset: module.patchOffset, pieces: pieces))
        }

        let manifest = ModuleManifest.Image(modules: modules)
        let header = try v2 ? encodeV2(manifest, guests: guests) : ModuleManifest.write(manifest)
        var payload = [UInt8](repeating: 0, count: Int(ModuleManifest.manifestRegion))
        payload.replaceSubrange(0..<header.count, with: header)
        payload.append(contentsOf: body)
        var trimmed = 0
        while let last = payload.last, last == 0 {
            payload.removeLast()
            trimmed += 1
        }
        return Embedding(payload: payload, manifest: manifest, trimmedTail: trimmed, version: v2 ? 2 : 1)
    }

    // MARK: - The v3 signed index

    /// The payload a v3 executable carries: the 64-byte header, 144-byte module records and
    /// 40-byte piece records in the first 4 KiB of `__dmcode`, then every module's text,
    /// initialized data and patch bytes on page boundaries, and the gate records in
    /// `__TEXT,__dmmeta`.
    ///
    /// **The data piece ends where the initialized image ends.** A module's bss is the gap
    /// between its last stored byte and its patch area in guest space; the loader maps the
    /// patch at the guest offset the record states, and the gap is left as the zero pages
    /// the mapping already reserved. Carrying bss as section bytes is what made Balatro's
    /// 277 MB of it impossible to embed.
    private static func embedV3(for plan: Plan) throws -> Embedding {
        guard plan.modules.count <= 14 else { throw Failure.invalidEmbedding("too many modules") }
        var body: [UInt8] = []
        var modules: [ModuleManifest.Module] = []
        var layouts: [SourceLayout] = []
        var gates: [Gate] = []
        var names = Set<String>()
        var offset = try MachOWriter.roundUp(ModuleManifest.manifestRegion, page)
        body.append(contentsOf: repeatElement(0, count: Int(offset - ModuleManifest.manifestRegion)))
        for module in plan.modules {
            guard let layout = module.layout, names.insert(module.name).inserted,
                  validIndexedName(module.name), module.pieces.count == 3,
                  layout.keyIndices.count == 4,
                  module.textEnd <= UInt64(module.pieces[0].bytes.count),
                  module.pieces.map(\.section) == ["__dm\(module.name)x0", "__img", "__dm\(module.name)x1"],
                  module.pieces.map(\.executable) == [true, false, true],
                  layout.patchDelta != 0, layout.patchDelta != Int64.min,
                  layout.patchDelta % Int64(page) == 0 else {
                throw Failure.invalidEmbedding(module.name)
            }
            let textLength = try MachOWriter.roundUp(module.textEnd, page)
            let initializedLength = UInt64(module.pieces[1].bytes.count)
            // A piece is mapped with vm_remap, which takes whole pages: the data piece is
            // rounded up, and the zeros it gains are the first page of the module's bss.
            let dataLength = try MachOWriter.roundUp(initializedLength, page)
            let patchLength = UInt64(module.pieces[2].bytes.count)
            let front = layout.patchDelta < 0
            let (storedEnd, storedOverflow) = textLength.addingReportingOverflow(dataLength)
            let (guestEnd, guestOverflow) = UInt64(bitPattern: layout.patchDelta).addingReportingOverflow(patchLength)
            guard !storedOverflow,
                  UInt64(module.pieces[0].bytes.count) == textLength,
                  layout.fileImageLength == textLength + initializedLength,
                  (front ? (patchLength > 0 && patchLength <= UInt64(-layout.patchDelta) &&
                            storedEnd == layout.fileImageLength && storedEnd <= layout.keyPageOffset) :
                           (!guestOverflow && storedEnd <= UInt64(layout.patchDelta) && layout.imageSize == guestEnd)),
                  patchLength % page == 0,
                  layout.keyPageOffset % page == 0,
                  layout.keyPageOffset <= layout.imageSize,
                  page <= layout.imageSize - layout.keyPageOffset,
                  layout.keyPageOffset >= layout.dataOffset,
                  layout.readOnlyOffset <= layout.dataOffset,
                  initializedLength % 4 == 0 else {
                throw Failure.invalidEmbedding(module.name)
            }
            try validateCopiedGates(
                layout.gates, name: module.name,
                text: module.pieces[0].bytes, textEnd: module.textEnd,
                patch: module.pieces[2].bytes, patchOffset: layout.patchDelta,
                keyPage: layout.keyPageOffset, gateKeyIndex: layout.keyIndices[3]
            )
            let firstGate = gates.count
            let textOffset = offset + (front ? patchLength : 0)
            let pieces = [
                ModuleManifest.Piece(section: module.pieces[0].section, offset: textOffset,
                                     length: textLength, executable: true),
                ModuleManifest.Piece(section: module.pieces[1].section, offset: textOffset + textLength,
                                     length: dataLength, executable: false),
                ModuleManifest.Piece(section: module.pieces[2].section,
                                     offset: front ? offset : offset + textLength + dataLength,
                                     length: patchLength, executable: true)
            ]
            let lengths = [textLength, dataLength, patchLength]
            for index in front ? [2, 0, 1] : [0, 1, 2] {
                let piece = module.pieces[index]
                body.append(contentsOf: piece.bytes)
                body.append(contentsOf: repeatElement(0, count: Int(lengths[index]) - piece.bytes.count))
            }
            modules.append(ModuleManifest.Module(
                name: module.name, buildID: module.buildID, imageBase: textOffset,
                imageSize: layout.imageSize, textEnd: module.textEnd,
                patchOffset: UInt64(bitPattern: layout.patchDelta), pieces: pieces
            ))
            layouts.append(layout)
            gates.append(contentsOf: layout.gates)
            guard firstGate <= 8192, layout.gates.count <= 8192 - firstGate else {
                throw Failure.invalidEmbedding(module.name)
            }
            let (prefix, prefixOverflow) = textLength.addingReportingOverflow(dataLength)
            let (span, spanOverflow) = prefix.addingReportingOverflow(patchLength)
            let (end, endOverflow) = offset.addingReportingOverflow(span)
            guard !prefixOverflow, !spanOverflow, !endOverflow else {
                throw Failure.invalidEmbedding(module.name)
            }
            let next = try MachOWriter.roundUp(end, page)
            guard next >= ModuleManifest.manifestRegion,
                  next - ModuleManifest.manifestRegion >= UInt64(body.count) else {
                throw Failure.invalidEmbedding(module.name)
            }
            body.append(contentsOf: repeatElement(
                0, count: Int(next - ModuleManifest.manifestRegion) - body.count
            ))
            offset = next
        }

        let header = try encodeV3(modules: modules, layouts: layouts, gates: gates)
        guard header.count <= Int(ModuleManifest.manifestRegion) else {
            throw Failure.invalidEmbedding("the index table")
        }
        var payload = [UInt8](repeating: 0, count: Int(ModuleManifest.manifestRegion))
        payload.replaceSubrange(0..<header.count, with: header)
        payload.append(contentsOf: body)
        var trimmed = 0
        while let last = payload.last, last == 0 {
            payload.removeLast()
            trimmed += 1
        }
        let gatePayload = try encodeGateTable(gates)
        return Embedding(payload: payload, manifest: ModuleManifest.Image(modules: modules),
                         trimmedTail: trimmed, version: 3, gates: gatePayload, gateCount: gates.count)
    }

    private static func buildIDBytes(_ module: ModuleManifest.Module) throws -> [UInt8] {
        let digits = Array(module.buildID.utf8)
        guard digits.count == 32 else { throw ModuleManifest.Failure.badBuildID(module.name) }
        var id: [UInt8] = []
        for j in stride(from: 0, to: digits.count, by: 2) {
            let pair = digits[j...j+1]
            guard pair.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }),
                  let byte = UInt8(String(decoding: pair, as: UTF8.self), radix: 16) else {
                throw ModuleManifest.Failure.buildIDNotHexadecimal(module.name)
            }
            id.append(byte)
        }
        guard id.contains(where: { $0 != 0 }) else { throw ModuleManifest.Failure.zeroBuildID(module.name) }
        return id
    }

    private static func encodeV3(modules: [ModuleManifest.Module], layouts: [SourceLayout],
                                 gates: [Gate]) throws -> [UInt8] {
        let indexBytes = 64 + modules.count * 144 + modules.count * 3 * 40
        guard indexBytes <= Int(ModuleManifest.manifestRegion), gates.count <= 8192 else {
            throw Failure.invalidEmbedding("the index table")
        }
        var out: [UInt8] = []
        out.reserveCapacity(indexBytes)
        func word(_ value: UInt64, _ width: Int) {
            for i in 0..<width { out.append(UInt8(truncatingIfNeeded: value >> (i * 8))) }
        }
        func field(_ value: String, _ length: Int) {
            let bytes = Array(value.utf8)
            out.append(contentsOf: bytes.prefix(length))
            out.append(contentsOf: repeatElement(0, count: max(0, length - bytes.count)))
        }
        out.append(contentsOf: Array("DMMODIDX".utf8))
        for value in [3, 64, modules.count, modules.count * 3, indexBytes, 0] { word(UInt64(value), 4) }
        for _ in 0..<4 { word(0, 8) }

        var firstGate = 0
        for (i, module) in modules.enumerated() {
            let layout = layouts[i]
            guard layout.keyIndices.count == 4 else { throw Failure.invalidEmbedding(module.name) }
            let firstPiece = i * 3
            guard UInt64(firstPiece) <= UInt64(UInt32.max) else { throw Failure.invalidEmbedding(module.name) }
            field(module.name, 16)
            out.append(contentsOf: try buildIDBytes(module))
            word(UInt64(firstPiece), 4)
            word(3, 4)
            word(UInt64(firstGate), 4)
            word(UInt64(layout.gates.count), 4)
            word(0, 4)
            word(0, 4)
            word(UInt64(bitPattern: layout.patchDelta), 8)
            word(layout.imageSize, 8)
            word(module.pieces[0].length + module.pieces[1].length, 8)
            word(0, 8)
            word(0, 8)
            word(layout.keyPageOffset, 8)
            word(module.textEnd, 8)
            word(layout.readOnlyOffset, 8)
            word(layout.dataOffset, 8)
            for value in layout.keyIndices { word(UInt64(value), 4) }
            firstGate += layout.gates.count
        }

        for module in modules {
            let sections = ["__dm\(module.name)x0", "__img", "__dm\(module.name)x1"]
            for (j, piece) in module.pieces.enumerated() {
                word(UInt64(j + 1), 4)
                field(sections[j], 12)
                word(piece.offset, 8)
                word(piece.length, 8)
                word(0, 8)
            }
        }
        guard firstGate == gates.count else { throw Failure.invalidEmbedding("the gate table") }
        return out
    }

    private static func encodeGateTable(_ gates: [Gate]) throws -> [UInt8] {
        let bytes = 64 + gates.count * 32
        guard UInt64(bytes) <= gateRegion else { throw Failure.invalidEmbedding("the gate table") }
        var out: [UInt8] = []
        out.reserveCapacity(bytes)
        func word(_ value: UInt64, _ width: Int) {
            for i in 0..<width { out.append(UInt8(truncatingIfNeeded: value >> (i * 8))) }
        }
        out.append(contentsOf: Array("DMMGTAB0".utf8))
        for value in [1, 64, gates.count, 0] { word(UInt64(value), 4) }
        out.append(contentsOf: repeatElement(0, count: 40))
        for gate in gates {
            word(UInt64(bitPattern: gate.retOffset), 8)
            word(gate.origOffset, 8)
            word(UInt64(gate.kind), 4)
            word(UInt64(gate.argument), 4)
            word(0, 8)
        }
        return out
    }

    /// Parses the fixup fields only the NxNative rewriter writes, and its gate table.
    /// A module without them is a legacy rewrite and keeps the v1/v2 manifest.
    private static func sourceLayout(
        _ fields: [String: String], gates: String, name: String,
        textPieceEnd: UInt64, patchOffset: UInt64, patchLength: UInt64,
        text: [UInt8], patch: [UInt8], guest: GuestExtent?
    ) throws -> SourceLayout {
        guard patchOffset > 0, patchOffset <= UInt64(Int64.max) else {
            throw Failure.frontPatchNotIndexed(name, Int64(bitPattern: patchOffset))
        }
        guard let guest else { throw Failure.unsupportedProducerLayout(name, "a MOD0 guest extent") }
        guard fields["IMAGE_SIZE"] == nil, fields["FILE_IMAGE_LEN"] == nil else {
            throw Failure.unsupportedProducerLayout(name, "front-only image fields on a trailing patch")
        }
        let keyPage = try number(fields, "KEY_PAGE_OFF", name)
        guard try number(fields, "KEY_PAGE_SIZE", name) == 0x4000 else {
            throw Failure.unsupportedProducerLayout(name, "KEY_PAGE_SIZE")
        }
        let readOnly = try number(fields, "RO_OFF", name)
        let data = try number(fields, "DATA_OFF", name)
        let textEnd = try number(fields, "TEXT_END", name)
        var indices: [UInt32] = []
        for slot in ["K18", "KTLS", "KTLR", "KGATE"] {
            // The fixups table states these in decimal after a literal tab, as `loader.c`
            // reads them; every offset beside them is hexadecimal.
            let value = try decimal(fields, "KEY_\(slot)_IDX", name)
            guard value < 0x800, !indices.contains(UInt32(value)) else {
                throw Failure.unsupportedProducerLayout(name, "the \(slot) thread-slot index")
            }
            indices.append(UInt32(value))
        }
        func require(_ valid: Bool, _ field: String, _ value: UInt64, _ requirement: String) throws {
            guard valid else { throw Failure.invalidGuestGeometry(name, field, value, requirement) }
        }
        let (fileImageLength, overflow) = textPieceEnd.addingReportingOverflow(guest.initializedSize)
        try require(!overflow, "FILE_IMAGE_LEN", textPieceEnd,
                    "overflows when adding initialized size 0x\(String(guest.initializedSize, radix: 16))")
        let (imageSize, imageOverflow) = patchOffset.addingReportingOverflow(patchLength)
        try require(!imageOverflow, "PATCH_OFF", patchOffset,
                    "overflows when adding PATCH_LENGTH=0x\(String(patchLength, radix: 16))")
        try require(patchOffset <= UInt64.max - 0x40, "PATCH_OFF", patchOffset,
                    "must leave at least 0x40 bytes before address overflow")
        try require(patchLength % page == 0, "PATCH_LENGTH", patchLength, "must be aligned to 0x4000")
        try require(fileImageLength <= patchOffset, "FILE_IMAGE_LEN", fileImageLength,
                    "must not exceed PATCH_OFF=0x\(String(patchOffset, radix: 16))")
        try require(keyPage % page == 0, "KEY_PAGE_OFF", keyPage, "must be aligned to 0x4000")
        try require(keyPage >= data, "KEY_PAGE_OFF", keyPage,
                    "must not precede DATA_OFF=0x\(String(data, radix: 16))")
        let (bssEnd, bssOverflow) = fileImageLength.addingReportingOverflow(guest.bssSize)
        try require(!bssOverflow, "BSS_SIZE", guest.bssSize, "overflows when adding the initialized extent")
        try require(keyPage >= bssEnd, "KEY_PAGE_OFF", keyPage,
                    "must not precede BSS_END=0x\(String(bssEnd, radix: 16))")
        let (keyPageEnd, keyPageOverflow) = keyPage.addingReportingOverflow(0x4000)
        try require(!keyPageOverflow, "KEY_PAGE_OFF", keyPage, "overflows when adding KEY_PAGE_SIZE=0x4000")
        try require(keyPageEnd <= patchOffset, "KEY_PAGE_OFF", keyPage,
                    "plus 0x4000 must not exceed PATCH_OFF=0x\(String(patchOffset, radix: 16))")
        try require(readOnly >= textEnd && readOnly <= data, "RO_OFF", readOnly,
                    "must be between TEXT_END=0x\(String(textEnd, radix: 16)) and DATA_OFF=0x\(String(data, radix: 16))")
        try require(data % 0x1000 == 0, "DATA_OFF", data, "must be aligned to 0x1000")
        try require(data >= textPieceEnd, "DATA_OFF", data,
                    "must not precede the RX piece end 0x\(String(textPieceEnd, radix: 16))")
        try require(guest.initializedSize % 4 == 0, "INITIALIZED_SIZE", guest.initializedSize,
                    "must be a whole number of four-byte words")
        let records = try parseGates(gates, name: name, patchOffset: patchOffset,
                                     patchLength: patchLength, textEnd: textEnd)
        try validateCopiedGates(records, name: name, text: text, textEnd: textEnd,
                                patch: patch, patchOffset: Int64(patchOffset), keyPage: keyPage,
                                gateKeyIndex: indices[3])
        return SourceLayout(patchDelta: Int64(patchOffset),
                            imageSize: imageSize,
                            fileImageLength: fileImageLength,
                            keyPageOffset: keyPage,
                            readOnlyOffset: readOnly,
                            dataOffset: data,
                            keyIndices: indices,
                            gates: records)
    }

    private static func validateCopiedGates(
        _ gates: [Gate], name: String, text: [UInt8], textEnd: UInt64,
        patch: [UInt8], patchOffset: Int64, keyPage: UInt64, gateKeyIndex: UInt32
    ) throws {
        guard textEnd <= UInt64(text.count), gateKeyIndex < 0x800 else {
            throw Failure.invalidEmbedding(name)
        }
        for gate in gates where gate.kind == 5 || gate.kind == 6 {
            var record = SFGateRecord()
            record.ret_offset = gate.retOffset
            record.orig_offset = gate.origOffset
            record.kind = gate.kind
            record.argument = gate.argument
            record.reserved = 0
            let error = text.withUnsafeBufferPointer { source in
                patch.withUnsafeBufferPointer { output in
                    sf_gate_copied_validate(
                        &record, source.baseAddress, Int(textEnd), output.baseAddress,
                        output.count, patchOffset, keyPage, gateKeyIndex
                    )
                }
            }
            if let error {
                throw Failure.invalidGate(name, String(cString: error))
            }
        }
    }

    static func signedNumber(_ text: Substring) -> Int64? {
        var body = text
        var negative = false
        if body.first == "-" { negative = true; body = body.dropFirst() }
        let hexadecimal = body.hasPrefix("0x") || body.hasPrefix("0X")
        let digits = hexadecimal ? body.dropFirst(2) : body
        guard !digits.isEmpty, let magnitude = Int64(digits, radix: hexadecimal ? 16 : 10) else {
            return nil
        }
        return negative ? -magnitude : magnitude
    }

    static func parseGates(_ text: String, name: String, patchOffset: UInt64,
                           patchLength: UInt64, textEnd: UInt64) throws -> [Gate] {
        guard patchOffset > 0, patchOffset <= UInt64(Int64.max) else {
            throw Failure.unsupportedProducerLayout(name, "PATCH_OFF")
        }
        return try signedGates(text, name: name, patchOffset: Int64(patchOffset),
                               patchLength: patchLength, textEnd: textEnd)
    }

    private static func signedGates(_ text: String, name: String, patchOffset: Int64,
                                    patchLength: UInt64, textEnd: UInt64) throws -> [Gate] {
        guard patchLength <= UInt64(Int64.max) else {
            throw Failure.unsupportedProducerLayout(name, "PATCH_LENGTH")
        }
        let (patchEnd, endOverflow) = patchOffset.addingReportingOverflow(Int64(patchLength))
        let (firstReturn, startOverflow) = patchOffset.addingReportingOverflow(32)
        guard !endOverflow, !startOverflow else {
            throw Failure.unsupportedProducerLayout(name, "gate patch bounds")
        }
        var records: [Gate] = []
        var returns = Set<Int64>()
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) where !line.allSatisfy(\.isWhitespace) {
            let parts = line.split(whereSeparator: { $0 == "\t" || $0 == " " })
            guard parts.count == 4 else {
                throw Failure.invalidGate(name, String(line))
            }
            guard let ret = signedNumber(parts[0]), let site = signedNumber(parts[3]) else {
                throw Failure.invalidGate(name, String(line))
            }
            let kind: UInt32
            switch parts[1] {
            case "svc": kind = 1
            case "cntpct": kind = 2
            case "cntvct": kind = 3
            case "ctr": kind = 4
            case "obs": kind = 5
            case "spin": kind = 6
            default: throw Failure.invalidGate(name, String(line))
            }
            guard let argument = UInt32(parts[2]) else {
                throw Failure.invalidGate(name, String(line))
            }
            let limit: UInt32 = kind == 1 ? 0xFFFF : 28
            if kind == 4 {
                guard name == "sdk", argument == 9, site == 0x13bb64,
                      patchOffset >= 0, ret >= 64, ret - patchOffset >= 64 else {
                    throw Failure.invalidGate(name, String(line))
                }
            }
            guard (kind == 5 || kind == 6 || argument <= limit), patchLength >= 40,
                  ret != 0, ret % 4 == 0, site > 0, site % 4 == 0,
                  ret >= firstReturn, ret <= patchEnd - 8,
                  UInt64(site) < textEnd,
                  records.count < 8192, returns.insert(ret).inserted else {
                throw Failure.invalidGate(name, String(line))
            }
            records.append(Gate(retOffset: ret, origOffset: UInt64(site), kind: kind, argument: argument))
        }
        return records
    }

    private static func encodeV2(_ image: ModuleManifest.Image, guests: [GuestExtent]) throws -> [UInt8] {
        let modules = image.modules
        let headerSize = 32 + modules.count * (96 + 3 * 40)
        var out = Array("DMMODIDX".utf8)
        out.reserveCapacity(headerSize)
        func word(_ value: UInt64, _ width: Int) {
            for i in 0..<width { out.append(UInt8(truncatingIfNeeded: value >> (i * 8))) }
        }
        func field(_ value: String) {
            out.append(contentsOf: value.utf8)
            out.append(contentsOf: repeatElement(0, count: 16 - value.utf8.count))
        }
        for value in [2, 0, modules.count, modules.count * 3, headerSize, 0] { word(UInt64(value), 4) }
        var names = Set<String>()
        for (i, module) in modules.enumerated() {
            guard names.insert(module.name).inserted else { throw ModuleManifest.Failure.duplicateName(module.name) }
            let digits = Array(module.buildID.utf8)
            guard digits.count == 32 else { throw ModuleManifest.Failure.badBuildID(module.name) }
            var id: [UInt8] = []
            for j in stride(from: 0, to: digits.count, by: 2) {
                let pair = digits[j...j+1]
                guard pair.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }),
                      let byte = UInt8(String(decoding: pair, as: UTF8.self), radix: 16) else {
                    throw ModuleManifest.Failure.buildIDNotHexadecimal(module.name)
                }
                id.append(byte)
            }
            guard id.contains(where: { $0 != 0 }) else { throw ModuleManifest.Failure.zeroBuildID(module.name) }
            let (vmSize, overflow) = module.patchOffset.addingReportingOverflow(module.pieces[2].length)
            guard !overflow else { throw Failure.invalidEmbedding(module.name) }
            field(module.name)
            out.append(contentsOf: id)
            word(UInt64(i * 3), 4)
            word(3, 4)
            for value in [module.imageBase, module.imageSize, module.textEnd, module.patchOffset,
                          vmSize, guests[i].initializedSize, guests[i].bssSize] { word(value, 8) }
        }
        for module in modules {
            for piece in module.pieces {
                field(piece.section)
                word(piece.offset, 8)
                word(piece.length, 8)
                word(UInt64(piece.encodedFlags), 4)
                word(0, 4)
            }
        }
        return out
    }
}
