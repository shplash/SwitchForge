import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// A structured, streaming record of everything a build does.
///
/// The build screen's log is a summary written for a person watching. This is the
/// other thing: every decision, every offset, every hash and every refusal, in the
/// order they happened, written to a file as they happen. When something fails on a
/// phone there is no debugger to attach and no console to watch, so the log is the
/// only witness — and it has to survive the app being killed, which is exactly what
/// iOS does to a backgrounded build.
///
/// **It streams.** Each event is written to the file through a buffered handle as it
/// is recorded, not at the end, so a run that is killed mid-extraction still leaves
/// everything up to that point. The in-memory copy is a bounded tail kept only so the
/// UI can show recent events without re-reading the file.
///
/// **It is bounded.** The file is capped at `maxFileBytes`. Past that it stops
/// appending and writes one line saying so, rather than filling the phone. The tail
/// is capped at `tailLimit` events for the same reason.
///
/// **It never holds key material.** Every call site passes labels, offsets, sizes and
/// hashes of *content* — never a key, a title key or decrypted key bytes. `hex()` is
/// for structure bytes only. `redact()` exists for anything a caller is unsure about,
/// and refuses anything that could be a key value.
///
/// Recording is thread-safe and cheap enough to call from a detached extraction task:
/// the lock covers a buffer append, and the file write happens in batches.
enum Diagnostics {

    /// What part of the build an event came from, so a reader can filter.
    enum Category: String, CaseIterable, Codable {
        case system      // launch, storage, device
        case pipeline    // stage boundaries and outcomes
        case package     // container headers and entry tables
        case keys        // key file inspection (names only)
        case crypto      // NCA header, key area, section keys
        case exefs       // ExeFS section and its HierarchicalSha256 chain
        case rewrite     // the module rewriter: what it changed and what it left
        case ivfc        // the IVFC chain
        case romfs       // RomFS metadata and files
        case archive     // the DMROMFS1 image
        case split       // finding and packaging the game's shader programs
        case macho       // Mach-O reading and rewriting
        case metal       // on-device Metal compilation
        case io          // files, folders, space
    }

    /// How much a reader should care.
    ///
    /// `trace` is for the things that only matter when something is wrong: a
    /// per-file decision, a per-block hash. It is recorded always, because a build
    /// that fails on someone else's phone cannot be re-run with a flag.
    enum Level: Int, Codable, Comparable, CaseIterable {
        case trace = 0
        case debug
        case info
        case warn
        case error

        static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }

        var label: String {
            switch self {
            case .trace: return "TRACE"
            case .debug: return "DEBUG"
            case .info: return "INFO "
            case .warn: return "WARN "
            case .error: return "ERROR"
            }
        }
    }

    /// One recorded event.
    struct Event: Identifiable {
        let id = UUID()
        var at: Date
        var category: Category
        var level: Level
        var message: String
        /// Extra lines, already broken; the recorder indents them.
        var detail: [String]

        /// The event as one line plus its indented detail, which is also what goes
        /// into the file.
        var text: String {
            var out = "\(Event.stamp.string(from: at)) \(level.label) \(category.rawValue.padding(toLength: 8, withPad: " ", startingAt: 0)) \(message)"
            for line in detail { out += "\n    | " + line }
            return out
        }

        static let stamp: ISO8601DateFormatter = {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter
        }()
    }

    /// The most events kept in memory for the UI. The file keeps everything else.
    static let tailLimit = 4_000
    /// The most bytes written to one build's log before it stops.
    static let maxFileBytes = 64 * 1_024 * 1_024
    /// How much is buffered before it is handed to the file.
    private static let flushThreshold = 32 * 1_024
    /// The piece a finished log is copied into a report in.
    ///
    /// The report is assembled around the raw events, and reading the whole log to do
    /// that held it three times over at its peak. Copying through this chunk keeps the
    /// peak at one chunk whatever the log's size.
    static let copyChunkSize = 1 << 20

    // MARK: - The recorder

    /// The live recorder. One at a time: a build owns the log while it runs.
    ///
    /// `@unchecked Sendable` because every mutation is behind `lock`, which is the
    /// property the checker cannot see.
    final class Recorder: @unchecked Sendable {
        let url: URL?
        let startedAt = Date()

        private let lock = NSLock()
        private var handle: FileHandle?
        private var pending = Data()
        private var events: [Event] = []
        private var dropped = 0
        private var written: Int64 = 0
        private var truncated = false
        private var closed = false

        init(url: URL?) {
            self.url = url
            guard let url else { return }
            let manager = FileManager.default
            try? manager.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            manager.createFile(atPath: url.path, contents: nil)
            handle = try? FileHandle(forWritingTo: url)
            _ = try? handle?.seekToEnd()
        }

        // MARK: Recording

        func record(_ category: Category, _ level: Level, _ message: String, detail: [String] = []) {
            let event = Event(at: Date(), category: category, level: level, message: message, detail: detail)

            lock.lock()
            defer { lock.unlock() }
            guard !closed else { return }

            events.append(event)
            if events.count > Diagnostics.tailLimit {
                let excess = events.count - Diagnostics.tailLimit
                events.removeFirst(excess)
                dropped += excess
            }

            guard !truncated, let handle else { return }
            pending.append(Data((event.text + "\n").utf8))
            if pending.count >= Diagnostics.flushThreshold { flushLocked(handle) }
        }

        /// Records only every `every`th event, so a per-file trace of a 300,000-file
        /// game stays readable. The first `always` events are always kept, which is
        /// where a failure usually is.
        func recordSampled(
            _ category: Category,
            _ level: Level,
            _ message: String,
            index: Int,
            every: Int = 500,
            always: Int = 20,
            detail: [String] = []
        ) {
            guard index < always || index % every == 0 else { return }
            record(category, level, message, detail: detail)
        }

        private func flushLocked(_ handle: FileHandle) {
            guard !pending.isEmpty else { return }
            let chunk = pending
            pending.removeAll(keepingCapacity: true)
            do {
                try handle.write(contentsOf: chunk)
                written += Int64(chunk.count)
                if written > Int64(Diagnostics.maxFileBytes) {
                    truncated = true
                    let note = "\n\(Event.stamp.string(from: Date())) WARN  system   "
                        + "log reached \(ByteText.string(Int64(Diagnostics.maxFileBytes))) and stops here; "
                        + "the build carried on\n"
                    try? handle.write(contentsOf: Data(note.utf8))
                }
            } catch {
                // A log that cannot be written must not fail the build it describes.
                truncated = true
            }
        }

        // MARK: Reading back

        /// A copy of the in-memory tail, oldest first.
        func snapshot() -> [Event] {
            lock.lock()
            defer { lock.unlock() }
            return events
        }

        /// How many events were dropped from the tail because it is bounded.
        var droppedCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return dropped
        }

        // MARK: Closing

        func close() {
            lock.lock()
            defer { lock.unlock() }
            guard !closed else { return }
            closed = true
            if let handle {
                flushLocked(handle)
                try? handle.synchronize()
                try? handle.close()
            }
            handle = nil
        }
    }

    // MARK: - The current recorder

    private static let currentLock = NSLock()
    private static var current: Recorder?

    /// Starts a log for a build and returns it. Any previous one is closed first.
    @discardableResult
    static func begin(url: URL?) -> Recorder {
        currentLock.lock()
        let previous = current
        let recorder = Recorder(url: url)
        current = recorder
        currentLock.unlock()
        previous?.close()
        return recorder
    }

    /// The recorder in force, if any.
    static var recorder: Recorder? {
        currentLock.lock()
        defer { currentLock.unlock() }
        return current
    }

    /// Ends the current log.
    static func end() {
        currentLock.lock()
        let previous = current
        current = nil
        currentLock.unlock()
        previous?.close()
    }

    // MARK: - Shorthands, so a call site reads as one line

    static func trace(_ c: Category, _ m: String, _ d: [String] = []) { recorder?.record(c, .trace, m, detail: d) }
    static func debug(_ c: Category, _ m: String, _ d: [String] = []) { recorder?.record(c, .debug, m, detail: d) }
    static func info(_ c: Category, _ m: String, _ d: [String] = []) { recorder?.record(c, .info, m, detail: d) }
    static func warn(_ c: Category, _ m: String, _ d: [String] = []) { recorder?.record(c, .warn, m, detail: d) }
    static func error(_ c: Category, _ m: String, _ d: [String] = []) { recorder?.record(c, .error, m, detail: d) }

    /// Records an error with everything Swift knows about it.
    ///
    /// The `NSError` domain and code matter: a `LocalizedError` from this project and
    /// a `POSIXError` from the filesystem both read as prose otherwise, and the code
    /// is what makes them searchable.
    static func error(_ c: Category, _ message: String, _ error: Swift.Error, _ d: [String] = []) {
        let ns = error as NSError
        var detail = d
        detail.append("type \(String(reflecting: type(of: error)))")
        detail.append("domain \(ns.domain) code \(ns.code)")
        recorder?.record(c, .error, message, detail: detail)
    }

    // MARK: - Byte dumps

    /// A hex dump of structure bytes, as `offset  hex  ascii` lines.
    ///
    /// For headers, load commands and index records — the things a reader has to see
    /// to believe a parse. **Never** for key material or decrypted key bytes; see the
    /// rule at the top of this file.
    static func hex(
        _ bytes: ArraySlice<UInt8>,
        label: String,
        offset: Int = 0,
        limit: Int = 128,
        width: Int = 16
    ) -> [String] {
        guard !bytes.isEmpty else { return ["\(label): (empty)"] }
        var lines = ["\(label): \(bytes.count) byte(s) from 0x\(String(offset, radix: 16))"]
        var at = bytes.startIndex
        var shown = 0
        while at < bytes.endIndex, shown < limit {
            let end = min(at + width, bytes.endIndex)
            let slice = bytes[at..<end]
            let hex = slice.map { String(format: "%02x", $0) }.joined(separator: " ")
            let ascii = slice.map { byte -> Character in
                (byte >= 0x20 && byte < 0x7F) ? Character(UnicodeScalar(byte)) : "."
            }
            let pad = String(repeating: "   ", count: width - slice.count)
            lines.append("  \(String(format: "%08x", offset + (at - bytes.startIndex)))  \(hex)\(pad)  \(String(ascii))")
            at = end
            shown += 1
        }
        if at < bytes.endIndex {
            lines.append("  … \(bytes.count - (at - bytes.startIndex)) more byte(s)")
        }
        return lines
    }

    /// Replaces anything that could be a key value with a marker.
    ///
    /// A 32- or 64-character hex run is the shape of an AES-128/256 key. Content
    /// hashes are also 64 hex characters, which is why this is not applied
    /// automatically: it is for a caller who is about to log something it did not
    /// construct itself.
    static func redact(_ text: String) -> String {
        guard let expression = try? NSRegularExpression(pattern: "\\b[0-9a-fA-F]{32,}\\b") else {
            return text
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return expression.stringByReplacingMatches(
            in: text, range: range, withTemplate: "<redacted>"
        )
    }

    // MARK: - The report

    /// Everything the log holds, as one text document.
    ///
    /// The header is the part a reader needs before the events: what device, what
    /// build, how the run ended. Without it a log is a list of offsets with no
    /// context, which is the failure mode this whole file exists to avoid.
    static func report(
        title: String,
        header: [String],
        footer: [String] = [],
        includeTrace: Bool = true
    ) -> String {
        guard let recorder else {
            return ["\(title)", "", "No log was recorded."].joined(separator: "\n")
        }
        let events = recorder.snapshot()
        let stamp = Event.stamp

        var lines: [String] = []
        lines.append("SwitchForge diagnostics")
        lines.append("======================")
        lines.append("")
        lines.append("Run: \(title)")
        lines.append("Started: \(stamp.string(from: recorder.startedAt))")
        lines.append("Ended: \(stamp.string(from: Date()))")
        if let url = recorder.url { lines.append("File: \(url.path)") }
        lines.append("")
        for line in header { lines.append(line) }
        lines.append("")

        let counts = Dictionary(grouping: events, by: { $0.level })
            .mapValues { $0.count }
            .sorted { $0.key > $1.key }
        lines.append("Events: \(events.count) in memory"
            + (recorder.droppedCount > 0 ? " (\(recorder.droppedCount) older ones only in the file)" : ""))
        for (level, count) in counts { lines.append("  \(level.label) \(count)") }
        lines.append("")

        lines.append("--- events ---")
        for event in events where includeTrace || event.level > .trace {
            lines.append(event.text)
        }

        if !footer.isEmpty {
            lines.append("")
            lines.append("--- summary ---")
            for line in footer { lines.append(line) }
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Facts about this device and this build

    /// What a log needs to be read by someone else: the app, the OS and the hardware,
    /// because a failure on an A17 Pro and a failure on an A14 are different bugs.
    static func environment() -> [String] {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        let os = ProcessInfo.processInfo.operatingSystemVersion
        var lines = [
            "App: \(version) (\(build))",
            "OS: \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
            "Model: \(deviceModel())",
            "Cores: \(ProcessInfo.processInfo.processorCount)",
            "Memory: \(ByteText.string(Int64(ProcessInfo.processInfo.physicalMemory)))"
        ]
        let layoutRoot = StorageLayout(root: URL.documentsDirectory).root
        lines.append("Free: \(ByteText.string(DeviceStorage.available(at: layoutRoot)))")
        lines.append("Locale: \(Locale.current.identifier), time zone \(TimeZone.current.identifier)")
        return lines
    }

    /// The hardware identifier, e.g. `iPhone16,1`, which is what tells an A17 Pro
    /// from an A16 in a bug report.
    static func deviceModel() -> String {
        var system = utsname()
        guard uname(&system) == 0 else { return "unknown" }
        let machine = withUnsafeBytes(of: &system.machine) { raw -> String in
            let bytes = raw.prefix(while: { $0 != 0 })
            return String(decoding: bytes, as: UTF8.self)
        }
        return machine.isEmpty ? "unknown" : machine
    }
}
