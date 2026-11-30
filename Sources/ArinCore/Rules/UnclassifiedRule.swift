import Foundation

public struct UnclassifiedRule: Rule {
    public let id = "unclassified"
    public let name = "Unclassified large folders"

    struct Root {
        var relative: String
        var minimum: Int64
        var trash: Bool
    }

    var roots: [Root] = [
        Root(relative: "Library/Caches", minimum: 300 * 1024 * 1024, trash: false),
        Root(relative: ".cache", minimum: 300 * 1024 * 1024, trash: false),
        Root(relative: "Library/Application Support", minimum: 1024 * 1024 * 1024, trash: true),
        Root(relative: "Library/Developer", minimum: 1024 * 1024 * 1024, trash: true),
    ]

    public init() {}

    public func discover(_ ctx: ScanContext) async throws -> [Candidate] {
        await discover(ctx, excluding: [])
    }

    public func discover(_ ctx: ScanContext, excluding claimed: [String]) async -> [Candidate] {
        let guardrails = Guardrails(home: ctx.home, tmpDir: ctx.options.tmpDir)
        var result: [Candidate] = []
        for root in roots {
            let base = ctx.path(root.relative)
            let children = FileInfo.children(base).filter { child in
                let name = (child as NSString).lastPathComponent
                return !(name.hasPrefix("com.apple.") || name.hasPrefix(".") && root.relative != ".cache")
            }
            .flatMap { unclaimed($0, claimed: claimed, depth: 0) }
            .filter { (try? guardrails.check($0)) != nil }
            let sizes = await Size.allocated(children)
            for child in children {
                guard let bytes = sizes[child], bytes >= root.minimum else { continue }
                let name = String(child.dropFirst(base.count + 1))
                result.append(Candidate(
                    ruleID: id,
                    key: child,
                    title: "\(name) (\(root.relative))",
                    detail: root.trash
                        ? "No rule recognizes this app data. It may hold settings, downloads or local databases. Ask your agent to review it; if removed, it goes to the Trash."
                        : "A cache no rule recognizes. Caches are normally regenerable, but ask your agent to confirm.",
                    category: .unclassified,
                    level: root.trash ? .deep : .standard,
                    risk: .review,
                    bytes: bytes,
                    paths: [child],
                    action: root.trash ? .trash([child]) : .delete([child]),
                    lastModified: FileInfo.modified(child),
                    blockers: ctx.state.isBusy(child) ? ["files are open by a running process"] : []
                ))
            }
        }
        result += await HomeOverview.discover(ctx, claimed: claimed + result.flatMap(\.paths))
        return result
    }

    func unclaimed(_ path: String, claimed: [String], depth: Int) -> [String] {
        if claimed.contains(where: { $0 == path || path.hasPrefix($0 + "/") }) { return [] }
        guard claimed.contains(where: { $0.hasPrefix(path + "/") }) else { return [path] }
        guard depth < 3 else { return [] }
        return FileInfo.children(path)
            .filter { !($0 as NSString).lastPathComponent.hasPrefix(".") }
            .flatMap { unclaimed($0, claimed: claimed, depth: depth + 1) }
    }
}

struct SnapshotInsightRule: InsightRule {
    func insights(_ ctx: ScanContext) async -> [Insight] {
        let snapshots = await Disk.localSnapshots()
        guard !snapshots.isEmpty else { return [] }
        let update = snapshots.contains { $0.contains("os.update") || $0.contains("MSUPrepareUpdate") }
        return [Insight(
            id: "snapshots",
            title: update ? "A macOS update is holding space" : "Local snapshots are holding space",
            detail: update
                ? "\(snapshots.count) update snapshot(s) exist. Until the update installs and you restart, deleted files can keep using disk space. Don't remove these by hand."
                : "\(snapshots.count) local snapshot(s) exist. Deleted files stay on disk until macOS thins them. Time Machine's own snapshots are listed at the Deep level."
        )]
    }
}
