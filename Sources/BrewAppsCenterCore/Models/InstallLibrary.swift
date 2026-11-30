import Foundation

/// 安装库类型
public enum InstallLibraryKind: String, Codable, Hashable, Sendable {
    /// Cask .app 应用安装目录（如 /Applications、/Applications/SSD-Apps、/Volumes/SSD/Applications）
    case caskAppDir
    /// Homebrew Caskroom 核心存储库（存放二进制型 Cask、PKG 存档与元数据）
    case brewCaskroom
    /// Homebrew Cellar 核心存储库（存放 Formula 命令行工具与依赖库）
    case brewCellar

    public var displayTitle: String {
        switch self {
        case .caskAppDir: return "Cask 应用库"
        case .brewCaskroom: return "Brew Caskroom 库"
        case .brewCellar: return "Brew Cellar 依赖库"
        }
    }
}

/// 逻辑安装库实体（映射具体的安装目录与实际所属物理磁盘）
public struct InstallLibrary: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public var displayName: String
    /// 写入 Homebrew config.json 的逻辑配置路径（如 /Applications/SSD-Apps 或 /Applications）
    public var configuredPath: String
    /// 穿透软链后的真实物理目录路径（如 /Volumes/SSD/Applications）
    public var resolvedPhysicalPath: String
    /// 所属物理磁盘卷 ID（对应 StorageVolume.id）
    public var volumeID: String
    public var kind: InstallLibraryKind
    /// 是否通过软链桥接（configuredPath != resolvedPhysicalPath）
    public var isSymlinkBridge: Bool
    /// 所属磁盘当前是否已挂载
    public var isVolumeMounted: Bool
    /// 是否为用户手动登记/固定的自定义外接安装库
    public var isUserRegistered: Bool

    public init(
        id: String,
        displayName: String,
        configuredPath: String,
        resolvedPhysicalPath: String,
        volumeID: String,
        kind: InstallLibraryKind,
        isSymlinkBridge: Bool,
        isVolumeMounted: Bool,
        isUserRegistered: Bool = false
    ) {
        self.id = id
        self.displayName = displayName
        self.configuredPath = configuredPath
        self.resolvedPhysicalPath = resolvedPhysicalPath
        self.volumeID = volumeID
        self.kind = kind
        self.isSymlinkBridge = isSymlinkBridge
        self.isVolumeMounted = isVolumeMounted
        self.isUserRegistered = isUserRegistered
    }

    /// 是否可作为标准 Cask 应用跨盘迁移的目标库
    public var canAcceptCaskAppMigration: Bool {
        kind == .caskAppDir && isVolumeMounted
    }
}

/// 用户持久化的自定义外接安装库配置
public struct SavedLibraryConfig: Codable, Hashable, Sendable {
    public var displayName: String
    public var configuredPath: String
    public var physicalTargetPath: String
    public var usesSymlinkBridge: Bool

    public init(
        displayName: String,
        configuredPath: String,
        physicalTargetPath: String,
        usesSymlinkBridge: Bool
    ) {
        self.displayName = displayName
        self.configuredPath = configuredPath
        self.physicalTargetPath = physicalTargetPath
        self.usesSymlinkBridge = usesSymlinkBridge
    }
}
