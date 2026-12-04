import Foundation

struct GameFacts: Equatable {
    var titleID: String?
    var moduleBuildID: String?

    init(titleID: String? = nil, moduleBuildID: String? = nil) {
        self.titleID = titleID
        self.moduleBuildID = moduleBuildID
    }
}

final class GameFactsState {
    private let lock = NSLock()
    private var facts = GameFacts()

    func merge(_ update: GameFacts) {
        lock.lock()
        defer { lock.unlock() }
        if let titleID = update.titleID, !titleID.isEmpty { facts.titleID = titleID }
        if let moduleBuildID = update.moduleBuildID, !moduleBuildID.isEmpty { facts.moduleBuildID = moduleBuildID }
    }

    func applying(to game: GameRecord) -> GameRecord {
        lock.lock()
        defer { lock.unlock() }
        var resolved = game
        if let titleID = facts.titleID { resolved.titleID = titleID }
        if let moduleBuildID = facts.moduleBuildID { resolved.buildID = moduleBuildID }
        return resolved
    }
}
