import CoreServices
import Foundation

final class SizeCache: @unchecked Sendable {
    struct State: Codable {
        var eventID: UInt64
        var sizes: [String: Int64]
        var updatedAt: Date
    }

    static let shared = SizeCache(url: ArinStore.directory.appendingPathComponent("size-cache.json"))

    private let url: URL
    private let lock = NSLock()
    private var entries: [String: Int64] = [:]
    private var watchedRoots: [String] = []
    private var eventID: UInt64 = 0
    private var dirty = false
    private var activeScans = 0

    init(url: URL) {
        self.url = url
    }

    func prepare(roots: [String]) {
        let canonicalRoots = Array(Set(roots.map { Guardrails.canonical($0) }))
        let nowID = FSEventsGetCurrentEventId()
        let saved = loadFromDisk()
        guard let saved, saved.eventID > 0, saved.eventID <= nowID else {
            lock.withLock {
                entries = [:]
                watchedRoots = canonicalRoots
                eventID = nowID
                activeScans += 1
                dirty = nowID > 0
            }
            return
        }
        guard let changes = FSEventsJournal.changes(under: canonicalRoots, since: saved.eventID, until: nowID, timeout: 2.0),
              !changes.lost
        else {
            lock.withLock {
                entries = [:]
                watchedRoots = canonicalRoots
                eventID = nowID
                activeScans += 1
                dirty = true
            }
            return
        }
        let invalidated = changes.paths + changes.rescanDirs
        var kept: [String: Int64] = [:]
        for (path, bytes) in saved.sizes {
            guard Self.isCovered(path, by: canonicalRoots) else { continue }
            if !Self.isAffected(path, by: invalidated) {
                kept[path] = bytes
            }
        }
        lock.withLock {
            entries = kept
            watchedRoots = canonicalRoots
            eventID = nowID
            activeScans += 1
            dirty = kept.count != saved.sizes.count || nowID != saved.eventID
        }
    }

    func finishScan() {
        persist()
        lock.withLock {
            if activeScans > 0 { activeScans -= 1 }
        }
    }

    func lookup(_ path: String) -> Int64? {
        let key = Guardrails.canonical(path)
        return lock.withLock {
            guard activeScans > 0, Self.isCovered(key, by: watchedRoots) else { return nil }
            return entries[key]
        }
    }

    func store(_ path: String, bytes: Int64) {
        let key = Guardrails.canonical(path)
        lock.withLock {
            guard activeScans > 0, Self.isCovered(key, by: watchedRoots) else { return }
            if entries[key] != bytes {
                entries[key] = bytes
                dirty = true
            }
        }
    }

    func invalidate(_ paths: [String]) {
        let normalized = paths.map { Guardrails.canonical($0) }
        guard !normalized.isEmpty else { return }
        let snapshot: State? = lock.withLock {
            if activeScans > 0 {
                let before = entries.count
                entries = entries.filter { !Self.isAffected($0.key, by: normalized) }
                if entries.count != before { dirty = true }
                return nil
            }
            guard var saved = loadFromDisk() else { return nil }
            let before = saved.sizes.count
            saved.sizes = saved.sizes.filter { !Self.isAffected($0.key, by: normalized) }
            guard saved.sizes.count != before else { return nil }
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
            return State(eventID: eventID, sizes: entries, updatedAt: Date())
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

    static func isCovered(_ path: String, by roots: [String]) -> Bool {
        roots.contains { root in
            path == root || path.hasPrefix(root == "/" ? "/" : root + "/")
        }
    }

    static func isAffected(_ cachedPath: String, by changedPaths: [String]) -> Bool {
        for changed in changedPaths {
            if cachedPath == changed
                || cachedPath.hasPrefix(changed + "/")
                || changed.hasPrefix(cachedPath + "/") {
                return true
            }
        }
        return false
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
                let canonical = Guardrails.canonical(trimmed)
                if flags & FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs) != 0 {
                    st.rescanDirs.append(canonical)
                }
                st.paths.append(canonical)
            }
        }

        let cfPaths = existing as CFArray
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagNoDefer)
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
