import Foundation

/// Pure transitions. Only the owner of the current countdown can accept a capture.
struct ShutterState {
    enum Action: Equatable { case none, start(Int), cancel, capture, unavailable }
    private(set) var remaining: Int?
    private(set) var capturing = false
    private var generation = 0

    mutating func press(delay: Int, ready: Bool) -> Action {
        if remaining != nil { return cancel() }
        guard !capturing, ready else { return .none }
        if delay > 0 {
            generation += 1
            remaining = delay
            return .start(generation)
        }
        capturing = true
        return .capture
    }

    mutating func cancel() -> Action {
        guard remaining != nil else { return .none }
        remaining = nil
        return .cancel
    }

    mutating func tick(_ token: Int, ready: Bool) -> Action {
        guard generation == token, let seconds = remaining else { return .none }
        if seconds > 1 { remaining = seconds - 1; return .start(token) }
        remaining = nil
        guard ready else { return .unavailable }
        return press(delay: 0, ready: true)
    }

    mutating func finish() { capturing = false }
}

/// Capture order determines the thumbnail, independent of development completion order.
struct FrameProgress {
    private(set) var latest: URL?
    private(set) var pending: Set<String> = []

    mutating func captured(_ source: URL) { latest = source }
    mutating func begin(_ id: String) { pending.insert(id) }
    mutating func finish(_ id: String) { pending.remove(id) }

    @discardableResult
    mutating func publish(_ jpeg: URL, for source: URL) -> Bool {
        guard latest == source else { return false }
        latest = jpeg
        return true
    }
}

/// A request is valid only for the exact bag and selection the user saw.
struct FilmChoice: Equatable {
    let ids: [String]
    let active: Int
    let target: String
    let replacing: String?

    var result: (ids: [String], active: Int)? {
        guard ids.indices.contains(active) else { return nil }
        if let index = ids.firstIndex(of: target) {
            return replacing == nil ? (ids, index) : nil
        }
        guard let replacing, let index = ids.firstIndex(of: replacing) else { return nil }
        var next = ids
        next[index] = target
        return (next, active)
    }
}

struct FilmRequests {
    private(set) var pending: FilmChoice?
    private(set) var failed: FilmChoice?
    private var generation = 0

    mutating func begin(_ choice: FilmChoice?) -> Int {
        generation += 1
        pending = choice
        failed = nil
        return generation
    }

    mutating func finish(_ token: Int, success: Bool) -> FilmChoice? {
        guard token == generation, let choice = pending else { return nil }
        pending = nil
        if !success { failed = choice; return nil }
        return choice
    }
}

/// Both writes are atomic individually. Keep the previous print until the recipe commits.
enum EditFiles {
    /// A previous JPEG can still exist after a failed save. Never export that version.
    @MainActor
    static func canExport(needsSave: Bool, save: () async -> Bool, isCurrent: () -> Bool) async -> Bool {
        if needsSave {
            guard await save() else { return false }
        }
        return isCurrent()
    }

    static func save(_ data: Data, jpeg: URL, saveRecipe: () throws -> Void) throws {
        let manager = FileManager.default
        let backup = jpeg.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).backup")
        let existing = manager.fileExists(atPath: jpeg.path)
        if existing { try manager.copyItem(at: jpeg, to: backup) }
        do {
            try data.write(to: jpeg, options: .atomic)
        } catch {
            if existing { try? manager.removeItem(at: backup) }
            throw error
        }
        do {
            try saveRecipe()
        } catch {
            if existing {
                // Keep the backup if recovery itself fails.
                _ = try manager.replaceItemAt(jpeg, withItemAt: backup)
            } else {
                try manager.removeItem(at: jpeg)
            }
            throw error
        }
        if existing { try? manager.removeItem(at: backup) }
    }
}

/// Lock direction on first movement. Use total travel from the starting value to avoid drift.
struct PhotoAdjustmentDrag {
    let vertical: Bool
    let initialIndex: Int
    let initialValue: Double

    func index(distance: Double, count: Int) -> Int {
        min(max(initialIndex - Int((distance / 54).rounded()), 0), max(count - 1, 0))
    }

    func value(distance: Double, width: Double, limit: Double, step: Double) -> Double {
        let value = initialValue + distance / max(width, 1) * limit * 2
        return min(limit, max(-limit, (value / step).rounded() * step))
    }
}
