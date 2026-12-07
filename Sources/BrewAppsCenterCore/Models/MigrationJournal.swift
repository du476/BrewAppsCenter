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

    /// 尚未对目标盘应用包、暂存目录或 Homebrew 元数据做任何磁盘写入的准备阶段
    public var isPreMutationPhase: Bool {
        switch self {
        case .queued, .prechecking, .writingJournal:
            return true
        default:
            return false
        }
    }

    /// 仅当已通过上架、Brew 元数据改写及 Brew 官方校验并进入清理源包/刷新系统阶段后，源包消失且目标包存在才可判定为迁移已完成
    public var canSafelyCompleteIfSourceRemoved: Bool {
        switch self {
        case .cleaningSource, .refreshingSystem:
            return true
        default:
            return false
        }
    }

    /// 兼容旧版本事务日志（未显式记录 `promotedTargetPaths`）：仅在已完整越过步骤 4 的阶段才视为目标包已由本次迁移上架
    var hasCompletedPromotionInLegacyJournal: Bool {
        switch self {
        case .rewritingBrewMetadata, .verifyingBrewCLI, .cleaningSource, .refreshingSystem:
            return true
        default:
            return false
        }
    }

    /// 兼容旧版本事务日志（未显式记录 `metadataModified`）：仅在步骤 5 及之后的阶段视为可能已改写元数据
    var mayHaveModifiedMetadataInLegacyJournal: Bool {
        switch self {
        case .rewritingBrewMetadata, .verifyingBrewCLI, .cleaningSource, .refreshingSystem:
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
    /// 已明确由本次迁移上架（或正在原子上架）的目标物理路径列表；启动自愈仅允许清理该列表内的目标路径，防止误删目标盘已有同名应用
    public var promotedTargetPaths: [String]
    /// 标记本次迁移是否已开始改写 Homebrew 元数据与软链
    public var metadataModified: Bool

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
        replacedLauncherSymlinks: [SymlinkSnapshot] = [],
        promotedTargetPaths: [String] = [],
        metadataModified: Bool = false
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
        self.promotedTargetPaths = promotedTargetPaths
        self.metadataModified = metadataModified
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case packageToken
        case packageDisplayName
        case brewPrefix
        case sourceVolumeName
        case targetVolumeName
        case sourceAppDir
        case targetAppDir
        case estimatedSizeBytes
        case phase
        case startedAt
        case finishedAt
        case errorMessage
        case originalConfigData
        case configFilePath
        case originalReceiptData
        case receiptFilePath
        case originalCaskfileData
        case caskfilePath
        case bundleMappings
        case symlinkSnapshots
        case replacedLauncherSymlinks
        case promotedTargetPaths
        case metadataModified
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(UUID.self, forKey: .id)
        self.packageToken = try container.decode(String.self, forKey: .packageToken)
        self.packageDisplayName = try container.decode(String.self, forKey: .packageDisplayName)
        self.brewPrefix = try container.decode(String.self, forKey: .brewPrefix)
        self.sourceVolumeName = try container.decode(String.self, forKey: .sourceVolumeName)
        self.targetVolumeName = try container.decode(String.self, forKey: .targetVolumeName)
        self.sourceAppDir = try container.decode(String.self, forKey: .sourceAppDir)
        self.targetAppDir = try container.decode(String.self, forKey: .targetAppDir)
        self.estimatedSizeBytes = try container.decode(Int64.self, forKey: .estimatedSizeBytes)
        let decodedPhase = try container.decode(MigrationPhase.self, forKey: .phase)
        self.phase = decodedPhase
        self.startedAt = try container.decode(Date.self, forKey: .startedAt)
        self.finishedAt = try container.decodeIfPresent(Date.self, forKey: .finishedAt)
        self.errorMessage = try container.decodeIfPresent(String.self, forKey: .errorMessage)
        self.originalConfigData = try container.decodeIfPresent(Data.self, forKey: .originalConfigData)
        self.configFilePath = try container.decodeIfPresent(String.self, forKey: .configFilePath)
        self.originalReceiptData = try container.decodeIfPresent(Data.self, forKey: .originalReceiptData)
        self.receiptFilePath = try container.decodeIfPresent(String.self, forKey: .receiptFilePath)
        self.originalCaskfileData = try container.decodeIfPresent(Data.self, forKey: .originalCaskfileData)
        self.caskfilePath = try container.decodeIfPresent(String.self, forKey: .caskfilePath)
        let decodedMappings = try container.decodeIfPresent([BundleMigrationMapping].self, forKey: .bundleMappings) ?? []
        self.bundleMappings = decodedMappings
        let decodedSymlinks = try container.decodeIfPresent([SymlinkSnapshot].self, forKey: .symlinkSnapshots) ?? []
        self.symlinkSnapshots = decodedSymlinks
        self.replacedLauncherSymlinks = try container.decodeIfPresent([SymlinkSnapshot].self, forKey: .replacedLauncherSymlinks) ?? []

        if let decodedPromoted = try container.decodeIfPresent([String].self, forKey: .promotedTargetPaths) {
            self.promotedTargetPaths = decodedPromoted
        } else if decodedPhase.hasCompletedPromotionInLegacyJournal {
            self.promotedTargetPaths = decodedMappings.map(\.targetPhysicalPath)
        } else {
            self.promotedTargetPaths = []
        }

        if let decodedMetadataModified = try container.decodeIfPresent(Bool.self, forKey: .metadataModified) {
            self.metadataModified = decodedMetadataModified
        } else if decodedPhase == .rollingBack {
            self.metadataModified = self.configFilePath != nil
                || self.receiptFilePath != nil
                || self.caskfilePath != nil
                || !decodedSymlinks.isEmpty
        } else {
            self.metadataModified = decodedPhase.mayHaveModifiedMetadataInLegacyJournal
        }
    }
}
