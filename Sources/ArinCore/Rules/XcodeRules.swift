import Foundation

struct DerivedDataRule: Rule {
    let id = "xcode.derived-data"
    let name = "Xcode DerivedData"
    let activeWindow: TimeInterval = 3 * 3600

    func discover(_ ctx: ScanContext) async throws -> [Candidate] {
        let root = ctx.path("Library/Developer/Xcode/DerivedData")
        let entries = FileInfo.children(root)
        guard !entries.isEmpty else { return [] }
        let sizes = await Size.allocated(entries)
        let checked = await concurrentMap(entries, limit: 4) { [activeWindow] entry in
            (entry, await GitSafety.repositoryRefusal(in: entry), await FileInfo.hasRecentWrites(entry, within: activeWindow))
        }
        var orphaned: [String] = []
        var stale: [String] = []
        var recent: [String] = []
        var holdingWork: [(path: String, reason: String)] = []
        for (entry, refusal, written) in checked {
            if let refusal {
                holdingWork.append((entry, refusal))
                continue
            }
            if Self.workspaceIsGone(entry), !ctx.state.isBusy(entry) {
                orphaned.append(entry)
                continue
            }
            if written || ctx.state.isBusy(entry) { recent.append(entry) } else { stale.append(entry) }
        }
        var result: [Candidate] = []
        if !orphaned.isEmpty {
            result.append(Candidate(
                ruleID: id,
                key: "orphaned",
                title: "Xcode DerivedData for deleted projects (\(orphaned.count))",
                detail: "Build output whose project or workspace no longer exists, often a removed worktree. Nothing will build into it again.",
                category: .xcode,
                level: .quick,
                risk: .safe,
                bytes: orphaned.reduce(0) { $0 + (sizes[$1] ?? 0) },
                paths: orphaned,
                action: .delete(orphaned),
                lastModified: orphaned.compactMap(FileInfo.modified).max(),
                blockingProcesses: []
            ))
        }
        if !stale.isEmpty {
            result.append(Candidate(
                ruleID: id,
                key: "stale",
                title: "Xcode DerivedData (\(stale.count) idle builds)",
                detail: "Build output and indexes not touched in the last 3 hours. Each project rebuilds from scratch next time.",
                category: .xcode,
                level: .quick,
                risk: .safe,
                bytes: stale.reduce(0) { $0 + (sizes[$1] ?? 0) },
                paths: stale,
                action: .delete(stale),
                lastModified: stale.compactMap(FileInfo.modified).max(),
                blockingProcesses: [],
                minIdleSeconds: activeWindow
            ))
        }
        if !recent.isEmpty {
            result.append(Candidate(
                ruleID: id,
                key: "recent",
                title: "Xcode DerivedData (\(recent.count) recent builds)",
                detail: "Built within the last 3 hours, likely by active work. Deleting forces a full rebuild.",
                category: .xcode,
                level: .standard,
                risk: .review,
                bytes: recent.reduce(0) { $0 + (sizes[$1] ?? 0) },
                paths: recent,
                action: .delete(recent),
                lastModified: recent.compactMap(FileInfo.modified).max(),
                blockers: ctx.state.blockers(paths: recent, processes: ["xcodebuild"], minIdle: nil),
                blockingProcesses: ["xcodebuild"],
                reviewGroup: .recentBuilds
            ))
        }
        if !holdingWork.isEmpty {
            let paths = holdingWork.map(\.path)
            result.append(Candidate(
                ruleID: id,
                key: "git-work",
                title: "Xcode DerivedData holding git work (\(paths.count))",
                detail: "Build output with a package checkout or repository that may hold changes nothing else has.",
                category: .xcode,
                level: .deep,
                risk: .review,
                bytes: paths.reduce(0) { $0 + (sizes[$1] ?? 0) },
                paths: paths,
                action: .delete(paths),
                lastModified: paths.compactMap(FileInfo.modified).max(),
                blockers: holdingWork.map { "not cleaned: \(($0.path as NSString).lastPathComponent) \($0.reason)" },
                blockingProcesses: ["xcodebuild"]
            ))
        }
        return result
    }
}

extension DerivedDataRule {
    static func workspaceIsGone(_ folder: String) -> Bool {
        guard let data = FileManager.default.contents(atPath: (folder as NSString).appendingPathComponent("info.plist")),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let workspace = plist["WorkspacePath"] as? String, workspace.hasPrefix("/")
        else { return false }
        let components = workspace.split(separator: "/")
        if components.first == "Volumes", components.count > 1, !FileInfo.isDirectory("/Volumes/\(components[1])") {
            return false
        }
        var info = stat()
        return lstat(workspace, &info) != 0 && errno == ENOENT
    }
}

struct SimDevice: Decodable {
    var udid: String
    var name: String
    var state: String
    var isAvailable: Bool
    var dataPath: String?
    var lastUsedAt: String?
}

struct SimDeviceList: Decodable {
    var devices: [String: [SimDevice]]
}

enum Simctl {
    static func devices() async -> [(runtime: String, device: SimDevice)] {
        guard Shell.which("xcrun") != nil else { return [] }
        let result = await Shell.run("xcrun", ["simctl", "list", "devices", "-j"], timeout: 30)
        guard result.ok, let list = try? JSONDecoder().decode(SimDeviceList.self, from: Data(result.stdout.utf8)) else {
            return []
        }
        return list.devices.flatMap { runtime, devices in devices.map { (runtime, $0) } }
    }

    static func runtimeName(_ identifier: String) -> String {
        let tail = identifier.components(separatedBy: "SimRuntime.").last ?? identifier
        let parts = tail.split(separator: "-")
        guard let platform = parts.first else { return tail }
        return "\(platform) \(parts.dropFirst().joined(separator: "."))"
    }
}

struct SimulatorRule: Rule {
    let id = "xcode.simulators"
    let name = "Simulators"
    static let duplicateID = "xcode.simulators:ci-duplicates"

    static func duplicates(
        in devices: [(runtime: String, device: SimDevice)], state: SystemState
    ) -> [(id: String, path: String)] {
        let ci = devices.filter { $0.device.isAvailable && $0.device.name == "CI iPhone" }
        var result: [(id: String, path: String)] = []
        for group in Dictionary(grouping: ci, by: \.runtime).values where group.count > 1 {
            let idle = group.map(\.device).filter { device in
                guard device.state == "Shutdown", UUID(uuidString: device.udid) != nil,
                      let data = device.dataPath, data.hasSuffix("/\(device.udid)/data") else { return false }
                return !state.isBusy((data as NSString).deletingLastPathComponent)
            }
            let keep = idle.count == group.count ? idle.max {
                ($0.lastUsedAt ?? "", $0.udid) < ($1.lastUsedAt ?? "", $1.udid)
            }?.udid : nil
            for device in idle where device.udid != keep {
                guard let path = device.dataPath else { continue }
                result.append((device.udid, (path as NSString).deletingLastPathComponent))
            }
        }
        return result.sorted { $0.id < $1.id }
    }

    static func refusal(_ command: CommandSpec, candidate: Candidate, state: SystemState) async -> String? {
        let args = command.arguments
        if args.starts(with: ["simctl", "erase"]) {
            let devices = await Simctl.devices()
            guard let device = devices.first(where: { $0.device.udid == args.last })?.device,
                  device.state == "Shutdown", device.isAvailable,
                  let data = device.dataPath, candidate.paths == [data]
            else { return "Simulator is running or changed since the scan." }
        } else if args == ["simctl", "delete", "unavailable"] {
            let unavailable = await Simctl.devices().filter { !$0.device.isAvailable }
            let paths = unavailable.compactMap { $0.device.dataPath.map { ($0 as NSString).deletingLastPathComponent } }
            guard !paths.isEmpty, paths.count == unavailable.count, Set(paths) == Set(candidate.paths),
                  unavailable.allSatisfy({ $0.device.state == "Shutdown" })
            else { return "Unavailable simulators changed since the scan. Scan again." }
        } else if args.starts(with: ["simctl", "delete"]) {
            let ids = Array(args.dropFirst(2))
            let current = duplicates(in: await Simctl.devices(), state: state)
            guard candidate.id == duplicateID, ids.count == candidate.paths.count,
                  zip(ids, candidate.paths).allSatisfy({ id, path in current.contains { $0.id == id && $0.path == path } })
            else { return "CI simulators changed or are in use. Scan again." }
        }
        return nil
    }

    func discover(_ ctx: ScanContext) async throws -> [Candidate] {
        let all = await Simctl.devices()
        guard !all.isEmpty else { return [] }
        var result: [Candidate] = []

        let unavailable = all.filter { !$0.device.isAvailable }
        let unavailableDirs = unavailable.compactMap { $0.device.dataPath.map { ($0 as NSString).deletingLastPathComponent } }
        if !unavailable.isEmpty {
            let bytes = await Size.total(unavailableDirs)
            result.append(Candidate(
                ruleID: id,
                key: "unavailable",
                title: "Unavailable simulators (\(unavailable.count))",
                detail: "Simulators for runtimes that are no longer installed. They can't boot, but their data stays on disk. Worth repeating after every Xcode upgrade.",
                category: .xcode,
                level: .quick,
                risk: .safe,
                bytes: bytes,
                paths: unavailableDirs,
                action: .commands([CommandSpec("xcrun", ["simctl", "delete", "unavailable"])])
            ))
        }

        let duplicates = Self.duplicates(in: all, state: ctx.state)
        let ids = duplicates.map(\.id)
        let paths = duplicates.map(\.path)
        if !ids.isEmpty {
            result.append(Candidate(
                ruleID: id,
                key: "ci-duplicates",
                title: "Delete duplicate CI iPhone simulators (\(ids.count))",
                detail: "Removes shut-down devices named CI iPhone and their app data. Keeps devices in use and at least one per runtime.",
                category: .xcode,
                level: .deep,
                risk: .review,
                bytes: await Size.total(paths),
                paths: paths,
                action: .commands([CommandSpec("xcrun", ["simctl", "delete"] + ids)]),
                reviewGroup: .ciSimulators
            ))
        }

        let grouped = Set(ids)
        let available = all.filter { $0.device.isAvailable && !grouped.contains($0.device.udid) }
        let dataPaths = available.compactMap(\.device.dataPath)
        let sizes = await Size.allocated(dataPaths)
        for (runtime, device) in available {
            guard let dataPath = device.dataPath, let bytes = sizes[dataPath], bytes > 50 * 1024 * 1024 else { continue }
            let booted = device.state != "Shutdown"
            result.append(Candidate(
                ruleID: id,
                key: device.udid,
                title: "Simulator data: \(device.name) (\(Simctl.runtimeName(runtime)))",
                detail: "Erasing resets the simulator to factory state: installed apps and their data are removed, the device itself stays.",
                category: .xcode,
                level: .deep,
                risk: .review,
                bytes: bytes,
                paths: [dataPath],
                action: .commands([CommandSpec("xcrun", ["simctl", "erase", device.udid])]),
                lastModified: FileInfo.modified(dataPath),
                blockers: booted ? ["simulator is booted"] : []
            ))
        }
        return result
    }
}

struct SimRuntime: Decodable {
    var identifier: String
    var version: String?
    var build: String?
    var platformIdentifier: String?
    var deletable: Bool?
    var sizeBytes: Int64?
    var lastUsedAt: String?
    var state: String?
}

struct SimulatorRuntimeRule: Rule {
    let id = "xcode.sim-runtimes"
    let name = "Simulator runtimes"

    func discover(_ ctx: ScanContext) async throws -> [Candidate] {
        guard Shell.which("xcrun") != nil else { return [] }
        let result = await Shell.run("xcrun", ["simctl", "runtime", "list", "-j"], timeout: 30)
        guard result.ok,
              let runtimes = try? JSONDecoder().decode([String: SimRuntime].self, from: Data(result.stdout.utf8))
        else { return [] }

        let byPlatform = Dictionary(grouping: runtimes.values) { $0.platformIdentifier ?? "unknown" }
        var candidates: [Candidate] = []
        for (_, group) in byPlatform {
            let sorted = group.sorted { Self.isNewer($0, than: $1) }
            for runtime in sorted.dropFirst() where runtime.deletable ?? false {
                let label = "\(Self.platformName(runtime.platformIdentifier)) \(runtime.version ?? "") (\(runtime.build ?? "?"))"
                candidates.append(Candidate(
                    ruleID: id,
                    key: runtime.identifier,
                    title: "Simulator runtime: \(label)",
                    detail: "An older or duplicate runtime; a newer one for this platform is installed. Removed with `simctl runtime delete`. The disk image can stay mounted until the next reboot, so the space may only come back then.",
                    category: .xcode,
                    level: .deep,
                    risk: .review,
                    bytes: runtime.sizeBytes ?? 0,
                    paths: [],
                    action: .commands([CommandSpec("xcrun", ["simctl", "runtime", "delete", runtime.identifier])]),
                    blockingProcesses: ["Simulator"]
                ))
            }
        }
        return candidates
    }

    static func platformName(_ id: String?) -> String {
        switch id {
        case "com.apple.platform.iphonesimulator": "iOS"
        case "com.apple.platform.watchsimulator": "watchOS"
        case "com.apple.platform.appletvsimulator": "tvOS"
        case "com.apple.platform.xrsimulator": "visionOS"
        default: id ?? "Unknown"
        }
    }

    static func isNewer(_ a: SimRuntime, than b: SimRuntime) -> Bool {
        let va = (a.version ?? "").split(separator: ".").compactMap { Int($0) }
        let vb = (b.version ?? "").split(separator: ".").compactMap { Int($0) }
        if va != vb { return va.lexicographicallyPrecedes(vb) == false }
        let betaA = a.build?.last?.isLetter ?? false
        let betaB = b.build?.last?.isLetter ?? false
        if betaA != betaB { return !betaA }
        return (a.lastUsedAt ?? "") > (b.lastUsedAt ?? "")
    }
}
