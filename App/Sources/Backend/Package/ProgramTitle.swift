import Foundation

/// What a Program NCA's title ID says it is.
///
/// A base game, its update and its add-on content are three different titles, and the
/// relationship is in the title ID itself — not in a file name. The low 13 bits
/// (`0x1FFF`) carry the variant:
///
/// | Title | Low 13 bits of the Program ID | Example |
/// |---|---|---|
/// | base game | `0x000` | `010015100B514000` |
/// | update | `0x800` | `010015100B514800` |
/// | add-on content *n* | `0x1000 + n` | `010015100B515000` |
///
/// The base and update examples are upstream's own, from
/// `dm/games/010015100B514000/README.md`: Super Mario Bros. Wonder's base game is
/// `010015100B514000` and its 1.2.1 update is `010015100B514800`, the same value with
/// `0x800` added. The add-on figure follows the same rule — the base plus `0x1000` —
/// which `dm/tools/triage_report.py` states outright: "an update (+0x800) and add-on
/// content (+0x1000 + n) share the base game's", computing the base as
/// `title_id & ~0x1FFF`. The base title of any title ID is therefore the ID with those
/// 13 bits cleared.
///
/// **The mask has to be `0x1FFF`, not `0xFFF`.** `0x1000` is bit 12, so a 12-bit mask
/// cannot see it: every add-on content title would look exactly like its base game, and
/// an add-on content Program NCA could be chosen as the game. That is the same class of
/// mistake this file exists to prevent.
///
/// **Why this exists.** The extractor used to walk the game's folder in file-name order
/// and take the first container holding *any* Program NCA. An update's package sorts
/// beside the base game's and carries a Program NCA of its own, so a folder holding both
/// could have the update selected. An update's RomFS section is a *patch* (BKTR) section,
/// which is a description of differences from the base game rather than a filesystem, so
/// reading it as one fails its integrity check for a reason that has nothing to do with
/// the key. That is a plausible explanation for a RomFS extraction failing its master
/// hash while the ExeFS extraction of the same run succeeded — and either way, silently
/// choosing an update is wrong.
enum ProgramTitle {

    /// The bits of a title ID that say which kind of title it is: the low 13.
    static let variantMask: UInt64 = 0x1FFF
    static let baseVariant: UInt64 = 0x000
    static let updateVariant: UInt64 = 0x800
    /// The first add-on content title ID, as an offset from the base. Each further
    /// add-on content title adds one to this.
    static let addOnVariant: UInt64 = 0x1000

    enum Kind: String, Equatable {
        case base
        case update
        case addOnContent
        case unknown

        var label: String {
            switch self {
            case .base: return "base game"
            case .update: return "update"
            case .addOnContent: return "add-on content"
            case .unknown: return "unknown kind"
            }
        }
    }

    /// Which kind of title a Program ID names.
    static func kind(of programID: UInt64) -> Kind {
        let variant = programID & variantMask
        if variant == baseVariant { return .base }
        if variant == updateVariant { return .update }
        if variant >= addOnVariant { return .addOnContent }
        return .unknown
    }

    /// The base game's title ID for any title ID: the ID with its variant bits cleared.
    ///
    /// An update's ID maps back to its base game's, and so does each add-on content ID,
    /// which is what makes "is this the base game for that update?" answerable.
    static func base(of programID: UInt64) -> UInt64 { programID & ~variantMask }

    /// The title ID as the 16 hex digits every Nintendo tool prints.
    static func text(_ programID: UInt64) -> String { String(format: "%016llx", programID) }
}

/// Decides which Program NCA a build may use.
///
/// The decision is made from the parsed headers alone: the content type says an NCA is a
/// program, and the Program ID says whose. Nothing here looks at a file name or at the
/// order the folder happened to list.
enum ProgramSelector {

    /// One container that holds a Program NCA.
    struct Candidate {
        /// The container's path within the game's folder, used for ordering and for
        /// naming it in a message.
        var containerName: String
        /// The title ID the NCA header gave.
        var programID: UInt64
        var kind: ProgramTitle.Kind
        var container: URL
        var scan: PackageScan
        var member: PackageScan.Member

        /// One line naming what this candidate is, for the detailed log.
        var summary: String {
            "\(containerName): \(member.name), title \(ProgramTitle.text(programID)), \(kind.label)"
        }
    }

    enum Decision {
        /// Exactly one base-game Program NCA: the only thing a standalone extraction
        /// may use.
        case base(Candidate)
        /// No base game, but at least one update. Extraction cannot proceed.
        case updateOnly([Candidate])
        /// More than one base game, and they are different titles.
        case ambiguous([Candidate])
        /// Nothing that could be a base game — add-on content, unknown IDs, or nothing.
        case noBase([Candidate])
    }

    /// The decision for a set of candidates.
    ///
    /// Ordering is deterministic — container name, then Program ID — so two runs over the
    /// same folder decide the same way. Two containers holding the *same* base program
    /// are the same game and either may be used; two holding different base programs are
    /// ambiguous and refused rather than guessed between.
    static func decide(_ candidates: [Candidate]) -> Decision {
        let ordered = candidates.sorted { a, b in
            if a.containerName != b.containerName { return a.containerName < b.containerName }
            return a.programID < b.programID
        }
        let bases = ordered.filter { $0.kind == .base }
        let updates = ordered.filter { $0.kind == .update }

        var seen = Set<UInt64>()
        let distinctBases = bases.filter { seen.insert($0.programID).inserted }

        if distinctBases.count == 1 { return .base(distinctBases[0]) }
        if distinctBases.count > 1 { return .ambiguous(distinctBases) }
        if !updates.isEmpty { return .updateOnly(updates) }
        return .noBase(ordered)
    }

    /// Whether a decision names a base game.
    static func isBase(_ decision: Decision) -> Bool {
        if case .base = decision { return true }
        return false
    }

    /// What to tell the user when no base game can be extracted, and why.
    ///
    /// Each case names a different problem, because they need different actions: an
    /// update-only folder needs the base game imported, two base games need one of them
    /// removed, and a folder with nothing recognisable needs a different file. One
    /// generic refusal for all four would leave the user guessing which they have.
    ///
    /// The wording lives here, beside the decision, rather than in the pipeline, so it can
    /// be tested without a package or a device — a message that names the wrong problem is
    /// as bad as a wrong decision.
    static func blockedReason(for decision: Decision, unreadable: [String] = []) -> String {
        let tail = unreadable.isEmpty
            ? ""
            : " These file(s) could not be read at all: \(unreadable.joined(separator: ", "))."

        switch decision {
        case .base(let candidate):
            return "Using the base game \(ProgramTitle.text(candidate.programID))."

        case .updateOnly(let updates):
            let titles = updates.map { ProgramTitle.text($0.programID) }.joined(separator: ", ")
            return "The package(s) here hold only update data (title \(titles)), not the base game. "
                + "An update's RomFS is a patch over the base game's files, not a filesystem of its own, "
                + "so it cannot be extracted on its own — and reading it as one would fail its integrity "
                + "check for a reason that has nothing to do with the keys. Import the base game's package "
                + "as well. Merging an update over the base game is not implemented yet." + tail

        case .ambiguous(let bases):
            let list = bases.map { "\(ProgramTitle.text($0.programID)) in \($0.containerName)" }
                .joined(separator: ", ")
            return "\(bases.count) different base games are in this folder (\(list)), so there is no single "
                + "game to extract. Move all but one out of the game's folder and run the build again." + tail

        case .noBase(let others):
            if others.isEmpty {
                return "No package in this game's folder holds a Program NCA, so there is no game code to "
                    + "extract. Import the base game's package: an update or a DLC on its own has no Program "
                    + "NCA." + tail
            }
            let list = others.map { "\(ProgramTitle.text($0.programID)) (\($0.kind.label)) in \($0.containerName)" }
                .joined(separator: ", ")
            return "The Program NCA(s) here are not a base game: \(list). Import the base game's package." + tail
        }
    }
}
