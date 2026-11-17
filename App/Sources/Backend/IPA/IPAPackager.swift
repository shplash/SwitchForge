import Foundation

/// The last stage: the `.ipa` a sideloader installs.
///
/// **What this assembles, and from where.** An IPA is a zip whose root holds
/// `Payload/<App>.app`. Inside that folder the host in nxnative finds things by name, and
/// the names are taken from its own source (`dm/ios/Sources/main.m`), not from a README:
///
///     <App>/<App>              the executable, which has to keep its executable mode
///     <App>/Info.plist         iOS reads CFBundleExecutable, which has to name that binary
///     <App>/romfs.id           the identity the host compares its game-data image against
///     <App>/dm/shader_map.tsv  the shader table the host loads (DM_NVN_SHMAP)
///     <App>/dm/                the host's own tables
///     <App>/msl/b-<V>.img      the shader libraries, one image per chain version
///
/// **What is never in it.** The game's data — and the reason is this project's, not the
/// host's. The host *does* accept a bundled `<App>/romfs.img` (that is nxnative's default
/// build, `DM_COPY_ROMFS=YES`); SwitchForge's builds put the image in `Documents/romfs.img`
/// instead, and refuse to place it in the app because a 15 GB image makes an IPA no phone
/// can install, and because it would copy the user's own game into an archive that is
/// trivial to hand to someone else. So a placement that names the image, the extracted
/// folder it may be replaced by, add-on content or the image's own manifest is refused, as
/// is a placement whose source *is* the image this build wrote, whatever it is called.
///
/// **What is verified.** The archive is written and then read back from disk: the entry
/// list, the executable's mode, and every file's size against its source. A build that
/// fails the read-back deletes the archive rather than leaving one that looks finished.
///
/// **What this does not do.** It does not sign the bundle. Signing is the sideloader's
/// step — CI does it with `codesign` before zipping, and a person installing through
/// AltStore or SideStore signs on the way in. An unsigned `.app` inside a correctly built
/// IPA is what those tools expect.
enum IPAPackager {

    /// The folder an IPA's zip has at its root. `pack_ipa.py` and CI both use this name,
    /// and a sideloader rejects an archive that puts the app anywhere else.
    static let payloadFolder = HostBundle.payloadFolder
    static let suffix = ".ipa"
    static let infoPlistName = "Info.plist"

    /// The Unix modes an entry keeps. `zip` stores these in the central directory's
    /// external attributes, and a sideloader that unpacks them gets a runnable binary.
    static let executableMode: UInt16 = 0o100755
    static let fileMode: UInt16 = 0o100644

    /// Names that belong to the game data, which the host reads from `Documents` and
    /// never from the app. Compared case-insensitively, because the image this project
    /// writes is `RomFS.img` while the name the host mounts is `romfs.img`.
    static let gameDataNames: Set<String> = [
        RomFSIdentity.hostImageName.lowercased(),          // romfs.img
        GameDataArchive.imageName.lowercased(),            // RomFS.img
        GameDataArchive.manifestName.lowercased(),         // archive.json
        HostBundle.addOnFolder.lowercased()                // aoc
    ]

    /// The material for one app bundle.
    struct App {
        /// The name of the app: the `.app` folder, the executable inside it, and what
        /// `Info.plist`'s `CFBundleExecutable` has to say.
        var appName: String
        /// The linked executable, built for the device.
        var executable: URL
        /// The property list Xcode generated for the app.
        var infoPlist: URL
        /// Everything else the app carries, as a source on disk and the path it takes.
        var placements: [HostBundle.Placement]
        /// The game-data image this build wrote, if any. It is refused inside the app
        /// even when it is offered under a different name.
        var gameDataImage: URL?
        /// The modification time every entry gets, so an installed app has a plausible
        /// date instead of the moment of packing.
        var modified: Date

        init(
            appName: String,
            executable: URL,
            infoPlist: URL,
            placements: [HostBundle.Placement] = [],
            gameDataImage: URL? = nil,
            modified: Date = Date()
        ) {
            self.appName = appName
            self.executable = executable
            self.infoPlist = infoPlist
            self.placements = placements
            self.gameDataImage = gameDataImage
            self.modified = modified
        }
    }

    struct Result {
        /// Where the archive was written.
        var path: String
        /// The app folder's path inside it, `Payload/<App>.app`.
        var appPath: String
        var entryCount: Int
        var fileCount: Int
        var uncompressedBytes: Int64
        var compressedBytes: Int64
        var steps: [ZipWriter.Step]
    }

    enum Error: LocalizedError {
        case invalidAppName(String)
        case notAnApp(String)
        case gameDataInApp(String)
        case verificationFailed(String)

        var errorDescription: String? {
            switch self {
            case .invalidAppName(let name):
                return "\"\(name)\" is not a usable app name: an app's folder and executable are one "
                    + "name, which cannot be empty, hold \"/\", or be \".\" or \"..\"."
            case .notAnApp(let why):
                return "This build has no usable app bundle to package: \(why)"
            case .gameDataInApp(let why):
                return "The app would carry the game's data, which must stay outside it: \(why)"
            case .verificationFailed(let why):
                return "The IPA did not read back as written, so it was removed rather than left "
                    + "looking finished: \(why)"
            }
        }
    }

    // MARK: - Paths

    /// The app folder's path inside the archive, `Payload/<App>.app`.
    static func appPath(appName: String) -> String {
        "\(payloadFolder)/\(appName).app"
    }

    /// Where a file goes inside the archive: `Payload/<App>.app/<path>`.
    static func archiveName(appName: String, path: String) -> String {
        HostBundle.archiveName(app: appName, path: path)
    }

    // MARK: - Building the entry list

    /// Every entry the archive will hold, folders first.
    ///
    /// The executable and the property list are added here rather than by the caller:
    /// where they go is decided by the app's name, which the caller does not get to
    /// disagree with. Everything else is a `HostBundle.Placement`, so the paths are the
    /// ones the host reads.
    static func entries(for app: App) throws -> [ZipWriter.Entry] {
        try check(appName: app.appName)
        try check(executable: app.executable)
        try check(infoPlist: app.infoPlist, appName: app.appName)

        let placements = [
            HostBundle.Placement(source: app.executable, path: app.appName),
            HostBundle.Placement(source: app.infoPlist, path: infoPlistName)
        ] + app.placements

        // This refuses a path that is absolute, empty or holds `.` or `..`, a duplicate
        // path, and a source that is not on disk.
        try HostBundle.validate(placements)
        for placement in placements {
            try check(notGameData: placement, image: app.gameDataImage)
        }

        let folder = appPath(appName: app.appName)
        var folders: Set<String> = [payloadFolder + "/", folder + "/"]
        for placement in placements {
            var prefix = folder
            for component in placement.path.split(separator: "/").dropLast() {
                prefix += "/" + component
                folders.insert(prefix + "/")
            }
        }

        // A folder's path is a prefix of its children's, so sorting by name puts every
        // folder before the files it holds. `unzip`, `ditto` and the sideloaders all
        // accept a file before its folder, but an archive that does it is a sign of a
        // writer nobody checked.
        var entries = folders.sorted().map { ZipWriter.Entry.folder($0, modified: app.modified) }
        for placement in placements.sorted(by: { $0.path < $1.path }) {
            entries.append(ZipWriter.Entry.file(
                archiveName(appName: app.appName, path: placement.path),
                at: placement.source,
                executable: placement.path == app.appName,
                modified: app.modified
            ))
        }
        return entries
    }

    // MARK: - Writing

    /// Writes the archive, then proves it by reading it back.
    ///
    /// The archive is written to `<output>.part` by `ZipWriter` and renamed, so a run that
    /// is stopped leaves nothing that looks like an IPA. The read-back happens after the
    /// rename, so a failure removes the published file: an IPA that is missing a file is
    /// worse than no IPA, because it installs and then fails at launch.
    static func write(
        _ app: App,
        to output: URL,
        isCancelled: () -> Bool = { false }
    ) throws -> Result {
        // Named `list` rather than `entries` so it cannot shadow the `entries(for:)` call
        // that produces it.
        let list = try entries(for: app)
        let written = try ZipWriter.write(entries: list, to: output, isCancelled: isCancelled)

        let files = list.filter { !$0.isDirectory }
        do {
            try verify(at: output, appName: app.appName, expecting: list)
        } catch {
            try? FileManager.default.removeItem(at: output)
            throw error
        }

        var steps = written.steps
        steps.append(ZipWriter.Step(
            title: "App bundle read back",
            detail: "\(list.count) entr\(list.count == 1 ? "y" : "ies") over "
                + "\(files.count) file(s) were read back out of the archive: the app is at "
                + "\(appPath(appName: app.appName))/ and its executable keeps its mode"
        ))

        return Result(
            path: output.path,
            appPath: appPath(appName: app.appName),
            entryCount: written.entryCount,
            fileCount: written.fileCount,
            uncompressedBytes: written.uncompressedBytes,
            compressedBytes: written.compressedBytes,
            steps: steps
        )
    }

    // MARK: - Reading it back

    /// Checks an archive against the entries it was meant to hold.
    ///
    /// This is not a full integrity check: it does not inflate every entry and compare a
    /// checksum, which would cost a second pass over hundreds of megabytes. It checks the
    /// things that make an IPA uninstallable or unlaunchable — the `Payload/` root, the
    /// `.app` folder, the executable and its mode, the property list, and each file's
    /// recorded size against its source. `ZipWriter` already computed and stored each
    /// file's CRC from the bytes it read, so a size that disagrees means the header and
    /// the data do not belong together.
    @discardableResult
    static func verify(
        at url: URL,
        appName: String,
        expecting entries: [ZipWriter.Entry]
    ) throws -> [ZipWriter.EntryInfo] {
        let read = try ZipWriter.read(at: url)
        let names = Set(read.map { $0.name })
        let app = appPath(appName: appName)

        guard names.contains(payloadFolder + "/") else {
            throw Error.verificationFailed("the archive has no \(payloadFolder)/ folder entry")
        }
        guard names.contains(app + "/") else {
            throw Error.verificationFailed("the archive has no \(app)/ folder entry")
        }
        let executable = app + "/" + appName
        guard let found = read.first(where: { $0.name == executable }) else {
            throw Error.verificationFailed("the archive has no \(executable)")
        }
        guard found.mode & 0o111 != 0 else {
            throw Error.verificationFailed(
                "\(executable) came back with mode \(String(found.mode, radix: 8)), so a sideloader would "
                    + "unpack a binary it cannot run"
            )
        }
        guard names.contains(app + "/" + infoPlistName) else {
            throw Error.verificationFailed("the archive has no \(app)/\(infoPlistName)")
        }

        for entry in entries where !entry.isDirectory {
            guard let info = read.first(where: { $0.name == entry.name }) else {
                throw Error.verificationFailed("the archive is missing \(entry.name)")
            }
            guard let source = entry.source else {
                throw Error.verificationFailed("\(entry.name) was expected and has no source")
            }
            let attributes = (try? FileManager.default.attributesOfItem(atPath: source.path)) ?? [:]
            let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
            guard info.uncompressedSize == size else {
                throw Error.verificationFailed(
                    "\(entry.name) is \(info.uncompressedSize) bytes in the archive and \(size) on disk"
                )
            }
        }
        return read
    }

    // MARK: - The rules an app bundle has to satisfy

    /// An app's name is a folder name and a file name at once.
    static func check(appName: String) throws {
        guard !appName.isEmpty, !appName.hasPrefix(".") else { throw Error.invalidAppName(appName) }
        guard !appName.contains("/"), !appName.contains("\0"), !appName.contains(":") else {
            throw Error.invalidAppName(appName)
        }
        guard appName != ".", appName != ".." else { throw Error.invalidAppName(appName) }
        // The host's loader refuses a name longer than 0x300 bytes, and an app's folder
        // name becomes an entry in the archive, so the same limit applies here.
        guard appName.utf8.count <= ShaderLibrary.maxNameLength else {
            throw Error.invalidAppName(appName)
        }
    }

    /// The executable has to be a non-empty regular file, and it is given an execute bit
    /// when the one on disk has none.
    ///
    /// The bit is not cosmetic: a sideloader unpacks the mode the archive records, and a
    /// bundle whose binary is `0644` installs and then fails to launch. The mode the archive
    /// records is written by `ZipWriter` from the entry, not read from the source, so a
    /// source whose own mode says `0644` was refused here for a property this project sets
    /// itself — which stopped a build whose archive would have been correct.
    static func check(executable url: URL) throws {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw Error.notAnApp("\(url.lastPathComponent) is not on disk")
        }
        guard !isDirectory.boolValue else {
            throw Error.notAnApp("\(url.lastPathComponent) is a folder, not an executable")
        }
        let attributes = (try? FileManager.default.attributesOfItem(atPath: url.path)) ?? [:]
        guard let size = (attributes[.size] as? NSNumber)?.int64Value, size > 0 else {
            throw Error.notAnApp("\(url.lastPathComponent) is empty, so there is no program to launch")
        }
        guard !FileManager.default.isExecutableFile(atPath: url.path) else { return }
        try? FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: Int16(0o755))],
            ofItemAtPath: url.path
        )
    }

    /// The property list has to name the executable that is actually there.
    ///
    /// iOS reads `CFBundleExecutable` and looks for that file in the bundle. A plist that
    /// disagrees with the app's name produces a bundle that installs and then crashes at
    /// launch with no useful message, which is exactly the failure a packaging stage has
    /// to catch before it happens.
    static func check(infoPlist url: URL, appName: String) throws {
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch { throw Error.notAnApp("\(url.lastPathComponent) could not be read: \(error.localizedDescription)") }
        let plist: Any
        do { plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) }
        catch {
            throw Error.notAnApp("\(url.lastPathComponent) is not a property list: \(error.localizedDescription)")
        }
        guard let dictionary = plist as? [String: Any] else {
            throw Error.notAnApp("\(url.lastPathComponent) does not hold a dictionary")
        }
        guard let executable = dictionary["CFBundleExecutable"] as? String, !executable.isEmpty else {
            throw Error.notAnApp("\(url.lastPathComponent) names no CFBundleExecutable")
        }
        guard executable == appName else {
            throw Error.notAnApp(
                "\(url.lastPathComponent) names the executable \(executable) and the app is \(appName), "
                    + "so iOS would look for a file that is not there"
            )
        }
        guard let identifier = dictionary["CFBundleIdentifier"] as? String, !identifier.isEmpty else {
            throw Error.notAnApp("\(url.lastPathComponent) names no CFBundleIdentifier")
        }
    }

    /// Refuses a placement that is the game's data, by name or by identity.
    ///
    /// The host would read a bundled `romfs.img`, so this is not a check on the host's
    /// lookup: it is this project's rule that the game's data stays out of the archive,
    /// because an IPA carrying it cannot be installed and should not be passed on.
    static func check(notGameData placement: HostBundle.Placement, image: URL?) throws {
        for component in placement.path.split(separator: "/") {
            let name = component.lowercased()
            guard !gameDataNames.contains(name) else {
                throw Error.gameDataInApp(
                    "\(placement.path) is named \(component). SwitchForge keeps the game's data out of "
                        + "the app and mounts it from the app's Documents, so this build refuses to pack "
                        + "it: the archive would be far larger than a phone can install, and it would "
                        + "copy the user's game into a file that is easy to hand on"
                )
            }
        }
        guard let image else { return }
        let source = placement.source.standardizedFileURL.resolvingSymlinksInPath().path
        let data = image.standardizedFileURL.resolvingSymlinksInPath().path
        guard source != data else {
            throw Error.gameDataInApp(
                "\(placement.path) is the game-data image itself, \(image.lastPathComponent), under "
                    + "another name"
            )
        }
    }
}
