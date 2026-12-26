import Foundation

var shutter = ShutterState()
var requests = 0
@MainActor func accept(_ action: ShutterState.Action) {
    if action == .capture { requests += 1 }
}
@MainActor func start() -> Int {
    guard case .start(let token) = shutter.press(delay: 3, ready: true) else { fatalError() }
    return token
}
let old = start()
accept(shutter.tick(old, ready: true))
accept(shutter.tick(old, ready: true))
precondition(shutter.remaining == 1)
precondition(shutter.press(delay: 0, ready: false) == .cancel)
let current = start()
accept(shutter.tick(old, ready: true))
precondition(requests == 0 && shutter.remaining == 3)
for _ in 0..<4 { accept(shutter.tick(current, ready: true)) }
accept(shutter.press(delay: 0, ready: true))
precondition(requests == 1 && shutter.capturing)
shutter.finish()
for _ in 0..<2 {
    let token = start()
    precondition(shutter.cancel() == .cancel)
    accept(shutter.tick(token, ready: true))
}
let interrupted = start()
for _ in 0..<3 { accept(shutter.tick(interrupted, ready: false)) }
precondition(requests == 1 && shutter.remaining == nil)
accept(shutter.press(delay: 0, ready: true))
precondition(requests == 2)

var frames = FrameProgress()
let firstSource = URL(fileURLWithPath: "/fixture/frame1.dng")
let secondSource = URL(fileURLWithPath: "/fixture/frame2.heic")
let secondPrint = URL(fileURLWithPath: "/fixture/frame2.jpg")
frames.captured(firstSource)
frames.begin("1")
frames.captured(secondSource)
frames.begin("2")
precondition(frames.pending.count == 2)
precondition(frames.publish(secondPrint, for: secondSource))
frames.finish("2")
precondition(!frames.publish(firstSource.appendingPathExtension("jpg"), for: firstSource))
frames.finish("1")
precondition(!frames.publish(secondPrint, for: URL(fileURLWithPath: "/fixture/import.png")))
precondition(frames.latest == secondPrint && frames.pending.isEmpty)

let bag = ["A", "D"]
let b = FilmChoice(ids: bag, active: 0, target: "B", replacing: "A")
let c = FilmChoice(ids: bag, active: 0, target: "C", replacing: "A")
let inactive = FilmChoice(ids: bag, active: 0, target: "B", replacing: "D")
precondition(inactive.result?.ids == ["A", "B"] && inactive.result?.active == 0)
precondition(b.result?.ids == ["B", "D"] && b.result?.active == 0)
precondition(FilmChoice(ids: bag, active: 0, target: "D", replacing: nil).result?.active == 1)
precondition(FilmChoice(ids: bag, active: 0, target: "C", replacing: "missing").result == nil)
for success in [false, true] {
    var films = FilmRequests()
    let first = films.begin(b)
    let last = films.begin(c)
    precondition(films.finish(last, success: success) == (success ? c : nil))
    precondition(films.finish(first, success: true) == nil)
    precondition(films.finish(first, success: false) == nil)
    precondition(films.failed == (success ? nil : c))
    let retry = films.begin(c)
    precondition(films.finish(retry, success: true) == c)
    let pending = films.begin(b)
    _ = films.begin(nil)
    precondition(films.finish(pending, success: true) == nil)
}

enum Failure: Error { case recipe }
func testFiles() throws {
    let manager = FileManager.default
    let folder = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try manager.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? manager.removeItem(at: folder) }
    let url = folder.appendingPathComponent("print.jpg")
    let original = folder.appendingPathComponent("source.dng")
    try Data([0]).write(to: original)
    for existing in [false, true] {
        if existing { try Data([1]).write(to: url) }
        do {
            try EditFiles.save(Data([2]), jpeg: url) { throw Failure.recipe }
            fatalError("Recipe failure swallowed")
        } catch Failure.recipe {}
        precondition((try? Data(contentsOf: url)) == (existing ? Data([1]) : nil))
    }
    do {
        try EditFiles.save(Data(), jpeg: folder.appendingPathComponent("missing/x.jpg")) { fatalError() }
        fatalError("JPEG failure swallowed")
    } catch {}
    try EditFiles.save(Data([3]), jpeg: url) {}
    precondition((try? Data(contentsOf: url)) == Data([3]))
    precondition((try? Data(contentsOf: original)) == Data([0]))
}
try testFiles()
let stale = await EditFiles.canExport(needsSave: true, save: { false }, isCurrent: { true })
let changed = await EditFiles.canExport(needsSave: true, save: { true }, isCurrent: { false })
let clean = await EditFiles.canExport(needsSave: false, save: { fatalError() }, isCurrent: { true })
let updated = await EditFiles.canExport(needsSave: true, save: { true }, isCurrent: { true })
precondition(!stale && !changed && clean && updated)
print("Passed shutter, frame order, film request, edit rollback and export checks")

let drag = PhotoAdjustmentDrag(vertical: true, initialIndex: 2, initialValue: 0.3)
precondition(drag.index(distance: -55, count: 6) == 3)
precondition(drag.index(distance: -500, count: 6) == 5)
precondition(drag.index(distance: 500, count: 6) == 0)
precondition(abs(drag.value(distance: 10, width: 400, limit: 2, step: 0.1) - 0.4) < 0.0001)
precondition(drag.value(distance: -500, width: 400, limit: 2, step: 0.1) == -2)
precondition(drag.value(distance: 500, width: 400, limit: 1, step: 0.01) == 1)
print("Passed adjustment selection, precision and bounds")
