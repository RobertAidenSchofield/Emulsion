import Foundation

/// A roll of film: up to `capacity` frames on one stock (Emulsion design: "PORTRA 400 · 12 / 36").
struct FilmRoll: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let stock: String
    var capacity = 36
    var frames: [String] = []          // shot ids, in order
    var loadedAt: Date
    var finishedAt: Date?

    var isFinished: Bool { finishedAt != nil }
    var nextFrame: Int { frames.count + 1 }
}

/// The rolls you've shot, stored beside the shots (Documents/Roll/rolls.json). Each stock has
/// one roll in progress; when it reaches its capacity it is finished and the next frame
/// starts a new roll.
enum RollBook {
    private static var url: URL { RollStore.folder.appending(path: "rolls.json") }

    static func all() -> [FilmRoll] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? Data(contentsOf: url)).flatMap { try? decoder.decode([FilmRoll].self, from: $0) } ?? []
    }

    private static func save(_ rolls: [FilmRoll]) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try? FileManager.default.createDirectory(at: RollStore.folder, withIntermediateDirectories: true)
        try? encoder.encode(rolls).write(to: url, options: .atomic)
    }

    /// The roll in progress for a stock (not yet created if you haven't shot it).
    static func current(for stock: String) -> FilmRoll? {
        all().last { $0.stock == stock && !$0.isFinished }
    }

    /// Adds a shot to the stock's roll, loading a new roll if needed. Returns the roll and frame number.
    @discardableResult
    static func record(shot: String, stock: String, date: Date = .now) -> (roll: FilmRoll, frame: Int) {
        var rolls = all()
        let index: Int
        if let open = rolls.lastIndex(where: { $0.stock == stock && !$0.isFinished }) {
            index = open
        } else {
            rolls.append(FilmRoll(id: UUID().uuidString, stock: stock, loadedAt: date))
            index = rolls.count - 1
        }
        rolls[index].frames.append(shot)
        let frame = rolls[index].frames.count
        if frame >= rolls[index].capacity { rolls[index].finishedAt = date }
        save(rolls)
        return (rolls[index], frame)
    }

    /// Removes a deleted shot from its roll.
    static func remove(shot: String) {
        var rolls = all()
        for i in rolls.indices { rolls[i].frames.removeAll { $0 == shot } }
        save(rolls.filter { !$0.frames.isEmpty || !$0.isFinished })
    }
}
