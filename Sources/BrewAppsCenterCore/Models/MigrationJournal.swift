import Foundation

/// 8 步原子迁移状态机阶段
public enum MigrationPhase: String, Codable, Hashable, Sendable {
    case queued = "排队等待中"
    case prechecking = "1/8 环境与运行态预检"
    case writingJournal = "2/8 写入崩溃保护事务日志"
    case cloningBundle = "3/8 无损克隆应用包 (ditto)"
    case verifyingSignature = "4/8 校验代码签名并上架"
    case rewritingBrewMetadata = "5/8 同步改写 Brew 元数据与软链"
    case verifyingBrewCLI = "6/8 执行 Brew 官方路径校验"
    case cleaningSource = "7/8 清理源硬盘旧应用包"
    case refreshingSystem = "8/8 刷新系统注册表与 Dock"
    case completed = "迁移完成"
    case rollingBack = "异常自动回滚中"
    case rolledBackSafe = "已安全回滚（源应用完好）"
    case failed = "失败"

    public var stepProgress: Double {
        switch self {
        case .queued: return 0.0
        case .prechecking: return 0.12
        case .writingJournal: return 0.22
        case .cloningBundle: return 0.45
        case .verifyingSignature: return 0.60
        case .rewritingBrewMetadata: return 0.72
        case .verifyingBrewCLI: return 0.84
        case .cleaningSource: return 0.93
        case .refreshingSystem: return 0.98
        case .completed: return 1.0
        case .rollingBack: return 0.5
        case .rolledBackSafe, .failed: return 1.0
        }
    }

    public var isTerminal: Bool {
        switch self {
        case .completed, .rolledBackSafe, .failed:
            return true
        default:
            return false
        }
    }
}

/// 单个符号链接的回滚快照
public struct SymlinkSnapshot: Codable, Hashable, Sendable {
    public let linkPath: String
    public let originalTargetPath: String

    public init(linkPath: String, originalTargetPath: String) {
        self.linkPath = linkPath
        self.originalTargetPath = originalTargetPath
    }
}

/// 单个 .app 迁移前后路径映射
public struct BundleMigrationMapping: Codable, Hashable, Sendable {
    public let bundleName: String
    public let bundleIdentifier: String?
    public let caskroomSymlinkPath: String
    public let sourceConfiguredPath: String
    public let sourcePhysicalPath: String
    public let targetConfiguredPath: String
    public let targetPhysicalPath: String
    public let stagingPhysicalPath: String

    public init(
        bundleName: String,
        bundleIdentifier: String?,
        caskroomSymlinkPath: String,
        sourceConfiguredPath: String,
        sourcePhysicalPath: String,
        targetConfiguredPath: String,
        targetPhysicalPath: String,
        stagingPhysicalPath: String
    ) {
        self.bundleName = bundleName
        self.bundleIdentifier = bundleIdentifier
        self.caskroomSymlinkPath = caskroomSymlinkPath
        self.sourceConfiguredPath = sourceConfiguredPath
        self.sourcePhysicalPath = sourcePhysicalPath
        self.targetConfiguredPath = targetConfiguredPath
        self.targetPhysicalPath = targetPhysicalPath
        self.stagingPhysicalPath = stagingPhysicalPath
    }
}

/// 持久化迁移事务日志（支持异常回滚与断电启动恢复）
public struct MigrationJournalEntry: Identifiable, Codable, Hashable, Sendable {
    public let id: UUID
    public let packageToken: String
    public let packageDisplayName: String
    public let brewPrefix: String
    public let sourceVolumeName: String
    public let targetVolumeName: String
    public let sourceAppDir: String
    public let targetAppDir: String
    public let estimatedSizeBytes: Int64
    public var phase: MigrationPhase
    public let startedAt: Date
    public var finishedAt: Date?
    public var errorMessage: String?

    /// 原始元数据内容备份（Base64 Data 存于 JSON，确保单文件原子恢复）
    public var originalConfigData: Data?
    public var configFilePath: String?
    public var originalReceiptData: Data?
    public var receiptFilePath: String?
    public var originalCaskfileData: Data?
    public var caskfilePath: String?

    public var bundleMappings: [BundleMigrationMapping]
    public var symlinkSnapshots: [SymlinkSnapshot]
    /// 迁回系统盘时被临时移除的原 `/Applications/<App>.app` 启动器软链快照（供异常回滚还原）
    public var replacedLauncherSymlinks: [SymlinkSnapshot]

    public init(
        id: UUID = UUID(),
        packageToken: String,
        packageDisplayName: String,
        brewPrefix: String,
        sourceVolumeName: String,
        targetVolumeName: String,
        sourceAppDir: String,
        targetAppDir: String,
        estimatedSizeBytes: Int64,
        phase: MigrationPhase = .queued,
        startedAt: Date = Date(),
        finishedAt: Date? = nil,
        errorMessage: String? = nil,
        originalConfigData: Data? = nil,
        configFilePath: String? = nil,
        originalReceiptData: Data? = nil,
        receiptFilePath: String? = nil,
        originalCaskfileData: Data? = nil,
        caskfilePath: String? = nil,
        bundleMappings: [BundleMigrationMapping] = [],
        symlinkSnapshots: [SymlinkSnapshot] = [],
        replacedLauncherSymlinks: [SymlinkSnapshot] = []
    ) {
        self.id = id
        self.packageToken = packageToken
        self.packageDisplayName = packageDisplayName
        self.brewPrefix = brewPrefix
        self.sourceVolumeName = sourceVolumeName
        self.targetVolumeName = targetVolumeName
        self.sourceAppDir = sourceAppDir
        self.targetAppDir = targetAppDir
        self.estimatedSizeBytes = estimatedSizeBytes
        self.phase = phase
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.errorMessage = errorMessage
        self.originalConfigData = originalConfigData
        self.configFilePath = configFilePath
        self.originalReceiptData = originalReceiptData
        self.receiptFilePath = receiptFilePath
        self.originalCaskfileData = originalCaskfileData
        self.caskfilePath = caskfilePath
        self.bundleMappings = bundleMappings
        self.symlinkSnapshots = symlinkSnapshots
        self.replacedLauncherSymlinks = replacedLauncherSymlinks
    }
}
