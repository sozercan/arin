import Foundation
import Testing
@testable import ArinCore

@Suite struct ScanAndCleanupEnhancementTests {
    @Test func offlineSquashAndRebaseMergeDetection() async throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let repo = try box.mkdir("repo")
        let git: ([String]) async -> ShellResult = { args in
            await Shell.run("git", ["-C", repo] + args, environment: [
                "GIT_AUTHOR_NAME": "Arin",
                "GIT_AUTHOR_EMAIL": "arin@example.com",
                "GIT_COMMITTER_NAME": "Arin",
                "GIT_COMMITTER_EMAIL": "arin@example.com",
            ], timeout: 30)
        }
        #expect(await git(["init", "-b", "main"]).ok)
        _ = try box.write("repo/base.txt", "hello\n")
        #expect(await git(["add", "."]).ok)
        #expect(await git(["commit", "-m", "init"]).ok)

        #expect(await git(["checkout", "-b", "squash-feature"]).ok)
        _ = try box.write("repo/a.txt", "one\n")
        #expect(await git(["add", "."]).ok)
        #expect(await git(["commit", "-m", "part 1"]).ok)
        _ = try box.write("repo/b.txt", "two\n")
        #expect(await git(["add", "."]).ok)
        #expect(await git(["commit", "-m", "part 2"]).ok)
        let squashHead = await git(["rev-parse", "HEAD"]).lines.first!

        #expect(await git(["checkout", "main"]).ok)
        #expect(await git(["merge", "--squash", "squash-feature"]).ok)
        #expect(await git(["commit", "-m", "squashed"]).ok)

        let squashReason = await WorktreeRule.mergedBy(
            head: squashHead,
            branch: "squash-feature",
            repo: repo,
            base: "main",
            prs: [:]
        )
        #expect(squashReason?.contains("squash or rebase merge") == true)
        let detachedSquash = await WorktreeRule.mergedBy(
            head: squashHead,
            branch: nil,
            repo: repo,
            base: "main",
            prs: [:]
        )
        #expect(detachedSquash == nil)

        #expect(await git(["checkout", "-b", "unmerged-feature"]).ok)
        _ = try box.write("repo/unmerged.txt", "not landed\n")
        #expect(await git(["add", "."]).ok)
        #expect(await git(["commit", "-m", "unmerged"]).ok)
        let unmergedHead = await git(["rev-parse", "HEAD"]).lines.first!
        #expect(await WorktreeRule.mergedBy(head: unmergedHead, branch: "unmerged-feature", repo: repo, base: "main", prs: [:]) == nil)

        #expect(await git(["checkout", "main"]).ok)
        _ = try box.write("repo/other.txt", "diverge\n")
        #expect(await git(["add", "."]).ok)
        #expect(await git(["commit", "-m", "diverge main"]).ok)
        #expect(await git(["cherry-pick", unmergedHead]).ok)
        #expect(await git(["revert", "--no-edit", "HEAD"]).ok)
        let afterRevert = await WorktreeRule.mergedBy(head: unmergedHead, branch: nil, repo: repo, base: "main", prs: [:])
        #expect(afterRevert == nil)
    }

    @Test func bulkDiskUsageMatchesSmallDirectoryTree() async throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let root = try box.mkdir("sized-tree")
        _ = try box.write("sized-tree/nested/a.bin", String(repeating: "x", count: 8192))
        _ = try box.write("sized-tree/nested/deep/b.bin", String(repeating: "y", count: 8192))
        let bytes = await Size.allocated(root)
        #expect(bytes >= 16_384 && bytes < 1_000_000)
    }

    @Test func mergedPRCacheReusesFreshAndExpiresStaleEntries() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let url = URL(fileURLWithPath: "\(box.root)/pr-cache.json")
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let sample = [WorktreeRule.PR(number: 42, headRefName: "feat/x", headRefOid: "abc123")]

        MergedPRCache.record(repoKey: "/tmp/repo", prs: sample, failed: false, at: url, now: t0)
        let fresh = MergedPRCache.load(from: url).fresh(for: "/tmp/repo", now: t0.addingTimeInterval(600))
        #expect(fresh == sample)
        let expired = MergedPRCache.load(from: url).fresh(for: "/tmp/repo", now: t0.addingTimeInterval(3600))
        #expect(expired == nil)

        MergedPRCache.record(repoKey: "/tmp/repo", prs: nil, failed: true, at: url, now: t0)
        let backoff = MergedPRCache.load(from: url).fresh(for: "/tmp/repo", now: t0.addingTimeInterval(3600))
        #expect(backoff == sample)
    }

    @Test func growthAnomaliesAndForecast() {
        let day: TimeInterval = 86400
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let gb: Int64 = 1_000_000_000

        var scans: [ScanRecord] = []
        for offset in (1 ... 6).reversed() {
            let free = 100 * gb + Int64(offset) * 10 * gb
            let when = baseDate.addingTimeInterval(-Double(offset) * day)
            let candidate = Candidate(
                ruleID: "go.build-cache",
                title: "Go build cache",
                detail: "",
                category: .devCaches,
                level: .quick,
                risk: .safe,
                bytes: 2 * gb,
                paths: ["/tmp/go"],
                action: .delete(["/tmp/go"])
            )
            let report = ScanReport(
                startedAt: when,
                finishedAt: when,
                disk: DiskStatus(totalBytes: 1000 * gb, freeBytes: free, availableForImportantUsage: free),
                candidates: [candidate],
                insights: [],
                ruleErrors: [:]
            )
            scans.append(ScanRecord(report))
        }
        let currentCandidate = Candidate(
            ruleID: "go.build-cache",
            title: "Go build cache",
            detail: "",
            category: .devCaches,
            level: .quick,
            risk: .safe,
            bytes: 20 * gb,
            paths: ["/tmp/go"],
            action: .delete(["/tmp/go"])
        )
        let currentReport = ScanReport(
            startedAt: baseDate,
            finishedAt: baseDate,
            disk: DiskStatus(totalBytes: 1000 * gb, freeBytes: 100 * gb, availableForImportantUsage: 100 * gb),
            candidates: [currentCandidate],
            insights: [],
            ruleErrors: [:]
        )
        scans.append(ScanRecord(currentReport))

        let anomalies = History.anomalies(in: scans)
        #expect(anomalies.contains { $0.ruleID == "go.build-cache" && $0.deltaBytes == 18 * gb })

        let forecast = History.forecast(from: scans)
        #expect(forecast != nil)
        #expect((9.0 ... 11.0).contains(forecast?.daysUntilFull ?? -1))
    }

    @Test func leastRegretPicksQuickBeforeStandardAndTrimsOvershoot() {
        let now = Date()
        let quick = Candidate(
            ruleID: "cache.quick",
            title: "Quick",
            detail: "",
            category: .devCaches,
            level: .quick,
            risk: .safe,
            bytes: 3_000_000_000,
            paths: ["/tmp/q"],
            action: .delete(["/tmp/q"]),
            lastModified: now
        )
        let oldStd = Candidate(
            ruleID: "proj.old",
            title: "Old",
            detail: "",
            category: .projects,
            level: .standard,
            risk: .safe,
            bytes: 5_000_000_000,
            paths: ["/tmp/old"],
            action: .delete(["/tmp/old"]),
            lastModified: now.addingTimeInterval(-30 * 86400)
        )
        let newStd = Candidate(
            ruleID: "proj.new",
            title: "New",
            detail: "",
            category: .projects,
            level: .standard,
            risk: .safe,
            bytes: 4_000_000_000,
            paths: ["/tmp/new"],
            action: .delete(["/tmp/new"]),
            lastModified: now.addingTimeInterval(-2 * 86400)
        )
        let picked = CandidateSelection.leastRegret(toFree: 7_000_000_000, from: [newStd, oldStd, quick], maxLevel: .standard)
        #expect(picked.map(\.ruleID) == ["cache.quick", "proj.old"])
    }

    @Test func sizeCacheInvalidatesParentAndChildPaths() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let dirA = try box.mkdir("a/sub")
        let dirB = try box.mkdir("b")
        let cache = SizeCache(url: URL(fileURLWithPath: "\(box.root)/size-cache.json"))
        cache.prepare(roots: [box.root])
        cache.store(dirA, bytes: 1000, identity: SizeCache.Identity(dirA))
        cache.store(dirB, bytes: 2000, identity: SizeCache.Identity(dirB))
        #expect(cache.lookup(dirA) == 1000)
        #expect(cache.lookup(dirB) == 2000)

        cache.invalidate(["\(box.root)/a"])
        #expect(cache.lookup(dirA) == nil)
        #expect(cache.lookup(dirB) == 2000)

        let outside = "/private/tmp"
        cache.store(outside, bytes: 9999, identity: SizeCache.Identity(outside))
        #expect(cache.lookup(outside) == nil)

        cache.finishScan()
        #expect(cache.lookup(dirB) == nil)
    }

    @Test func githubRepoSlugParsesSSHAndHTTPS() {
        #expect(WorktreeRule.githubRepoSlug(from: "git@github.com:Sozercan/Arin.git") == "sozercan/arin")
        #expect(WorktreeRule.githubRepoSlug(from: "https://github.com/sozercan/arin.git") == "sozercan/arin")
        #expect(WorktreeRule.githubRepoSlug(from: "https://github.com/sozercan/arin/") == "sozercan/arin")
        #expect(WorktreeRule.githubRepoSlug(from: "git@notgithub.com:sozercan/arin.git") == nil)
        #expect(WorktreeRule.githubRepoSlug(from: "https://gitlab.com/sozercan/arin.git") == nil)
    }

    @Test func baselineRejectsWeekOldScanForDailyAnomaly() {
        let day: TimeInterval = 86400
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let gb: Int64 = 1_000_000_000
        let oldReport = ScanReport(
            startedAt: now.addingTimeInterval(-7 * day),
            finishedAt: now.addingTimeInterval(-7 * day),
            disk: DiskStatus(totalBytes: 500 * gb, freeBytes: 200 * gb, availableForImportantUsage: 200 * gb),
            candidates: [],
            insights: [],
            ruleErrors: [:]
        )
        let newReport = ScanReport(
            startedAt: now,
            finishedAt: now,
            disk: DiskStatus(totalBytes: 500 * gb, freeBytes: 150 * gb, availableForImportantUsage: 150 * gb),
            candidates: [],
            insights: [],
            ruleErrors: [:]
        )
        let scans = [ScanRecord(oldReport), ScanRecord(newReport)]
        #expect(History.anomalies(in: scans).isEmpty)
    }

    @Test func parallelTreeRemoverClearsManySubdirectories() async throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let root = try box.mkdir("big-tree")
        for i in 0 ..< 8 {
            for j in 0 ..< 10 {
                _ = try box.write("big-tree/dir-\(i)/file-\(j).txt", "payload-\(i)-\(j)")
            }
        }
        let removal = await TreeRemover.remove(root)
        #expect(removal.isComplete)
        #expect(removal.removedEntries >= 89)
        #expect(!FileInfo.exists(root))
    }
}
