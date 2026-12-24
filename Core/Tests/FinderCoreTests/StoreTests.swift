import Foundation
import Testing
@testable import FinderCore

@Suite struct StoreTests {
    let store: FinderStore
    init() throws { store = try FinderStore(FileManager.default.temporaryDirectory.appending(path: "odf-s3-tests/\(UUID().uuidString).sqlite")) }

    func file(_ name: String, _ etag: String = "a", writable: Bool = false) -> Found { Found(kind: .file, name: name, connection: "c", size: 1, etag: etag, isWritable: writable) }
    func folder(_ name: String, writable: Bool = false) -> Found { Found(kind: .folder, name: name, connection: "c", isWritable: writable) }

    @Test func listingAgainKeepsNumbersAndReportsOnlyChanges() throws {
        let first = try store.add([file("a"), file("b")], to: 0), start = try store.change()
        #expect(try store.add([file("a"), file("b")], to: 0) == first)
        #expect(try store.change() == start)
        let second = try store.add([file("a", "new"), file("c")], to: 0)
        try store.keep(only: Set(second.map(\.id)), in: 0)
        let changes = try store.changes(after: start, limit: 100)
        #expect(changes.isComplete)
        #expect(changes.changes.first { $0.id == first[0].id }?.entry?.etag == "new")
        #expect(changes.changes.contains { $0.id == first[1].id && $0.entry == nil })
        #expect(changes.changes.count == 3)
        #expect(try store.changes(after: changes.upTo, limit: 100).changes.isEmpty)
    }

    @Test func manyChangesComeInPartsWithoutLoss() throws {
        for start in stride(from: 0, to: 50, by: 5) { try store.add((start..<start + 5).map { file("f\($0)") }, to: 0) }
        var seen: Set<Int64> = [], change: Int64 = 0, isComplete = false, rounds = 0
        while !isComplete {
            let part = try store.changes(after: change, limit: 7)
            seen.formUnion(part.changes.map(\.id))
            (change, isComplete, rounds) = (part.upTo, part.isComplete, rounds + 1)
            #expect(rounds < 100)
        }
        #expect(seen.count == 50)
    }

    @Test func namesThatMacOSSeesAsTheSame() throws {
        let entries = try store.add([file("A.txt"), file("a.txt"), file("\u{010D}"), file("c\u{030C}"), folder("x"), file("x")], to: 0)
        #expect(entries.map(\.shown) == ["A.txt", "a 2.txt", "\u{010D}", "c\u{030C} 2", "x", "x 2"])
        #expect(Set(entries.map(\.id)).count == 6)
        #expect(try store.add([file("a.txt")], to: 0)[0] == entries[1])
    }

    @Test func movingAFolderMovesItsContents() throws {
        let folders = try store.add([folder("old", writable: true), folder("other", writable: true)], to: 0)
        let inside = try store.add([file("f", writable: true)], to: folders[0].id)[0]
        _ = try store.update(folders[0].id, parent: folders[1].id, folder("new", writable: true))
        #expect(try store.path(inside.id).map(\.name) == ["other", "new", "f"])
        try store.remove(folders[1].id)
        #expect(try store.entry(inside.id) == nil)
        #expect(try store.path(inside.id).isEmpty)
    }

    @Test func theSwitchReachesEverythingInside() throws {
        let top = try store.add([folder("top")], to: 0)[0], middle = try store.add([folder("middle")], to: top.id)[0], inside = try store.add([file("f")], to: middle.id)[0]
        let before = try store.change()
        try store.add([folder("top", writable: true)], to: 0)
        #expect(try store.entry(inside.id)?.isWritable == true)
        #expect(try store.changes(after: before, limit: 10).changes.count == 3)
    }

    @Test func anotherServerStartsAgain() throws {
        func bucket(_ server: String) -> Found { Found(kind: .bucket, name: "b", shown: "b", connection: "c", etag: server, isWritable: false) }
        let old = try store.add([bucket("https://one")], to: 0)[0]
        _ = try store.add([file("f")], to: old.id)
        let new = try store.add([bucket("https://two")], to: 0)[0]
        #expect(new.id != old.id && new.shown == "b")
        #expect(try store.children(new.id).isEmpty)
    }

    @Test func namesFinderCannotShow() {
        #expect(FinderSync.name("a/b.txt", in: "a/") == "b.txt")
        for bad in ["a/", "a/.", "a/..", "a/.DS_Store", "a/" + String(repeating: "č", count: 128)] { #expect(FinderSync.name(bad[...], in: "a/") == nil) }
    }
}
