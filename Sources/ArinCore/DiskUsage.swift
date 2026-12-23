import Darwin
import Foundation

enum DiskUsage {
    struct Measurement: Equatable, Sendable {
        var bytes: Int64
        var allocated: Int64
        var hasExternalSharedData: Bool
        var isReusable: Bool
    }

    static func measureTree(_ path: String, depth: Int = 0, excluding: Set<String> = [], deadline: Date) async -> [String: Measurement]? {
        await TreeWalk.run(path, maxDepth: depth, excluding: excluding, deadline: deadline)
    }

    static let bulkBufferWords = 32 * 1024
    private static let attrBitMapCount = UInt16(ATTR_BIT_MAP_COUNT)
    private static let commonReturnedAttrs = UInt32(ATTR_CMN_RETURNED_ATTRS)
    private static let commonName = UInt32(ATTR_CMN_NAME)
    private static let commonDevID = UInt32(ATTR_CMN_DEVID)
    private static let commonObjType = UInt32(ATTR_CMN_OBJTYPE)
    private static let commonFlags = UInt32(ATTR_CMN_FLAGS)
    private static let commonFileID = UInt32(ATTR_CMN_FILEID)
    private static let commonError = UInt32(ATTR_CMN_ERROR)
    private static let commonRequested: UInt32 = commonReturnedAttrs | commonDevID | commonObjType | commonFlags | commonFileID
    private static let commonRequired: UInt32 = commonDevID | commonObjType | commonFileID
    private static let bulkCommonRequested: UInt32 = commonReturnedAttrs | commonName | commonDevID | commonObjType | commonFlags | commonFileID | commonError
    private static let fileLinkCount = UInt32(ATTR_FILE_LINKCOUNT)
    private static let fileAllocSize = UInt32(ATTR_FILE_ALLOCSIZE)
    private static let fileRequested: UInt32 = fileLinkCount | fileAllocSize
    private static let dirMountStatus = UInt32(ATTR_DIR_MOUNTSTATUS)
    private static let dirAllocSize = UInt32(ATTR_DIR_ALLOCSIZE)
    private static let bulkDirRequested: UInt32 = dirMountStatus | dirAllocSize
    private static let privateSize = UInt32(ATTR_CMNEXT_PRIVATESIZE)
    private static let cloneID = UInt32(ATTR_CMNEXT_CLONEID)
    private static let extFlags = UInt32(ATTR_CMNEXT_EXT_FLAGS)
    private static let cloneRefCount = UInt32(ATTR_CMNEXT_CLONE_REFCNT)
    private static let options = UInt32(FSOPT_NOFOLLOW | FSOPT_REPORT_FULLSIZE | FSOPT_ATTR_CMN_EXTENDED)
    private static let bulkOptions = UInt64(FSOPT_ATTR_CMN_EXTENDED)
    private static let regularFile: UInt32 = 1
    private static let directoryType: UInt32 = 2
    private static let compressed = UInt32(UF_COMPRESSED)
    private static let mayShareBlocks = UInt64(EF_MAY_SHARE_BLOCKS)
    private static let dirMountPoint = UInt32(DIR_MNTSTATUS_MNTPOINT)

    struct Listing {
        var files: [FileSize] = []
        var subdirs: [(path: String, size: FileSize)] = []
        var isComplete = true
    }

    static func readDirectory(_ dir: String, buffer: inout [UInt64], stopped: () -> Bool) -> Listing? {
        if let listing = readDirectoryBulk(dir, buffer: &buffer, stopped: stopped) { return listing }
        return stopped() ? nil : readDirectoryFallback(dir, stopped: stopped)
    }

    private static func readDirectoryBulk(
        _ dir: String,
        buffer: inout [UInt64],
        stopped: () -> Bool
    ) -> Listing? {
        let fd = open(dir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var request = attrlist()
        request.bitmapcount = attrBitMapCount
        request.commonattr = bulkCommonRequested
        request.dirattr = bulkDirRequested
        request.fileattr = fileRequested
        request.forkattr = extFlags

        let byteCount = buffer.count * MemoryLayout<UInt64>.stride
        var listing = Listing()
        let prefix = dir == "/" ? "/" : dir + "/"

        while true {
            if stopped() { return nil }
            let count = buffer.withUnsafeMutableBytes { raw in
                getattrlistbulk(fd, &request, raw.baseAddress, byteCount, bulkOptions)
            }
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if count == 0 { break }

            let ok = buffer.withUnsafeBytes { raw -> Bool in
                func u32(_ offset: Int) -> UInt32 { raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
                func u64(_ offset: Int) -> UInt64 { raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self) }
                var pos = 0
                for _ in 0 ..< Int(count) {
                    guard pos + 4 <= byteCount else { return false }
                    let entryLen = Int(u32(pos))
                    guard entryLen >= 24, pos + entryLen <= byteCount else { return false }
                    let end = pos + entryLen

                    let common = u32(pos + 4)
                    let dirAttr = u32(pos + 12)
                    let fileAttr = u32(pos + 16)
                    let forkAttr = u32(pos + 20)
                    var cursor = pos + 24

                    var entryError: UInt32 = 0
                    if common & commonError != 0 {
                        guard cursor + 4 <= end else { return false }
                        entryError = u32(cursor)
                        cursor += 4
                    }
                    guard common & commonName != 0, cursor + 8 <= end else {
                        pos = end
                        continue
                    }
                    let nameOffset = Int(Int32(bitPattern: u32(cursor)))
                    let nameLen = Int(u32(cursor + 4))
                    let nameStart = cursor + nameOffset
                    cursor += 8
                    guard nameStart >= pos, nameLen > 0, nameStart + nameLen <= end else {
                        pos = end
                        continue
                    }
                    let rawName = raw[nameStart ..< (nameStart + nameLen)]
                    let trimmed = rawName.last == 0 ? rawName.dropLast() : rawName
                    if trimmed.isEmpty || trimmed.elementsEqual(".".utf8) || trimmed.elementsEqual("..".utf8) {
                        pos = end
                        continue
                    }
                    var fullPath: String { prefix + String(decoding: trimmed, as: UTF8.self) }

                    if entryError != 0 {
                        if entryError != UInt32(ENOENT) {
                            addFallbackEntry(fullPath, to: &listing)
                        }
                        pos = end
                        continue
                    }

                    guard common & commonDevID != 0, cursor + 4 <= end else {
                        addFallbackEntry(fullPath, to: &listing)
                        pos = end
                        continue
                    }
                    let dev = UInt64(bitPattern: Int64(Int32(bitPattern: u32(cursor))))
                    cursor += 4

                    guard common & commonObjType != 0, cursor + 4 <= end else {
                        addFallbackEntry(fullPath, to: &listing)
                        pos = end
                        continue
                    }
                    let objType = u32(cursor)
                    cursor += 4

                    var flags: UInt32 = 0
                    if common & commonFlags != 0 {
                        guard cursor + 4 <= end else { return false }
                        flags = u32(cursor)
                        cursor += 4
                    }

                    guard common & commonFileID != 0, cursor + 8 <= end else {
                        addFallbackEntry(fullPath, to: &listing)
                        pos = end
                        continue
                    }
                    let fileID = u64(cursor)
                    cursor += 8

                    var mountStatus: UInt32 = 0
                    var dirBytes: Int64 = 0
                    if objType == directoryType {
                        if dirAttr & dirMountStatus != 0 {
                            guard cursor + 4 <= end else { return false }
                            mountStatus = u32(cursor)
                            cursor += 4
                        }
                        if dirAttr & dirAllocSize != 0 {
                            guard cursor + 8 <= end else { return false }
                            dirBytes = Int64(bitPattern: u64(cursor))
                            cursor += 8
                        }
                        if mountStatus & dirMountPoint != 0 {
                            addFallbackEntry(fullPath, to: &listing)
                        } else {
                            listing.subdirs.append((fullPath, FileSize(bytes: max(dirBytes, 0), device: dev, inode: fileID, links: 1)))
                        }
                        pos = end
                        continue
                    }

                    var links: UInt32 = 1
                    var allocBytes: Int64 = 0
                    if fileAttr & fileLinkCount != 0 {
                        guard cursor + 4 <= end else { return false }
                        links = max(u32(cursor), 1)
                        cursor += 4
                    }
                    if fileAttr & fileAllocSize != 0 {
                        guard cursor + 8 <= end else { return false }
                        allocBytes = max(Int64(bitPattern: u64(cursor)), 0)
                        cursor += 8
                    }

                    var extendedFlags: UInt64 = 0
                    if forkAttr & extFlags != 0 {
                        guard cursor + 8 <= end else { return false }
                        extendedFlags = u64(cursor)
                        cursor += 8
                    }

                    if objType == regularFile, flags & compressed == 0, extendedFlags & mayShareBlocks != 0 {
                        var st = stat()
                        let path = fullPath
                        if lstat(path, &st) == 0 {
                            listing.files.append(file(path, stat: st))
                        } else {
                            listing.files.append(FileSize(bytes: allocBytes, device: dev, inode: fileID, links: links))
                        }
                    } else if fileAttr & fileAllocSize != 0 {
                        listing.files.append(FileSize(bytes: allocBytes, device: dev, inode: fileID, links: links))
                    } else {
                        addFallbackEntry(fullPath, to: &listing)
                    }
                    pos = end
                }
                return true
            }
            guard ok else { return nil }
        }
        return listing
    }

    private static func addFallbackEntry(_ path: String, to listing: inout Listing) {
        guard let (size, isDirectory) = entry(path) else {
            if errno != ENOENT { listing.isComplete = false }
            return
        }
        if isDirectory { listing.subdirs.append((path, size)) } else { listing.files.append(size) }
    }

    static func entry(_ path: String) -> (size: FileSize, isDirectory: Bool)? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        switch st.st_mode & S_IFMT {
        case S_IFDIR: return (FileSize(stat: st), true)
        case S_IFREG: return (file(path, stat: st), false)
        default: return (FileSize(stat: st), false)
        }
    }

    static func names(in dir: String, stopped: () -> Bool) -> [(name: String, isDirectory: Bool)]? {
        let fd = open(dir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return [] }
        guard let handle = fdopendir(fd) else {
            close(fd)
            return []
        }
        defer { closedir(handle) }
        var result: [(String, Bool)] = []
        while let entry = readdir(handle) {
            if result.count % 2048 == 2047, stopped() { return nil }
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: entry.pointee.d_name) { String(decoding: $0.prefix(length), as: UTF8.self) }
            if name == "." || name == ".." { continue }
            var type = Int32(entry.pointee.d_type)
            if type == DT_UNKNOWN {
                var st = stat()
                if fstatat(fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0, st.st_mode & S_IFMT == S_IFDIR { type = DT_DIR }
            }
            result.append((name, type == DT_DIR))
        }
        return result
    }

    private static func readDirectoryFallback(_ dir: String, stopped: () -> Bool) -> Listing? {
        var listing = Listing()
        guard let handle = opendir(dir) else {
            listing.isComplete = errno == ENOENT
            return listing
        }
        defer { closedir(handle) }
        let prefix = dir == "/" ? "/" : dir + "/"
        var visited = 0
        while true {
            errno = 0
            guard let entry = readdir(handle) else { break }
            visited += 1
            if visited % 2048 == 0, stopped() { return nil }
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: entry.pointee.d_name) { String(decoding: $0.prefix(length), as: UTF8.self) }
            if name == "." || name == ".." { continue }
            addFallbackEntry(prefix + name, to: &listing)
        }
        if errno != 0 { listing.isComplete = false }
        return listing
    }

    struct FileSize {
        var bytes: Int64
        var allocated: Int64
        var device: UInt64
        var inode: UInt64
        var links: UInt32
        var family: Family?
        var clones: UInt32 = 0
        var shared: Int64 = 0

        init(bytes: Int64, device: UInt64, inode: UInt64, links: UInt32) {
            self.bytes = bytes
            allocated = bytes
            self.device = device
            self.inode = inode
            self.links = links
        }

        init(stat: stat) {
            bytes = Int64(stat.st_blocks) * 512
            allocated = bytes
            device = UInt64(bitPattern: Int64(stat.st_dev))
            inode = UInt64(stat.st_ino)
            links = (stat.st_mode & S_IFMT) == S_IFDIR ? 1 : UInt32(stat.st_nlink)
        }
    }

    struct Family: Hashable {
        var device: UInt64
        var id: UInt64
    }

    struct Inode: Hashable {
        var device: UInt64
        var id: UInt64
    }

    struct Tally {
        var isReusable = true
        private struct Link {
            var file: FileSize
            var found: UInt32
        }

        private struct Clones {
            var found: UInt32 = 0
            var expected: UInt32
            var shared: Int64 = 0
        }

        private var bytes: Int64 = 0
        private var allocated: Int64 = 0
        private var links: [Inode: Link] = [:]
        private var families: [Family: Clones] = [:]

        mutating func add(_ file: FileSize) {
            guard file.links > 1 else { return count(file) }
            addLink(Link(file: file, found: 1), Inode(device: file.device, id: file.inode))
        }

        mutating func merge(_ other: Tally) {
            bytes += other.bytes
            allocated += other.allocated
            isReusable = isReusable && other.isReusable
            for (inode, link) in other.links { addLink(link, inode) }
            for (family, clones) in other.families { addClones(clones, family) }
        }

        var measurement: Measurement {
            var whole = self
            var partial = false
            for link in links.values {
                if link.found >= link.file.links {
                    whole.count(link.file)
                } else {
                    whole.allocated += link.file.allocated
                    partial = true
                }
            }
            for clones in whole.families.values {
                if clones.found >= clones.expected { whole.bytes += clones.shared } else { partial = true }
            }
            return Measurement(bytes: whole.bytes, allocated: whole.allocated, hasExternalSharedData: partial, isReusable: isReusable)
        }

        private mutating func count(_ file: FileSize) {
            bytes += file.bytes
            allocated += file.allocated
            guard let family = file.family, file.clones > 1, file.shared > 0 else { return }
            addClones(Clones(found: 1, expected: file.clones, shared: file.shared), family)
        }

        private mutating func addLink(_ link: Link, _ inode: Inode) {
            guard var known = links[inode] else { return links[inode] = link }
            known.found += link.found
            known.file.links = max(known.file.links, link.file.links)
            links[inode] = known
        }

        private mutating func addClones(_ clones: Clones, _ family: Family) {
            guard var known = families[family] else { return families[family] = clones }
            known.found += clones.found
            known.shared = max(known.shared, clones.shared)
            families[family] = known
        }
    }

    static func file(_ path: String, stat: stat) -> FileSize {
        var size = FileSize(stat: stat)
        var request = attrlist()
        request.bitmapcount = attrBitMapCount
        request.commonattr = commonRequested
        request.fileattr = fileRequested
        request.forkattr = privateSize | cloneID | cloneRefCount
        var buffer = [UInt8](repeating: 0, count: 128)
        let status = buffer.withUnsafeMutableBytes { raw in
            getattrlist(path, &request, raw.baseAddress, raw.count, options)
        }
        guard status == 0 else { return size }
        return buffer.withUnsafeBytes { raw -> FileSize in
            func u32(_ offset: Int) -> UInt32 { raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
            func u64(_ offset: Int) -> UInt64 { raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self) }
            guard Int(u32(0)) <= raw.count else { return size }
            let common = u32(4), file = u32(16), fork = u32(20)
            guard common & commonRequired == commonRequired, file & fileRequested == fileRequested else { return size }
            let values = 24
            let objectType = u32(values + 4)
            let flags = common & commonFlags != 0 ? u32(values + 8) : 0
            let fileID = u64(values + 12)
            let links = u32(values + 20)
            let allocated = Int64(bitPattern: u64(values + 24))
            let privateBytes = Int64(bitPattern: u64(values + 32))
            let family = u64(values + 40)
            let clones = u32(values + 48)
            guard objectType == regularFile, allocated >= 0 else { return size }
            size.inode = fileID
            size.links = max(links, 1)
            size.bytes = allocated
            size.allocated = allocated
            guard fork & privateSize != 0, flags & compressed == 0, privateBytes >= 0, privateBytes <= allocated else {
                return size
            }
            size.bytes = privateBytes
            if fork & cloneID != 0, fork & cloneRefCount != 0, clones > 1 {
                size.family = Family(device: size.device, id: family)
                size.clones = clones
                size.shared = allocated - privateBytes
            }
            return size
        }
    }
}

final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}
