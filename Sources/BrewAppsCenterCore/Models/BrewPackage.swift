import Foundation

/// Homebrew 管理的软件形态分类
public enum BrewPackageKind: String, Codable, Hashable, CaseIterable, Sendable {
    /// 标准 .app 应用包型 Cask（Artifact::App / Moved，支持跨盘双向无损迁移）
    case caskApp
    /// 纯命令行二进制型 Cask（仅 Artifact::Binary，无 .app，随 Caskroom 存放）
    case caskBinary
    /// 系统安装包型 Cask（Artifact::Pkg / Installer，写入系统级收据，锁定不可迁移）
    case caskPkg
    /// Formula 命令行工具与依赖库（存放于 Cellar）
    case formula

    public var shortLabel: String {
        switch self {
        case .caskApp: return "桌面应用"
        case .caskBinary: return "CLI Cask"
        case .caskPkg: return "PKG 安装包"
        case .formula: return "Formula"
        }
    }

    public var isCask: Bool {
        switch self {
        case .caskApp, .caskBinary, .caskPkg: return true
        case .formula: return false
        }
    }
}

/// 跨盘可迁移性状态与防呆说明
public enum PackageMigratability: Hashable, Codable, Sendable {
    /// 完全支持自由双向跨盘迁移
    case supported
    /// 支持迁移，但迁往外接硬盘时带稳定性提醒（如含开机自启、后台守护进程或菜单栏辅助工具）
    case supportedWithStabilityNote(String)
    /// 源或目标外接盘未连接，暂时离线不可操作
    case offlineVolume(String)
    /// 不可通过 appdir 跨盘迁移（附带技术原因）
    case locked(String)

    public var canMigrateNow: Bool {
        switch self {
        case .supported, .supportedWithStabilityNote:
            return true
        case .offlineVolume, .locked:
            return false
        }
    }

    public var stabilityWarningText: String? {
        if case let .supportedWithStabilityNote(note) = self {
            return note
        }
        return nil
    }

    public var lockReasonText: String? {
        switch self {
        case let .locked(reason), let .offlineVolume(reason):
            return reason
        default:
            return nil
        }
    }
}

/// Cask 路径固化健康状态（针对 WailBrew / CaskHub 更新串盘风险）
public enum CaskConfigHealth: Hashable, Codable, Sendable {
    /// 非 .app 型 Cask 或 Formula，无需 appdir 固化
    case notApplicable
    /// 已在 config.json 的 explicit.appdir 中显式锁定当前路径，更新 100% 安全
    case pinnedExplicit
    /// 危险：仅在 env.appdir 中记录（来自安装时的环境变量），通过 WailBrew 更新会丢失并串回系统盘！
    case driftRiskEnvOnly(envAppDir: String)
    /// 隐患：explicit 与 env 均为空（依赖默认 /Applications），若图形工具配置全局外接参数更新会串往外接盘
    case driftRiskImplicitDefault
    /// 异常：explicit.appdir 记录值与当前实际 .app 所在目录不一致
    case mismatch(recordedExplicit: String, actualAppDir: String)
    /// 异常：Caskroom 软链已损坏且外接盘处于挂载状态（目标包丢失）
    case brokenSymlink

    public var needsPinning: Bool {
        switch self {
        case .driftRiskEnvOnly, .driftRiskImplicitDefault, .mismatch:
            return true
        case .notApplicable, .pinnedExplicit, .brokenSymlink:
            return false
        }
    }

    public var badgeTitle: String {
        switch self {
        case .notApplicable: return "默认锁定"
        case .pinnedExplicit: return "路径已固化"
        case .driftRiskEnvOnly: return "易串盘 (仅环境变量)"
        case .driftRiskImplicitDefault: return "未显式固化"
        case .mismatch: return "配置路径偏差"
        case .brokenSymlink: return "目标应用缺失"
        }
    }

    public var detailExplanation: String {
        switch self {
        case .notApplicable:
            return "由 Homebrew 核心目录统一管理，不涉及 appdir 更新漂移。"
        case .pinnedExplicit:
            return "已在 .metadata/config.json 的 explicit.appdir 中显式锁定，使用 WailBrew / CaskHub 或终端更新均保持原硬盘不变。"
        case let .driftRiskEnvOnly(envDir):
            return "安装时仅通过环境变量记录了 \(envDir)，explicit 为空。Homebrew 升级合并配置时会丢弃 env，在 WailBrew 中更新会导致软件串回系统盘！建议一键固化。"
        case .driftRiskImplicitDefault:
            return "explicit.appdir 为空。若后续在终端或图形客户端开启了全局外接目录环境变量，更新时可能被意外迁移到外接盘。建议一键固化。"
        case let .mismatch(recorded, actual):
            return "config.json 记录为 \(recorded)，但实际应用位于 \(actual)，更新时位置会发生跳变，建议立即固化修复。"
        case .brokenSymlink:
            return "未在目标路径找到对应的 .app 应用包，可能已被手动移动或删除。"
        }
    }
}

/// 指向 .app 内部的衍生子制品符号链接（如 /opt/homebrew/bin/code、man 手册、补全脚本）
public struct SubSymlinkItem: Identifiable, Hashable, Codable, Sendable {
    public var id: String { linkPath }
    /// 位于 /opt/homebrew/{bin,share,etc}/ 下的符号链接路径
    public let linkPath: String
    /// 当前符号链接字面指向的目标路径
    public let targetPath: String
    /// 相对于所属 .app 包根目录的内部子路径（如 Contents/Resources/app/bin/code）
    public let relativeSubpathInApp: String
    /// 所属 .app 包名称（如 Visual Studio Code.app）
    public let ownerAppBundleName: String

    public init(
        linkPath: String,
        targetPath: String,
        relativeSubpathInApp: String,
        ownerAppBundleName: String
    ) {
        self.linkPath = linkPath
        self.targetPath = targetPath
        self.relativeSubpathInApp = relativeSubpathInApp
        self.ownerAppBundleName = ownerAppBundleName
    }
}

/// Cask 内单个 .app 制品信息（兼容单 Cask 含多个 .app 的套件情况）
public struct CaskAppBundleRecord: Hashable, Codable, Sendable {
    /// 应用包文件名（如 WailBrew.app）
    public let bundleName: String
    /// Caskroom 版本目录下的回指软链路径（如 /opt/homebrew/Caskroom/wailbrew/0.15.1/WailBrew.app）
    public let caskroomSymlinkPath: String
    /// 配置层目标路径（如 /Applications/SSD-Apps/WailBrew.app）
    public let configuredTargetPath: String
    /// 穿透软链后的真实物理路径（如 /Volumes/SSD/Applications/WailBrew.app）
    public let resolvedPhysicalPath: String
    /// CFBundleIdentifier（若在线可读 Info.plist）
    public let bundleIdentifier: String?

    public init(
        bundleName: String,
        caskroomSymlinkPath: String,
        configuredTargetPath: String,
        resolvedPhysicalPath: String,
        bundleIdentifier: String?
    ) {
        self.bundleName = bundleName
        self.caskroomSymlinkPath = caskroomSymlinkPath
        self.configuredTargetPath = configuredTargetPath
        self.resolvedPhysicalPath = resolvedPhysicalPath
        self.bundleIdentifier = bundleIdentifier
    }
}

/// 统一的 Homebrew 软件包实体
public struct BrewPackage: Identifiable, Hashable, Sendable {
    public let id: String
    public let token: String
    public var displayName: String
    public var summaryDescription: String?
    public let kind: BrewPackageKind
    public let brewPrefix: String
    public let installedVersion: String
    public let installedTime: Date?
    public let installedOnRequest: Bool
    public let tapName: String?

    /// 逻辑主路径（如 /Applications/SSD-Apps/WailBrew.app 或 /opt/homebrew/Cellar/node/26.13.1_2）
    public var primaryConfiguredPath: String
    /// 穿透软链后的真实物理路径
    public var resolvedPhysicalPath: String
    /// 软链解析跳数路径链（用于详情抽屉直观展示软链穿透关系）
    public var symlinkHops: [String]

    /// 所属物理磁盘卷 ID 与名称快照
    public var volumeID: String
    public var volumeName: String
    public var isInternalVolume: Bool
    public var isVolumeMounted: Bool

    /// 所属逻辑安装库 ID 与配置目录路径
    public var libraryID: String
    public var configuredAppDir: String?

    /// 用于加载图标的本地文件路径（仅主线程 AppIconCache 使用）
    public var iconSourcePath: String?

    /// 磁盘占用空间（字节，nil 表示正在后台异步统计中）
    public var diskSizeBytes: Int64?
    /// Caskroom 辅助/残留文件占用空间（位于系统盘 Caskroom 内非软链部分）
    public var caskroomAuxBytes: Int64?

    /// Cask 专属元数据与迁移关联项
    public var containerDirectoryPath: String
    public var metadataConfigPath: String?
    public var installReceiptPath: String?
    public var installedCaskfilePath: String?
    public var appBundles: [CaskAppBundleRecord]
    public var subSymlinks: [SubSymlinkItem]
    public var configHealth: CaskConfigHealth
    public var migratability: PackageMigratability

    public init(
        id: String,
        token: String,
        displayName: String,
        summaryDescription: String? = nil,
        kind: BrewPackageKind,
        brewPrefix: String,
        installedVersion: String,
        installedTime: Date? = nil,
        installedOnRequest: Bool = true,
        tapName: String? = nil,
        primaryConfiguredPath: String,
        resolvedPhysicalPath: String,
        symlinkHops: [String] = [],
        volumeID: String,
        volumeName: String,
        isInternalVolume: Bool,
        isVolumeMounted: Bool,
        libraryID: String,
        configuredAppDir: String? = nil,
        iconSourcePath: String? = nil,
        diskSizeBytes: Int64? = nil,
        caskroomAuxBytes: Int64? = nil,
        containerDirectoryPath: String,
        metadataConfigPath: String? = nil,
        installReceiptPath: String? = nil,
        installedCaskfilePath: String? = nil,
        appBundles: [CaskAppBundleRecord] = [],
        subSymlinks: [SubSymlinkItem] = [],
        configHealth: CaskConfigHealth = .notApplicable,
        migratability: PackageMigratability
    ) {
        self.id = id
        self.token = token
        self.displayName = displayName
        self.summaryDescription = summaryDescription
        self.kind = kind
        self.brewPrefix = brewPrefix
        self.installedVersion = installedVersion
        self.installedTime = installedTime
        self.installedOnRequest = installedOnRequest
        self.tapName = tapName
        self.primaryConfiguredPath = primaryConfiguredPath
        self.resolvedPhysicalPath = resolvedPhysicalPath
        self.symlinkHops = symlinkHops
        self.volumeID = volumeID
        self.volumeName = volumeName
        self.isInternalVolume = isInternalVolume
        self.isVolumeMounted = isVolumeMounted
        self.libraryID = libraryID
        self.configuredAppDir = configuredAppDir
        self.iconSourcePath = iconSourcePath
        self.diskSizeBytes = diskSizeBytes
        self.caskroomAuxBytes = caskroomAuxBytes
        self.containerDirectoryPath = containerDirectoryPath
        self.metadataConfigPath = metadataConfigPath
        self.installReceiptPath = installReceiptPath
        self.installedCaskfilePath = installedCaskfilePath
        self.appBundles = appBundles
        self.subSymlinks = subSymlinks
        self.configHealth = configHealth
        self.migratability = migratability
    }
}
