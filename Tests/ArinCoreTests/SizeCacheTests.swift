@testable import ArinCore
import Foundation
import Testing

@Suite struct SizeCacheTests {
    func cache(_ box: Sandbox) -> SizeCache {
        SizeCache(url: URL(fileURLWithPath: "\(box.root)/store/size-cache.json"))
    }

    func scan(_ box: Sandbox, _ path: String, bytes: Int64 = 1000) -> Int64? {
        let cache = cache(box)
        cache.prepare(roots: ["\(box.root)/home"])
        defer { cache.finishScan() }
        let found = cache.lookup(path)
        if found == nil { cache.store(bytes, for: cache.ticket(path)) }
        return found
    }

    func eventually(_ condition: () throws -> Bool) async throws -> Bool {
        for _ in 0 ..< 50 {
            if try condition() { return true }
            try await Task.sleep(for: .milliseconds(200))
        }
        return false
    }

    @Test func changeInAFolderAffectsOnlyThatFolderAndItsParents() {
        let changed = SizeCache.ChangedPaths(["/h", "/h/Library", "/h/a/b"], subtrees: ["/h/dropped"])
        for path in ["/", "/h", "/h/Library", "/h/a", "/h/a/b", "/h/dropped", "/h/dropped/x/y"] {
            #expect(changed.affects(path), "\(path)")
        }
        for path in ["/h/Library/Caches/pip", "/h/a/b/c", "/h/a/bc", "/h/other", "/h/dropped2"] {
            #expect(!changed.affects(path), "\(path)")
        }
    }

    @Test func laterScanReusesSizesUntilSomethingInsideChanges() async throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        _ = try box.write("home/tree/deep/file")
        let tree = "\(box.root)/home/tree"
        #expect(try await eventually { scan(box, tree) == 1000 })
        _ = try box.write("home/sibling")
        try await Task.sleep(for: .seconds(1))
        #expect(scan(box, tree) == 1000)
        _ = try box.write("home/tree/deep/file", "changed")
        #expect(try await eventually { scan(box, tree) == nil })
    }

    @Test func changesReachPathsSpelledThroughASymlink() async throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        _ = try box.write("home/real/tree/deep/file")
        try FileManager.default.createSymbolicLink(atPath: "\(box.root)/home/link", withDestinationPath: "\(box.root)/home/real")
        let tree = "\(box.root)/home/link/tree"
        #expect(try await eventually { scan(box, tree) == 1000 })
        _ = try box.write("home/real/tree/deep/file", "changed")
        #expect(try await eventually { scan(box, tree) == nil })
    }

    @Test func replacedFolderIsMeasuredAgain() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let tree = try box.mkdir("home/parent/tree")
        let cache = cache(box)
        cache.prepare(roots: ["\(box.root)/home"])
        defer { cache.finishScan() }
        cache.store(1000, for: cache.ticket(tree))
        #expect(cache.lookup(tree) == 1000)
        try FileManager.default.moveItem(atPath: "\(box.root)/home/parent", toPath: "\(box.root)/home/old")
        _ = try box.mkdir("home/parent/tree")
        #expect(cache.lookup(tree) == nil)
    }

    @Test func measurementStartedBeforeANewerScanIsNotSaved() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let tree = try box.mkdir("home/tree")
        let cache = cache(box)
        cache.prepare(roots: ["\(box.root)/home"])
        let older = cache.ticket(tree)
        cache.prepare(roots: ["\(box.root)/home"])
        cache.store(1000, for: older)
        #expect(cache.lookup(tree) == nil)
        cache.store(2000, for: cache.ticket(tree))
        #expect(cache.lookup(tree) == 2000)
    }

    @Test func symlinkedRootWatchesItsTarget() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let tree = try box.mkdir("elsewhere/tree")
        let link = "\(box.root)/projects"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "\(box.root)/elsewhere")
        let cache = cache(box)
        cache.prepare(roots: [link])
        defer { cache.finishScan() }
        cache.store(1000, for: cache.ticket("\(link)/tree"))
        #expect(cache.lookup(tree) == 1000)
    }

    @Test func otherVolumesAreNotCached() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let cache = cache(box)
        cache.prepare(roots: ["/dev", box.root])
        defer { cache.finishScan() }
        #expect(cache.ticket("/dev/fd") == nil)
        #expect(cache.ticket(box.root) != nil)
    }

    @Test func anotherJournalOrALongGapStartsOver() async throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let tree = try box.mkdir("home/tree")
        let url = URL(fileURLWithPath: "\(box.root)/store/size-cache.json")
        func rewrite(_ change: (inout SizeCache.State) -> Void) throws {
            var state = try ArinStore.decoder.decode(SizeCache.State.self, from: Data(contentsOf: url))
            change(&state)
            try ArinStore.write(ArinStore.encoder.encode(state), to: url)
        }
        #expect(try await eventually { scan(box, tree) == 1000 })
        try rewrite { $0.journalID = "another" }
        #expect(scan(box, tree) == nil)
        #expect(try await eventually { scan(box, tree) == 1000 })
        try rewrite { $0.eventID -= min($0.eventID - 1, SizeCache.longestReplay + 1) }
        #expect(scan(box, tree) == nil)
    }
}
