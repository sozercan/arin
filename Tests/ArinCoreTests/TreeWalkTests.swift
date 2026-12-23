@testable import ArinCore
import Foundation
import Testing

@Suite struct TreeWalkTests {
    let kib: Int64 = 1024

    @Test func wideTreeMatchesDuAtEveryLevel() async throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        for a in 0 ..< 12 {
            for b in 0 ..< 12 {
                for file in 0 ..< 3 {
                    _ = try box.write("tree/a\(a)/b\(b)/c/f\(file)", String(repeating: "x", count: 1 + (a + b + file) * 3000))
                }
            }
        }
        let root = "\(box.root)/tree"
        let sizes = await Size.tree(root, depth: 2, timeout: 60)
        let du = await Shell.run("du", ["-k", "-d", "2", root], timeout: 30)
        var expected: [String: Int64] = [:]
        for line in du.lines {
            let parts = line.split(separator: "\t", maxSplits: 1)
            expected[String(parts[1])] = Int64(parts[0].trimmingCharacters(in: .whitespaces))
        }
        #expect(expected.count == 1 + 12 + 144)
        #expect(sizes.mapValues { $0.allocated / kib } == expected)
    }

    @Test func linksAcrossFoldersCountOnlyWhereAllOfThemMeet() async throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let mib = kib * kib
        let blob = try box.write("tree/a/blob", String(repeating: "x", count: Int(mib)))
        _ = try box.mkdir("tree/b")
        try FileManager.default.linkItem(atPath: blob, toPath: "\(box.root)/tree/b/blob")
        let root = "\(box.root)/tree"
        let sizes = await Size.tree(root, depth: 1, timeout: 60)
        let (whole, a, b) = try (#require(sizes[root]), #require(sizes["\(root)/a"]), #require(sizes["\(root)/b"]))
        #expect(whole.bytes >= mib && whole.bytes < 2 * mib && !whole.hasExternalSharedData)
        #expect(whole.allocated >= mib && whole.allocated < 2 * mib)
        for part in [a, b] {
            #expect(part.bytes < mib && part.hasExternalSharedData)
            #expect(part.allocated >= mib)
        }
    }

    @Test func excludedFoldersAreLeftOut() async throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        _ = try box.write("tree/keep/blob", String(repeating: "x", count: 64 * 1024))
        _ = try box.write("tree/skip/blob", String(repeating: "x", count: 1024 * 1024))
        let root = "\(box.root)/tree"
        let sizes = await Size.tree(root, depth: 3, excluding: ["\(root)/skip"], timeout: 60)
        #expect(Set(sizes.keys) == [root, "\(root)/keep"])
        #expect(try #require(sizes[root]).allocated < 512 * kib)
    }

    @Test func stoppedAndMissingWalksReportNothing() async throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        _ = try box.write("tree/a/blob")
        let root = "\(box.root)/tree"
        let cancelled = CancelFlag()
        cancelled.set()
        let later = Date().addingTimeInterval(60)
        #expect(await DiskUsage.measureTree(root, deadline: later, cancelled: cancelled) == nil)
        #expect(await DiskUsage.measureTree(root, deadline: .distantPast, cancelled: CancelFlag()) == nil)
        #expect(await DiskUsage.measureTree("\(root)/missing", deadline: later, cancelled: CancelFlag()) == nil)
        #expect(await Task { await Size.allocated(root) }.value > 0)
    }

    @Test func projectSearchPrunesAndStopsAtItsDepth() async throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        for dir in [
            "p/node_modules/x/node_modules", "p/build/target", "p/.git/bin", "p/Library/bin", "p/Pods/bin",
            "1/2/3/4/5/6/7/bin", "1/2/3/4/5/6/7/8/bin", "outside/bin",
        ] { _ = try box.mkdir("root/\(dir)") }
        _ = try box.write("root/p/.cache/CACHEDIR.TAG")
        let root = "\(box.root)/root"
        try FileManager.default.createSymbolicLink(atPath: "\(root)/venv", withDestinationPath: "\(root)/outside")
        let found = await ProjectArtifactRule.search(root)
        #expect(found.map { String($0.dropFirst(root.count + 1)) } == [
            "1/2/3/4/5/6/7/bin", "outside/bin", "p/.cache/CACHEDIR.TAG", "p/build", "p/build/target", "p/node_modules",
        ])
        #expect(await ProjectArtifactRule.search("\(root)/p/Library").isEmpty)
        #expect(await WorktreeRule.repositories(roots: ["\(root)/p/node_modules"]).isEmpty)
    }

    @Test func repositorySearchFindsCheckoutsWithinFiveLevels() async throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        for dir in ["app/.git/modules/.git", "app/nested/.git", "1/2/3/4/.git", "1/2/3/4/5/.git", "app/node_modules/dep/.git"] {
            _ = try box.mkdir("root/\(dir)")
        }
        _ = try box.write("root/linked/.git", "gitdir: elsewhere")
        let root = "\(box.root)/root"
        let found = await WorktreeRule.repositories(roots: [root])
        #expect(Set(found) == ["\(root)/app", "\(root)/app/nested", "\(root)/1/2/3/4"])
    }
}
