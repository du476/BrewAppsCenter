import AppKit
import Foundation
import Observation

/// 侧边栏导航项枚举
public enum SidebarDestination: Hashable, Sendable {
    case allPackages
    case caskAppsOnly
    case healthPinningNeeded
    case volume(String)
    case library(String)
    case migrationHistory
}

/// 列表种类过滤
public enum PackageKindFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "全部"
    case casks = "所有 Cask"
    case caskApps = "桌面应用"
    case formulae = "Formula 库"

    public var id: String { rawValue }
}

/// 列表排序字段
public enum PackageSortField: String, CaseIterable, Identifiable, Sendable {
    case sizeDesc = "空间从大到小"
    case nameAsc = "名称 A-Z"
    case diskGroup = "按所属硬盘"
    case installedDateDesc = "最近安装"

    public var id: String { rawValue }
}

/// 主线程应用图标缓存，避免滚动重复解码 `.app` 图标
@MainActor
public final class AppIconCache {
    public static let shared = AppIconCache()
    private var cache: [String: NSImage] = [:]

    private init() {}

    public func icon(for package: BrewPackage) -> NSImage {
        if let path = package.iconSourcePath {
            if let hit = cache[path] {
                return hit
            }
            if FileManager.default.fileExists(atPath: path) {
                let img = NSWorkspace.shared.icon(forFile: path)
                img.size = NSSize(width: 32, height: 32)
                cache[path] = img
                return img
            }
        }
        let symbolName: String
        switch package.kind {
        case .caskApp:
            symbolName = package.isVolumeMounted ? "app.dashed" : "externaldrive.badge.xmark"
        case .caskBinary:
            symbolName = "terminal.fill"
        case .caskPkg:
            symbolName = "shippingbox.and.arrow.backward.fill"
        case .formula:
            symbolName = "cube.box.fill"
        }
        return NSImage(systemSymbolName: symbolName, accessibilityDescription: package.displayName)
            ?? NSWorkspace.shared.icon(for: .applicationBundle)
    }

    public func invalidate() {
        cache.removeAll()
    }
}

/// 顶部横幅提示消息
public struct BannerNotice: Identifiable, Equatable, Sendable {
    public enum Level: Equatable, Sendable {
        case info
        case success
        case warning
        case error
    }

    public let id = UUID()
    public let level: Level
    public let message: String
    public let showOpenAppManagementButton: Bool

    public init(level: Level, message: String, showOpenAppManagementButton: Bool = false) {
        self.level = level
        self.message = message
        self.showOpenAppManagementButton = showOpenAppManagementButton
    }
}

/// 全局响应式状态协调中心
@MainActor
@Observable
public final class AppStore {
    // 扫描出的核心资产数据
    public var brewPrefixes: [String] = []
    public var volumes: [StorageVolume] = []
    public var libraries: [InstallLibrary] = []
    public var packages: [BrewPackage] = []
    public var journalHistory: [MigrationJournalEntry] = []

    // 导航、搜索、过滤与选择状态
    public var selectedSidebar: SidebarDestination = .allPackages
    public var searchText: String = ""
    public var kindFilter: PackageKindFilter = .all
    public var onlyInstalledOnRequest: Bool = false
    public var sortField: PackageSortField = .sizeDesc
    public var selectedPackageIDs: Set<String> = []
    public var inspectorPackageID: String?

    // 加载与任务执行态
    public var isScanningFast: Bool = false
    public var isEnrichingSizes: Bool = false
    public var lastScanDurationMs: Double = 0
    public var bannerNotice: BannerNotice?

    // 弹窗控制态
    public var showingHealthSheet: Bool = false
    public var showingLibraryManagerSheet: Bool = false
    public var pendingMigrationPackages: [BrewPackage] = []
    public var showingMigrationSheet: Bool = false
    public var isExecutingMigration: Bool = false
    public var liveMigrationEntries: [MigrationJournalEntry] = []

    // 偏好设置：新建外接库默认启用软链桥模式
    public var preferSymlinkBridgeByDefault: Bool {
        didSet {
            UserDefaults.standard.set(preferSymlinkBridgeByDefault, forKey: "preferSymlinkBridgeByDefault")
        }
    }

    // 底层服务
    public let volumeService: VolumeMonitorService
    public let libraryService: LibraryManagerService
    public let scannerService: BrewScannerService
    public let metadataRewriter: BrewMetadataRewriter
    public let migrationEngine: MigrationEngine
    public let systemIntegration: MacSystemIntegration
    private var mountObserver: VolumeMountObserver?

    public init() {
        let volSvc = VolumeMonitorService()
        let libSvc = LibraryManagerService()
        let scanSvc = BrewScannerService(volumeService: volSvc, libraryService: libSvc)
        let rewriter = BrewMetadataRewriter()
        let sysInt = MacSystemIntegration()
        let migEngine = MigrationEngine(metadataRewriter: rewriter, systemIntegration: sysInt)

        self.volumeService = volSvc
        self.libraryService = libSvc
        self.scannerService = scanSvc
        self.metadataRewriter = rewriter
        self.systemIntegration = sysInt
        self.migrationEngine = migEngine

        if UserDefaults.standard.object(forKey: "preferSymlinkBridgeByDefault") == nil {
            self.preferSymlinkBridgeByDefault = true
        } else {
            self.preferSymlinkBridgeByDefault = UserDefaults.standard.bool(forKey: "preferSymlinkBridgeByDefault")
        }

        // 启动时执行中断事务自检恢复
        let recovered = migEngine.recoverIncompleteJournalsOnStartup()
        self.journalHistory = migEngine.loadJournals().reversed()
        if let firstRecovered = recovered.first {
            self.bannerNotice = BannerNotice(
                level: .warning,
                message: "已自动恢复上次未完成的迁移任务「\(firstRecovered.packageDisplayName)」，源应用安全无损。"
            )
        }

        // 监听外接 SSD 插拔事件实时刷新
        self.mountObserver = VolumeMountObserver { [weak self] in
            self?.refreshAll(enrichDescriptions: false)
        }
    }

    // MARK: - 派生视图计算属性

    /// 所有存在更新串盘隐患（explicit.appdir 未固化或偏差）的包
    public var packagesNeedingPinning: [BrewPackage] {
        packages.filter { $0.configHealth.needsPinning }
    }

    /// 高风险漂移包（仅靠环境变量记录在外接盘，WailBrew 更新会直接串回系统盘）
    public var highRiskEnvOnlyPackages: [BrewPackage] {
        packages.filter {
            if case .driftRiskEnvOnly = $0.configHealth { return true }
            if case .mismatch = $0.configHealth { return true }
            return false
        }
    }

    /// 可供跨盘迁移选择的已挂载 Cask 应用库
    public var availableTargetAppLibraries: [InstallLibrary] {
        libraries.filter { $0.canAcceptCaskAppMigration }
    }

    public var filteredPackages: [BrewPackage] {
        var list = packages

        // 1. 侧边栏范围过滤
        switch selectedSidebar {
        case .allPackages:
            break
        case .caskAppsOnly:
            list = list.filter { $0.kind == .caskApp }
        case .healthPinningNeeded:
            list = list.filter { $0.configHealth.needsPinning }
        case let .volume(volID):
            list = list.filter { $0.volumeID == volID }
        case let .library(libID):
            list = list.filter { $0.libraryID == libID }
        case .migrationHistory:
            break
        }

        // 2. 顶部类型段控过滤
        switch kindFilter {
        case .all:
            break
        case .casks:
            list = list.filter { $0.kind.isCask }
        case .caskApps:
            list = list.filter { $0.kind == .caskApp }
        case .formulae:
            list = list.filter { $0.kind == .formula }
        }

        // 3. 仅看主动安装过滤
        if onlyInstalledOnRequest {
            list = list.filter { $0.installedOnRequest }
        }

        // 4. 搜索关键词过滤
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !query.isEmpty {
            list = list.filter { pkg in
                pkg.displayName.lowercased().contains(query)
                    || pkg.token.lowercased().contains(query)
                    || (pkg.summaryDescription?.lowercased().contains(query) ?? false)
                    || pkg.volumeName.lowercased().contains(query)
                    || pkg.primaryConfiguredPath.lowercased().contains(query)
                    || pkg.resolvedPhysicalPath.lowercased().contains(query)
            }
        }

        // 5. 排序
        switch sortField {
        case .sizeDesc:
            list.sort { lhs, rhs in
                let ls = lhs.diskSizeBytes ?? -1
                let rs = rhs.diskSizeBytes ?? -1
                if ls != rs { return ls > rs }
                return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
            }
        case .nameAsc:
            list.sort {
                $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
            }
        case .diskGroup:
            list.sort { lhs, rhs in
                if lhs.isInternalVolume != rhs.isInternalVolume {
                    return !lhs.isInternalVolume // 外接盘靠前便于查看
                }
                if lhs.volumeName != rhs.volumeName {
                    return lhs.volumeName.localizedStandardCompare(rhs.volumeName) == .orderedAscending
                }
                return (lhs.diskSizeBytes ?? 0) > (rhs.diskSizeBytes ?? 0)
            }
        case .installedDateDesc:
            list.sort {
                ($0.installedTime ?? .distantPast) > ($1.installedTime ?? .distantPast)
            }
        }

        return list
    }

    public var inspectorPackage: BrewPackage? {
        if let id = inspectorPackageID, let match = packages.first(where: { $0.id == id }) {
            return match
        }
        if selectedPackageIDs.count == 1, let onlyID = selectedPackageIDs.first {
            return packages.first(where: { $0.id == onlyID })
        }
        return nil
    }

    public var selectedMigratablePackages: [BrewPackage] {
        packages.filter { selectedPackageIDs.contains($0.id) && $0.kind == .caskApp && $0.migratability.canMigrateNow }
    }

    public func library(for id: String) -> InstallLibrary? {
        libraries.first { $0.id == id }
    }

    public func volume(for id: String) -> StorageVolume? {
        volumes.first { $0.id == id }
    }

    public func packageCount(inVolume volumeID: String) -> Int {
        packages.filter { $0.volumeID == volumeID }.count
    }

    public func packageCount(inLibrary libraryID: String) -> Int {
        packages.filter { $0.libraryID == libraryID }.count
    }

    // MARK: - 扫描动作

    public func refreshAll(enrichDescriptions: Bool = true) {
        guard !isScanningFast else { return }
        isScanningFast = true

        let scanner = self.scannerService
        Task {
            // L1 极速扫描
            let fastSnapshot = await Task.detached(priority: .userInitiated) {
                scanner.scanFast()
            }.value

            AppIconCache.shared.invalidate()
            self.applySnapshot(fastSnapshot)
            self.isScanningFast = false
            self.isEnrichingSizes = true

            // 后台自动为已迁往外接盘但缺失 /Applications/<App>.app 启动器软链的应用（如 Motrix）补齐顶层软链并触发聚焦搜索索引
            let sysIntegration = self.systemIntegration
            let fastPackages = fastSnapshot.packages
            let syncedCount = await Task.detached(priority: .utility) {
                sysIntegration.syncAllExternalAppLauncherSymlinks(packages: fastPackages)
            }.value
            if syncedCount > 0 && self.bannerNotice == nil {
                self.bannerNotice = BannerNotice(
                    level: .success,
                    message: "已自动为 \(syncedCount) 款外接盘应用补齐 /Applications 启动索引软链，现在可在「应用」与聚焦搜索中直接搜到了！"
                )
            }

            // L2 异步真实体积与离线描述补齐
            let fullSnapshot = await Task.detached(priority: .utility) {
                await scanner.computeSizesAndDescriptions(
                    for: fastSnapshot,
                    includeBrewDescriptions: enrichDescriptions
                )
            }.value

            self.applySnapshot(fullSnapshot)
            self.isEnrichingSizes = false
        }
    }

    private func applySnapshot(_ snapshot: BrewScanSnapshot) {
        self.brewPrefixes = snapshot.brewPrefixes
        self.volumes = snapshot.volumes
        self.libraries = snapshot.libraries
        self.packages = snapshot.packages
        self.lastScanDurationMs = snapshot.scanDurationMs

        let validIDs = Set(snapshot.packages.map(\.id))
        self.selectedPackageIDs = self.selectedPackageIDs.intersection(validIDs)
        if let inspectorID = self.inspectorPackageID, !validIDs.contains(inspectorID) {
            self.inspectorPackageID = nil
        }
    }

    // MARK: - 路径防漂移一键固化动作

    public func pinSinglePackage(_ package: BrewPackage) {
        pinBatchPackages([package])
    }

    public func pinBatchPackages(_ targets: [BrewPackage]) {
        guard !targets.isEmpty else { return }
        var successCount = 0
        var lastError: String?

        for pkg in targets where pkg.kind == .caskApp {
            do {
                try metadataRewriter.pinExplicitAppDir(for: pkg)
                successCount += 1
            } catch {
                lastError = error.localizedDescription
            }
        }

        if let lastError, successCount == 0 {
            bannerNotice = BannerNotice(level: .error, message: "路径固化失败：\(lastError)")
        } else if let lastError {
            bannerNotice = BannerNotice(level: .warning, message: "已成功固化 \(successCount) 款应用，部分失败：\(lastError)")
        } else {
            bannerNotice = BannerNotice(
                level: .success,
                message: "已将 \(successCount) 款应用的安装库路径显式锁定至 config.json (explicit.appdir)，使用 WailBrew / CaskHub 更新不再串盘！"
            )
        }
        refreshAll(enrichDescriptions: false)
    }

    // MARK: - 外接安装库管理动作

    public func createNewExternalLibrary(
        displayName: String,
        physicalTargetPath: String,
        usesSymlinkBridge: Bool,
        customBridgeName: String?
    ) throws {
        let executor = PrivilegedExecutor()
        _ = try libraryService.registerExternalLibrary(
            displayName: displayName,
            physicalTargetPath: physicalTargetPath,
            usesSymlinkBridge: usesSymlinkBridge,
            customBridgeName: customBridgeName,
            privilegedCreator: { bridgePath, targetPath in
                try executor.createSymlinkWithAdmin(bridgePath: bridgePath, targetPath: targetPath)
            }
        )
        bannerNotice = BannerNotice(
            level: .success,
            message: "外接安装库「\(displayName)」创建成功，现在可将应用迁移至该库。"
        )
        refreshAll(enrichDescriptions: false)
    }

    public func deleteSavedLibrary(_ library: InstallLibrary) {
        try? libraryService.removeSavedLibrary(configuredPath: library.configuredPath)
        refreshAll(enrichDescriptions: false)
    }

    // MARK: - 发起跨盘无损迁移

    public func presentMigrationSheet(for targets: [BrewPackage]) {
        let valid = targets.filter { $0.kind == .caskApp && $0.migratability.canMigrateNow }
        guard !valid.isEmpty else { return }
        pendingMigrationPackages = valid
        liveMigrationEntries = []
        isExecutingMigration = false
        showingMigrationSheet = true
    }

    public func startMigration(
        targetLibrary: InstallLibrary,
        autoQuitRunningApps: Bool
    ) {
        guard !isExecutingMigration,
              let targetVol = volume(for: targetLibrary.volumeID) else {
            return
        }

        let targets = pendingMigrationPackages
        isExecutingMigration = true
        liveMigrationEntries = targets.map { pkg in
            MigrationJournalEntry(
                packageToken: pkg.token,
                packageDisplayName: pkg.displayName,
                brewPrefix: pkg.brewPrefix,
                sourceVolumeName: pkg.volumeName,
                targetVolumeName: targetVol.name,
                sourceAppDir: pkg.configuredAppDir ?? "/Applications",
                targetAppDir: targetLibrary.configuredPath,
                estimatedSizeBytes: pkg.diskSizeBytes ?? 0,
                phase: .queued
            )
        }

        let engine = self.migrationEngine
        Task {
            let finalEntries = await Task.detached(priority: .userInitiated) {
                await engine.migrateQueue(
                    packages: targets,
                    targetLibrary: targetLibrary,
                    targetVolume: targetVol,
                    autoQuitRunningApps: autoQuitRunningApps,
                    onProgress: { updatedEntry in
                        Task { @MainActor in
                            if let idx = self.liveMigrationEntries.firstIndex(where: { $0.packageToken == updatedEntry.packageToken }) {
                                self.liveMigrationEntries[idx] = updatedEntry
                            } else {
                                self.liveMigrationEntries.append(updatedEntry)
                            }
                        }
                    }
                )
            }.value

            self.liveMigrationEntries = finalEntries
            self.journalHistory = engine.loadJournals().reversed()
            self.isExecutingMigration = false

            let succeeded = finalEntries.filter { $0.phase == .completed }.count
            let failedEntries = finalEntries.filter { $0.phase != .completed }

            if failedEntries.isEmpty {
                let freedBytes = finalEntries.reduce(Int64(0)) { $0 + $1.estimatedSizeBytes }
                let sizeStr = ByteCountFormatter.string(fromByteCount: freedBytes, countStyle: .file)
                self.bannerNotice = BannerNotice(
                    level: .success,
                    message: "成功迁移 \(succeeded) 款应用至「\(targetLibrary.displayName)」（涉及空间 \(sizeStr)），Brew 与 WailBrew 更新路径已同步切换！"
                )
            } else {
                let firstErr = failedEntries.first?.errorMessage ?? "未知错误"
                let needsAppMgmt = firstErr.contains("App 管理")
                self.bannerNotice = BannerNotice(
                    level: .error,
                    message: "完成 \(succeeded) 款，\(failedEntries.count) 款已安全回滚：\(firstErr)",
                    showOpenAppManagementButton: needsAppMgmt
                )
            }

            self.refreshAll(enrichDescriptions: false)
        }
    }
}
