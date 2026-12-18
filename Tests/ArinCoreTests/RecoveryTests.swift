@testable import ArinCore
import Foundation
import Testing

private actor SimulatorRunner: CommandRunner {
    let inventory: String
    var mutations: [[String]] = []

    init(_ inventory: String) { self.inventory = inventory }

    nonisolated func which(_ name: String) -> String? { "/fake/\(name)" }

    func run(_ executable: String, _ arguments: [String], cwd: String?, input: String?,
             environment: [String: String], timeout: TimeInterval) async -> ShellResult {
        var output = ""
        if executable == "lsof" { output = "n/other\n" }
        if executable == "xcrun" {
            if arguments == ["simctl", "list", "devices", "-j"] { output = inventory }
            else { mutations.append(arguments) }
        }
        return ShellResult(status: 0, stdout: output, stderr: "", timedOut: false)
    }
}

@Suite struct RecoveryTests {
    @Test func simulatorCommandsAreNarrow() {
        let id = UUID().uuidString
        func allows(_ args: String...) -> Bool { Guardrails.allows(CommandSpec("xcrun", ["simctl"] + args)) }
        #expect(allows("delete", id, UUID().uuidString))
        #expect(allows("delete", "unavailable"))
        #expect(allows("erase", id))
        #expect(allows("runtime", "delete", id))
        #expect(!allows("delete", "all"))
        #expect(!allows("delete", id, "unavailable"))
        #expect(!allows("delete", id, id))
        #expect(!allows("delete", "booted"))
        #expect(!allows("erase", "all"))
        #expect(!allows("runtime", "delete", "all"))
        #expect(!Guardrails.allows(CommandSpec("xcrun", ["other"])))
    }

    @Test func onlyIdleDuplicatesAreGroupedAndRechecked() async throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let ids = (0 ..< 8).map { _ in UUID().uuidString }
        let paths = try ids.map { try box.mkdir("Library/Developer/CoreSimulator/Devices/\($0)") }
        func inventory(state: String = "Shutdown", name: String = "CI iPhone") throws -> String {
            let devices: [[String: Any]] = ids.indices.map { i in
                ["udid": ids[i], "name": i == 0 ? name : i == 4 ? "My CI iPhone" : "CI iPhone",
                 "state": i == 0 ? state : i == 2 ? "Booted" : "Shutdown",
                 "dataPath": paths[i] + "/data", "isAvailable": i != 5, "lastUsedAt": "2026-12-0\(i + 1)"]
            }
            let groups = ["iOS-27": Array(devices.prefix(6)), "iOS-26": Array(devices.suffix(2))]
            return String(decoding: try JSONSerialization.data(withJSONObject: ["devices": groups]), as: UTF8.self)
        }
        let ctx = ScanContext(options: ScanOptions(home: box.root, projectRoots: [], keepListURL: nil),
                              state: SystemState(processPaths: [], openPaths: [paths[3] + "/data/log"]), now: Date())
        let runner = try SimulatorRunner(inventory())
        let results = try await Shell.$runner.withValue(runner) { try await SimulatorRule().discover(ctx) }
        let group = try #require(results.first { $0.reviewGroup == .ciSimulators })
        let expected = [ids[0], ids[1], ids[6]].sorted()
        #expect(Set(group.paths) == Set([paths[0], paths[1], paths[6]]))
        #expect(group.action == .commands([CommandSpec("xcrun", ["simctl", "delete"] + expected)]))
        #expect(!group.isDefaultSelected(at: .deep))
        let unavailable = try #require(results.first { $0.id == "xcode.simulators:unavailable" })
        #expect(unavailable.paths == [paths[5]])
        let executor = Executor(guardrails: box.guardrails, keepListURL: nil)
        let changedSet = SimulatorRunner(try inventory().replacingOccurrences(of: ids[5], with: UUID().uuidString))
        let unavailableResult = await Shell.$runner.withValue(changedSet) { await executor.clean(unavailable, state: .empty) }
        #expect(unavailableResult.status == .skipped)
        #expect(await changedSet.mutations.isEmpty)
        for output in [try inventory(state: "Booted"), try inventory(name: "Personal"), "{}"] {
            let changed = SimulatorRunner(output)
            let item = await Shell.$runner.withValue(changed) { await executor.clean(group, state: .empty) }
            #expect(item.status == .skipped)
            #expect(await changed.mutations.isEmpty)
        }
        var keep = KeepList()
        keep.add(id: "xcode.simulators:\(ids[0])", title: "Keep CI iPhone")
        #expect(![group].applying(keep: .success(keep))[0].keepBlockers.isEmpty)
        var protected = executor
        protected.keepListURL = URL(fileURLWithPath: box.root + "/keep.json")
        try keep.save(to: #require(protected.keepListURL))
        let skipped = await Shell.$runner.withValue(runner) { await protected.run([group]) }
        #expect(skipped.items.first?.status == .skipped)
        var groupedKeep = KeepList()
        groupedKeep.add(id: group.id, title: group.title, paths: group.paths)
        try groupedKeep.save(to: #require(protected.keepListURL))
        let reset = Candidate(ruleID: "xcode.simulators", key: ids[0], title: "Reset", detail: "", category: .xcode,
                              level: .deep, risk: .review, bytes: 100, paths: [paths[0] + "/data"],
                              action: .commands([CommandSpec("xcrun", ["simctl", "erase", ids[0]])]))
        #expect(![reset].applying(keep: .success(groupedKeep))[0].keepBlockers.isEmpty)
        let resetResult = await Shell.$runner.withValue(runner) { await protected.run([reset]) }
        #expect(resetResult.items.first?.status == .skipped)
        #expect(await runner.mutations.isEmpty)
        let cleaned = await Shell.$runner.withValue(runner) { await executor.clean(group, state: ctx.state) }
        #expect(cleaned.status == .cleaned)
        #expect(await runner.mutations == [["simctl", "delete"] + expected])
    }

    @Test func mergedPRCoversDifferentBranchButNotLaterWork() async throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let repo = try box.mkdir("app")
        try await git(repo, "init", "-q", "-b", "main")
        try await git(repo, "commit", "--allow-empty", "-m", "base")
        let path = box.root + "/.t3/worktrees/app/topic"
        try await git(repo, "worktree", "add", "-b", "topic", path)
        _ = try box.write(".t3/worktrees/app/topic/file", "one")
        try await git(path, "add", "file")
        try await git(path, "commit", "-m", "topic")
        let head = try #require(await Shell.run("git", ["-C", path, "rev-parse", "HEAD"]).lines.first)
        try await git(repo, "switch", "-c", "combined", head)
        _ = try box.write("app/file", "two")
        try await git(repo, "commit", "-am", "combined")
        let tip = try #require(await Shell.run("git", ["-C", repo, "rev-parse", "HEAD"]).lines.first)
        try await git(repo, "switch", "main")
        try await git(repo, "merge", "--squash", "combined")
        try await git(repo, "commit", "-m", "squashed")
        let pr = WorktreeRule.PR(number: 42, headRefName: "combined", headRefOid: tip, baseRefName: "main")
        var missing = pr
        missing.headRefOid = String(repeating: "f", count: 40)
        let prs = await WorktreeRule.prMap([missing, pr], repo: repo, base: "main")
        #expect(prs[head] == pr)
        #expect(prs[tip] == pr)
        #expect(await WorktreeRule.mergedBy(
            head: head, branch: "topic", repo: repo, base: "main", prs: prs, allowCrossBranch: false
        ) == nil)
        #expect(await WorktreeRule.mergedBy(
            head: head, branch: "combined", repo: repo, base: "main", prs: prs, allowCrossBranch: false
        )?.contains("#42") == true)
        #expect(await WorktreeRule.prMap([pr], repo: repo, base: "release").isEmpty)
        let ctx = ScanContext(options: ScanOptions(home: box.root), state: .empty, now: Date())
        let entry = WorktreeEntry(path: path, head: head, branch: "topic")
        #expect(await WorktreeRule.classify(entry, repo: repo, base: "main", prs: [:], ctx: ctx) == nil)
        let item = try #require(await WorktreeRule.classify(entry, repo: repo, base: "main", prs: prs, ctx: ctx))
        #expect(item.detail.contains("#42"))
        #expect(item.reviewGroup == .mergedWorktrees)
        #expect(!item.isDefaultSelected(at: .deep))
        try await git(repo, "config", "status.showUntrackedFiles", "no")
        _ = try box.write(".t3/worktrees/app/topic/new")
        let dirty = try #require(await WorktreeRule.classify(entry, repo: repo, base: "main", prs: prs, ctx: ctx))
        #expect(dirty.reviewGroup == nil)
        let refused = await Executor(guardrails: box.guardrails).clean(item, state: .empty)
        #expect(refused.status == .failed)
        #expect(FileInfo.exists(path + "/new"))
        try await git(path, "add", "new")
        try await git(path, "commit", "-m", "new work")
        let later = try #require(await Shell.run("git", ["-C", path, "rev-parse", "HEAD"]).lines.first)
        #expect(await WorktreeRule.mergedBy(head: later, branch: "topic", repo: repo, base: "main", prs: prs) == nil)
        let result = await Executor(guardrails: box.guardrails).clean(item, state: .empty)
        #expect(result.status == .skipped)
        #expect(FileInfo.exists(path + "/new"))
    }

    @Test func ignoredWorkBlocksGroupSelectionAndStaleRemoval() async throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let repo = try box.mkdir("app")
        try await git(repo, "init", "-q", "-b", "main")
        _ = try box.write("app/.gitignore", ".build/\nPackage.resolved\n.env\nscratch/\n")
        _ = try box.write("app/Package.swift")
        try await git(repo, "add", ".")
        try await git(repo, "commit", "-qm", "base")
        let relative = ".t3/worktrees/app/done"
        let path = box.root + "/" + relative
        try await git(repo, "worktree", "add", "-b", "done", path)
        _ = try box.write(relative + "/.build/debug/output")
        _ = try box.write(relative + "/Package.resolved", #"{"pins":[],"version":3}"#)
        let head = try #require(await Shell.run("git", ["-C", path, "rev-parse", "HEAD"]).lines.first)
        let entry = WorktreeEntry(path: path, head: head, branch: "done")
        let ctx = ScanContext(options: ScanOptions(home: box.root), state: .empty, now: Date())
        let clean = try #require(await WorktreeRule.classify(entry, repo: repo, base: "main", prs: [:], ctx: ctx))
        #expect(clean.reviewGroup == .mergedWorktrees)
        for file in [".env", "scratch/notes.txt", "Package.resolved"] {
            let local = try box.write(relative + "/" + file, "local notes")
            let item = try #require(await WorktreeRule.classify(entry, repo: repo, base: "main", prs: [:], ctx: ctx))
            #expect(item.reviewGroup == nil)
            #expect(item.blockers.contains { $0.contains("ignored item") })
            let result = await Executor(guardrails: box.guardrails).clean(clean, state: .empty)
            #expect(result.status == .skipped)
            #expect(try String(contentsOfFile: local, encoding: .utf8) == "local notes")
            try FileManager.default.removeItem(atPath: file.hasPrefix("scratch/") ? path + "/scratch" : local)
        }
    }

    @Test func reviewGroupsExcludeBusyAndKeptBuildOutput() async throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let project = try box.mkdir("rust")
        _ = try box.write("rust/Cargo.toml")
        _ = try box.write("rust/target/CACHEDIR.TAG")
        var ctx = ScanContext(options: ScanOptions(home: box.root, projectRoots: [project]), state: .empty, now: Date())
        let item = try #require(try await ProjectArtifactRule().discover(ctx).first)
        #expect(!item.isDefaultSelected(at: .deep))
        #expect(CleanupPlan([item]).resolve(against: [item]).ready == [item])
        #expect(CandidateSelection.reviewGroups(in: [item]).first?.group == .recentBuilds)
        var keep = KeepList()
        keep.add(id: "child", title: "Kept", paths: [project + "/target/child"])
        #expect(CandidateSelection.reviewGroups(in: [item].applying(keep: .success(keep))).isEmpty)
        var advised = item
        advised.agentVerdict = AgentVerdict(risk: .keep, reason: "In use", agent: "test")
        #expect(CandidateSelection.reviewGroups(in: [advised]).isEmpty)
        ctx.state = SystemState(processPaths: [], openPaths: [project + "/target/debug"])
        let busy = try await ProjectArtifactRule().discover(ctx)
        #expect(CandidateSelection.reviewGroups(in: busy).isEmpty)
    }

    @Test func followUpDoesNotIncreaseMeasuredGainOrCrossCleanups() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let history = History(url: URL(fileURLWithPath: box.root + "/history.jsonl"))
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let item = CleanupItemResult(id: "a", title: "a", status: .cleaned, message: "", estimatedBytes: 95, trashed: false)
        let report = CleanupReport(items: [item], freeBefore: 5, freeAfter: 44, estimatedBytes: 95, explanations: [])
        let record = CleanupRecord(report, auto: false, date: now)
        let disk = DiskStatus(totalBytes: 460, freeBytes: 80, availableForImportantUsage: 80)
        let later = now.addingTimeInterval(95 * 60)
        #expect(record.observation(disk: disk, now: now.addingTimeInterval(30)) == nil)
        #expect(record.observation(disk: disk, now: now.addingTimeInterval(3 * 3600)) == nil)
        let observation = try #require(record.observation(disk: disk, now: later))
        try history.append(.cleanup(record))
        try history.append(.cleanup(CleanupRecord(report, auto: false, remoteHost: "vm", date: now)))
        try history.append(observation)
        let records = History.cleanups(history.load())
        #expect(records.first?.measuredBytes == 39)
        #expect(records.first?.followUp?.freeBytes == 80)
        #expect(records.last?.followUp == nil)
        let next = CleanupRecord(report, auto: false, date: now.addingTimeInterval(120))
        #expect(History.cleanups([.cleanup(record), .cleanup(next), observation]).allSatisfy { $0.followUp == nil })
    }
}
