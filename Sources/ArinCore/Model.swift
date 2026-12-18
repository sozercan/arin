import Foundation

public enum Risk: Int, Codable, Sendable, Comparable, CaseIterable {
    case safe = 0
    case review = 1
    case keep = 2

    public static func < (lhs: Risk, rhs: Risk) -> Bool { lhs.rawValue < rhs.rawValue }

    public var label: String {
        switch self {
        case .safe: "Safe"
        case .review: "Review"
        case .keep: "Keep"
        }
    }

    public init?(name: String) {
        switch name.lowercased() {
        case "safe": self = .safe
        case "review": self = .review
        case "keep": self = .keep
        default: return nil
        }
    }
}

public enum Level: Int, Codable, Sendable, Comparable, CaseIterable {
    case quick = 0
    case standard = 1
    case deep = 2

    public static func < (lhs: Level, rhs: Level) -> Bool { lhs.rawValue < rhs.rawValue }

    public var label: String {
        switch self {
        case .quick: "Quick"
        case .standard: "Standard"
        case .deep: "Deep"
        }
    }

    public init?(name: String) {
        switch name.lowercased() {
        case "quick": self = .quick
        case "standard": self = .standard
        case "deep": self = .deep
        default: return nil
        }
    }
}

public enum CleanupCategory: String, Codable, Sendable, CaseIterable {
    case devCaches
    case xcode
    case temp
    case toolVersions
    case projects
    case worktrees
    case containers
    case appCaches
    case agentData
    case models
    case snapshots
    case unclassified

    public var label: String {
        switch self {
        case .devCaches: "Developer caches"
        case .xcode: "Xcode & Simulators"
        case .temp: "Temporary files"
        case .toolVersions: "Old tool versions"
        case .projects: "Project build output"
        case .worktrees: "Git worktrees"
        case .containers: "Containers"
        case .appCaches: "App caches"
        case .agentData: "Agent data"
        case .models: "Local AI models"
        case .snapshots: "Local snapshots"
        case .unclassified: "Unclassified"
        }
    }

    public var symbol: String {
        switch self {
        case .devCaches: "shippingbox"
        case .xcode: "hammer"
        case .temp: "clock.arrow.circlepath"
        case .toolVersions: "square.stack.3d.up"
        case .projects: "folder.badge.gearshape"
        case .worktrees: "arrow.triangle.branch"
        case .containers: "cube"
        case .appCaches: "app.badge"
        case .agentData: "sparkles"
        case .models: "cpu"
        case .snapshots: "timemachine"
        case .unclassified: "questionmark.folder"
        }
    }
}

public struct CommandSpec: Codable, Sendable, Hashable {
    public var executable: String
    public var arguments: [String]
    public var cwd: String?

    public init(_ executable: String, _ arguments: [String], cwd: String? = nil) {
        self.executable = executable
        self.arguments = arguments
        self.cwd = cwd
    }

    public var display: String {
        ([executable] + arguments.map { $0.contains(" ") ? "'\($0)'" : $0 }).joined(separator: " ")
    }
}

public enum CleanupAction: Codable, Sendable, Hashable {
    case delete([String])
    case trash([String])
    case commands([CommandSpec])
    case removeWorktree(repo: String, path: String, head: String? = nil)
    case none

    public var summary: String {
        switch self {
        case let .delete(paths): "Delete \(paths.count == 1 ? "1 item" : "\(paths.count) items")"
        case let .trash(paths): "Move \(paths.count == 1 ? "1 item" : "\(paths.count) items") to Trash"
        case let .commands(cmds) where cmds.count > 3:
            "\(cmds.prefix(2).map(\.display).joined(separator: " && ")) && … (\(cmds.count) commands)"
        case let .commands(cmds): cmds.map(\.display).joined(separator: " && ")
        case let .removeWorktree(repo, path, _): "git -C \(repo) worktree remove \(path)"
        case .none: "No action"
        }
    }

    public var isDestructive: Bool {
        if case .none = self { return false }
        return true
    }
}

public struct AgentVerdict: Codable, Sendable, Hashable {
    public var risk: Risk
    public var reason: String
    public var agent: String

    public init(risk: Risk, reason: String, agent: String) {
        self.risk = risk
        self.reason = reason
        self.agent = agent
    }
}

public enum ReviewGroup: String, Codable, Sendable, CaseIterable {
    case ciSimulators, mergedWorktrees, recentBuilds, signingClones, scratch

    public var title: String {
        switch self {
        case .ciSimulators: "Duplicate CI simulators"
        case .mergedWorktrees: "Merged worktrees"
        case .recentBuilds: "Recent build output"
        case .signingClones: "Idle signing clones"
        case .scratch: "Unrecognized temp files"
        }
    }

    public var warning: String {
        switch self {
        case .ciSimulators: "Deletes the devices and all their app data."
        case .mergedWorktrees: "Check for active threads. Git keeps the branches."
        case .recentBuilds: "You may need to rebuild or reinstall dependencies."
        case .signingClones: "Shared blocks may limit the space recovered."
        case .scratch: "These may contain work. Inspect each folder before selecting it."
        }
    }
}

public struct Candidate: Codable, Sendable, Identifiable, Hashable {
    public var id: String
    public var ruleID: String
    public var title: String
    public var detail: String
    public var category: CleanupCategory
    public var level: Level
    public var risk: Risk
    public var bytes: Int64
    public var paths: [String]
    public var action: CleanupAction
    public var lastModified: Date?
    public var blockers: [String]
    public var blockingProcesses: [String]
    public var minIdleSeconds: TimeInterval?
    public var agentVerdict: AgentVerdict?
    public var kept: Bool
    public var reviewGroup: ReviewGroup?

    public init(
        ruleID: String,
        key: String? = nil,
        title: String,
        detail: String,
        category: CleanupCategory,
        level: Level,
        risk: Risk,
        bytes: Int64,
        paths: [String],
        action: CleanupAction,
        lastModified: Date? = nil,
        blockers: [String] = [],
        blockingProcesses: [String] = [],
        minIdleSeconds: TimeInterval? = nil,
        reviewGroup: ReviewGroup? = nil
    ) {
        self.id = "\(ruleID):\(key ?? paths.first ?? title)"
        self.ruleID = ruleID
        self.title = title
        self.detail = detail
        self.category = category
        self.level = level
        self.risk = risk
        self.bytes = bytes
        self.paths = paths
        self.action = action
        self.lastModified = lastModified
        self.blockers = blockers
        self.blockingProcesses = blockingProcesses
        self.minIdleSeconds = minIdleSeconds
        self.reviewGroup = reviewGroup
        self.agentVerdict = nil
        self.kept = false
    }

    public var effectiveRisk: Risk {
        if kept { return .keep }
        var result = risk
        if let verdict = agentVerdict {
            if verdict.risk > result {
                result = verdict.risk
            } else if category == .unclassified, result == .review {
                result = verdict.risk
            }
        }
        if !blockers.isEmpty { result = max(result, .review) }
        return result
    }

    public var isActionable: Bool { action.isDestructive }

    public func isDefaultSelected(at level: Level) -> Bool {
        isActionable && !kept && blockers.isEmpty && effectiveRisk == .safe && self.level <= level
    }
}

public struct Insight: Codable, Sendable, Identifiable, Hashable {
    public var id: String
    public var title: String
    public var detail: String
    public var bytes: Int64?

    public init(id: String, title: String, detail: String, bytes: Int64? = nil) {
        self.id = id
        self.title = title
        self.detail = detail
        self.bytes = bytes
    }
}

public struct ScanReport: Codable, Sendable {
    public var startedAt: Date
    public var finishedAt: Date
    public var disk: DiskStatus
    public var candidates: [Candidate]
    public var insights: [Insight]
    public var ruleErrors: [String: String]
    public var keptPaths: [String: [String]] = [:]
    public var remoteHost: String?
    public var remoteIdentity: String?

    public var totalBytes: Int64 { candidates.reduce(0) { $0 + $1.bytes } }
}

public extension Int64 {
    var formattedBytes: String {
        ByteCountFormatter.string(fromByteCount: self, countStyle: .binary)
    }
}

public enum CandidateSelection {
    public static func reviewGroups(in candidates: [Candidate]) -> [(group: ReviewGroup, items: [Candidate], bytes: Int64)] {
        let eligible = candidates.filter {
            $0.reviewGroup != nil && $0.isActionable && $0.effectiveRisk == .review && $0.blockers.isEmpty
        }
        return ReviewGroup.allCases.compactMap { group in
            let items = eligible.filter { $0.reviewGroup == group }
            return items.isEmpty ? nil : (group, items, items.dedupedBytes)
        }.sorted { $0.2 > $1.2 }
    }

    public static func pick(_ ids: [String], from candidates: [Candidate]) -> (picked: [Candidate], unmatched: [String]) {
        let known = Set(candidates.map(\.id))
        var unmatched: [String] = []
        for id in ids where !known.contains(id) && !unmatched.contains(id) { unmatched.append(id) }
        let wanted = Set(ids)
        return (candidates.filter { wanted.contains($0.id) }, unmatched)
    }

    public static func leastRegret(
        toFree targetBytes: Int64,
        from candidates: [Candidate],
        maxLevel: Level = .standard
    ) -> [Candidate] {
        guard targetBytes > 0 else { return [] }
        let eligible = candidates
            .filter { $0.isDefaultSelected(at: maxLevel) && $0.bytes > 0 }
            .sorted { lhs, rhs in
                if lhs.level != rhs.level { return lhs.level < rhs.level }
                let lDate = lhs.lastModified ?? .distantPast
                let rDate = rhs.lastModified ?? .distantPast
                if lDate != rDate { return lDate < rDate }
                return lhs.bytes > rhs.bytes
            }
        var picked: [Candidate] = []
        var pickedPaths = Set<String>()
        var pickedPathless = Set<String>()
        var total: Int64 = 0
        for candidate in eligible {
            if total >= targetBytes { break }
            if candidate.paths.isEmpty {
                if pickedPathless.insert(candidate.id).inserted {
                    picked.append(candidate)
                    total += candidate.bytes
                }
                continue
            }
            let nestedInPicked = candidate.paths.allSatisfy { path in
                pickedPaths.contains(path) || Self.hasAncestor(of: path, in: pickedPaths)
            }
            if nestedInPicked { continue }
            var overlapsExisting = false
            for p in candidate.paths {
                if pickedPaths.contains(p) || Self.hasAncestor(of: p, in: pickedPaths) {
                    overlapsExisting = true
                    break
                }
            }
            if !overlapsExisting {
                let prefixes = candidate.paths.map { $0 == "/" ? "/" : $0 + "/" }
                overlapsExisting = pickedPaths.contains { existing in
                    prefixes.contains { existing.hasPrefix($0) }
                }
            }
            if overlapsExisting { continue }
            picked.append(candidate)
            for p in candidate.paths { pickedPaths.insert(p) }
            total += candidate.bytes
        }
        if total > targetBytes {
            var indices = Array(picked.indices)
            indices.sort { a, b in
                let lhs = picked[a], rhs = picked[b]
                if lhs.level != rhs.level { return lhs.level > rhs.level }
                let lDate = lhs.lastModified ?? .distantPast
                let rDate = rhs.lastModified ?? .distantPast
                if lDate != rDate { return lDate > rDate }
                return lhs.bytes < rhs.bytes
            }
            var dropped = Set<Int>()
            var currentTotal = total
            for idx in indices where picked[idx].level != .quick {
                if currentTotal - picked[idx].bytes >= targetBytes {
                    dropped.insert(idx)
                    currentTotal -= picked[idx].bytes
                }
            }
            picked = picked.enumerated().filter { !dropped.contains($0.offset) }.map(\.element)
        }
        return picked
    }

    private static func hasAncestor(of path: String, in paths: Set<String>) -> Bool {
        var cur = (path as NSString).deletingLastPathComponent
        while cur.count > 1 {
            if paths.contains(cur) { return true }
            let next = (cur as NSString).deletingLastPathComponent
            if next == cur { break }
            cur = next
        }
        return false
    }
}
