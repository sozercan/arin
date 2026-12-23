@testable import ArinCore
import CoreServices
import Foundation
import Testing

@Suite struct SizeCacheTests {
    typealias Changes = FSEventsJournal.Changes
    static let quiet = Changes(paths: [], rescanDirs: [], lost: false)

    func cache(_ box: Sandbox, _ changes: Changes? = quiet) -> SizeCache {
        cache(box, eventID: 1_000_000, changes)
    }

    func cache(_ box: Sandbox, eventID: UInt64, _ changes: Changes? = quiet) -> SizeCache {
        let url = URL(fileURLWithPath: "\(box.root)/store/size-cache.json")
        return SizeCache(url: url, currentEventID: { eventID }, replay: { _, _, _ in changes })
    }

    func scan(_ box: Sandbox, _ path: String, eventID: UInt64 = 1_000_000, after changes: Changes? = quiet) -> Int64? {
        let cache = cache(box, eventID: eventID, changes)
        cache.prepare(roots: ["\(box.root)/home"])
        defer { cache.finishScan() }
        let found = cache.lookup(path)
        if found == nil { cache.store(1000, for: cache.ticket(path)) }
        return found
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

    @Test func laterScanReusesSizesUntilSomethingInsideChanges() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let deep = SizeCache.key(try box.mkdir("home/tree/deep"))
        let home = SizeCache.key("\(box.root)/home")
        let tree = "\(box.root)/home/tree"
        #expect(scan(box, tree) == nil)
        #expect(scan(box, tree) == 1000)
        #expect(scan(box, tree, after: Changes(paths: [home], rescanDirs: [], lost: false)) == 1000)
        for changes in [
            Changes(paths: [deep], rescanDirs: [], lost: false),
            Changes(paths: [home], rescanDirs: [home], lost: false),
            Changes(paths: [], rescanDirs: [], lost: true),
            nil,
        ] {
            #expect(scan(box, tree, after: changes) == nil)
            #expect(scan(box, tree) == 1000)
        }
    }

    @Test func changesReachPathsSpelledThroughASymlink() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let deep = SizeCache.key(try box.mkdir("home/real/tree/deep"))
        try FileManager.default.createSymbolicLink(atPath: "\(box.root)/home/link", withDestinationPath: "\(box.root)/home/real")
        let tree = "\(box.root)/home/link/tree"
        #expect(scan(box, tree) == nil)
        #expect(scan(box, tree) == 1000)
        #expect(scan(box, tree, after: Changes(paths: [deep], rescanDirs: [], lost: false)) == nil)
    }

    @Test func journalReplayReportsChangedFolders() async throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let file = try box.write("home/tree/deep/file")
        let since = FSEventsGetCurrentEventId()
        try await Task.sleep(for: .seconds(1))
        let handle = try #require(FileHandle(forWritingAtPath: file))
        try handle.write(contentsOf: Data("changed".utf8))
        try handle.close()
        let deep = SizeCache.key("\(box.root)/home/tree/deep")
        var reported = false
        for _ in 0 ..< 50 where !reported {
            try await Task.sleep(for: .milliseconds(200))
            let changes = FSEventsJournal.changes(under: [box.root], since: since, until: FSEventsGetCurrentEventId(), timeout: 5)
            reported = changes?.paths.contains(deep) == true
        }
        #expect(reported)
    }

    @Test func aliasesShareTheSpellingTheJournalUses() throws {
        #expect(SizeCache.key("/System/Volumes/Data/Users") == "/Users")
        if let upper = SizeCache.Identity("/USERS"), upper == SizeCache.Identity("/Users") {
            #expect(SizeCache.key("/USERS") == "/Users")
        }
        #expect(SizeCache.key("/var/folders") == "/private/var/folders")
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

    @Test func anotherJournalOrALongGapStartsOver() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let tree = try box.mkdir("home/tree")
        let url = URL(fileURLWithPath: "\(box.root)/store/size-cache.json")
        func rewrite(_ change: (inout SizeCache.State) -> Void) throws {
            var state = try ArinStore.decoder.decode(SizeCache.State.self, from: Data(contentsOf: url))
            change(&state)
            try ArinStore.write(ArinStore.encoder.encode(state), to: url)
        }
        #expect(scan(box, tree) == nil)
        #expect(scan(box, tree) == 1000)
        try rewrite { $0.journalID = "another" }
        #expect(scan(box, tree) == nil)
        #expect(scan(box, tree) == 1000)
        let edge = 1_000_000 + SizeCache.longestReplay
        #expect(scan(box, tree, eventID: edge) == 1000)
        #expect(scan(box, tree, eventID: edge + SizeCache.longestReplay + 1) == nil)
        #expect(scan(box, tree, eventID: 5) == nil)
    }
}
