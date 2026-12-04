import Foundation

struct FileRangeReader {
    private let handle: FileHandle

    init(url: URL) throws {
        handle = try FileHandle(forReadingFrom: url)
    }

    func close() { try? handle.close() }

    var size: UInt64 {
        (try? handle.seekToEnd()) ?? 0
    }

    func read(_ offset: UInt64, _ length: Int) throws -> [UInt8] {
        try handle.seek(toOffset: offset)
        let data = try handle.read(upToCount: length) ?? Data()
        return [UInt8](data)
    }
}

enum ByteText { static func string(_ count: Int64) -> String { String(count) } }

enum Diagnostics {
    enum Category { case exefs }
    static func debug(_ category: Category, _ message: String, _ details: [String]) {}
}
