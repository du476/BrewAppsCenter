import Foundation

public enum MigrationPrecheckError: LocalizedError {
    case packageNotMigratable(String)
    case alreadyInTargetLibrary(String)
    case targetVolumeOffline(String)
    case sourceVolumeOffline(String)
    case insufficientDiskSpace(requiredBytes: Int64, availableBytes: Int64, volumeName: String)
    case targetPathAlreadyExists(String)
    case applicationStillRunning(names: [String])

    public var errorDescription: String? {
        switch self {
        case let .packageNotMigratable(reason):
            return reason
        case let .alreadyInTargetLibrary(name):
            return "「\(name)」已位于目标安装库中，无需重复迁移。"
        case let .targetVolumeOffline(volName):
            return "目标磁盘「\(volName)」当前未连接。"
        case let .sourceVolumeOffline(volName):
            return "源磁盘「\(volName)」当前未连接。"
        case let .insufficientDiskSpace(requiredBytes, availableBytes, volumeName):
            let reqStr = ByteCountFormatter.string(fromByteCount: requiredBytes, countStyle: .file)
            let availStr = ByteCountFormatter.string(fromByteCount: availableBytes, countStyle: .file)
            return "目标磁盘「\(volumeName)」可用空间不足（需至少 \(reqStr)，当前剩余 \(availStr)）。"
        case let .targetPathAlreadyExists(path):
            return "目标位置已存在同名应用包：\(path)，为避免覆盖数据已中止。"
        case let .applicationStillRunning(names):
            return "请先退出正在运行的应用后再执行迁移：\(names.joined(separator: "、"))。"
        }
    }
}

/// 8 步原子跨盘无损迁移引擎（支持批量队列、崩溃日志持久化与全自动异常回滚）
public struct MigrationEngine: Sendable {
    public let storageDirectoryURL: URL
    public let applicationsRootPath: String
    public let metadataRewriter: BrewMetadataRewriter
    public let executor: PrivilegedExecutor
    public let systemIntegration: MacSystemIntegration
    public let enableSystemRefresh: Bool

    public init(
        storageDirectoryURL: URL? = nil,
        applicationsRootPath: String = "/Applications",
        metadataRewriter: BrewMetadataRewriter = BrewMetadataRewriter(),
        executor: PrivilegedExecutor = PrivilegedExecutor(),
        systemIntegration: MacSystemIntegration = MacSystemIntegration(),
        enableSystemRefresh: Bool = true
    ) {
        if let storageDirectoryURL {
            self.storageDirectoryURL = storageDirectoryURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
            self.storageDirectoryURL = appSupport.appendingPathComponent("BrewAppsCenter", isDirectory: true)
        }
        self.applicationsRootPath = SymlinkResolver.normalizeLexicalPath(applicationsRootPath)
        self.metadataRewriter = metadataRewriter
        self.executor = executor
        self.systemIntegration = systemIntegration
        self.enableSystemRefresh = enableSystemRefresh
    }

    private var journalFileURL: URL {
        storageDirectoryURL.appendingPathComponent("migration_journals.json")
    }

    // MARK: - 事务日志读写与启动崩溃自愈

    public func loadJournals() -> [MigrationJournalEntry] {
        guard let data = try? Data(contentsOf: journalFileURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([MigrationJournalEntry].self, from: data)) ?? []
    }

    public func saveJournals(_ entries: [MigrationJournalEntry]) {
        do {
            try FileManager.default.createDirectory(at: storageDirectoryURL, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
            // 保留最近 150 条历史记录
            let trimmed = Array(entries.suffix(150))
            let data = try encoder.encode(trimmed)
            try data.write(to: journalFileURL, options: .atomic)
        } catch {
            // 忽略非致命日志写入错误
        }
    }

    /// 应用启动时检查是否存在上次未完成的迁移事务，若源包仍在则自动回滚清理残余
    public func recoverIncompleteJournalsOnStartup() -> [MigrationJournalEntry] {
        var journals = loadJournals()
        var recovered: [MigrationJournalEntry] = []
        let fm = FileManager.default
        var changed = false

        for idx in journals.indices where !journals[idx].phase.isTerminal {
            var entry = journals[idx]
            let allSourcesExist = entry.bundleMappings.allSatisfy { fm.fileExists(atPath: $0.sourcePhysicalPath) }
            let allTargetsExist = !entry.bundleMappings.isEmpty && entry.bundleMappings.allSatisfy { fm.fileExists(atPath: $0.targetPhysicalPath) }

            if allSourcesExist {
                // 源盘包完好无损：立即回滚所有元数据与软链，清理目标盘临时残留
                metadataRewriter.restoreRollbackSnapshot(from: entry)
                for mapping in entry.bundleMappings {
                    try? executor.removePath(mapping.stagingPhysicalPath)
                    if mapping.targetPhysicalPath != mapping.sourcePhysicalPath {
                        try? executor.removePath(mapping.targetPhysicalPath)
                    }
                }
                entry.phase = .rolledBackSafe
                entry.finishedAt = Date()
                entry.errorMessage = "检测到上次迁移意外中断，启动自检已自动回滚并清理临时文件，源应用完好无损。"
            } else if allTargetsExist {
                // 已执行到步骤 7 清理源盘之后中断：目标盘与元数据均已就位，标记完成
                for mapping in entry.bundleMappings {
                    try? executor.removePath(mapping.stagingPhysicalPath)
                }
                entry.phase = .completed
                entry.finishedAt = Date()
            } else {
                entry.phase = .failed
                entry.finishedAt = Date()
                entry.errorMessage = "检测到上次中断的迁移任务，请手动检查磁盘挂载状态。"
            }

            journals[idx] = entry
            recovered.append(entry)
            changed = true
        }

        if changed {
            saveJournals(journals)
        }
        return recovered
    }

    // MARK: - 执行单包或批量迁移队列

    public func migrateQueue(
        packages: [BrewPackage],
        targetLibrary: InstallLibrary,
        targetVolume: StorageVolume,
        autoQuitRunningApps: Bool,
        onProgress: @Sendable (MigrationJournalEntry) -> Void
    ) async -> [MigrationJournalEntry] {
        var results: [MigrationJournalEntry] = []
        for pkg in packages {
            let finalEntry = await migrateSinglePackage(
                package: pkg,
                targetLibrary: targetLibrary,
                targetVolume: targetVolume,
                autoQuitRunningApps: autoQuitRunningApps,
                onProgress: onProgress
            )
            results.append(finalEntry)
        }
        return results
    }

    public func migrateSinglePackage(
        package: BrewPackage,
        targetLibrary: InstallLibrary,
        targetVolume: StorageVolume,
        autoQuitRunningApps: Bool,
        onProgress: @Sendable (MigrationJournalEntry) -> Void
    ) async -> MigrationJournalEntry {
        let fm = FileManager.default
        let normalizedTargetAppDir = SymlinkResolver.normalizeLexicalPath(targetLibrary.configuredPath)
        let resolvedTargetPhysicalDir = SymlinkResolver.resolveChain(normalizedTargetAppDir).finalPath
        let sourceAppDir = package.configuredAppDir ?? "/Applications"
        let estimatedBytes = package.diskSizeBytes ?? 0

        let mappings: [BundleMigrationMapping] = package.appBundles.map { bundle in
            let targetConfigured = "\(normalizedTargetAppDir)/\(bundle.bundleName)"
            let targetPhysical = "\(resolvedTargetPhysicalDir)/\(bundle.bundleName)"
            let stagingPhysical = "\(resolvedTargetPhysicalDir)/.\(bundle.bundleName).migrating"
            return BundleMigrationMapping(
                bundleName: bundle.bundleName,
                bundleIdentifier: bundle.bundleIdentifier,
                caskroomSymlinkPath: bundle.caskroomSymlinkPath,
                sourceConfiguredPath: bundle.configuredTargetPath,
                sourcePhysicalPath: bundle.resolvedPhysicalPath,
                targetConfiguredPath: targetConfigured,
                targetPhysicalPath: targetPhysical,
                stagingPhysicalPath: stagingPhysical
            )
        }

        var journal = MigrationJournalEntry(
            packageToken: package.token,
            packageDisplayName: package.displayName,
            brewPrefix: package.brewPrefix,
            sourceVolumeName: package.volumeName,
            targetVolumeName: targetVolume.name,
            sourceAppDir: sourceAppDir,
            targetAppDir: normalizedTargetAppDir,
            estimatedSizeBytes: estimatedBytes,
            phase: .prechecking,
            bundleMappings: mappings
        )

        func persistAndNotify(_ phase: MigrationPhase, error: String? = nil, finished: Bool = false) {
            journal.phase = phase
            if let error {
                journal.errorMessage = error
            }
            if finished {
                journal.finishedAt = Date()
            }
            upsertJournal(journal)
            onProgress(journal)
        }

        persistAndNotify(.prechecking)

        var promotedTargetPaths: [String] = []
        var metadataModified = false

        do {
            // === 步骤 1：前置安全检查 ===
            guard package.kind == .caskApp, package.migratability.canMigrateNow, !mappings.isEmpty else {
                throw MigrationPrecheckError.packageNotMigratable(
                    package.migratability.lockReasonText ?? "该软件包类型不支持跨盘迁移。"
                )
            }
            if SymlinkResolver.normalizeLexicalPath(sourceAppDir) == normalizedTargetAppDir {
                throw MigrationPrecheckError.alreadyInTargetLibrary(package.displayName)
            }
            guard package.isVolumeMounted else {
                throw MigrationPrecheckError.sourceVolumeOffline(package.volumeName)
            }
            guard targetVolume.isMounted, targetLibrary.isVolumeMounted else {
                throw MigrationPrecheckError.targetVolumeOffline(targetVolume.name)
            }

            // 检查目标盘剩余空间（留出 200MB 安全余量；若是同卷不同目录则无需额外物理空间但仍安全检查）
            if targetVolume.id != package.volumeID && targetVolume.availableBytes > 0 {
                let safetyMargin: Int64 = 200 * 1024 * 1024
                let required = estimatedBytes + safetyMargin
                if targetVolume.availableBytes < required {
                    throw MigrationPrecheckError.insufficientDiskSpace(
                        requiredBytes: required,
                        availableBytes: targetVolume.availableBytes,
                        volumeName: targetVolume.name
                    )
                }
            }

            // 确保目标物理目录存在且检查同名冲突（若目标路径只是指向当前源包的启动器软链，则允许平滑替换并记录回滚快照）
            try fm.createDirectory(atPath: resolvedTargetPhysicalDir, withIntermediateDirectories: true)
            var launcherSymlinksToReplace: [SymlinkSnapshot] = []
            for mapping in mappings {
                if SymlinkResolver.isSymbolicLink(atPath: mapping.targetPhysicalPath, fileManager: fm) {
                    let existingDest = (try? fm.destinationOfSymbolicLink(atPath: mapping.targetPhysicalPath)) ?? ""
                    let resolvedDest = SymlinkResolver.resolveChain(mapping.targetPhysicalPath).finalPath
                    if resolvedDest == mapping.sourcePhysicalPath {
                        launcherSymlinksToReplace.append(
                            SymlinkSnapshot(linkPath: mapping.targetPhysicalPath, originalTargetPath: existingDest)
                        )
                    } else {
                        throw MigrationPrecheckError.targetPathAlreadyExists(mapping.targetPhysicalPath)
                    }
                } else if fm.fileExists(atPath: mapping.targetPhysicalPath) {
                    throw MigrationPrecheckError.targetPathAlreadyExists(mapping.targetPhysicalPath)
                }
            }
            journal.replacedLauncherSymlinks = launcherSymlinksToReplace

            // 检测运行态进程
            if enableSystemRefresh {
                let running = systemIntegration.findRunningProcesses(for: package)
                if !running.isEmpty {
                    if autoQuitRunningApps {
                        let exited = await systemIntegration.requestGracefulQuit(pids: running.map(\.pid))
                        if !exited {
                            throw MigrationPrecheckError.applicationStillRunning(names: running.map(\.localizedName))
                        }
                    } else {
                        throw MigrationPrecheckError.applicationStillRunning(names: running.map(\.localizedName))
                    }
                }
            }

            // === 步骤 2：采集快照并写入持久化事务日志 ===
            persistAndNotify(.writingJournal)
            try metadataRewriter.captureRollbackSnapshot(for: package, into: &journal)
            upsertJournal(journal)

            // === 步骤 3：调用 ditto 无损克隆应用包到目标盘临时目录 ===
            persistAndNotify(.cloningBundle)
            for mapping in mappings {
                try executor.cloneAppBundle(
                    sourcePhysicalPath: mapping.sourcePhysicalPath,
                    stagingPhysicalPath: mapping.stagingPhysicalPath
                )
            }

            // === 步骤 4：校验签名完整性并原子重命名为正式 .app ===
            persistAndNotify(.verifyingSignature)
            for mapping in mappings {
                try executor.verifyClonedBundle(
                    stagingPhysicalPath: mapping.stagingPhysicalPath,
                    originalSourcePhysicalPath: mapping.sourcePhysicalPath
                )
                // 若目标位置（如迁回 /Applications 时）原本有一条指向源包的启动器软链，先移除软链再上架实体包
                if journal.replacedLauncherSymlinks.contains(where: { $0.linkPath == mapping.targetPhysicalPath }) {
                    try? fm.removeItem(atPath: mapping.targetPhysicalPath)
                }
                try executor.promoteStagingBundle(
                    stagingPhysicalPath: mapping.stagingPhysicalPath,
                    targetPhysicalPath: mapping.targetPhysicalPath
                )
                promotedTargetPaths.append(mapping.targetPhysicalPath)
            }

            // === 步骤 5：同步改写 4 处 Homebrew 元数据与软链 ===
            persistAndNotify(.rewritingBrewMetadata)
            metadataModified = true
            try metadataRewriter.applyMigrationRewrite(for: package, journal: journal)

            // === 步骤 6：执行离线 `brew info --json=v2 --cask` 权威校验 ===
            persistAndNotify(.verifyingBrewCLI)
            try executor.verifyBrewCaskTarget(
                brewPrefix: package.brewPrefix,
                token: package.token,
                expectedConfiguredPaths: mappings.map(\.targetConfiguredPath)
            )

            // === 步骤 7：校验全部通过，安全移除源盘旧 .app 包 ===
            persistAndNotify(.cleaningSource)
            for mapping in mappings {
                do {
                    try executor.removePath(mapping.sourcePhysicalPath)
                } catch {
                    // 注意：若此时因用户未授予 App 管理权限导致无法删除源盘旧包，
                    // 立即触发完整回滚，避免双盘同时残留两份相同应用造成混乱！
                    throw error
                }
            }

            // === 步骤 8：补齐 /Applications 顶层启动器软链，注销旧路径与软链桥重复路径，仅注册唯一规范物理路径 ===
            persistAndNotify(.refreshingSystem)
            var canonicalPhysicalPaths: [String] = []
            var staleOrBridgePathsToUnregister: [String] = []

            for mapping in mappings {
                canonicalPhysicalPaths.append(mapping.targetPhysicalPath)
                if mapping.sourcePhysicalPath != mapping.targetPhysicalPath {
                    staleOrBridgePathsToUnregister.append(mapping.sourcePhysicalPath)
                }
                if mapping.sourceConfiguredPath != mapping.targetPhysicalPath {
                    staleOrBridgePathsToUnregister.append(mapping.sourceConfiguredPath)
                }
                // 关键防重：若目标使用了软链桥（如 /Applications/SSD-Apps/Motrix.app），绝不将其保留在 LaunchServices 中，避免出现双图标
                if mapping.targetConfiguredPath != mapping.targetPhysicalPath {
                    staleOrBridgePathsToUnregister.append(mapping.targetConfiguredPath)
                }

                if mapping.targetPhysicalPath != "\(applicationsRootPath)/\(mapping.bundleName)" {
                    _ = systemIntegration.ensureApplicationsLauncherSymlink(
                        bundleName: mapping.bundleName,
                        targetPhysicalAppPath: mapping.targetPhysicalPath,
                        applicationsRootPath: applicationsRootPath
                    )
                }
            }

            if enableSystemRefresh {
                systemIntegration.unregisterLaunchServicesPaths(staleOrBridgePathsToUnregister, garbageCollect: true)
                systemIntegration.refreshLaunchServices(forCanonicalPhysicalAppPaths: canonicalPhysicalPaths)
                systemIntegration.syncDockIconIfPinned(mappings: mappings)
            }

            // 成功后清空大型二进制备份块，轻量化保存历史记录
            journal.originalConfigData = nil
            journal.originalReceiptData = nil
            journal.originalCaskfileData = nil
            persistAndNotify(.completed, finished: true)
            return journal

        } catch {
            // === 异常全自动回滚 ===
            let errMsg = error.localizedDescription
            persistAndNotify(.rollingBack, error: errMsg)

            if metadataModified {
                metadataRewriter.restoreRollbackSnapshot(from: journal)
            }
            for mapping in mappings {
                try? executor.removePath(mapping.stagingPhysicalPath)
            }
            for promotedPath in promotedTargetPaths {
                // 仅当源包依然完好存在时清理已拷贝的目标包
                let matchingSource = mappings.first(where: { $0.targetPhysicalPath == promotedPath })?.sourcePhysicalPath
                if let matchingSource, fm.fileExists(atPath: matchingSource) {
                    try? executor.removePath(promotedPath)
                }
            }
            for launcherSnap in journal.replacedLauncherSymlinks where !fm.fileExists(atPath: launcherSnap.linkPath) {
                try? fm.createSymbolicLink(atPath: launcherSnap.linkPath, withDestinationPath: launcherSnap.originalTargetPath)
            }

            journal.originalConfigData = nil
            journal.originalReceiptData = nil
            journal.originalCaskfileData = nil

            // 如果是前置预检阶段直接拦截（尚未改动任何磁盘文件），标记为 failed；若已发生写入并成功回滚，标记为 rolledBackSafe
            let didTouchDisk = !promotedTargetPaths.isEmpty || metadataModified
            persistAndNotify(didTouchDisk ? .rolledBackSafe : .failed, error: errMsg, finished: true)
            return journal
        }
    }

    private func upsertJournal(_ entry: MigrationJournalEntry) {
        var all = loadJournals()
        if let idx = all.firstIndex(where: { $0.id == entry.id }) {
            all[idx] = entry
        } else {
            all.append(entry)
        }
        saveJournals(all)
    }
}
