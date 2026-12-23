import CoreServices
import Foundation

final class SizeCache: @unchecked Sendable {
    struct Identity: Codable, Equatable {
        var device: Int32
        var inode: UInt64
        var changedSeconds: Int
        var changedNanoseconds: Int

        init?(_ path: String) {
            var info = stat()
            guard lstat(path, &info) == 0 else { return nil }
            device = info.st_dev
            inode = info.st_ino
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanoseconds = info.st_ctimespec.tv_nsec
        }
    }

    struct Entry: Codable, Equatable {
        var bytes: Int64
        var identity: Identity
    }

    struct Ticket {
        fileprivate var key: String
        fileprivate var identity: Identity
        fileprivate var generation: Int
    }

    struct State: Codable {
        var eventID: UInt64
        var journalID: String
        var entries: [String: Entry]
        var updatedAt: Date
    }

    static let longestReplay: UInt64 = 750_000
    static let shared = SizeCache(url: ArinStore.directory.appendingPathComponent("size-cache.json"))

    typealias Replay = @Sendable (_ roots: [String], _ since: UInt64, _ until: UInt64) -> FSEventsJournal.Changes?

    private let url: URL
    private let currentEventID: @Sendable () -> UInt64
    private let replay: Replay
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var watchedRoots: [String] = []
    private var volume: Int32?
    private var journalID = ""
    private var generation = 0
    private var eventID: UInt64 = 0
    private var dirty = false
    private var activeScans = 0

    init(
        url: URL,
        currentEventID: @escaping @Sendable () -> UInt64 = { FSEventsGetCurrentEventId() },
        replay: @escaping Replay = { FSEventsJournal.changes(under: $0, since: $1, until: $2, timeout: 5) }
    ) {
        self.url = url
        self.currentEventID = currentEventID
        self.replay = replay
    }

    func prepare(roots: [String]) {
        let device = Identity(NSHomeDirectory())?.device
        let journal = device.flatMap(FSEventsJournal.id)
        let watched = journal == nil ? [] : Set(roots.compactMap(Self.resolve)).filter { Identity($0)?.device == device }
        let nowID = currentEventID()
        let kept = journal.map { unchangedEntries(roots: Array(watched), journal: $0, until: nowID) } ?? [:]
        lock.withLock {
            entries = kept
            watchedRoots = Array(watched)
            volume = device
            journalID = journal ?? ""
            generation += 1
            eventID = nowID
            activeScans += 1
            dirty = nowID > 0
        }
    }

    private func unchangedEntries(roots: [String], journal: String, until nowID: UInt64) -> [String: Entry] {
        guard let saved = loadFromDisk(), !saved.entries.isEmpty, saved.journalID == journal,
              saved.eventID > 0, saved.eventID <= nowID, nowID - saved.eventID <= Self.longestReplay,
              let changes = replay(roots, saved.eventID, nowID),
              !changes.lost
        else { return [:] }
        let changed = ChangedPaths(changes.paths, subtrees: changes.rescanDirs)
        return saved.entries.filter { Self.isCovered($0.key, by: roots) && !changed.affects($0.key) }
    }

    func finishScan() {
        persist()
        lock.withLock {
            if activeScans > 0 { activeScans -= 1 }
        }
    }

    func lookup(_ path: String) -> Int64? {
        let key = Self.key(path)
        let entry: Entry? = lock.withLock {
            guard activeScans > 0, Self.isCovered(key, by: watchedRoots) else { return nil }
            return entries[key]
        }
        guard let entry, entry.identity == Identity(path) else { return nil }
        return entry.bytes
    }

    func ticket(_ path: String) -> Ticket? {
        let key = Self.key(path)
        guard let identity = Identity(path) else { return nil }
        return lock.withLock {
            guard activeScans > 0, identity.device == volume, Self.isCovered(key, by: watchedRoots) else { return nil }
            return Ticket(key: key, identity: identity, generation: generation)
        }
    }

    func store(_ bytes: Int64, for ticket: Ticket?) {
        guard let ticket else { return }
        let entry = Entry(bytes: bytes, identity: ticket.identity)
        lock.withLock {
            guard activeScans > 0, ticket.generation == generation else { return }
            if entries[ticket.key] != entry {
                entries[ticket.key] = entry
                dirty = true
            }
        }
    }

    func invalidate(_ paths: [String]) {
        let normalized = paths.map(Self.key)
        guard !normalized.isEmpty else { return }
        let changed = ChangedPaths([], subtrees: normalized)
        let snapshot: State? = lock.withLock {
            if activeScans > 0 {
                let before = entries.count
                entries = entries.filter { !changed.affects($0.key) }
                if entries.count != before { dirty = true }
                return nil
            }
            guard var saved = loadFromDisk() else { return nil }
            let before = saved.entries.count
            saved.entries = saved.entries.filter { !changed.affects($0.key) }
            guard saved.entries.count != before else { return nil }
            saved.updatedAt = Date()
            return saved
        }
        if let snapshot {
            writeSnapshot(snapshot)
        } else {
            persist()
        }
    }

    func persist() {
        let snapshot: State? = lock.withLock {
            guard activeScans > 0, dirty else { return nil }
            dirty = false
            return State(eventID: eventID, journalID: journalID, entries: entries, updatedAt: Date())
        }
        guard let snapshot else { return }
        writeSnapshot(snapshot)
    }

    private func writeSnapshot(_ snapshot: State) {
        try? ArinStore.withLock(url) {
            if let data = try? ArinStore.encoder.encode(snapshot) {
                try? ArinStore.write(data, to: url)
            }
        }
    }

    static func key(_ path: String) -> String {
        if !FileInfo.isSymlink(path), let resolved = resolve(path) { return resolved }
        let parent = (path as NSString).deletingLastPathComponent
        guard let resolved = resolve(parent) else { return journalSpelling(path) }
        return (resolved as NSString).appendingPathComponent((path as NSString).lastPathComponent)
    }

    private static func resolve(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return journalSpelling(String(cString: resolved))
    }

    static func journalSpelling(_ path: String) -> String {
        let data = "/System/Volumes/Data/"
        return Guardrails.canonical(path.hasPrefix(data) ? String(path.dropFirst(data.count - 1)) : path)
    }

    static func isCovered(_ path: String, by roots: [String]) -> Bool {
        roots.contains { root in
            path == root || path.hasPrefix(root == "/" ? "/" : root + "/")
        }
    }

    struct ChangedPaths {
        private var containing: Set<String> = []
        private let subtrees: Set<String>

        init(_ paths: [String], subtrees: [String]) {
            self.subtrees = Set(subtrees)
            for path in paths + subtrees {
                for ancestor in Self.ancestry(of: path) where !containing.insert(ancestor).inserted { break }
            }
        }

        func affects(_ path: String) -> Bool {
            containing.contains(path) || !subtrees.isEmpty && Self.ancestry(of: path).contains { subtrees.contains($0) }
        }

        private static func ancestry(of path: String) -> some Sequence<String> {
            sequence(first: path) { current in
                guard current != "/", let slash = current.lastIndex(of: "/") else { return nil }
                return slash == current.startIndex ? "/" : String(current[..<slash])
            }
        }
    }

    private func loadFromDisk() -> State? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? ArinStore.decoder.decode(State.self, from: data)
    }
}

enum FSEventsJournal {
    struct Changes {
        var paths: [String]
        var rescanDirs: [String]
        var lost: Bool
    }

    private final class ReplayState {
        var paths: [String] = []
        var rescanDirs: [String] = []
        var lost = false
        var done = false
        let until: UInt64
        let semaphore: DispatchSemaphore

        init(until: UInt64, semaphore: DispatchSemaphore) {
            self.until = until
            self.semaphore = semaphore
        }
    }

    static func id(of device: Int32) -> String? {
        guard let uuid = FSEventsCopyUUIDForDevice(device) else { return nil }
        return CFUUIDCreateString(nil, uuid) as String
    }

    static func changes(under roots: [String], since: UInt64, until: UInt64, timeout: TimeInterval) -> Changes? {
        let existing = roots.filter { FileInfo.isDirectory($0) }
        guard !existing.isEmpty else {
            return Changes(paths: [], rescanDirs: [], lost: false)
        }
        let semaphore = DispatchSemaphore(value: 0)
        let state = ReplayState(until: until, semaphore: semaphore)
        let unmanaged = Unmanaged.passRetained(state)
        defer { unmanaged.release() }

        var context = FSEventStreamContext(
            version: 0,
            info: unmanaged.toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        let callback: FSEventStreamCallback = { _, info, count, eventPaths, eventFlags, eventIDs in
            guard let info else { return }
            let st = Unmanaged<ReplayState>.fromOpaque(info).takeUnretainedValue()
            let ptrs = eventPaths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
            for index in 0 ..< count {
                let flags = eventFlags[index]
                let id = eventIDs[index]
                if flags & FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone) != 0 {
                    st.done = true
                    st.semaphore.signal()
                    continue
                }
                if id > st.until { continue }
                let dropFlags = FSEventStreamEventFlags(
                    kFSEventStreamEventFlagUserDropped
                        | kFSEventStreamEventFlagKernelDropped
                        | kFSEventStreamEventFlagEventIdsWrapped
                        | kFSEventStreamEventFlagRootChanged
                )
                if flags & dropFlags != 0 {
                    st.lost = true
                }
                let raw = String(cString: ptrs[index])
                let trimmed = raw.count > 1 && raw.hasSuffix("/") ? String(raw.dropLast()) : raw
                let canonical = SizeCache.journalSpelling(trimmed)
                if flags & FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs) != 0 {
                    st.rescanDirs.append(canonical)
                }
                st.paths.append(canonical)
            }
        }

        let cfPaths = existing as CFArray
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagFullHistory)
        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            cfPaths,
            FSEventStreamEventId(since),
            0.0,
            flags
        ) else {
            return nil
        }

        let queue = DispatchQueue(label: "com.sertacozercan.Arin.fsevents")
        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
        _ = semaphore.wait(timeout: .now() + timeout)
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)

        guard state.done else { return nil }
        return Changes(
            paths: Array(Set(state.paths)),
            rescanDirs: Array(Set(state.rescanDirs)),
            lost: state.lost
        )
    }
}
