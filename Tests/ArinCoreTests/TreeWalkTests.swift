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
        let later = Date().addingTimeInterval(60)
        let cancelled = Task {
            while !Task.isCancelled { await Task.yield() }
            return await DiskUsage.measureTree(root, deadline: later)
        }
        cancelled.cancel()
        #expect(await cancelled.value == nil)
        #expect(await DiskUsage.measureTree(root, deadline: .distantPast) == nil)
        #expect(await DiskUsage.measureTree("\(root)/missing", deadline: later) == nil)
        #expect(await Task { await Size.allocated(root) }.value > 0)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func stuckFolderReleasesItsCallerAndItsSlot(cancel: Bool) async throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        _ = try box.write("stuck/before/file")
        _ = try box.mkdir("other/.git")
        let pool = TreeWalkPool(limit: 1)
        let (entered, release) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0))
        defer { release.signal() }
        let stuck = Task {
            await PathSearch.run("\(box.root)/stuck", timeout: cancel ? 600 : 3, pool: pool) { name, isDirectory, _ in
                if name == "file" {
                    entered.signal()
                    release.wait()
                }
                return isDirectory ? [.report, .descend] : .report
            }
        }
        try #require(await wait(for: entered))
        if cancel { stuck.cancel() }
        #expect(await stuck.value == ["\(box.root)/stuck/before"])
        let sizes = await TreeWalk.run("\(box.root)/other", maxDepth: 1, excluding: [], deadline: Date().addingTimeInterval(30), pool: pool)
        #expect(sizes?.count == 2)
    }

    @Test(.timeLimit(.minutes(1)))
    func smallSearchDoesNotWaitForAWideOne() async throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        for index in 0 ..< 200 { _ = try box.mkdir("wide/\(index)/leaf") }
        _ = try box.mkdir("small/1/2/3")
        let pool = TreeWalkPool(limit: 1)
        let order = Order()
        let entered = DispatchSemaphore(value: 0)
        let small = "\(box.root)/small"
        async let wide = PathSearch.run("\(box.root)/wide", timeout: 60, pool: pool) { name, _, depth in
            if depth == 1 { entered.signal() }
            while depth == 1, pool.waitingWalks == 0 { usleep(1000) }
            if name == "leaf" { order.add("wide") }
            return .descend
        }
        try #require(await wait(for: entered))
        async let narrow = PathSearch.run(small, timeout: 60, pool: pool) { name, _, _ in
            if name == "3" { order.add("small") }
            return .descend
        }
        _ = await (wide, narrow)
        #expect(order.names.count == 201)
        #expect(try #require(order.names.firstIndex(of: "small")) < 10)
    }

    func wait(for semaphore: DispatchSemaphore) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: semaphore.wait(timeout: .now() + 20) == .success)
            }
        }
    }

    final class Order: @unchecked Sendable {
        private let lock = NSLock()
        private var added: [String] = []
        var names: [String] { lock.withLock { added } }
        func add(_ name: String) { lock.withLock { added.append(name) } }
    }

    @Test func unreadableFolderIsNotReusable() async throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        _ = try box.write("tree/open/blob")
        let locked = try box.mkdir("tree/locked")
        #expect(chmod(locked, 0) == 0)
        defer { chmod(locked, 0o755) }
        let root = "\(box.root)/tree"
        let sizes = await Size.tree(root, depth: 1, timeout: 60)
        #expect(sizes[root]?.isReusable == false)
        #expect(sizes[locked]?.isReusable == false)
        #expect(sizes["\(root)/open"]?.isReusable == true)
    }

    @Test func rootsLoseExtraSeparators() async throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        _ = try box.mkdir("projects/app/node_modules")
        let options = ScanOptions(home: box.root, projectRoots: ["\(box.root)//projects/"])
        #expect(options.projectRoots == ["\(box.root)/projects"])
        #expect(await ProjectArtifactRule.search("\(box.root)/projects/") == ["\(box.root)/projects/app/node_modules"])
        #expect(ScanOptions.uniqueDirectories(["/"]) == ["/"])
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
