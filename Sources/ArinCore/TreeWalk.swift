import Foundation

private protocol PooledWalk: AnyObject, Sendable {
    func visit(_ item: WalkItem, buffer: inout [UInt64]) -> [WalkItem]
}

private struct WalkItem {
    var walk: any PooledWalk
    var path: String
    var node: Int?
    var depth: Int
}

final class TreeWalk: PooledWalk, @unchecked Sendable {
    typealias Sizes = [String: DiskUsage.Measurement]

    private struct Node {
        var path: String
        var parent: Int?
        var tally = DiskUsage.Tally()
    }

    private let root: String
    private let maxDepth: Int
    private let excluding: Set<String>
    private let deadline: Date
    private let cancelled: CancelFlag
    private let completion: @Sendable (Sizes?) -> Void
    private let lock = NSLock()
    private var nodes: [Node] = []
    private var pending = 1
    private var stopped = false

    init(root: String, maxDepth: Int, excluding: Set<String> = [], deadline: Date, cancelled: CancelFlag, completion: @escaping @Sendable (Sizes?) -> Void) {
        self.root = root
        self.maxDepth = maxDepth
        self.excluding = excluding
        self.deadline = deadline
        self.cancelled = cancelled
        self.completion = completion
    }

    func start() {
        TreeWalkPool.shared.push([WalkItem(walk: self, path: root, depth: 0)])
    }

    fileprivate func visit(_ item: WalkItem, buffer: inout [UInt64]) -> [WalkItem] {
        guard let node = item.node else { return visitRoot() }
        let listing = shouldStop ? nil : DiskUsage.readDirectory(item.path, buffer: &buffer) { shouldStop }
        let (items, done) = lock.withLock { () -> ([WalkItem], Bool) in
            pending -= 1
            guard let listing, !stopped else {
                stopped = true
                return ([], pending == 0)
            }
            for file in listing.files { nodes[node].tally.add(file) }
            let depth = item.depth + 1
            let items = listing.subdirs.filter { !excluding.contains($0.path) }.map { path, size -> WalkItem in
                var target = node
                if depth <= maxDepth {
                    target = nodes.count
                    nodes.append(Node(path: path, parent: node))
                }
                nodes[target].tally.add(size)
                return WalkItem(walk: self, path: path, node: target, depth: depth)
            }
            pending += items.count
            return (items, pending == 0)
        }
        if done { finish() }
        return items
    }

    private func visitRoot() -> [WalkItem] {
        guard !shouldStop, let (size, isDirectory) = DiskUsage.entry(root) else {
            completion(nil)
            return []
        }
        nodes = [Node(path: root, parent: nil)]
        nodes[0].tally.add(size)
        guard isDirectory else {
            finish()
            return []
        }
        return [WalkItem(walk: self, path: root, node: 0, depth: 0)]
    }

    private var shouldStop: Bool { cancelled.isSet || Date() > deadline }

    private func finish() {
        guard !stopped else { return completion(nil) }
        var sizes: Sizes = [:]
        for index in nodes.indices.reversed() {
            let node = nodes[index]
            nodes[index].tally = DiskUsage.Tally()
            sizes[node.path] = node.tally.measurement
            if let parent = node.parent { nodes[parent].tally.merge(node.tally) }
        }
        completion(sizes)
    }
}

final class PathSearch: PooledWalk, @unchecked Sendable {
    struct Step: OptionSet {
        let rawValue: Int
        static let report = Step(rawValue: 1)
        static let descend = Step(rawValue: 2)
    }

    typealias Decide = @Sendable (_ name: String, _ isDirectory: Bool, _ depth: Int) -> Step

    private let deadline: Date
    private let cancelled = CancelFlag()
    private let decide: Decide
    private let lock = NSLock()
    private var found: [String] = []
    private var pending = 1
    private var continuation: CheckedContinuation<[String], Never>?

    private init(timeout: TimeInterval, decide: @escaping Decide) {
        deadline = Date().addingTimeInterval(timeout)
        self.decide = decide
    }

    static func run(_ root: String, timeout: TimeInterval, decide: @escaping Decide) async -> [String] {
        let step = decide((root as NSString).lastPathComponent, true, 0)
        guard step.contains(.descend) else { return step.contains(.report) ? [root] : [] }
        let search = PathSearch(timeout: timeout, decide: decide)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                search.continuation = continuation
                TreeWalkPool.shared.push([WalkItem(walk: search, path: root, depth: 0)])
            }
        } onCancel: {
            search.cancelled.set()
        }
    }

    fileprivate func visit(_ item: WalkItem, buffer _: inout [UInt64]) -> [WalkItem] {
        var matches: [String] = []
        var items: [WalkItem] = []
        if !cancelled.isSet, Date() <= deadline {
            let prefix = item.path == "/" ? "/" : item.path + "/"
            for (name, isDirectory) in DiskUsage.names(in: item.path) {
                let step = decide(name, isDirectory, item.depth + 1)
                if step.contains(.report) { matches.append(prefix + name) }
                if isDirectory, step.contains(.descend) {
                    items.append(WalkItem(walk: self, path: prefix + name, depth: item.depth + 1))
                }
            }
        }
        let done = lock.withLock {
            found += matches
            pending += items.count - 1
            return pending == 0
        }
        if done { continuation?.resume(returning: found.sorted()) }
        return items
    }
}

private final class TreeWalkPool: @unchecked Sendable {
    static let shared = TreeWalkPool()

    private let limit = min(8, ProcessInfo.processInfo.activeProcessorCount)
    private let queue = DispatchQueue(label: "com.sertacozercan.Arin.tree-walk", qos: .utility, attributes: .concurrent)
    private let lock = NSLock()
    private var searches: [WalkItem] = []
    private var sizes: [WalkItem] = []
    private var workers = 0

    func push(_ items: [WalkItem]) {
        guard !items.isEmpty else { return }
        let added = lock.withLock {
            if items[0].walk is PathSearch { searches += items } else { sizes += items }
            let added = min(limit - workers, items.count)
            workers += added
            return added
        }
        for _ in 0 ..< added { queue.async { self.work() } }
    }

    private func work() {
        var buffer = [UInt64](repeating: 0, count: DiskUsage.bulkBufferWords)
        while let item = next() { push(item.walk.visit(item, buffer: &buffer)) }
    }

    private func next() -> WalkItem? {
        lock.withLock {
            if let item = searches.popLast() ?? sizes.popLast() { return item }
            workers -= 1
            return nil
        }
    }
}
