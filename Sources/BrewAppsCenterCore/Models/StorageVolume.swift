import Foundation

/// 物理磁盘卷（统一内置 APFS 系统盘与各外接硬盘卷，支持在线与拔盘离线状态）
public struct StorageVolume: Identifiable, Hashable, Codable, Sendable {
    public static let internalSystemID = "internal-system-volume"

    public let id: String
    public var name: String
    public var mountPoint: String
    public var volumeUUID: String?
    public var isInternal: Bool
    public var isMounted: Bool
    public var fileSystemType: String?
    public var totalBytes: Int64
    public var availableBytes: Int64
    public var brewAllocatedBytes: Int64

    public init(
        id: String,
        name: String,
        mountPoint: String,
        volumeUUID: String? = nil,
        isInternal: Bool,
        isMounted: Bool,
        fileSystemType: String? = nil,
        totalBytes: Int64 = 0,
        availableBytes: Int64 = 0,
        brewAllocatedBytes: Int64 = 0
    ) {
        self.id = id
        self.name = name
        self.mountPoint = mountPoint
        self.volumeUUID = volumeUUID
        self.isInternal = isInternal
        self.isMounted = isMounted
        self.fileSystemType = fileSystemType
        self.totalBytes = totalBytes
        self.availableBytes = availableBytes
        self.brewAllocatedBytes = brewAllocatedBytes
    }

    public var usedBytes: Int64 {
        max(0, totalBytes - availableBytes)
    }

    public var usedFraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1.0, max(0.0, Double(usedBytes) / Double(totalBytes)))
    }

    public var brewFractionOfTotal: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1.0, max(0.0, Double(brewAllocatedBytes) / Double(totalBytes)))
    }

    public var roleLabel: String {
        if isInternal {
            return "内置系统盘"
        }
        return isMounted ? "外接硬盘" : "外接硬盘 · 未连接"
    }
}
