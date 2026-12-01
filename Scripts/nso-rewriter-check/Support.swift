// Linkage for the off-device fixture only. Compiles the real NSO model and
// rewriter, but does not exercise extraction or open files containing NSOs.
import Foundation

struct FileRangeReader {
    init(url: URL) throws { fatalError("rewriter fixture must not open an NSO") }
    var size: UInt64 { fatalError("rewriter fixture must not read an NSO") }
    func close() {}
    func read(_ offset: UInt64, _ count: Int) throws -> [UInt8] { fatalError("unexpected read") }
}

enum ByteText { static func string(_ count: Int64) -> String { String(count) } }

enum Diagnostics {
    enum Category { case exefs }
    static func debug(_ category: Category, _ message: String, _ details: [String]) {}
}
