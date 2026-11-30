import Foundation

/// 全量离线扫描快照输出
public struct BrewScanSnapshot: Sendable {
    public let brewPrefixes: [String]
    public var volumes: [StorageVolume]
    public var libraries: [InstallLibrary]
    public var packages: [BrewPackage]
    public let scannedAt: Date
    public let scanDurationMs: Double

    public init(
        brewPrefixes: [String],
        volumes: [StorageVolume],
        libraries: [InstallLibrary],
        packages: [BrewPackage],
        scannedAt: Date,
        scanDurationMs: Double
    ) {
        self.brewPrefixes = brewPrefixes
        self.volumes = volumes
        self.libraries = libraries
        self.packages = packages
        self.scannedAt = scannedAt
        self.scanDurationMs = scanDurationMs
    }
}

/// 磁盘占用缓存记录
private struct DiskSizeCacheEntry: Codable, Sendable {
    let modTimestamp: TimeInterval
    let allocatedBytes: Int64
}

/// 双层混合扫描器：L1 文件系统毫秒级直读 + L2 后台异步真实体积与离线描述增强
public struct BrewScannerService: Sendable {
    public let customBrewPrefixes: [String]?
    public let volumeService: VolumeMonitorService
    public let libraryService: LibraryManagerService
    public let cacheDirectoryURL: URL

    /// 已知含菜单栏常驻、辅助功能权限或系统级后台守护特征的 Cask 关键字提示
    private static let stabilitySensitiveTokens: Set<String> = [
        "docker", "docker-desktop", "orbstack", "colima", "utm", "parallels",
        "rectangle", "magnet", "loop", "aerospace", "yabai", "skhd",
        "stats", "istat-menus", "ice", "ice-2", "bartender", "hiddenbar",
        "mos", "scroll-reverser", "linear-mouse", "karabiner-elements",
        "bettertouchtool", "alfred", "raycast", "clash-verge-rev", "surge", "tailscale-app"
    ]

    public init(
        customBrewPrefixes: [String]? = nil,
        volumeService: VolumeMonitorService = VolumeMonitorService(),
        libraryService: LibraryManagerService = LibraryManagerService(),
        cacheDirectoryURL: URL? = nil
    ) {
        self.customBrewPrefixes = customBrewPrefixes
        self.volumeService = volumeService
        self.libraryService = libraryService
        if let cacheDirectoryURL {
            self.cacheDirectoryURL = cacheDirectoryURL
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            self.cacheDirectoryURL = caches.appendingPathComponent("com.brewappscenter.macos", isDirectory: true)
        }
    }

    private var sizeCacheURL: URL {
        cacheDirectoryURL.appendingPathComponent("disk_size_cache_v1.json")
    }

    // MARK: - L1 极速本地扫描 (< 50ms)

    /// 执行纯本地文件系统直读扫描，毫秒级还原全部磁盘卷、安装库与 Cask / Formula 包状态
    public func scanFast() -> BrewScanSnapshot {
        let startTime = CFAbsoluteTimeGetCurrent()
        let fm = FileManager.default

        let volResult = volumeService.discoverMountedVolumes()
        var volumesByID: [String: StorageVolume] = Dictionary(
            uniqueKeysWithValues: volResult.mountedVolumes.map { ($0.id, $0) }
        )
        let knownExternalRecords = volResult.knownExternalRecords

        let prefixes = discoverBrewPrefixes(mountedVolumes: volResult.mountedVolumes, fileManager: fm)
        var librariesByID: [String: InstallLibrary] = [:]

        // 1. 预注册默认 /Applications、自动发现的软链桥以及用户保存的外接安装库
        _ = Self.registerOrFetchLibrary(
            configuredPath: libraryService.applicationsRootPath,
            kind: .caskAppDir,
            preferredTitle: "系统应用程序 (/Applications)",
            librariesByID: &librariesByID,
            volumesByID: &volumesByID,
            knownExternalRecords: knownExternalRecords
        )
        for (bridgePath, _) in libraryService.discoverSymlinkBridgesInApplications() {
            _ = Self.registerOrFetchLibrary(
                configuredPath: bridgePath,
                kind: .caskAppDir,
                librariesByID: &librariesByID,
                volumesByID: &volumesByID,
                knownExternalRecords: knownExternalRecords
            )
        }
        for saved in libraryService.loadSavedLibraries() {
            _ = Self.registerOrFetchLibrary(
                configuredPath: saved.configuredPath,
                kind: .caskAppDir,
                preferredTitle: saved.displayName,
                isUserRegistered: true,
                librariesByID: &librariesByID,
                volumesByID: &volumesByID,
                knownExternalRecords: knownExternalRecords
            )
        }

        // 读取上次缓存的体积，使二次启动连软件大小也能瞬间渲染
        let sizeCache = loadSizeCache()
        var allPackages: [BrewPackage] = []

        // 2. 遍历所有发现的 Homebrew Prefix
        for prefix in prefixes {
            let subSymlinksIndex = buildPrefixSubSymlinksIndex(brewPrefix: prefix, fileManager: fm)

            let caskroomPath = "\(prefix)/Caskroom"
            if fm.fileExists(atPath: caskroomPath) {
                let caskroomLib = Self.registerOrFetchLibrary(
                    configuredPath: caskroomPath,
                    kind: .brewCaskroom,
                    librariesByID: &librariesByID,
                    volumesByID: &volumesByID,
                    knownExternalRecords: knownExternalRecords
                )
                let casks = scanCaskroom(
                    brewPrefix: prefix,
                    caskroomPath: caskroomPath,
                    caskroomLibrary: caskroomLib,
                    subSymlinksIndex: subSymlinksIndex,
                    sizeCache: sizeCache,
                    librariesByID: &librariesByID,
                    volumesByID: &volumesByID,
                    knownExternalRecords: knownExternalRecords,
                    fileManager: fm
                )
                allPackages.append(contentsOf: casks)
            }

            let cellarPath = "\(prefix)/Cellar"
            if fm.fileExists(atPath: cellarPath) {
                let cellarLib = Self.registerOrFetchLibrary(
                    configuredPath: cellarPath,
                    kind: .brewCellar,
                    librariesByID: &librariesByID,
                    volumesByID: &volumesByID,
                    knownExternalRecords: knownExternalRecords
                )
                let formulae = scanCellar(
                    brewPrefix: prefix,
                    cellarPath: cellarPath,
                    cellarLibrary: cellarLib,
                    sizeCache: sizeCache,
                    volumesByID: &volumesByID,
                    knownExternalRecords: knownExternalRecords,
                    fileManager: fm
                )
                allPackages.append(contentsOf: formulae)
            }
        }

        // 汇总已缓存的各卷 Brew 占用空间
        recomputeVolumeBrewBytes(volumesByID: &volumesByID, packages: allPackages)

        let sortedVolumes = volumesByID.values.sorted { lhs, rhs in
            if lhs.isInternal != rhs.isInternal { return lhs.isInternal }
            if lhs.isMounted != rhs.isMounted { return lhs.isMounted }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }

        let sortedLibraries = librariesByID.values.sorted { lhs, rhs in
            if lhs.kind != rhs.kind {
                return lhs.kind.rawValue < rhs.kind.rawValue
            }
            if lhs.configuredPath == "/Applications" { return true }
            if rhs.configuredPath == "/Applications" { return false }
            return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
        }

        allPackages.sort { lhs, rhs in
            if lhs.kind.isCask != rhs.kind.isCask { return lhs.kind.isCask }
            return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
        }

        let elapsedMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0
        return BrewScanSnapshot(
            brewPrefixes: prefixes,
            volumes: sortedVolumes,
            libraries: sortedLibraries,
            packages: allPackages,
            scannedAt: Date(),
            scanDurationMs: elapsedMs
        )
    }

    // MARK: - L2 后台异步计算真实磁盘体积与补充本地描述

    public func computeSizesAndDescriptions(
        for snapshot: BrewScanSnapshot,
        includeBrewDescriptions: Bool = true
    ) async -> BrewScanSnapshot {
        var cache = loadSizeCache()
        let packages = snapshot.packages

        // 1. 多核并发统计每个包的磁盘真实分配空间
        let computedSizes: [(String, Int64?, Int64?, [String: DiskSizeCacheEntry])] = await withTaskGroup(
            of: (String, Int64?, Int64?, [String: DiskSizeCacheEntry]).self
        ) { group in
            for pkg in packages {
                let existingEntry = cache[pkg.resolvedPhysicalPath]
                let existingAuxEntry = cache["aux:\(pkg.containerDirectoryPath)"]
                group.addTask {
                    var updates: [String: DiskSizeCacheEntry] = [:]
                    let primaryBytes: Int64?
                    if pkg.isVolumeMounted {
                        let (bytes, entry) = Self.measureAllocatedBytes(
                            atPath: pkg.resolvedPhysicalPath,
                            cachedEntry: existingEntry
                        )
                        primaryBytes = bytes
                        if let entry {
                            updates[pkg.resolvedPhysicalPath] = entry
                        }
                    } else {
                        primaryBytes = existingEntry?.allocatedBytes
                    }

                    let auxBytes: Int64?
                    if pkg.kind == .caskApp {
                        let (bytes, entry) = Self.measureAllocatedBytesExcludingSymlinks(
                            caskVersionContainerPath: pkg.containerDirectoryPath,
                            cachedEntry: existingAuxEntry
                        )
                        auxBytes = bytes
                        if let entry {
                            updates["aux:\(pkg.containerDirectoryPath)"] = entry
                        }
                    } else {
                        auxBytes = nil
                    }
                    return (pkg.id, primaryBytes, auxBytes, updates)
                }
            }

            var results: [(String, Int64?, Int64?, [String: DiskSizeCacheEntry])] = []
            results.reserveCapacity(packages.count)
            for await item in group {
                results.append(item)
            }
            return results
        }

        var sizeMap: [String: (Int64?, Int64?)] = [:]
        for (pkgID, mainSize, auxSize, newEntries) in computedSizes {
            sizeMap[pkgID] = (mainSize, auxSize)
            for (k, v) in newEntries {
                cache[k] = v
            }
        }
        saveSizeCache(cache)

        // 2. 可选离线读取 brew 本地描述（HOMEBREW_NO_AUTO_UPDATE=1，完全不联网）
        var descMap: [String: (name: String?, desc: String?)] = [:]
        if includeBrewDescriptions, let primaryPrefix = snapshot.brewPrefixes.first {
            descMap = Self.loadOfflineBrewDescriptions(brewPrefix: primaryPrefix)
        }

        var enrichedPackages = snapshot.packages
        for idx in enrichedPackages.indices {
            let pkgID = enrichedPackages[idx].id
            if let (mainSize, auxSize) = sizeMap[pkgID] {
                enrichedPackages[idx].diskSizeBytes = mainSize
                enrichedPackages[idx].caskroomAuxBytes = auxSize
            }
            let key = "\(enrichedPackages[idx].kind.isCask ? "cask" : "formula"):\(enrichedPackages[idx].token)"
            if let meta = descMap[key] {
                if let desc = meta.desc, !desc.isEmpty {
                    enrichedPackages[idx].summaryDescription = desc
                }
                if let officialName = meta.name,
                   !officialName.isEmpty,
                   enrichedPackages[idx].displayName == enrichedPackages[idx].token {
                    enrichedPackages[idx].displayName = officialName
                }
            }
        }

        var volumesByID = Dictionary(uniqueKeysWithValues: snapshot.volumes.map { ($0.id, $0) })
        recomputeVolumeBrewBytes(volumesByID: &volumesByID, packages: enrichedPackages)
        let updatedVolumes = snapshot.volumes.map { volumesByID[$0.id] ?? $0 }

        return BrewScanSnapshot(
            brewPrefixes: snapshot.brewPrefixes,
            volumes: updatedVolumes,
            libraries: snapshot.libraries,
            packages: enrichedPackages,
            scannedAt: Date(),
            scanDurationMs: snapshot.scanDurationMs
        )
    }

    // MARK: - Homebrew Prefix 发现（支持主实例与外接盘副实例）

    private func discoverBrewPrefixes(mountedVolumes: [StorageVolume], fileManager: FileManager) -> [String] {
        if let customBrewPrefixes {
            return customBrewPrefixes.map(SymlinkResolver.normalizeLexicalPath)
        }
        var candidates: [String] = [
            "/opt/homebrew",
            "/usr/local"
        ]
        for vol in mountedVolumes where !vol.isInternal && vol.isMounted {
            candidates.append("\(vol.mountPoint)/homebrew")
            candidates.append("\(vol.mountPoint)/opt/homebrew")
            candidates.append("\(vol.mountPoint)/Homebrew")
        }

        var valid: [String] = []
        var seenReal = Set<String>()
        for path in candidates {
            let brewBin = "\(path)/bin/brew"
            let hasRepo = fileManager.fileExists(atPath: "\(path)/Cellar") || fileManager.fileExists(atPath: "\(path)/Caskroom")
            guard fileManager.isExecutableFile(atPath: brewBin) && hasRepo else { continue }
            let resolved = SymlinkResolver.resolveChain(path).finalPath
            if !seenReal.contains(resolved) {
                seenReal.insert(resolved)
                valid.append(SymlinkResolver.normalizeLexicalPath(path))
            }
        }
        return valid
    }

    // MARK: - 预索引指向 .app 内部的子制品软链（bin / man / completions）

    public func buildPrefixSubSymlinksIndex(brewPrefix: String, fileManager: FileManager = .default) -> [String: [SubSymlinkItem]] {
        var scanDirs: [String] = [
            "\(brewPrefix)/bin",
            "\(brewPrefix)/etc/bash_completion.d",
            "\(brewPrefix)/share/zsh/site-functions",
            "\(brewPrefix)/share/fish/vendor_completions.d",
            "\(brewPrefix)/share/pwsh/completions"
        ]
        for section in 1...8 {
            scanDirs.append("\(brewPrefix)/share/man/man\(section)")
        }

        // key: 标准化后的 .app 路径（同时按字面路径与穿透软链后的物理路径双键索引）
        var index: [String: [SubSymlinkItem]] = [:]

        for dir in scanDirs {
            guard let entries = try? fileManager.contentsOfDirectory(atPath: dir) else { continue }
            for name in entries where !name.hasPrefix(".") {
                let linkPath = "\(dir)/\(name)"
                guard SymlinkResolver.isSymbolicLink(atPath: linkPath, fileManager: fileManager),
                      let rawTarget = try? fileManager.destinationOfSymbolicLink(atPath: linkPath) else {
                    continue
                }
                let absTarget: String
                if rawTarget.hasPrefix("/") {
                    absTarget = SymlinkResolver.normalizeLexicalPath(rawTarget)
                } else {
                    absTarget = SymlinkResolver.normalizeLexicalPath((dir as NSString).appendingPathComponent(rawTarget))
                }

                guard let split = Self.extractAppBundleSplit(fromPath: absTarget) else { continue }
                let item = SubSymlinkItem(
                    linkPath: linkPath,
                    targetPath: absTarget,
                    relativeSubpathInApp: split.relativeSubpath,
                    ownerAppBundleName: split.bundleName
                )
                index[split.appBundlePath, default: []].append(item)

                let resolvedAppPath = SymlinkResolver.resolveChain(split.appBundlePath).finalPath
                if resolvedAppPath != split.appBundlePath {
                    index[resolvedAppPath, default: []].append(item)
                }
            }
        }
        return index
    }

    public static func extractAppBundleSplit(fromPath fullPath: String) -> (appBundlePath: String, bundleName: String, relativeSubpath: String)? {
        guard let range = fullPath.range(of: ".app/") else { return nil }
        let appPath = String(fullPath[..<range.upperBound].dropLast()) // 包含 .app
        let subpath = String(fullPath[range.upperBound...])
        let bundleName = (appPath as NSString).lastPathComponent
        guard !subpath.isEmpty else { return nil }
        return (appPath, bundleName, subpath)
    }

    // MARK: - Caskroom 扫描与健康度评估

    private static func registerOrFetchLibrary(
        configuredPath: String,
        kind: InstallLibraryKind,
        preferredTitle: String? = nil,
        isUserRegistered: Bool = false,
        librariesByID: inout [String: InstallLibrary],
        volumesByID: inout [String: StorageVolume],
        knownExternalRecords: [String: KnownExternalVolumeRecord]
    ) -> InstallLibrary {
        let normConfig = SymlinkResolver.normalizeLexicalPath(configuredPath)
        let libID = LibraryManagerService.libraryID(kind: kind, configuredPath: normConfig)
        if var existing = librariesByID[libID] {
            if isUserRegistered { existing.isUserRegistered = true }
            if let preferredTitle, !preferredTitle.isEmpty, existing.isUserRegistered == false {
                existing.displayName = preferredTitle
            }
            librariesByID[libID] = existing
            return existing
        }

        let chain = SymlinkResolver.resolveChain(normConfig)
        let (vol, offlineVol) = VolumeMonitorService.attributeVolume(
            forResolvedPath: chain.finalPath,
            mountedVolumes: Array(volumesByID.values),
            knownExternalRecords: knownExternalRecords
        )
        if let offlineVol, volumesByID[offlineVol.id] == nil {
            volumesByID[offlineVol.id] = offlineVol
        }

        let isBridge = normConfig != chain.finalPath
        let title: String
        if let preferredTitle, !preferredTitle.isEmpty {
            title = preferredTitle
        } else {
            switch kind {
            case .caskAppDir:
                if normConfig == "/Applications" {
                    title = "系统应用程序 (/Applications)"
                } else if normConfig == SymlinkResolver.normalizeLexicalPath("~/Applications") {
                    title = "用户应用程序 (~/Applications)"
                } else {
                    title = "\((normConfig as NSString).lastPathComponent) 应用库"
                }
            case .brewCaskroom:
                title = "Caskroom 核心库"
            case .brewCellar:
                title = "Cellar 命令行库"
            }
        }

        let lib = InstallLibrary(
            id: libID,
            displayName: title,
            configuredPath: normConfig,
            resolvedPhysicalPath: chain.finalPath,
            volumeID: vol.id,
            kind: kind,
            isSymlinkBridge: isBridge,
            isVolumeMounted: vol.isMounted,
            isUserRegistered: isUserRegistered
        )
        librariesByID[libID] = lib
        return lib
    }

    private func scanCaskroom(
        brewPrefix: String,
        caskroomPath: String,
        caskroomLibrary: InstallLibrary,
        subSymlinksIndex: [String: [SubSymlinkItem]],
        sizeCache: [String: DiskSizeCacheEntry],
        librariesByID: inout [String: InstallLibrary],
        volumesByID: inout [String: StorageVolume],
        knownExternalRecords: [String: KnownExternalVolumeRecord],
        fileManager: FileManager
    ) -> [BrewPackage] {
        guard let tokens = try? fileManager.contentsOfDirectory(atPath: caskroomPath) else { return [] }
        var results: [BrewPackage] = []

        for token in tokens where !token.hasPrefix(".") {
            let caskDir = "\(caskroomPath)/\(token)"
            // 对齐 Homebrew caskroom.rb:26 —— Caskroom/<token> 不能是符号链接且必须是目录
            guard !SymlinkResolver.isSymbolicLink(atPath: caskDir, fileManager: fileManager) else { continue }
            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: caskDir, isDirectory: &isDir), isDir.boolValue else { continue }

            // 定位版本目录（排除 .metadata 和 *.upgrading）
            let children = (try? fileManager.contentsOfDirectory(atPath: caskDir)) ?? []
            let versionDirs = children.filter { !$0.hasPrefix(".") && !$0.hasSuffix(".upgrading") }

            let metadataDir = "\(caskDir)/.metadata"
            let receiptPath = "\(metadataDir)/INSTALL_RECEIPT.json"
            let configPath = "\(metadataDir)/config.json"

            let receiptJSON = Self.readJSONDictionary(atPath: receiptPath)
            let configJSON = Self.readJSONDictionary(atPath: configPath)

            let receiptVersion = (receiptJSON?["source"] as? [String: Any])?["version"] as? String
            let installedVersion: String
            if let receiptVersion, versionDirs.contains(receiptVersion) {
                installedVersion = receiptVersion
            } else if let latestVerDir = versionDirs.sorted().last {
                installedVersion = latestVerDir
            } else {
                // 如 antigravity-cli 等仅残留空 .metadata 且无有效安装版本目录的孤儿项，跳过避免假阳性
                continue
            }

            let versionContainerPath = "\(caskDir)/\(installedVersion)"
            let installedCaskfilePath = Self.findInstalledCaskfile(
                metadataDir: metadataDir,
                version: installedVersion,
                token: token,
                fileManager: fileManager
            )

            let installedOnRequest = (receiptJSON?["installed_on_request"] as? Bool) ?? true
            let installedTime = (receiptJSON?["time"] as? TimeInterval).map { Date(timeIntervalSince1970: $0) }
            let tapName = (receiptJSON?["source"] as? [String: Any])?["tap"] as? String

            // 解析 config.json 中的 explicit.appdir 与 env.appdir
            let explicitDict = configJSON?["explicit"] as? [String: Any]
            let envDict = configJSON?["env"] as? [String: Any]
            let explicitAppDir = (explicitDict?["appdir"] as? String).map(SymlinkResolver.normalizeLexicalPath)
            let envAppDir = (envDict?["appdir"] as? String).map(SymlinkResolver.normalizeLexicalPath)

            // 解析 INSTALL_RECEIPT.json 中的 uninstall_artifacts
            let artifactInfo = Self.inspectReceiptArtifacts(receiptJSON: receiptJSON)

            // 扫描版本目录内所有指向外部的 .app 回指软链
            let versionItems = (try? fileManager.contentsOfDirectory(atPath: versionContainerPath)) ?? []
            var appBundles: [CaskAppBundleRecord] = []
            var hasPkgFile = false

            for item in versionItems where !item.hasPrefix(".") {
                if item.hasSuffix(".pkg") {
                    hasPkgFile = true
                }
                guard item.hasSuffix(".app") else { continue }
                let itemPath = "\(versionContainerPath)/\(item)"
                if SymlinkResolver.isSymbolicLink(atPath: itemPath, fileManager: fileManager),
                   let rawDest = try? fileManager.destinationOfSymbolicLink(atPath: itemPath) {
                    let configuredTarget = rawDest.hasPrefix("/")
                        ? SymlinkResolver.normalizeLexicalPath(rawDest)
                        : SymlinkResolver.normalizeLexicalPath((versionContainerPath as NSString).appendingPathComponent(rawDest))
                    let chain = SymlinkResolver.resolveChain(configuredTarget)
                    let bundleID = chain.targetExists ? Self.readAppInfoPlist(appPath: chain.finalPath).bundleID : nil
                    appBundles.append(
                        CaskAppBundleRecord(
                            bundleName: item,
                            caskroomSymlinkPath: itemPath,
                            configuredTargetPath: configuredTarget,
                            resolvedPhysicalPath: chain.finalPath,
                            bundleIdentifier: bundleID
                        )
                    )
                }
            }

            // 判定 Cask 具体子类型
            let kind: BrewPackageKind
            if artifactInfo.hasPkgOrSystemInstaller || hasPkgFile {
                kind = .caskPkg
            } else if !appBundles.isEmpty || !artifactInfo.declaredAppNames.isEmpty {
                kind = .caskApp
            } else {
                kind = .caskBinary
            }

            if kind == .caskApp, let primaryApp = appBundles.first {
                let fullChain = SymlinkResolver.resolveChain(primaryApp.caskroomSymlinkPath)
                let actualAppDir = SymlinkResolver.normalizeLexicalPath(
                    (primaryApp.configuredTargetPath as NSString).deletingLastPathComponent
                )
                let appLib = Self.registerOrFetchLibrary(
                    configuredPath: actualAppDir,
                    kind: .caskAppDir,
                    librariesByID: &librariesByID,
                    volumesByID: &volumesByID,
                    knownExternalRecords: knownExternalRecords
                )
                let (vol, offlineVol) = VolumeMonitorService.attributeVolume(
                    forResolvedPath: primaryApp.resolvedPhysicalPath,
                    mountedVolumes: Array(volumesByID.values),
                    knownExternalRecords: knownExternalRecords
                )
                if let offlineVol, volumesByID[offlineVol.id] == nil {
                    volumesByID[offlineVol.id] = offlineVol
                }

                // 读取应用显示名
                let plistMeta = vol.isMounted
                    ? Self.readAppInfoPlist(appPath: primaryApp.resolvedPhysicalPath)
                    : (displayName: nil, bundleID: nil)
                let fallbackTitle = (primaryApp.bundleName as NSString).deletingPathExtension
                let displayName = plistMeta.displayName ?? fallbackTitle

                // 收集关联的 bin / man / completion 软链
                var collectedLinks: [String: SubSymlinkItem] = [:]
                for bundle in appBundles {
                    for link in subSymlinksIndex[bundle.configuredTargetPath] ?? [] {
                        collectedLinks[link.linkPath] = link
                    }
                    for link in subSymlinksIndex[bundle.resolvedPhysicalPath] ?? [] {
                        collectedLinks[link.linkPath] = link
                    }
                }
                let subSymlinks = collectedLinks.values.sorted { $0.linkPath < $1.linkPath }

                // 计算路径固化健康状态
                let health: CaskConfigHealth
                if vol.isMounted && !fullChain.targetExists {
                    health = .brokenSymlink
                } else if let explicitAppDir, !explicitAppDir.isEmpty {
                    if explicitAppDir == actualAppDir {
                        health = .pinnedExplicit
                    } else {
                        health = .mismatch(recordedExplicit: explicitAppDir, actualAppDir: actualAppDir)
                    }
                } else if let envAppDir, !envAppDir.isEmpty {
                    health = .driftRiskEnvOnly(envAppDir: envAppDir)
                } else {
                    health = .driftRiskImplicitDefault
                }

                // 计算跨盘迁移可用性与稳定性提示
                let migratability: PackageMigratability
                if !vol.isMounted {
                    migratability = .offlineVolume("所属外接硬盘「\(vol.name)」未连接，连接硬盘后可执行迁移。")
                } else if health == .brokenSymlink {
                    migratability = .locked("目标应用包不存在（软链已断开），请先通过 Brew 重装修复。")
                } else if let stabilityReason = Self.evaluateStabilityNote(token: token, artifactInfo: artifactInfo) {
                    migratability = .supportedWithStabilityNote(stabilityReason)
                } else {
                    migratability = .supported
                }

                let cachedBytes = sizeCache[primaryApp.resolvedPhysicalPath]?.allocatedBytes
                let cachedAux = sizeCache["aux:\(versionContainerPath)"]?.allocatedBytes

                results.append(
                    BrewPackage(
                        id: "\(brewPrefix):cask:\(token)",
                        token: token,
                        displayName: displayName,
                        kind: .caskApp,
                        brewPrefix: brewPrefix,
                        installedVersion: installedVersion,
                        installedTime: installedTime,
                        installedOnRequest: installedOnRequest,
                        tapName: tapName,
                        primaryConfiguredPath: primaryApp.configuredTargetPath,
                        resolvedPhysicalPath: primaryApp.resolvedPhysicalPath,
                        symlinkHops: fullChain.hops,
                        volumeID: vol.id,
                        volumeName: vol.name,
                        isInternalVolume: vol.isInternal,
                        isVolumeMounted: vol.isMounted,
                        libraryID: appLib.id,
                        configuredAppDir: actualAppDir,
                        iconSourcePath: vol.isMounted ? primaryApp.resolvedPhysicalPath : nil,
                        diskSizeBytes: cachedBytes,
                        caskroomAuxBytes: cachedAux,
                        containerDirectoryPath: versionContainerPath,
                        metadataConfigPath: configPath,
                        installReceiptPath: receiptPath,
                        installedCaskfilePath: installedCaskfilePath,
                        appBundles: appBundles,
                        subSymlinks: subSymlinks,
                        configHealth: health,
                        migratability: migratability
                    )
                )
            } else {
                // caskPkg 或 caskBinary（本体存放在 Caskroom 或系统根目录）
                let chain = SymlinkResolver.resolveChain(versionContainerPath)
                let (vol, offlineVol) = VolumeMonitorService.attributeVolume(
                    forResolvedPath: chain.finalPath,
                    mountedVolumes: Array(volumesByID.values),
                    knownExternalRecords: knownExternalRecords
                )
                if let offlineVol, volumesByID[offlineVol.id] == nil {
                    volumesByID[offlineVol.id] = offlineVol
                }

                let lockReason: String
                switch kind {
                case .caskPkg:
                    lockReason = "系统安装包 (.pkg) 由 macOS Installer 写入系统盘收据与扩展目录，强行移动会破坏软件功能及卸载记录，已安全锁定。"
                case .caskBinary:
                    lockReason = "纯命令行二进制型 Cask，无 .app 包（--appdir 对其无效，且 Homebrew 禁止软链 Caskroom 子目录）。"
                default:
                    lockReason = "当前未检测到标准 .app 回指软链，已锁定。"
                }

                let cachedBytes = sizeCache[chain.finalPath]?.allocatedBytes

                results.append(
                    BrewPackage(
                        id: "\(brewPrefix):cask:\(token)",
                        token: token,
                        displayName: token,
                        kind: kind,
                        brewPrefix: brewPrefix,
                        installedVersion: installedVersion,
                        installedTime: installedTime,
                        installedOnRequest: installedOnRequest,
                        tapName: tapName,
                        primaryConfiguredPath: versionContainerPath,
                        resolvedPhysicalPath: chain.finalPath,
                        symlinkHops: chain.hops,
                        volumeID: vol.id,
                        volumeName: vol.name,
                        isInternalVolume: vol.isInternal,
                        isVolumeMounted: vol.isMounted,
                        libraryID: caskroomLibrary.id,
                        configuredAppDir: nil,
                        iconSourcePath: nil,
                        diskSizeBytes: cachedBytes,
                        caskroomAuxBytes: nil,
                        containerDirectoryPath: versionContainerPath,
                        metadataConfigPath: configPath,
                        installReceiptPath: receiptPath,
                        installedCaskfilePath: installedCaskfilePath,
                        appBundles: [],
                        subSymlinks: [],
                        configHealth: .notApplicable,
                        migratability: .locked(lockReason)
                    )
                )
            }
        }
        return results
    }

    // MARK: - Cellar (Formula) 扫描

    private func scanCellar(
        brewPrefix: String,
        cellarPath: String,
        cellarLibrary: InstallLibrary,
        sizeCache: [String: DiskSizeCacheEntry],
        volumesByID: inout [String: StorageVolume],
        knownExternalRecords: [String: KnownExternalVolumeRecord],
        fileManager: FileManager
    ) -> [BrewPackage] {
        guard let names = try? fileManager.contentsOfDirectory(atPath: cellarPath) else { return [] }
        var results: [BrewPackage] = []

        for name in names where !name.hasPrefix(".") {
            let rackPath = "\(cellarPath)/\(name)"
            // 对齐 Homebrew formula.rb:2869 —— 忽略符号链接与非目录
            guard !SymlinkResolver.isSymbolicLink(atPath: rackPath, fileManager: fileManager) else { continue }
            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: rackPath, isDirectory: &isDir), isDir.boolValue else { continue }

            let versions = ((try? fileManager.contentsOfDirectory(atPath: rackPath)) ?? [])
                .filter { !$0.hasPrefix(".") }
                .sorted()
            guard !versions.isEmpty else { continue }

            // 优先匹配 opt/<name> 指向的激活版本
            let optLink = "\(brewPrefix)/opt/\(name)"
            let activeVersion: String
            if let optDest = try? fileManager.destinationOfSymbolicLink(atPath: optLink) {
                let candidate = (optDest as NSString).lastPathComponent
                activeVersion = versions.contains(candidate) ? candidate : versions.last!
            } else {
                activeVersion = versions.last!
            }

            let kegPath = "\(rackPath)/\(activeVersion)"
            let receiptPath = "\(kegPath)/INSTALL_RECEIPT.json"
            let receiptJSON = Self.readJSONDictionary(atPath: receiptPath)
            let installedOnRequest = (receiptJSON?["installed_on_request"] as? Bool) ?? false
            let installedTime = (receiptJSON?["time"] as? TimeInterval).map { Date(timeIntervalSince1970: $0) }
            let tapName = (receiptJSON?["source"] as? [String: Any])?["tap"] as? String

            let chain = SymlinkResolver.resolveChain(kegPath)
            let (vol, offlineVol) = VolumeMonitorService.attributeVolume(
                forResolvedPath: chain.finalPath,
                mountedVolumes: Array(volumesByID.values),
                knownExternalRecords: knownExternalRecords
            )
            if let offlineVol, volumesByID[offlineVol.id] == nil {
                volumesByID[offlineVol.id] = offlineVol
            }

            // 统计整个 rack（含所有已装历史版本）的磁盘占用
            let rackChain = SymlinkResolver.resolveChain(rackPath)
            let cachedBytes = sizeCache[rackChain.finalPath]?.allocatedBytes

            results.append(
                BrewPackage(
                    id: "\(brewPrefix):formula:\(name)",
                    token: name,
                    displayName: name,
                    kind: .formula,
                    brewPrefix: brewPrefix,
                    installedVersion: activeVersion,
                    installedTime: installedTime,
                    installedOnRequest: installedOnRequest,
                    tapName: tapName,
                    primaryConfiguredPath: rackPath,
                    resolvedPhysicalPath: rackChain.finalPath,
                    symlinkHops: rackChain.hops,
                    volumeID: vol.id,
                    volumeName: vol.name,
                    isInternalVolume: vol.isInternal,
                    isVolumeMounted: vol.isMounted,
                    libraryID: cellarLibrary.id,
                    configuredAppDir: nil,
                    iconSourcePath: nil,
                    diskSizeBytes: cachedBytes,
                    caskroomAuxBytes: nil,
                    containerDirectoryPath: kegPath,
                    metadataConfigPath: nil,
                    installReceiptPath: receiptPath,
                    installedCaskfilePath: nil,
                    appBundles: [],
                    subSymlinks: [],
                    configHealth: .notApplicable,
                    migratability: .locked("Formula 命令行工具与动态库绑定于当前 Brew Cellar 前缀（Homebrew keg.rb 禁止单包跨盘软链）。")
                )
            )
        }
        return results
    }

    // MARK: - 辅助解析方法

    private struct ReceiptArtifactSummary {
        var declaredAppNames: [String] = []
        var hasPkgOrSystemInstaller = false
        var hasLaunchctl = false
        var hasLoginItem = false
    }

    private static func inspectReceiptArtifacts(receiptJSON: [String: Any]?) -> ReceiptArtifactSummary {
        var summary = ReceiptArtifactSummary()
        guard let artifacts = receiptJSON?["uninstall_artifacts"] as? [[String: Any]] else {
            return summary
        }
        for entry in artifacts {
            if let apps = entry["app"] as? [Any] {
                for raw in apps {
                    if let name = raw as? String {
                        summary.declaredAppNames.append(name)
                    }
                }
            }
            if entry["pkg"] != nil || entry["installer"] != nil {
                summary.hasPkgOrSystemInstaller = true
            }
            if let uninstallDirectives = entry["uninstall"] as? [[String: Any]] {
                for directive in uninstallDirectives {
                    if directive["pkgutil"] != nil || directive["kext"] != nil {
                        summary.hasPkgOrSystemInstaller = true
                    }
                    if directive["launchctl"] != nil {
                        summary.hasLaunchctl = true
                    }
                    if directive["login_item"] != nil {
                        summary.hasLoginItem = true
                    }
                }
            }
        }
        return summary
    }

    private static func evaluateStabilityNote(token: String, artifactInfo: ReceiptArtifactSummary) -> String? {
        if artifactInfo.hasLaunchctl || artifactInfo.hasLoginItem {
            return "该应用包含后台服务 (launchctl) 或登录自启项。迁往外接硬盘完全可用，但当外接盘未连接开机时无法自动启动；若追求全天候常驻稳定性，建议保留在系统盘。"
        }
        if stabilitySensitiveTokens.contains(token) {
            return "该应用属于常驻系统工具/容器环境。若日常脱离外接 SSD 使用电脑，建议保留在内置系统盘以获得最佳响应与自启稳定性。"
        }
        return nil
    }

    private static func findInstalledCaskfile(
        metadataDir: String,
        version: String,
        token: String,
        fileManager: FileManager
    ) -> String? {
        let verMetaDir = "\(metadataDir)/\(version)"
        guard let timestamps = try? fileManager.contentsOfDirectory(atPath: verMetaDir) else { return nil }
        for ts in timestamps.sorted().reversed() where !ts.hasPrefix(".") {
            let casksSub = "\(verMetaDir)/\(ts)/Casks"
            for ext in ["json", "internal.json", "rb"] {
                let candidate = "\(casksSub)/\(token).\(ext)"
                if fileManager.fileExists(atPath: candidate) {
                    return candidate
                }
            }
        }
        return nil
    }

    private static func readJSONDictionary(atPath path: String) -> [String: Any]? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return dict
    }

    private static func readAppInfoPlist(appPath: String) -> (displayName: String?, bundleID: String?) {
        let plistPath = "\(appPath)/Contents/Info.plist"
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: plistPath)),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            return (nil, nil)
        }
        let name = (plist["CFBundleDisplayName"] as? String)
            ?? (plist["CFBundleName"] as? String)
        let bundleID = plist["CFBundleIdentifier"] as? String
        return (name, bundleID)
    }

    private func recomputeVolumeBrewBytes(volumesByID: inout [String: StorageVolume], packages: [BrewPackage]) {
        for key in volumesByID.keys {
            volumesByID[key]?.brewAllocatedBytes = 0
        }
        for pkg in packages {
            if let size = pkg.diskSizeBytes {
                volumesByID[pkg.volumeID]?.brewAllocatedBytes += size
            }
            if let aux = pkg.caskroomAuxBytes, aux > 0 {
                volumesByID[StorageVolume.internalSystemID]?.brewAllocatedBytes += aux
            }
        }
    }

    // MARK: - 目录体积统计与缓存

    private static func measureAllocatedBytes(
        atPath path: String,
        cachedEntry: DiskSizeCacheEntry?
    ) -> (Int64?, DiskSizeCacheEntry?) {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: path) else {
            return (nil, nil)
        }
        let modTime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        if let cachedEntry, abs(cachedEntry.modTimestamp - modTime) < 0.5 {
            return (cachedEntry.allocatedBytes, nil)
        }

        let rootURL = URL(fileURLWithPath: path)
        let resourceKeys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .isSymbolicLinkKey,
            .totalFileAllocatedSizeKey,
            .fileAllocatedSizeKey,
            .fileSizeKey
        ]

        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir) else {
            return (nil, nil)
        }

        if !isDir.boolValue {
            let vals = try? rootURL.resourceValues(forKeys: resourceKeys)
            let bytes = Int64(vals?.totalFileAllocatedSize ?? vals?.fileAllocatedSize ?? vals?.fileSize ?? 0)
            let entry = DiskSizeCacheEntry(modTimestamp: modTime, allocatedBytes: bytes)
            return (bytes, entry)
        }

        var total: Int64 = 0
        if let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: Array(resourceKeys),
            options: []
        ) {
            for case let fileURL as URL in enumerator {
                guard let vals = try? fileURL.resourceValues(forKeys: resourceKeys) else { continue }
                if vals.isSymbolicLink == true {
                    enumerator.skipDescendants()
                    continue
                }
                if vals.isRegularFile == true {
                    total += Int64(vals.totalFileAllocatedSize ?? vals.fileAllocatedSize ?? vals.fileSize ?? 0)
                }
            }
        }
        let entry = DiskSizeCacheEntry(modTimestamp: modTime, allocatedBytes: total)
        return (total, entry)
    }

    private static func measureAllocatedBytesExcludingSymlinks(
        caskVersionContainerPath: String,
        cachedEntry: DiskSizeCacheEntry?
    ) -> (Int64?, DiskSizeCacheEntry?) {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: caskVersionContainerPath) else {
            return (nil, nil)
        }
        let modTime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        if let cachedEntry, abs(cachedEntry.modTimestamp - modTime) < 0.5 {
            return (cachedEntry.allocatedBytes, nil)
        }

        guard let children = try? fm.contentsOfDirectory(atPath: caskVersionContainerPath) else {
            return (0, DiskSizeCacheEntry(modTimestamp: modTime, allocatedBytes: 0))
        }
        var total: Int64 = 0
        for child in children where !child.hasPrefix(".") {
            let childPath = "\(caskVersionContainerPath)/\(child)"
            if SymlinkResolver.isSymbolicLink(atPath: childPath, fileManager: fm) {
                continue
            }
            let (subBytes, _) = measureAllocatedBytes(atPath: childPath, cachedEntry: nil)
            total += subBytes ?? 0
        }
        return (total, DiskSizeCacheEntry(modTimestamp: modTime, allocatedBytes: total))
    }

    private func loadSizeCache() -> [String: DiskSizeCacheEntry] {
        guard let data = try? Data(contentsOf: sizeCacheURL),
              let dict = try? JSONDecoder().decode([String: DiskSizeCacheEntry].self, from: data) else {
            return [:]
        }
        return dict
    }

    private func saveSizeCache(_ dict: [String: DiskSizeCacheEntry]) {
        do {
            try FileManager.default.createDirectory(at: cacheDirectoryURL, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(dict)
            try data.write(to: sizeCacheURL, options: .atomic)
        } catch {
            // 忽略缓存持久化失败
        }
    }

    private static func loadOfflineBrewDescriptions(brewPrefix: String) -> [String: (name: String?, desc: String?)] {
        let brewExecutable = "\(brewPrefix)/bin/brew"
        guard FileManager.default.isExecutableFile(atPath: brewExecutable) else { return [:] }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: brewExecutable)
        process.arguments = ["info", "--json=v2", "--installed"]
        var env = ProcessInfo.processInfo.environment
        env["HOMEBREW_NO_AUTO_UPDATE"] = "1"
        env["HOMEBREW_NO_INSTALL_FROM_API"] = nil
        env["HOMEBREW_NO_ANALYTICS"] = "1"
        env["HOMEBREW_NO_ENV_HINTS"] = "1"
        process.environment = env

        let outPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = Pipe()

        do {
            try process.run()
        } catch {
            return [:]
        }

        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }

        var map: [String: (name: String?, desc: String?)] = [:]
        if let casks = root["casks"] as? [[String: Any]] {
            for item in casks {
                guard let token = item["token"] as? String else { continue }
                let names = item["name"] as? [String]
                let desc = item["desc"] as? String
                map["cask:\(token)"] = (names?.first, desc)
            }
        }
        if let formulae = root["formulae"] as? [[String: Any]] {
            for item in formulae {
                guard let name = item["name"] as? String else { continue }
                let desc = item["desc"] as? String
                map["formula:\(name)"] = (name, desc)
            }
        }
        return map
    }
}
