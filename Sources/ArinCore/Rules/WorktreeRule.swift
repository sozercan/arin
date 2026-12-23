import Foundation

struct WorktreeEntry: Equatable {
    var path: String
    var head: String?
    var branch: String?
    var locked = false
    var prunable = false
    var bare = false

    static func parse(_ output: String) -> [WorktreeEntry] {
        var entries: [WorktreeEntry] = []
        var current: WorktreeEntry?
        for line in output.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            if line.hasPrefix("worktree ") {
                if let current { entries.append(current) }
                current = WorktreeEntry(path: String(line.dropFirst("worktree ".count)))
            } else if line.hasPrefix("HEAD ") {
                current?.head = String(line.dropFirst(5))
            } else if line.hasPrefix("branch ") {
                current?.branch = String(line.dropFirst(7)).replacingOccurrences(of: "refs/heads/", with: "")
            } else if line == "locked" || line.hasPrefix("locked ") {
                current?.locked = true
            } else if line == "prunable" || line.hasPrefix("prunable ") {
                current?.prunable = true
            } else if line == "bare" {
                current?.bare = true
            }
        }
        if let current { entries.append(current) }
        return entries
    }
}

struct WorktreeRule: Rule {
    let id = "git.worktrees"
    let name = "Merged git worktrees"

    func discover(_ ctx: ScanContext) async throws -> [Candidate] {
        let repos = await Self.repositories(roots: ctx.options.projectRoots)
        let perRepo = await concurrentMap(repos, limit: 4) { repo in
            await Self.scanRepo(repo, ctx: ctx)
        }
        return perRepo.flatMap { $0 }
    }

    static func repositories(roots: [String]) async -> [String] {
        var repos: [String] = []
        for root in roots {
            let gitDirs = await PathSearch.run(root, timeout: 120) { name, isDirectory, depth in
                guard isDirectory, name != "node_modules" else { return [] }
                if name == ".git" { return .report }
                return depth < 5 ? .descend : []
            }
            for gitDir in gitDirs {
                let repo = (gitDir as NSString).deletingLastPathComponent
                if !repos.contains(repo) { repos.append(repo) }
            }
        }
        return repos
    }

    static func scanRepo(_ repo: String, ctx: ScanContext) async -> [Candidate] {
        var result: [Candidate] = []
        let repoName = (repo as NSString).abbreviatingWithTildeInPath

        let trash = "\(repo)/.git/wt/trash"
        let trashed = FileInfo.children(trash)
        if !trashed.isEmpty {
            result.append(Candidate(
                ruleID: "git.wt-trash",
                key: trash,
                title: "worktrunk trash · \(repoName) (\(trashed.count))",
                detail: "Worktrees `wt` already removed but never emptied from its trash. Nothing registered points at them.",
                category: .worktrees,
                level: .quick,
                risk: .safe,
                bytes: await Size.total(trashed),
                paths: trashed,
                action: .delete(trashed)
            ))
        }

        let list = await Shell.run("git", ["--no-optional-locks", "-C", repo, "worktree", "list", "--porcelain"], timeout: 30)
        guard list.ok else { return result }
        let entries = WorktreeEntry.parse(list.stdout)
        let linked = entries.dropFirst().filter { !$0.bare }
        guard !linked.isEmpty else { return result }

        let prunable = linked.filter(\.prunable)
        if !prunable.isEmpty {
            result.append(Candidate(
                ruleID: "git.worktree-prune",
                key: repo,
                title: "Stale worktree entries · \(repoName) (\(prunable.count))",
                detail: "Git still lists worktrees whose folders are gone. `git worktree prune` tidies the list; it frees no space.",
                category: .worktrees,
                level: .quick,
                risk: .safe,
                bytes: 0,
                paths: [],
                action: .commands([CommandSpec("git", ["-C", repo, "worktree", "prune"])])
            ))
        }

        if ctx.options.fetchRemotes {
            _ = await Shell.run("git", ["-C", repo, "fetch", "--prune", "--quiet", "origin"], timeout: 120)
        }
        guard let base = await defaultBranch(repo) else { return result }
        let prs = ctx.options.checkPullRequests ? await mergedPRs(repo, base: base) : [:]

        let live = linked.filter { !$0.prunable && !$0.locked && FileInfo.isDirectory($0.path) }
        let classified = await concurrentMap(Array(live), limit: 6) { entry -> Candidate? in
            await classify(entry, repo: repo, base: base, prs: prs, ctx: ctx)
        }
        result += classified.compactMap { $0 }
        return result
    }

    static func status(_ path: String) async -> ShellResult {
        await Shell.run(
            "git", ["--no-optional-locks", "-C", path, "status", "--porcelain", "--untracked-files=normal", "--ignore-submodules=none"],
            timeout: 60
        )
    }

    static func classify(
        _ entry: WorktreeEntry,
        repo: String,
        base: String,
        prs: [String: PR],
        ctx: ScanContext
    ) async -> Candidate? {
        guard let head = entry.head,
              let mergedBy = await mergedBy(head: head, branch: entry.branch, repo: repo, base: base, prs: prs)
        else { return nil }

        let status = await status(entry.path)
        guard status.ok else { return nil }
        let dirty = status.lines.count
        var risk: Risk = dirty == 0 ? .safe : .review
        var notes: [String] = [mergedBy.prefix(1).uppercased() + mergedBy.dropFirst() + "."]
        if dirty > 0 { notes.append("Has \(dirty) uncommitted or untracked files. Arin will keep this worktree.") }
        var blockers: [String] = []
        if ctx.state.isBusy(entry.path) { blockers.append("a process is working inside it") }
        if dirty == 0, let refusal = await GitSafety.worktreeRefusal(entry.path) {
            blockers.append("not removed: \(refusal)")
        }
        if let pr = prs[head], pr.headRefName != entry.branch {
            risk = .review
        }
        if entry.path.contains("/.t3/worktrees/") {
            risk = max(risk, .review)
            notes.append("Created by T3; a live thread may still use it and recreate it.")
        }
        notes.append("The branch is kept.")

        let bytes = await Size.allocated(entry.path)
        let label = entry.branch ?? String(head.prefix(8))
        return Candidate(
            ruleID: "git.worktree",
            key: entry.path,
            title: "\((entry.path as NSString).lastPathComponent) · \(label)",
            detail: notes.joined(separator: " "),
            category: .worktrees,
            level: .standard,
            risk: risk,
            bytes: bytes,
            paths: [entry.path],
            action: .removeWorktree(repo: repo, path: entry.path, head: head),
            lastModified: FileInfo.modified(entry.path),
            blockers: blockers,
            reviewGroup: dirty == 0 && blockers.isEmpty && risk == .review ? .mergedWorktrees : nil
        )
    }

    static func mergedBy(
        head: String,
        branch: String?,
        repo: String,
        base: String,
        prs: [String: PR],
        allowCrossBranch: Bool = true
    ) async -> String? {
        let ancestor = await Shell.run("git", ["--no-optional-locks", "-C", repo, "merge-base", "--is-ancestor", head, base], timeout: 20)
        if ancestor.status == 0 { return "already in \(base)" }
        guard branch != nil else { return nil }
        if let pr = prs[head], allowCrossBranch || pr.headRefName == branch {
            if pr.headRefOid == head { return "PR #\(pr.number) merged at this commit" }
            return "this commit is in the history of merged PR #\(pr.number) (\(pr.headRefName))"
        }
        return await landedLocally(head: head, repo: repo, base: base)
    }

    static func landedLocally(head: String, repo: String, base: String) async -> String? {
        let aheadResult = await Shell.run(
            "git",
            ["--no-optional-locks", "-C", repo, "rev-list", "--count", "\(base)..\(head)"],
            timeout: 10
        )
        guard aheadResult.ok,
              let aheadText = aheadResult.lines.first?.trimmingCharacters(in: .whitespaces),
              let ahead = Int(aheadText),
              ahead > 0, ahead <= 500
        else { return nil }

        let mergeBase = await Shell.run(
            "git",
            ["--no-optional-locks", "-C", repo, "merge-base", base, head],
            timeout: 10
        )
        guard mergeBase.ok,
              let common = mergeBase.lines.first?.trimmingCharacters(in: .whitespaces),
              !common.isEmpty
        else { return nil }

        let changed = await Shell.run(
            "git",
            ["--no-optional-locks", "-C", repo, "diff-tree", "-r", "--name-only", "-z", common, head],
            timeout: 20
        )
        guard changed.ok else { return nil }
        let paths = changed.stdout.split(separator: "\0").map(String.init).filter { !$0.isEmpty }
        guard !paths.isEmpty, paths.count <= 2000 else { return nil }

        let diff = await Shell.run(
            "git",
            ["--no-optional-locks", "--literal-pathspecs", "-C", repo, "diff-tree", "-r", "--quiet", base, head, "--"] + paths,
            timeout: 20
        )
        if diff.status == 0 {
            return "changes are already in \(base) (squash or rebase merge)"
        }
        return nil
    }

    static func defaultBranch(_ repo: String) async -> String? {
        let head = await Shell.run("git", ["--no-optional-locks", "-C", repo, "symbolic-ref", "-q", "--short", "refs/remotes/origin/HEAD"], timeout: 10)
        if head.ok, let ref = head.lines.first { return ref }
        for ref in ["origin/main", "origin/master", "main", "master"] {
            let verify = await Shell.run("git", ["--no-optional-locks", "-C", repo, "rev-parse", "--verify", "-q", ref], timeout: 10)
            if verify.ok { return ref }
        }
        return nil
    }

    struct PR: Codable, Sendable, Equatable {
        var number: Int
        var headRefName: String
        var headRefOid: String
        var baseRefName: String?
    }

    static func mergedPRs(_ repo: String, base: String, cacheURL: URL = MergedPRCache.defaultURL, now: Date = Date()) async -> [String: PR] {
        guard Shell.which("gh") != nil else { return [:] }
        let remote = await Shell.run("git", ["--no-optional-locks", "-C", repo, "remote", "get-url", "origin"], timeout: 10)
        guard remote.ok,
              let remoteURL = remote.lines.first?.trimmingCharacters(in: .whitespacesAndNewlines),
              let ghRepo = githubRepoSlug(from: remoteURL)
        else { return [:] }
        if let cached = MergedPRCache.load(from: cacheURL).fresh(for: ghRepo, now: now), cached.allSatisfy({ $0.baseRefName != nil }) {
            return await prMap(cached, repo: repo, base: base)
        }
        let result = await Shell.run(
            "gh",
            ["pr", "list", "--repo", ghRepo, "--state", "merged", "--limit", "1000", "--json", "number,headRefName,headRefOid,baseRefName"],
            cwd: repo,
            timeout: 90
        )
        guard result.ok, let prs = try? JSONDecoder().decode([PR].self, from: Data(result.stdout.utf8)) else {
            MergedPRCache.record(repoKey: ghRepo, prs: nil, failed: true, at: cacheURL, now: now)
            return [:]
        }
        MergedPRCache.record(repoKey: ghRepo, prs: prs, failed: false, at: cacheURL, now: now)
        return await prMap(prs, repo: repo, base: base)
    }

    static func githubRepoSlug(from remoteURL: String) -> String? {
        let trimmed = remoteURL.trimmingCharacters(in: .whitespacesAndNewlines)
        var path: String?
        if trimmed.contains("://") {
            if let url = URL(string: trimmed), let host = url.host?.lowercased(), host == "github.com" {
                path = String(url.path.dropFirst(url.path.hasPrefix("/") ? 1 : 0))
            }
        } else if let colon = trimmed.firstIndex(of: ":") {
            let authority = String(trimmed[..<colon])
            let host = authority.split(separator: "@").last.map { String($0).lowercased() } ?? ""
            if host == "github.com" {
                path = String(trimmed[trimmed.index(after: colon)...])
            }
        }
        guard var slug = path else { return nil }
        if slug.hasSuffix("/") { slug.removeLast() }
        if slug.hasSuffix(".git") { slug.removeLast(4) }
        let parts = slug.split(separator: "/")
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
        return "\(parts[0].lowercased())/\(parts[1].lowercased())"
    }

    static func prMap(_ prs: [PR], repo: String, base: String) async -> [String: PR] {
        let branch = base.hasPrefix("origin/") ? String(base.dropFirst(7)) : base
        var index: [String: PR] = [:]
        for pr in prs where pr.baseRefName == branch && pr.headRefOid.wholeMatch(of: /[0-9a-f]{40}/) != nil {
            index[pr.headRefOid] = pr
        }
        guard !index.isEmpty else { return [:] }
        let git = ["--no-optional-locks", "-C", repo]
        let localOnly = ["GIT_NO_LAZY_FETCH": "1"]
        let objects = await Shell.run(
            "git", git + ["cat-file", "--batch-check=%(objectname) %(objecttype)"],
            input: index.keys.joined(separator: "\n") + "\n", environment: localOnly, timeout: 20
        )
        guard objects.ok else { return index }
        let tips = objects.lines.filter { $0.hasSuffix(" commit") }.map { String($0.prefix(40)) }
        guard !tips.isEmpty else { return index }
        let history = await Shell.run(
            "git", git + ["rev-list", "--topo-order", "--parents", "--max-count=50000", "^" + base] + tips,
            environment: localOnly, timeout: 30
        )
        guard history.ok else { return index }
        var pending: [String: PR] = [:]
        for line in history.lines {
            let ids = line.split(separator: " ").map(String.init)
            guard let head = ids.first, let pr = index[head] ?? pending.removeValue(forKey: head) else { continue }
            index[head] = pr
            for parent in ids.dropFirst() { pending[parent] = pr }
        }
        return index
    }
}

struct MergedPRCache: Codable, Sendable {
    struct Entry: Codable, Sendable {
        var checkedAt: Date
        var prs: [WorktreeRule.PR]
        var failed: Bool
    }

    var entries: [String: Entry] = [:]

    static var defaultURL: URL { ArinStore.directory.appendingPathComponent("pr-cache.json") }
    static let successTTL: TimeInterval = 20 * 60
    static let failureTTL: TimeInterval = 2 * 3600
    static let maxAge: TimeInterval = 60 * 86400

    static func load(from url: URL = defaultURL) -> MergedPRCache {
        guard let data = try? Data(contentsOf: url),
              let cache = try? ArinStore.decoder.decode(MergedPRCache.self, from: data)
        else { return MergedPRCache() }
        return cache
    }

    func fresh(for repoKey: String, now: Date) -> [WorktreeRule.PR]? {
        guard let entry = entries[repoKey] else { return nil }
        let ttl = entry.failed ? Self.failureTTL : Self.successTTL
        guard now.timeIntervalSince(entry.checkedAt) < ttl else { return nil }
        return entry.prs
    }

    static func record(repoKey: String, prs: [WorktreeRule.PR]?, failed: Bool, at url: URL = defaultURL, now: Date = Date()) {
        try? ArinStore.withLock(url) {
            var cache = load(from: url)
            let merged = prs ?? cache.entries[repoKey]?.prs ?? []
            cache.entries[repoKey] = Entry(checkedAt: now, prs: merged, failed: failed)
            cache.entries = cache.entries.filter { now.timeIntervalSince($0.value.checkedAt) < maxAge }
            if let data = try? ArinStore.encoder.encode(cache) {
                try? ArinStore.write(data, to: url)
            }
        }
    }
}
