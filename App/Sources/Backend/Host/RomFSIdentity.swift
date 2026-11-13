import Foundation

/// The `romfs.id` file the host compares its game-data image against, and the layout a
/// built app has to have for the host to find everything.
///
/// **Why this exists.** The image audit on `flash/romfs-compatibility` established that
/// the `DMROMFS1` image this project writes satisfies every guard in the host's loader,
/// and also that the host would still refuse it — for the wrong reason. `dm/ios/Sources/
/// main.m` reads:
///
///     romfs_id_check(<bundle>/romfs.id, <Documents>/romfs.img, &want, &got)
///
/// and `dm/host/romfs_identity.h` says what that does:
///
/// - `Documents/romfs.img` is the image it mounts, and `Documents/romfs` a folder in its
///   place. SwitchForge wrote `GameData/RomFS.img`, which the host never looks at.
/// - `<App>/romfs.id` is the identity it compares against, one ASCII line:
///   `DMROMFSID1 title=<t> version=<v> build=<b> size=<bytes> index=<16 hex>`, where
///   `size` and `index` decide the match and the other three only name the image in
///   messages (`romfs_id_same` compares size and index alone).
/// - A build with **no** `romfs.id` answers `ROMFS_ID_NONE` and is not refused
///   (`main.m`: `if (rc == ROMFS_ID_OK || rc == ROMFS_ID_NONE) return;`). A `romfs.id`
///   that is present but does not match is `ROMFS_ID_DIFFERENT`, which is a boot
///   failure with a message. So writing the file is only safe if it is right.
///
/// The `index` hash is FNV-1a 64 over the image's 32-byte header and its whole index,
/// taken as little-endian 64-bit words with the last one zero-padded — the same value
/// `GameDataArchive.identityLine(of:)` already computes for the `DMROMFSID1` line. This
/// file wraps that value in the full line the host's parser wants, with the three
/// descriptive fields filled in.
enum RomFSIdentity {

    /// The magic the host's parser requires, `romfs_identity.h` `ID_MAGIC`.
    static let magic = "DMROMFSID1"
    /// Where the host looks for the image, in the app's `Documents`.
    static let hostImageName = "romfs.img"
    /// Where the host looks for the identity, inside the app bundle.
    static let hostIdentityName = "romfs.id"
    /// The identity file a *player* build carries: `shader_lib.py`'s `PULLING` marker and
    /// the app's own suffixes are unrelated, so nothing else goes beside these.
    static let identityFieldCount = 6

    /// A parsed identity line, as `romfs_id_parse` fills it.
    struct Value: Equatable {
        var title: String
        var version: String
        var build: String
        var size: UInt64
        var index: UInt64

        /// The line, as `romfs_id_text` writes it. A space, a newline or a `=` in a
        /// descriptive field would break the parser, so those are replaced the way
        /// `romfs_image.py`'s `_clean` replaces anything outside its safe set.
        var text: String {
            var out = "\(RomFSIdentity.magic)"
            out += " title=" + Value.clean(title)
            out += " version=" + Value.clean(version)
            out += " build=" + Value.clean(build)
            out += " size=\(size)"
            out += String(format: " index=%016llx", index)
            return out
        }

        /// One token of the line: ASCII alphanumerics and `. _ - +` only, as `_clean`
        /// does, and `-` for nothing at all. ASCII and not "letters": the host's parser
        /// walks bytes, and a multi-byte character in a token would be compared as bytes
        /// it never expected.
        static func clean(_ field: String) -> String {
            let allowed = Set("._-+")
            let cleaned = field.map { character -> Character in
                guard character.isASCII else { return "_" }
                if character.isLetter || character.isNumber || allowed.contains(character) {
                    return character
                }
                return "_"
            }
            let text = String(cleaned)
            return text.isEmpty ? "-" : text
        }
    }

    enum Error: LocalizedError {
        case notAnIdentity(String)
        case imageUnusable(String)

        var errorDescription: String? {
            switch self {
            case .notAnIdentity(let why):
                return "This is not a RomFS identity line: \(why)"
            case .imageUnusable(let why):
                return "The game-data image cannot be identified: \(why)"
            }
        }
    }

    // MARK: - Writing

    /// The identity of the image at `url`, with the three descriptive fields filled in.
    ///
    /// The size and the index hash come from `GameDataArchive.identityLine(of:)`, which
    /// already computes them the way the host does; this splits that line and re-emits it
    /// in the host's own shape. Splitting it rather than recomputing it keeps one
    /// implementation of the hash in the project.
    static func value(ofImageAt url: URL, title: String, version: String, build: String) throws -> Value {
        let line: String
        do { line = try GameDataArchive.identityLine(of: url) }
        catch { throw Error.imageUnusable(error.localizedDescription) }
        let bare = try parse(line)
        return Value(title: title, version: version, build: build, size: bare.size, index: bare.index)
    }

    /// Writes the identity beside an app, named `romfs.id`.
    ///
    /// Written to a temporary name and renamed, so a run that stops leaves either the old
    /// identity or the new one, never half of either.
    @discardableResult
    static func write(
        image: URL,
        to folder: URL,
        title: String,
        version: String,
        build: String
    ) throws -> Value {
        let value = try value(ofImageAt: image, title: title, version: version, build: build)
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            throw Error.imageUnusable(error.localizedDescription)
        }
        let destination = folder.appendingPathComponent(hostIdentityName)
        let temporary = folder.appendingPathComponent("." + hostIdentityName + ".part")
        let text = value.text + "\n"
        do {
            try Data(text.utf8).write(to: temporary, options: .atomic)
            try? manager.removeItem(at: destination)
            try manager.moveItem(at: temporary, to: destination)
        } catch {
            throw Error.imageUnusable(error.localizedDescription)
        }
        return value
    }

    // MARK: - Reading

    /// Parses a line the way `romfs_id_parse` does.
    ///
    /// The parser requires the magic, a `size` and an `index`; `title`, `version` and
    /// `build` are optional there and default to empty here. An unknown key is ignored,
    /// which is also what the host does — it walks tokens and only looks at the six names
    /// it knows.
    static func parse(_ text: String) throws -> Value {
        let line = text.split(separator: "\n", omittingEmptySubsequences: true).first.map(String.init) ?? ""
        guard line.hasPrefix(magic) else {
            throw Error.notAnIdentity("it does not start with \(magic)")
        }
        var value = Value(title: "", version: "", build: "", size: 0, index: 0)
        var haveSize = false
        var haveIndex = false
        for token in line.split(separator: " ").dropFirst() {
            guard let equals = token.firstIndex(of: "=") else { continue }
            let key = String(token[token.startIndex..<equals])
            let raw = String(token[token.index(after: equals)...])
            switch key {
            case "title": value.title = raw
            case "version": value.version = raw
            case "build": value.build = raw
            case "size":
                guard let size = UInt64(raw) else {
                    throw Error.notAnIdentity("size \"\(raw)\" is not a decimal number")
                }
                value.size = size
                haveSize = true
            case "index":
                guard raw.count <= 16, let index = UInt64(raw, radix: 16) else {
                    throw Error.notAnIdentity("index \"\(raw)\" is not up to 16 hex digits")
                }
                value.index = index
                haveIndex = true
            default:
                continue
            }
        }
        guard haveSize, haveIndex else {
            throw Error.notAnIdentity("it has no size or no index, which are the two fields that decide a match")
        }
        return value
    }

    /// Whether two identities name the same image, which is `romfs_id_same`: size and
    /// index alone. The three descriptive fields are not part of the decision.
    static func same(_ a: Value, _ b: Value) -> Bool {
        a.size == b.size && a.index == b.index
    }
}

/// Where a built app has to put things for nxnative's host to find them.
///
/// Every path here is taken from the host's own source rather than from a README:
///
/// | Path | Who reads it | What happens without it |
/// |---|---|---|
/// | `<App>/SwitchForge` (the executable) | iOS | — |
/// | `<App>/romfs.id` | `main.m` `romfs_identity_report` | `ROMFS_ID_NONE`, tolerated |
/// | `<App>/dm/` | `main.m` `program_env` | the host's tables are missing |
/// | `<App>/msl/b-<chain>/` | `main.m`, `hle_nvn.c` | no shader libraries |
/// | `<App>/pso` | `main.m` `DM_PSO_BUNDLE` | offline pipeline archive, optional |
/// | `Documents/romfs.img` | `romfs_locate` | the game files are "not found" |
/// | `Documents/aoc/<n>.img` | `aoc_locate` | no add-on content |
///
/// The game-data image is **not** in the app: `main.m` excludes `romfs.img` from backups
/// and the whole point of the image is that a 15 GB game is not in the IPA.
enum HostBundle {

    /// The shader library folder inside an app, `msl/`.
    static let shaderFolder = "msl"
    /// The host's own tables folder, `dm/`.
    static let hostFolder = "dm"
    /// The offline pipeline archive, `pso`, which `main.m` sets `DM_PSO_BUNDLE` to.
    static let pipelineArchive = "pso"
    /// Add-on content, `aoc/<n>.img`, in `Documents`.
    static let addOnFolder = "aoc"
    /// The `Payload/` folder an IPA's zip has at its root.
    static let payloadFolder = "Payload"

    /// One file to put into the app, as a source on disk and the path it takes.
    struct Placement {
        /// Where the file is now.
        var source: URL
        /// Its path inside the app, relative to the `.app` folder, with `/` separators.
        var path: String
    }

    enum Error: LocalizedError {
        case missing(String)
        case invalidPath(String)
        case collision(String)

        var errorDescription: String? {
            switch self {
            case .missing(let path):
                return "The build is missing \(path), which the app has to carry."
            case .invalidPath(let path):
                return "\(path) is not a usable path inside an app bundle."
            case .collision(let path):
                return "Two files would take the path \(path) inside the app bundle."
            }
        }
    }

    /// The path of a shader library image inside an app: `msl/b-<chain>.img`.
    static func shaderLibraryPath(chain: String) -> String {
        "\(shaderFolder)/\(ShaderLibrary.imageName(chain: chain))"
    }

    /// The path of a per-program shader folder, for an app holding several programs:
    /// `<App>/msl/p<N>/` (`main.m` appends the program's folder name).
    static func shaderFolderPath(program: String?) -> String {
        guard let program, !program.isEmpty else { return shaderFolder }
        return "\(shaderFolder)/\(program)"
    }

    /// The app bundle's placements, checked.
    ///
    /// A path is refused when it is empty, absolute, or holds a `.` or `..` component:
    /// the app bundle is a directory tree, and a path that climbs out of it is not one.
    static func validate(_ placements: [Placement]) throws {
        var seen = Set<String>()
        for placement in placements {
            let path = placement.path
            guard !path.isEmpty, !path.hasPrefix("/"), !path.hasSuffix("/") else {
                throw Error.invalidPath(path)
            }
            for component in path.split(separator: "/", omittingEmptySubsequences: false) {
                guard !component.isEmpty, component != ".", component != ".." else {
                    throw Error.invalidPath(path)
                }
            }
            guard seen.insert(path).inserted else { throw Error.collision(path) }
            guard FileManager.default.fileExists(atPath: placement.source.path) else {
                throw Error.missing(path)
            }
        }
    }

    /// The zip entry names an app's placements take in an IPA: `Payload/<App>.app/<path>`.
    ///
    /// A directory's entry ends in `/`, which is what makes a zip reader create it rather
    /// than infer it, and what `pack_ipa.py` does for the same reason.
    static func archiveName(app: String, path: String) -> String {
        "\(payloadFolder)/\(app).app/\(path)"
    }
}
