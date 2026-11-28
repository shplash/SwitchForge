import Foundation

enum EmbedPlanner {

    static let page: UInt64 = 0x4000

    struct Piece {
        var segment: String
        var section: String
        var bytes: [UInt8]
        var executable: Bool
    }

    struct ModulePlan {
        var name: String
        var buildID: String
        var textEnd: UInt64
        var patchOffset: UInt64
        var pieces: [Piece]

        var reservedBytes: UInt64 { pieces.reduce(UInt64(0)) { $0 + UInt64($1.bytes.count) } }

        var sectionList: [String] { pieces.map { "\($0.segment),\($0.section)" } }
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

    private static func roundUp(_ value: UInt64, _ alignment: UInt64) -> UInt64 {
        guard alignment > 1 else { return value }
        let remainder = value % alignment
        guard remainder != 0 else { return value }
        let (sum, overflow) = value.addingReportingOverflow(alignment - remainder)
        return overflow ? value : sum
    }

    static func plan(fixups: String, patched: [UInt8], name: String) throws -> ModulePlan {
        let fields = parseFixups(fixups)
        let textEnd = try number(fields, "TEXT_END", name)
        let patchOffset = try number(fields, "PATCH_OFF", name)
        let buildID = fields["BUILD_ID"] ?? ""

        guard textEnd % 4 == 0 else { throw Failure.textEndNotAligned(name, textEnd) }
        guard patchOffset % page == 0 else { throw Failure.patchAreaNotAligned(name, patchOffset) }

        let textPieceEnd = roundUp(textEnd, page)
        guard textPieceEnd <= patchOffset else {
            throw Failure.patchAreaBeforeText(name, patchOffset, textEnd)
        }

        let fileBytes = UInt64(patched.count)
        let imageEnd = roundUp(fileBytes, page)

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

        // The middle piece is the module's rodata and data, then its bss, its key page and
        // its patch area. **bss is zeros by definition** — the loader allocates it and never
        // reads it from the file — and this rewriter emits no stubs yet, so the key page and
        // the patch area are zeros too. Carrying that tail as file bytes made a 5.4 MB module
        // a 283 MB payload, which is what stopped Balatro from fitting any sane reservation.
        // The section is still declared, so `loader.c` finds `__img` by name; only the zeros
        // at the end of it are left to the template, and everything a module actually holds
        // is still carried.
        var middle = slice(textPieceEnd, patchOffset)
        while let last = middle.last, last == 0 { middle.removeLast() }

        let pieces = [
            Piece(
                segment: "__TEXT",
                section: "__dm\(name)x0",
                bytes: slice(0, textPieceEnd),
                executable: true
            ),
            Piece(
                segment: "__DM\(name)W",
                section: "__img",
                bytes: middle,
                executable: false
            ),
            Piece(
                segment: "__TEXT",
                section: "__dm\(name)x1",
                bytes: slice(patchOffset, imageEnd),
                executable: true
            )
        ]

        return ModulePlan(
            name: name,
            buildID: buildID,
            textEnd: textEnd,
            patchOffset: patchOffset,
            pieces: pieces
        )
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

            planned.append(try plan(fixups: fixups, patched: patched, name: name))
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
        return order.compactMap { segment -> MachOWriter.SegmentPlan? in
            guard let pieces = grouped[segment], !pieces.isEmpty else { return nil }
            let sections = pieces.map {
                MachOWriter.SectionPlan(name: $0.section, bytes: $0.bytes)
            }
            if pieces[0].executable {
                return MachOWriter.SegmentPlan.executable(segment, sections: sections)
            }
            return MachOWriter.SegmentPlan.writable(segment, sections: sections)
        }
    }

    struct Embedding {
        /// The bytes for `__TEXT,__dmcode`: the manifest, then each module on its own page.
        var payload: [UInt8]
        var manifest: ModuleManifest.Image
        /// How many zero bytes were left at the end for the section's own reservation.
        var trimmedTail: Int
    }

    /// The payload a section carries: the manifest first, then every module image on a page
    /// boundary, its pieces in the order the planner made them.
    ///
    /// Offsets in the manifest are positions in the section, so the manifest is written at
    /// byte 0 and a module may start no earlier than `ModuleManifest.manifestRegion`. Each
    /// module's image begins on a 16 KB page because that is what the manifest demands of
    /// `imageBase` and what mapping its pieces wants.
    ///
    /// A tail of zeros is not carried: `__dmcode` is a zero-filled reservation, so the
    /// section already holds those bytes. The manifest still describes them, which is why a
    /// piece may extend past the last byte written.
    static func embed(for plan: Plan) throws -> Embedding {
        var body: [UInt8] = []
        var modules: [ModuleManifest.Module] = []
        for module in plan.modules {
            let base = roundUp(
                ModuleManifest.manifestRegion + UInt64(body.count),
                ModuleManifest.pageAlignment
            )
            while ModuleManifest.manifestRegion + UInt64(body.count) < base { body.append(0) }
            var pieces: [ModuleManifest.Piece] = []
            var offset = base
            for piece in module.pieces {
                pieces.append(ModuleManifest.Piece(
                    section: piece.section,
                    offset: offset,
                    length: UInt64(piece.bytes.count),
                    executable: piece.executable
                ))
                body.append(contentsOf: piece.bytes)
                offset += UInt64(piece.bytes.count)
            }
            var imageSize = UInt64(pieces.reduce(0) { $0 + Int($1.length) })
            if module.patchOffset > imageSize, let last = pieces.indices.last {
                let pad = module.patchOffset - imageSize
                pieces[last].length += pad
                body.append(contentsOf: [UInt8](repeating: 0, count: Int(pad)))
                imageSize += pad
            }
            modules.append(ModuleManifest.Module(
                name: module.name,
                buildID: module.buildID,
                imageBase: base,
                imageSize: imageSize,
                textEnd: module.textEnd,
                patchOffset: module.patchOffset,
                pieces: pieces
            ))
        }

        let manifest = ModuleManifest.Image(modules: modules)
        let header = try ModuleManifest.write(manifest)
        var payload = [UInt8](repeating: 0, count: Int(ModuleManifest.manifestRegion))
        payload.replaceSubrange(0..<header.count, with: header)
        payload.append(contentsOf: body)
        var trimmed = 0
        while let last = payload.last, last == 0 {
            payload.removeLast()
            trimmed += 1
        }
        return Embedding(payload: payload, manifest: manifest, trimmedTail: trimmed)
    }
}
