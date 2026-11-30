import AppKit
import Foundation

/// 已知外接卷的持久化快照（用于在拔出外接硬盘时仍能还原卷名称与历史总容量）
public struct KnownExternalVolumeRecord: Codable, Hashable, Sendable {
    public var mountPoint: String
    public var name: String
    public var volumeUUID: String?
    public var fileSystemType: String?
    public var totalBytes: Int64
    public var lastSeenAt: Date

    public init(
        mountPoint: String,
        name: String,
        volumeUUID: String?,
        fileSystemType: String?,
        totalBytes: Int64,
        lastSeenAt: Date = Date()
    ) {
        self.mountPoint = mountPoint
        self.name = name
        self.volumeUUID = volumeUUID
        self.fileSystemType = fileSystemType
        self.totalBytes = totalBytes
        self.lastSeenAt = lastSeenAt
    }
}

public struct VolumeSnapshotResult: Sendable {
    public let mountedVolumes: [StorageVolume]
    public let knownExternalRecords: [String: KnownExternalVolumeRecord]

    public init(
        mountedVolumes: [StorageVolume],
        knownExternalRecords: [String: KnownExternalVolumeRecord]
    ) {
        self.mountedVolumes = mountedVolumes
        self.knownExternalRecords = knownExternalRecords
    }
}

/// 磁盘卷枚举、APFS 主数据卷合并与离线外接卷归属服务
public struct VolumeMonitorService: Sendable {
    public let storageDirectoryURL: URL

    public init(storageDirectoryURL: URL? = nil) {
        if let storageDirectoryURL {
            self.storageDirectoryURL = storageDirectoryURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
            self.storageDirectoryURL = appSupport.appendingPathComponent("BrewAppsCenter", isDirectory: true)
        }
    }

    private var knownVolumesFileURL: URL {
        storageDirectoryURL.appendingPathComponent("known_external_volumes.json")
    }

    /// 扫描当前挂载的所有有效物理磁盘卷（自动合并 macOS `/` 与 `/System/Volumes/Data` 为单一内置系统盘）
    public func discoverMountedVolumes() -> VolumeSnapshotResult {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [
            .volumeNameKey,
            .volumeUUIDStringKey,
            .volumeIsInternalKey,
            .volumeIsLocalKey,
            .volumeIsReadOnlyKey,
            .volumeLocalizedFormatDescriptionKey,
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey
        ]

        let urls = fm.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? [URL(fileURLWithPath: "/")]

        // 读取系统根盘与数据盘信息
        let rootValues = try? URL(fileURLWithPath: "/").resourceValues(forKeys: Set(keys))
        let dataURL = URL(fileURLWithPath: "/System/Volumes/Data")
        let dataValues = try? dataURL.resourceValues(forKeys: Set(keys))

        let rootName = rootValues?.volumeName ?? "Macintosh HD"
        let totalSysBytes = Int64(dataValues?.volumeTotalCapacity ?? rootValues?.volumeTotalCapacity ?? 0)
        let availSysImportant = dataValues?.volumeAvailableCapacityForImportantUsage
            ?? rootValues?.volumeAvailableCapacityForImportantUsage
        let availSysFallback = Int64(dataValues?.volumeAvailableCapacity ?? rootValues?.volumeAvailableCapacity ?? 0)
        let availSysBytes = availSysImportant ?? availSysFallback

        let internalVolume = StorageVolume(
            id: StorageVolume.internalSystemID,
            name: rootName,
            mountPoint: "/",
            volumeUUID: dataValues?.volumeUUIDString ?? rootValues?.volumeUUIDString,
            isInternal: true,
            isMounted: true,
            fileSystemType: dataValues?.volumeLocalizedFormatDescription ?? rootValues?.volumeLocalizedFormatDescription,
            totalBytes: totalSysBytes,
            availableBytes: availSysBytes,
            brewAllocatedBytes: 0
        )

        var externalVolumes: [StorageVolume] = []
        var knownRecords = loadKnownExternalRecords()
        var recordsChanged = false

        for url in urls {
            let mountPath = SymlinkResolver.normalizeLexicalPath(url.path)
            if mountPath == "/" || mountPath.hasPrefix("/System/Volumes/") || mountPath.hasPrefix("/private/") {
                continue
            }
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            if values.volumeIsLocal == false {
                continue
            }
            // 跳过只读挂载的临时 DMG 镜像卷（除非是真实外接存储设备）
            if values.volumeIsReadOnly == true && mountPath.hasPrefix("/Volumes/") {
                continue
            }

            let isInternal = values.volumeIsInternal ?? false
            // 若是内置的额外分区或外接 SSD 均位于 /Volumes/ 下展示为独立可选卷
            let volName = values.volumeName ?? (mountPath as NSString).lastPathComponent
            let uuid = values.volumeUUIDString
            let total = Int64(values.volumeTotalCapacity ?? 0)
            let avail = values.volumeAvailableCapacityForImportantUsage ?? Int64(values.volumeAvailableCapacity ?? 0)
            let fsDesc = values.volumeLocalizedFormatDescription
            let volID = uuid.map { "vol-uuid:\($0)" } ?? "vol-mount:\(mountPath)"

            let volume = StorageVolume(
                id: volID,
                name: volName,
                mountPoint: mountPath,
                volumeUUID: uuid,
                isInternal: isInternal,
                isMounted: true,
                fileSystemType: fsDesc,
                totalBytes: total,
                availableBytes: avail,
                brewAllocatedBytes: 0
            )
            externalVolumes.append(volume)

            if !isInternal {
                knownRecords[mountPath] = KnownExternalVolumeRecord(
                    mountPoint: mountPath,
                    name: volName,
                    volumeUUID: uuid,
                    fileSystemType: fsDesc,
                    totalBytes: total,
                    lastSeenAt: Date()
                )
                recordsChanged = true
            }
        }

        if recordsChanged {
            saveKnownExternalRecords(knownRecords)
        }

        externalVolumes.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return VolumeSnapshotResult(
            mountedVolumes: [internalVolume] + externalVolumes,
            knownExternalRecords: knownRecords
        )
    }

    /// 根据穿透软链后的最终路径判定所属物理磁盘卷；若指向未挂载的 `/Volumes/<Name>/...` 则自动合成离线外接卷
    public static func attributeVolume(
        forResolvedPath resolvedPath: String,
        mountedVolumes: [StorageVolume],
        knownExternalRecords: [String: KnownExternalVolumeRecord]
    ) -> (volume: StorageVolume, synthesizedOfflineVolume: StorageVolume?) {
        let normalized = SymlinkResolver.normalizeLexicalPath(resolvedPath)

        // 1. 优先按最长挂载点前缀匹配非根挂载卷（如 /Volumes/SSD）
        let nonRootMounted = mountedVolumes
            .filter { $0.mountPoint != "/" }
            .sorted { $0.mountPoint.count > $1.mountPoint.count }

        for vol in nonRootMounted {
            if normalized == vol.mountPoint || normalized.hasPrefix(vol.mountPoint + "/") {
                return (vol, nil)
            }
        }

        // 2. 检查是否落在 /Volumes/<UnmountedName>/...（即外接硬盘已拔出离线）
        if normalized.hasPrefix("/Volumes/") {
            let comps = normalized.split(separator: "/", omittingEmptySubsequences: true)
            if comps.count >= 2 && comps[0] == "Volumes" {
                let volFolder = String(comps[1])
                let mountPoint = "/Volumes/\(volFolder)"
                let record = knownExternalRecords[mountPoint]
                let volID = record?.volumeUUID.map { "vol-uuid:\($0)" } ?? "offline-mount:\(mountPoint)"
                let offlineVol = StorageVolume(
                    id: volID,
                    name: record?.name ?? volFolder,
                    mountPoint: mountPoint,
                    volumeUUID: record?.volumeUUID,
                    isInternal: false,
                    isMounted: false,
                    fileSystemType: record?.fileSystemType,
                    totalBytes: record?.totalBytes ?? 0,
                    availableBytes: 0,
                    brewAllocatedBytes: 0
                )
                return (offlineVol, offlineVol)
            }
        }

        // 3. 其余归入内置系统盘（包括 /Applications、/opt/homebrew、/Users/...、/System/Volumes/Data/...）
        let fallbackInternal = mountedVolumes.first(where: { $0.id == StorageVolume.internalSystemID })
            ?? StorageVolume(
                id: StorageVolume.internalSystemID,
                name: "Macintosh HD",
                mountPoint: "/",
                isInternal: true,
                isMounted: true
            )
        return (fallbackInternal, nil)
    }

    public func loadKnownExternalRecords() -> [String: KnownExternalVolumeRecord] {
        guard let data = try? Data(contentsOf: knownVolumesFileURL),
              let decoded = try? JSONDecoder().decode([String: KnownExternalVolumeRecord].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private func saveKnownExternalRecords(_ records: [String: KnownExternalVolumeRecord]) {
        do {
            try FileManager.default.createDirectory(at: storageDirectoryURL, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(records)
            try data.write(to: knownVolumesFileURL, options: .atomic)
        } catch {
            // 忽略非关键缓存写入错误
        }
    }
}

/// 监听 macOS 外接硬盘热插拔与重命名事件的实时观察器
@MainActor
public final class VolumeMountObserver {
    private let listenerTasks: [Task<Void, Never>]

    public init(onVolumeChange: @escaping @Sendable @MainActor () -> Void) {
        let names: [NSNotification.Name] = [
            NSWorkspace.didMountNotification,
            NSWorkspace.didUnmountNotification,
            NSWorkspace.didRenameVolumeNotification
        ]
        self.listenerTasks = names.map { name in
            Task { @MainActor in
                for await _ in NSWorkspace.shared.notificationCenter.notifications(named: name) {
                    onVolumeChange()
                }
            }
        }
    }

    deinit {
        for task in listenerTasks {
            task.cancel()
        }
    }
}
