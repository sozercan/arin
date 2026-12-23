import Foundation

class PooledWalk: @unchecked Sendable {
    struct Item {
        var path: String
        var node = 0
        var depth = 0
    }

    fileprivate var queued: [Item] = []
    fileprivate var isAbandoned = false

    fileprivate func visit(_: Item, buffer _: inout [UInt64]) -> [Item] { [] }
}

class EndingWalk<Output: Sendable>: PooledWalk, @unchecked Sendable {
    private let pool: TreeWalkPool
    private let deadline: Date
    private let cancelled = CancelFlag()
    private let lock = NSLock()
    private var pending = 1
    private var waiting: CheckedContinuation<Output, Never>?

    fileprivate init(deadline: Date, pool: TreeWalkPool) {
        self.deadline = deadline
        self.pool = pool
    }

    fileprivate func output(complete _: Bool) -> Output { fatalError() }

    fileprivate final var shouldStop: Bool { cancelled.isSet || Date() > deadline }

    fileprivate final func run(_ root: String) async -> Output {
        let expiry = DispatchWorkItem { [weak self] in self?.stop() }
        defer { expiry.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lock.withLock { waiting = continuation }
                guard !shouldStop else { return stop() }
                DispatchQueue.global(qos: .utility).asyncAfter(wallDeadline: .now() + deadline.timeIntervalSinceNow, execute: expiry)
                pool.push([Item(path: root)], for: self)
            }
        } onCancel: {
            cancelled.set()
            stop()
        }
    }

    fileprivate final func stop() {
        guard let caller = lock.withLock({ takeCaller() }) else { return }
        pool.abandon(self)
        caller.resume(returning: output(complete: false))
    }

    fileprivate final func record(_ change: () -> [Item]) -> [Item] {
        let (items, caller) = lock.withLock { () -> ([Item], CheckedContinuation<Output, Never>?) in
            guard waiting != nil else { return ([], nil) }
            let items = change()
            pending += items.count - 1
            return (items, pending == 0 ? takeCaller() : nil)
        }
        caller?.resume(returning: output(complete: true))
        return items
    }

    private func takeCaller() -> CheckedContinuation<Output, Never>? {
        defer { waiting = nil }
        return waiting
    }
}

final class TreeWalk: EndingWalk<[String: DiskUsage.Measurement]?>, @unchecked Sendable {
    private struct Node {
        var path: String
        var parent: Int?
        var tally = DiskUsage.Tally()
    }

    private let maxDepth: Int
    private let excluding: Set<String>
    private var nodes: [Node] = []
    private var device: UInt64 = 0

    private init(maxDepth: Int, excluding: Set<String>, deadline: Date, pool: TreeWalkPool) {
        self.maxDepth = maxDepth
        self.excluding = excluding
        super.init(deadline: deadline, pool: pool)
    }

    static func run(_ root: String, maxDepth: Int, excluding: Set<String>, deadline: Date, pool: TreeWalkPool = .shared) async -> [String: DiskUsage.Measurement]? {
        await TreeWalk(maxDepth: maxDepth, excluding: excluding, deadline: deadline, pool: pool).run(root)
    }

    override fileprivate func visit(_ item: Item, buffer: inout [UInt64]) -> [Item] {
        if item.depth == 0 { return visitRoot(item.path) }
        guard !shouldStop, let listing = DiskUsage.readDirectory(item.path, buffer: &buffer, stopped: { shouldStop }) else {
            stop()
            return []
        }
        return record {
            if !listing.isComplete { nodes[item.node].tally.isReusable = false }
            for file in listing.files { nodes[item.node].tally.add(file) }
            return listing.subdirs.filter { !excluding.contains($0.path) }.map { path, size in
                var target = item.node
                if item.depth <= maxDepth {
                    target = nodes.count
                    nodes.append(Node(path: path, parent: item.node))
                }
                nodes[target].tally.add(size)
                if size.device != device { nodes[target].tally.isReusable = false }
                return Item(path: path, node: target, depth: item.depth + 1)
            }
        }
    }

    private func visitRoot(_ root: String) -> [Item] {
        guard !shouldStop, let (size, isDirectory) = DiskUsage.entry(root) else {
            stop()
            return []
        }
        return record {
            device = size.device
            nodes = [Node(path: root, parent: nil)]
            nodes[0].tally.add(size)
            return isDirectory ? [Item(path: root, depth: 1)] : []
        }
    }

    override fileprivate func output(complete: Bool) -> [String: DiskUsage.Measurement]? {
        guard complete else { return nil }
        var sizes: [String: DiskUsage.Measurement] = [:]
        for index in nodes.indices.reversed() {
            let node = nodes[index]
            nodes[index].tally = DiskUsage.Tally()
            sizes[node.path] = node.tally.measurement
            if let parent = node.parent { nodes[parent].tally.merge(node.tally) }
        }
        return sizes
    }
}

final class PathSearch: EndingWalk<[String]>, @unchecked Sendable {
    struct Step: OptionSet {
        let rawValue: Int
        static let report = Step(rawValue: 1)
        static let descend = Step(rawValue: 2)
    }

    typealias Decide = @Sendable (_ name: String, _ isDirectory: Bool, _ depth: Int) -> Step

    private let decide: Decide
    private var found: [String] = []

    private init(deadline: Date, pool: TreeWalkPool, decide: @escaping Decide) {
        self.decide = decide
        super.init(deadline: deadline, pool: pool)
    }

    static func run(_ root: String, timeout: TimeInterval, pool: TreeWalkPool = .shared, decide: @escaping Decide) async -> [String] {
        let step = decide((root as NSString).lastPathComponent, true, 0)
        guard step.contains(.descend) else { return step.contains(.report) ? [root] : [] }
        return await PathSearch(deadline: Date().addingTimeInterval(timeout), pool: pool, decide: decide).run(root)
    }

    override fileprivate func visit(_ item: Item, buffer _: inout [UInt64]) -> [Item] {
        guard !shouldStop, let names = DiskUsage.names(in: item.path, stopped: { shouldStop }) else {
            stop()
            return []
        }
        var matches: [String] = []
        var items: [Item] = []
        let prefix = item.path.hasSuffix("/") ? item.path : item.path + "/"
        for (name, isDirectory) in names {
            let step = decide(name, isDirectory, item.depth + 1)
            if step.contains(.report) { matches.append(prefix + name) }
            if isDirectory, step.contains(.descend) { items.append(Item(path: prefix + name, depth: item.depth + 1)) }
        }
        return record {
            found += matches
            return items
        }
    }

    override fileprivate func output(complete _: Bool) -> [String] { found.sorted() }
}

final class TreeWalkPool: @unchecked Sendable {
    static let shared = TreeWalkPool(limit: min(8, ProcessInfo.processInfo.activeProcessorCount))

    private final class Worker: @unchecked Sendable {
        var walk: PooledWalk?
        var hasSlot = true
    }

    private let limit: Int
    private let queue = DispatchQueue(label: "com.sertacozercan.Arin.tree-walk", qos: .utility, attributes: .concurrent)
    private let lock = NSLock()
    private var searches: [PooledWalk] = []
    private var sizes: [PooledWalk] = []
    private var workers: [ObjectIdentifier: Worker] = [:]
    private var usedSlots = 0

    init(limit: Int) { self.limit = limit }

    var waitingWalks: Int { lock.withLock { searches.count + sizes.count } }

    fileprivate func push(_ items: [PooledWalk.Item], for walk: PooledWalk) {
        guard !items.isEmpty else { return }
        lock.withLock {
            guard !walk.isAbandoned else { return }
            if walk.queued.isEmpty { wait(walk) }
            walk.queued += items
            startWorkers(upTo: items.count)
        }
    }

    fileprivate func abandon(_ walk: PooledWalk) {
        lock.withLock {
            walk.isAbandoned = true
            walk.queued = []
            searches.removeAll { $0 === walk }
            sizes.removeAll { $0 === walk }
            for worker in workers.values where worker.walk === walk && worker.hasSlot {
                worker.hasSlot = false
                usedSlots -= 1
            }
            startWorkers(upTo: (searches + sizes).reduce(0) { $0 + $1.queued.count })
        }
    }

    private func wait(_ walk: PooledWalk) {
        if walk is PathSearch { searches.append(walk) } else { sizes.append(walk) }
    }

    private func startWorkers(upTo count: Int) {
        for _ in 0 ..< max(0, min(limit - usedSlots, count)) {
            let worker = Worker()
            workers[ObjectIdentifier(worker)] = worker
            usedSlots += 1
            queue.async { self.work(worker) }
        }
    }

    private func work(_ worker: Worker) {
        var buffer = [UInt64](repeating: 0, count: DiskUsage.bulkBufferWords)
        while let (walk, item) = next(for: worker) { push(walk.visit(item, buffer: &buffer), for: walk) }
    }

    private func next(for worker: Worker) -> (PooledWalk, PooledWalk.Item)? {
        lock.withLock {
            worker.walk = nil
            if !worker.hasSlot, usedSlots < limit {
                worker.hasSlot = true
                usedSlots += 1
            }
            guard worker.hasSlot, let walk = searches.isEmpty ? sizes.first : searches.first else {
                if worker.hasSlot { usedSlots -= 1 }
                workers[ObjectIdentifier(worker)] = nil
                return nil
            }
            if searches.isEmpty { sizes.removeFirst() } else { searches.removeFirst() }
            let item = walk.queued.removeLast()
            if !walk.queued.isEmpty { wait(walk) }
            worker.walk = walk
            return (walk, item)
        }
    }
}
