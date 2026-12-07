import Darwin
import Foundation
import XCTest
@testable import BrewAppsCenterCore

final class BrewAppsCenterTests: XCTestCase {
    private var tempRootURL: URL!

    override func setUpWithError() throws {
        tempRootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("BrewAppsCenterTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRootURL, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRootURL {
            try? FileManager.default.removeItem(at: tempRootURL)
        }
    }

    // MARK: - 1. 逐跳软链解析与未挂载外接硬盘推导测试

    func testMultiHopSymlinkResolutionAndOfflineExternalVolumeAttribution() throws {
        let fm = FileManager.default
        let appsDir = tempRootURL.appendingPathComponent("Applications", isDirectory: true)
        let caskVerDir = tempRootURL.appendingPathComponent("Caskroom/demo/1.0.0", isDirectory: true)
        try fm.createDirectory(at: appsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: caskVerDir, withIntermediateDirectories: true)

        // 模拟 /Applications/FakeOfflineSSD-Apps -> /Volumes/__UnmountedTestSSD__/Applications
        let bridgePath = appsDir.appendingPathComponent("FakeOfflineSSD-Apps").path
        let offlineTargetDir = "/Volumes/__UnmountedTestSSD__/Applications"
        try fm.createSymbolicLink(atPath: bridgePath, withDestinationPath: offlineTargetDir)

        // 模拟 Caskroom/demo/1.0.0/Demo.app -> <appsDir>/FakeOfflineSSD-Apps/Demo.app
        let caskSymlink = caskVerDir.appendingPathComponent("Demo.app").path
        try fm.createSymbolicLink(atPath: caskSymlink, withDestinationPath: "\(bridgePath)/Demo.app")

        let chain = SymlinkResolver.resolveChain(caskSymlink)
        XCTAssertEqual(chain.hops.count, 3)
        XCTAssertEqual(chain.finalPath, "/Volumes/__UnmountedTestSSD__/Applications/Demo.app")
        XCTAssertFalse(chain.targetExists)

        let internalVol = StorageVolume(
            id: StorageVolume.internalSystemID,
            name: "Macintosh HD",
            mountPoint: "/",
            isInternal: true,
            isMounted: true
        )
        let (attributed, offlineSynthesized) = VolumeMonitorService.attributeVolume(
            forResolvedPath: chain.finalPath,
            mountedVolumes: [internalVol],
            knownExternalRecords: [:]
        )
        XCTAssertNotNil(offlineSynthesized)
        XCTAssertEqual(attributed.name, "__UnmountedTestSSD__")
        XCTAssertFalse(attributed.isMounted)
        XCTAssertFalse(attributed.isInternal)
    }

    // MARK: - 2. config.json 无转义斜杠固化测试

    func testConfigExplicitPinningPreservesFieldsWithoutEscapingSlashes() throws {
        let configURL = tempRootURL.appendingPathComponent("config.json")
        let initialJSON = """
        {"default":{"languages":["zh-Hans-CN"],"appdir":"/Applications"},"env":{"appdir":"/Applications/SSD-Apps"},"explicit":{}}
        """
        try initialJSON.data(using: .utf8)!.write(to: configURL)

        let rewriter = BrewMetadataRewriter()
        try rewriter.writeConfigExplicitAppDir(
            configPath: configURL.path,
            targetAppDir: "/Applications/SSD-Apps"
        )

        let rawAfter = try String(contentsOf: configURL, encoding: .utf8)
        XCTAssertFalse(rawAfter.contains("\\/"), "JSON 不得将斜杠转义为 \\/")
        XCTAssertTrue(rawAfter.contains("\"/Applications/SSD-Apps\""))

        let parsed = try JSONSerialization.jsonObject(with: Data(rawAfter.utf8)) as? [String: Any]
        let explicit = parsed?["explicit"] as? [String: Any]
        let def = parsed?["default"] as? [String: Any]
        XCTAssertEqual(explicit?["appdir"] as? String, "/Applications/SSD-Apps")
        XCTAssertEqual((def?["languages"] as? [String])?.first, "zh-Hans-CN")
    }

    // MARK: - 3. 8步无损双向跨盘迁移（含 xattr、子命令软链、收据路径同步）测试

    func testFullBidirectionalLosslessMigrationAndMetadataRewrite() async throws {
        let env = try buildMockBrewEnvironment()

        let scanner = env.makeScanner()
        let initialSnap = scanner.scanFast()
        guard let demoPkg = initialSnap.packages.first(where: { $0.token == "demo-editor" }) else {
            XCTFail("未扫描到模拟 Cask 包 demo-editor")
            return
        }

        XCTAssertEqual(demoPkg.kind, .caskApp)
        XCTAssertEqual(demoPkg.subSymlinks.count, 2)
        XCTAssertEqual(demoPkg.configuredAppDir, env.sysAppsDir)

        // 执行从系统应用库 -> 外接盘软链桥库迁移
        let engine = MigrationEngine(
            storageDirectoryURL: env.storageDir,
            applicationsRootPath: env.sysAppsDir,
            executor: PrivilegedExecutor(allowAdminPrompt: false, customBrewVerifier: { _, _, expected in
                XCTAssertEqual(expected, ["\(env.ssdBridgePath)/Demo Editor.app"])
            }),
            enableSystemRefresh: false
        )

        let targetLib = InstallLibrary(
            id: LibraryManagerService.libraryID(kind: .caskAppDir, configuredPath: env.ssdBridgePath),
            displayName: "SSD 软链桥库",
            configuredPath: env.ssdBridgePath,
            resolvedPhysicalPath: env.ssdPhysicalAppsDir,
            volumeID: "mock-ssd",
            kind: .caskAppDir,
            isSymlinkBridge: true,
            isVolumeMounted: true
        )
        let targetVol = StorageVolume(
            id: "mock-ssd",
            name: "SSD",
            mountPoint: env.ssdVolumeDir,
            isInternal: false,
            isMounted: true,
            totalBytes: 500_000_000_000,
            availableBytes: 400_000_000_000
        )

        let journal = await engine.migrateSinglePackage(
            package: demoPkg,
            targetLibrary: targetLib,
            targetVolume: targetVol,
            autoQuitRunningApps: false,
            onProgress: { _ in }
        )

        XCTAssertEqual(journal.phase, .completed, "迁移应成功完成，错误：\(journal.errorMessage ?? "无")")

        // 验证 1：源盘实体应用已彻底移除（不再在 /Applications 顶层残留软链，避免 macOS 聚焦搜索双图标），外接盘物理目录存在新包且 xattr 完整保留
        let oldAppPath = "\(env.sysAppsDir)/Demo Editor.app"
        let newPhysicalAppPath = "\(env.ssdPhysicalAppsDir)/Demo Editor.app"
        XCTAssertFalse(SymlinkResolver.isSymbolicLink(atPath: oldAppPath), "迁往外接盘后不应在 /Applications 顶层额外创建 .app 软链，以免与外接盘 Spotlight 索引冲突产生双图标")
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldAppPath), "源盘 /Applications 下的旧实体应用应已被安全移除")
        XCTAssertFalse(SymlinkResolver.isSymbolicLink(atPath: newPhysicalAppPath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: "\(newPhysicalAppPath)/Contents/Info.plist"))
        XCTAssertEqual(readXattr(path: newPhysicalAppPath, name: "com.brewappscenter.testxattr"), "preserved-ok")

        // 验证 2：Caskroom 回指软链指向新软链桥路径
        let caskLinkDest = try FileManager.default.destinationOfSymbolicLink(atPath: env.caskAppSymlinkPath)
        XCTAssertEqual(caskLinkDest, "\(env.ssdBridgePath)/Demo Editor.app")

        // 验证 3：bin 与 man 子制品软链均已重指且目标真实可读
        let binDest = try FileManager.default.destinationOfSymbolicLink(atPath: env.binSymlinkPath)
        XCTAssertEqual(binDest, "\(env.ssdBridgePath)/Demo Editor.app/Contents/Resources/bin/demo-code")
        XCTAssertTrue(FileManager.default.fileExists(atPath: env.binSymlinkPath))

        let manDest = try FileManager.default.destinationOfSymbolicLink(atPath: env.manSymlinkPath)
        XCTAssertEqual(manDest, "\(env.ssdBridgePath)/Demo Editor.app/Contents/Resources/man/demo.1")
        XCTAssertTrue(FileManager.default.fileExists(atPath: env.manSymlinkPath))

        // 验证 4：config.json 的 explicit.appdir 與 INSTALL_RECEIPT.json 路径均已同步
        let configText = try String(contentsOfFile: env.configPath, encoding: .utf8)
        XCTAssertTrue(configText.contains("\"explicit\":{\"appdir\":\"\(env.ssdBridgePath)\"}") || configText.contains("\"\(env.ssdBridgePath)\""))

        let receiptText = try String(contentsOfFile: env.receiptPath, encoding: .utf8)
        XCTAssertTrue(receiptText.contains("\(env.ssdBridgePath)/Demo Editor.app/Contents/Resources/bin/demo-code"))
        XCTAssertFalse(receiptText.contains("\(env.sysAppsDir)/Demo Editor.app"))

        // 验证反向迁回系统盘同样无损成功
        let afterSnap = scanner.scanFast()
        let movedPkg = try XCTUnwrap(afterSnap.packages.first(where: { $0.token == "demo-editor" }))
        XCTAssertEqual(movedPkg.configHealth, .pinnedExplicit)

        let sysLib = InstallLibrary(
            id: LibraryManagerService.libraryID(kind: .caskAppDir, configuredPath: env.sysAppsDir),
            displayName: "系统应用库",
            configuredPath: env.sysAppsDir,
            resolvedPhysicalPath: env.sysAppsDir,
            volumeID: StorageVolume.internalSystemID,
            kind: .caskAppDir,
            isSymlinkBridge: false,
            isVolumeMounted: true
        )
        let sysVol = StorageVolume(
            id: StorageVolume.internalSystemID,
            name: "Macintosh HD",
            mountPoint: "/",
            isInternal: true,
            isMounted: true,
            totalBytes: 500_000_000_000,
            availableBytes: 200_000_000_000
        )

        let engineBack = MigrationEngine(
            storageDirectoryURL: env.storageDir,
            applicationsRootPath: env.sysAppsDir,
            executor: PrivilegedExecutor(allowAdminPrompt: false, customBrewVerifier: { _, _, _ in }),
            enableSystemRefresh: false
        )
        let backJournal = await engineBack.migrateSinglePackage(
            package: movedPkg,
            targetLibrary: sysLib,
            targetVolume: sysVol,
            autoQuitRunningApps: false,
            onProgress: { _ in }
        )
        XCTAssertEqual(backJournal.phase, .completed)
        XCTAssertFalse(SymlinkResolver.isSymbolicLink(atPath: oldAppPath), "迁回系统盘后 /Applications 下应恢复为真实 .app 应用目录而非软链")
        XCTAssertTrue(FileManager.default.fileExists(atPath: "\(oldAppPath)/Contents/Info.plist"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: newPhysicalAppPath))
    }

    // MARK: - 4. 中途校验失败全自动回滚测试（确保源应用与全部软链字节级无损还原）

    func testAutomaticRollbackOnVerificationFailureLeavesSourceUntouched() async throws {
        let env = try buildMockBrewEnvironment()
        let originalConfigBytes = try Data(contentsOf: URL(fileURLWithPath: env.configPath))
        let originalReceiptBytes = try Data(contentsOf: URL(fileURLWithPath: env.receiptPath))

        let scanner = env.makeScanner()
        let demoPkg = try XCTUnwrap(scanner.scanFast().packages.first(where: { $0.token == "demo-editor" }))

        let failingEngine = MigrationEngine(
            storageDirectoryURL: env.storageDir,
            applicationsRootPath: env.sysAppsDir,
            executor: PrivilegedExecutor(allowAdminPrompt: false, customBrewVerifier: { _, _, _ in
                throw PrivilegedOperationError.brewVerificationMismatch(
                    expected: ["/expected/Demo Editor.app"],
                    actual: ["/wrong/Demo Editor.app"]
                )
            }),
            enableSystemRefresh: false
        )

        let targetLib = InstallLibrary(
            id: "caskAppDir:\(env.ssdBridgePath)",
            displayName: "SSD 库",
            configuredPath: env.ssdBridgePath,
            resolvedPhysicalPath: env.ssdPhysicalAppsDir,
            volumeID: "mock-ssd",
            kind: .caskAppDir,
            isSymlinkBridge: true,
            isVolumeMounted: true
        )
        let targetVol = StorageVolume(
            id: "mock-ssd",
            name: "SSD",
            mountPoint: env.ssdVolumeDir,
            isInternal: false,
            isMounted: true,
            totalBytes: 500_000_000_000,
            availableBytes: 400_000_000_000
        )

        let result = await failingEngine.migrateSinglePackage(
            package: demoPkg,
            targetLibrary: targetLib,
            targetVolume: targetVol,
            autoQuitRunningApps: false,
            onProgress: { _ in }
        )

        XCTAssertEqual(result.phase, .rolledBackSafe)
        // 源应用必须完好存在，目标盘残留必须被清除
        XCTAssertTrue(FileManager.default.fileExists(atPath: "\(env.sysAppsDir)/Demo Editor.app/Contents/Info.plist"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: "\(env.ssdPhysicalAppsDir)/Demo Editor.app"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: "\(env.ssdPhysicalAppsDir)/.Demo Editor.app.migrating"))

        // 元数据文件与所有软链必须 100% 字节级还原
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: env.configPath)), originalConfigBytes)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: env.receiptPath)), originalReceiptBytes)
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: env.caskAppSymlinkPath),
            "\(env.sysAppsDir)/Demo Editor.app"
        )
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: env.binSymlinkPath),
            "\(env.sysAppsDir)/Demo Editor.app/Contents/Resources/bin/demo-code"
        )
    }

    // MARK: - 5. 启动自愈防误删目标盘原有同名应用回归测试

    func testStartupRecoveryNeverDeletesPreexistingTargetAppWhenInterruptedInPrecheckingOrRollingBack() throws {
        let fm = FileManager.default
        let storageDir = tempRootURL.appendingPathComponent("RecoveryPrecheckGuard", isDirectory: true)
        let sourceAppsDir = tempRootURL.appendingPathComponent("SourceApps", isDirectory: true).path
        let targetAppsDir = tempRootURL.appendingPathComponent("TargetApps", isDirectory: true).path
        try fm.createDirectory(atPath: "\(sourceAppsDir)/Demo.app/Contents", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: "\(targetAppsDir)/Demo.app/Contents", withIntermediateDirectories: true)
        try "source-marker".write(toFile: "\(sourceAppsDir)/Demo.app/Contents/marker.txt", atomically: true, encoding: .utf8)
        try "preexisting-target-marker".write(toFile: "\(targetAppsDir)/Demo.app/Contents/marker.txt", atomically: true, encoding: .utf8)

        let sourcePath = "\(sourceAppsDir)/Demo.app"
        let targetPath = "\(targetAppsDir)/Demo.app"
        let stagingPath = "\(targetAppsDir)/.Demo.app.migrating"

        let engine = MigrationEngine(
            storageDirectoryURL: storageDir,
            applicationsRootPath: sourceAppsDir,
            executor: PrivilegedExecutor(allowAdminPrompt: false),
            enableSystemRefresh: false
        )

        // 场景 A：模拟旧版本在 .prechecking 阶段（不含 promotedTargetPaths / metadataModified 字段）崩溃落盘
        try fm.createDirectory(at: storageDir, withIntermediateDirectories: true)
        let legacyPrecheckingJSON = """
        [
          {
            "id": "\(UUID().uuidString)",
            "packageToken": "demo",
            "packageDisplayName": "Demo",
            "brewPrefix": "/opt/homebrew",
            "sourceVolumeName": "Macintosh HD",
            "targetVolumeName": "SSD",
            "sourceAppDir": "\(sourceAppsDir)",
            "targetAppDir": "\(targetAppsDir)",
            "estimatedSizeBytes": 1024,
            "phase": "1/8 环境与运行态预检",
            "startedAt": "2026-12-06T08:00:00Z",
            "bundleMappings": [
              {
                "bundleName": "Demo.app",
                "caskroomSymlinkPath": "/opt/homebrew/Caskroom/demo/1.0/Demo.app",
                "sourceConfiguredPath": "\(sourcePath)",
                "sourcePhysicalPath": "\(sourcePath)",
                "targetConfiguredPath": "\(targetPath)",
                "targetPhysicalPath": "\(targetPath)",
                "stagingPhysicalPath": "\(stagingPath)"
              }
            ],
            "symlinkSnapshots": [],
            "replacedLauncherSymlinks": []
          }
        ]
        """
        let journalFile = storageDir.appendingPathComponent("migration_journals.json")
        try legacyPrecheckingJSON.write(to: journalFile, atomically: true, encoding: .utf8)

        let recoveredPrecheck = engine.recoverIncompleteJournalsOnStartup()
        XCTAssertEqual(recoveredPrecheck.count, 1)
        XCTAssertEqual(recoveredPrecheck[0].phase, .failed)
        XCTAssertTrue(fm.fileExists(atPath: "\(targetPath)/Contents/marker.txt"), "目标盘原本就存在的同名 App 绝对不可被启动自愈误删")
        XCTAssertEqual(try String(contentsOfFile: "\(targetPath)/Contents/marker.txt", encoding: .utf8), "preexisting-target-marker")
        XCTAssertTrue(fm.fileExists(atPath: "\(sourcePath)/Contents/marker.txt"))

        // 场景 B：模拟旧版本预检抛出 targetPathAlreadyExists 后，在写入 .rollingBack 瞬间崩溃落盘
        let legacyRollingBackJSON = legacyPrecheckingJSON.replacingOccurrences(
            of: "1/8 环境与运行态预检",
            with: "异常自动回滚中"
        )
        try legacyRollingBackJSON.write(to: journalFile, atomically: true, encoding: .utf8)

        let recoveredRollingBack = engine.recoverIncompleteJournalsOnStartup()
        XCTAssertEqual(recoveredRollingBack.count, 1)
        XCTAssertTrue(fm.fileExists(atPath: "\(targetPath)/Contents/marker.txt"), "旧版 .rollingBack 未上架日志也不得误删目标盘已有同名 App")

        // 场景 C：模拟在 .cloningBundle 阶段中断（仅有 .migrating 暂存包，尚未上架目标路径）
        try fm.createDirectory(atPath: "\(stagingPath)/Contents", withIntermediateDirectories: true)
        let cloningEntry = MigrationJournalEntry(
            packageToken: "demo",
            packageDisplayName: "Demo",
            brewPrefix: "/opt/homebrew",
            sourceVolumeName: "Macintosh HD",
            targetVolumeName: "SSD",
            sourceAppDir: sourceAppsDir,
            targetAppDir: targetAppsDir,
            estimatedSizeBytes: 1024,
            phase: .cloningBundle,
            bundleMappings: [
                BundleMigrationMapping(
                    bundleName: "Demo.app",
                    bundleIdentifier: "com.example.demo",
                    caskroomSymlinkPath: "/opt/homebrew/Caskroom/demo/1.0/Demo.app",
                    sourceConfiguredPath: sourcePath,
                    sourcePhysicalPath: sourcePath,
                    targetConfiguredPath: targetPath,
                    targetPhysicalPath: targetPath,
                    stagingPhysicalPath: stagingPath
                )
            ],
            promotedTargetPaths: [],
            metadataModified: false
        )
        engine.saveJournals([cloningEntry])

        let recoveredCloning = engine.recoverIncompleteJournalsOnStartup()
        XCTAssertEqual(recoveredCloning.count, 1)
        XCTAssertEqual(recoveredCloning[0].phase, .rolledBackSafe)
        XCTAssertFalse(fm.fileExists(atPath: stagingPath), "暂存的 .migrating 目录应被清理")
        XCTAssertTrue(fm.fileExists(atPath: "\(targetPath)/Contents/marker.txt"), "未记录在 promotedTargetPaths 中的目标路径绝不可删除")

        // 场景 D：预检阶段中断且下次启动时源盘离线（source 不存在、target 存在原有同名应用），不得误判为 .completed
        let offlineSourcePrecheckEntry = MigrationJournalEntry(
            packageToken: "demo",
            packageDisplayName: "Demo",
            brewPrefix: "/opt/homebrew",
            sourceVolumeName: "OfflineDisk",
            targetVolumeName: "SSD",
            sourceAppDir: "/Volumes/__OfflineDisk__/Apps",
            targetAppDir: targetAppsDir,
            estimatedSizeBytes: 1024,
            phase: .prechecking,
            bundleMappings: [
                BundleMigrationMapping(
                    bundleName: "Demo.app",
                    bundleIdentifier: "com.example.demo",
                    caskroomSymlinkPath: "/opt/homebrew/Caskroom/demo/1.0/Demo.app",
                    sourceConfiguredPath: "/Volumes/__OfflineDisk__/Apps/Demo.app",
                    sourcePhysicalPath: "/Volumes/__OfflineDisk__/Apps/Demo.app",
                    targetConfiguredPath: targetPath,
                    targetPhysicalPath: targetPath,
                    stagingPhysicalPath: stagingPath
                )
            ],
            promotedTargetPaths: [],
            metadataModified: false
        )
        engine.saveJournals([offlineSourcePrecheckEntry])

        let recoveredOffline = engine.recoverIncompleteJournalsOnStartup()
        XCTAssertEqual(recoveredOffline.count, 1)
        XCTAssertEqual(recoveredOffline[0].phase, .failed, "预检阶段中断即使源盘离线也不得误判为已完成")
        XCTAssertTrue(fm.fileExists(atPath: "\(targetPath)/Contents/marker.txt"))
    }

    func testStartupRecoveryCleansPromotedTargetBundleAndRestoresLauncherSymlinkAfterStep4() throws {
        let fm = FileManager.default
        let storageDir = tempRootURL.appendingPathComponent("RecoveryPromotedCleanup", isDirectory: true)
        let sourceAppsDir = tempRootURL.appendingPathComponent("SSDApps", isDirectory: true).path
        let targetAppsDir = tempRootURL.appendingPathComponent("SysApps", isDirectory: true).path
        try fm.createDirectory(atPath: "\(sourceAppsDir)/Demo.app/Contents", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: "\(targetAppsDir)/Demo.app/Contents", withIntermediateDirectories: true)

        let sourcePath = "\(sourceAppsDir)/Demo.app"
        let targetPath = "\(targetAppsDir)/Demo.app"
        let stagingPath = "\(targetAppsDir)/.Demo.app.migrating"
        try fm.createDirectory(atPath: "\(stagingPath)/Contents", withIntermediateDirectories: true)

        let engine = MigrationEngine(
            storageDirectoryURL: storageDir,
            applicationsRootPath: targetAppsDir,
            executor: PrivilegedExecutor(allowAdminPrompt: false),
            enableSystemRefresh: false
        )

        let promotedEntry = MigrationJournalEntry(
            packageToken: "demo",
            packageDisplayName: "Demo",
            brewPrefix: "/opt/homebrew",
            sourceVolumeName: "SSD",
            targetVolumeName: "Macintosh HD",
            sourceAppDir: sourceAppsDir,
            targetAppDir: targetAppsDir,
            estimatedSizeBytes: 1024,
            phase: .verifyingBrewCLI,
            bundleMappings: [
                BundleMigrationMapping(
                    bundleName: "Demo.app",
                    bundleIdentifier: "com.example.demo",
                    caskroomSymlinkPath: "/opt/homebrew/Caskroom/demo/1.0/Demo.app",
                    sourceConfiguredPath: sourcePath,
                    sourcePhysicalPath: sourcePath,
                    targetConfiguredPath: targetPath,
                    targetPhysicalPath: targetPath,
                    stagingPhysicalPath: stagingPath
                )
            ],
            replacedLauncherSymlinks: [
                SymlinkSnapshot(linkPath: targetPath, originalTargetPath: sourcePath)
            ],
            promotedTargetPaths: [targetPath],
            metadataModified: false
        )
        engine.saveJournals([promotedEntry])

        let recovered = engine.recoverIncompleteJournalsOnStartup()
        XCTAssertEqual(recovered.count, 1)
        XCTAssertEqual(recovered[0].phase, .rolledBackSafe)
        XCTAssertFalse(fm.fileExists(atPath: stagingPath))
        XCTAssertTrue(SymlinkResolver.isSymbolicLink(atPath: targetPath), "由本次迁移上架的目标包应被移除并还原原有启动器软链")
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: targetPath), sourcePath)
        XCTAssertTrue(fm.fileExists(atPath: "\(sourcePath)/Contents"))
    }

    func testPrecheckConflictDoesNotPersistNonTerminalJournalOrDeletePreexistingTargetApp() async throws {
        let env = try buildMockBrewEnvironment()
        let fm = FileManager.default

        // 在目标盘提前放置一个原本就存在的同名应用
        let preexistingTargetApp = "\(env.ssdPhysicalAppsDir)/Demo Editor.app"
        try fm.createDirectory(atPath: "\(preexistingTargetApp)/Contents", withIntermediateDirectories: true)
        try "user-existing-app".write(
            toFile: "\(preexistingTargetApp)/Contents/existing.txt",
            atomically: true,
            encoding: .utf8
        )

        let scanner = env.makeScanner()
        let demoPkg = try XCTUnwrap(scanner.scanFast().packages.first(where: { $0.token == "demo-editor" }))

        let engine = MigrationEngine(
            storageDirectoryURL: env.storageDir,
            applicationsRootPath: env.sysAppsDir,
            executor: PrivilegedExecutor(allowAdminPrompt: false, customBrewVerifier: { _, _, _ in }),
            enableSystemRefresh: false
        )

        let targetLib = InstallLibrary(
            id: "caskAppDir:\(env.ssdBridgePath)",
            displayName: "SSD 库",
            configuredPath: env.ssdBridgePath,
            resolvedPhysicalPath: env.ssdPhysicalAppsDir,
            volumeID: "mock-ssd",
            kind: .caskAppDir,
            isSymlinkBridge: true,
            isVolumeMounted: true
        )
        let targetVol = StorageVolume(
            id: "mock-ssd",
            name: "SSD",
            mountPoint: env.ssdVolumeDir,
            isInternal: false,
            isMounted: true,
            totalBytes: 500_000_000_000,
            availableBytes: 400_000_000_000
        )

        let lock = NSLock()
        nonisolated(unsafe) var sawPersistedPrechecking = false
        nonisolated(unsafe) var sawRollingBackPhase = false

        let result = await engine.migrateSinglePackage(
            package: demoPkg,
            targetLibrary: targetLib,
            targetVolume: targetVol,
            autoQuitRunningApps: false,
            onProgress: { progressEntry in
                lock.lock()
                defer { lock.unlock() }
                if progressEntry.phase == .prechecking {
                    if !engine.loadJournals().isEmpty {
                        sawPersistedPrechecking = true
                    }
                }
                if progressEntry.phase == .rollingBack {
                    sawRollingBackPhase = true
                }
            }
        )

        XCTAssertEqual(result.phase, .failed)
        XCTAssertFalse(sawPersistedPrechecking, "预检阶段不得将非终态日志写入磁盘")
        XCTAssertFalse(sawRollingBackPhase, "预检直接拦截时不得进入 rollingBack 中间态")
        XCTAssertTrue(fm.fileExists(atPath: "\(preexistingTargetApp)/Contents/existing.txt"))
        XCTAssertEqual(try String(contentsOfFile: "\(preexistingTargetApp)/Contents/existing.txt", encoding: .utf8), "user-existing-app")

        // 即使再次触发启动自愈，也不会误删目标盘已有同名应用
        let recoveredAfter = engine.recoverIncompleteJournalsOnStartup()
        XCTAssertTrue(recoveredAfter.isEmpty)
        XCTAssertTrue(fm.fileExists(atPath: "\(preexistingTargetApp)/Contents/existing.txt"))
    }

    // MARK: - 6. 冗余顶层启动软链安全清理测试（防 Spotlight 双图标）

    func testRemoveRedundantApplicationsLauncherSymlinkOnlyRemovesMatchingSymlinks() throws {
        let fm = FileManager.default
        let appsDir = tempRootURL.appendingPathComponent("AppsCleanup", isDirectory: true).path
        let ssdAppsDir = tempRootURL.appendingPathComponent("SSDAppsCleanup", isDirectory: true).path
        let otherDir = tempRootURL.appendingPathComponent("OtherApps", isDirectory: true).path
        try fm.createDirectory(atPath: appsDir, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: "\(ssdAppsDir)/Motrix.app", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: "\(otherDir)/Other.app", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: "\(appsDir)/RealLocal.app", withIntermediateDirectories: true)

        let matchingLink = "\(appsDir)/Motrix.app"
        try fm.createSymbolicLink(atPath: matchingLink, withDestinationPath: "\(ssdAppsDir)/Motrix.app")

        let unrelatedLink = "\(appsDir)/Unrelated.app"
        try fm.createSymbolicLink(atPath: unrelatedLink, withDestinationPath: "\(otherDir)/Other.app")

        let sysInt = MacSystemIntegration()

        // 命中目标物理路径的软链应被移除
        XCTAssertTrue(
            sysInt.removeRedundantApplicationsLauncherSymlink(
                bundleName: "Motrix.app",
                matchingTargetPhysicalPaths: ["\(ssdAppsDir)/Motrix.app"],
                applicationsRootPath: appsDir
            )
        )
        XCTAssertFalse(SymlinkResolver.isSymbolicLink(atPath: matchingLink))
        XCTAssertTrue(fm.fileExists(atPath: "\(ssdAppsDir)/Motrix.app"), "物理本体必须完好无损")

        // 指向无关路径的软链不得误删
        XCTAssertFalse(
            sysInt.removeRedundantApplicationsLauncherSymlink(
                bundleName: "Unrelated.app",
                matchingTargetPhysicalPaths: ["\(ssdAppsDir)/Motrix.app"],
                applicationsRootPath: appsDir
            )
        )
        XCTAssertTrue(SymlinkResolver.isSymbolicLink(atPath: unrelatedLink))

        // 真实本地 .app 目录不得误删
        XCTAssertFalse(
            sysInt.removeRedundantApplicationsLauncherSymlink(
                bundleName: "RealLocal.app",
                matchingTargetPhysicalPaths: ["\(appsDir)/RealLocal.app"],
                applicationsRootPath: appsDir
            )
        )
        XCTAssertTrue(fm.fileExists(atPath: "\(appsDir)/RealLocal.app"))
    }

    // MARK: - 6. 本机 `/opt/homebrew` 真实环境只读扫描验证

    func testRealLocalHomebrewReadOnlyScanAccuracy() throws {
        guard FileManager.default.fileExists(atPath: "/opt/homebrew/Caskroom") else {
            throw XCTSkip("当前测试机器无 /opt/homebrew")
        }

        let testStorage = tempRootURL.appendingPathComponent("readonly-store", isDirectory: true)
        let volSvc = VolumeMonitorService(storageDirectoryURL: testStorage)
        let libSvc = LibraryManagerService(storageDirectoryURL: testStorage)
        let scanner = BrewScannerService(
            customBrewPrefixes: ["/opt/homebrew"],
            volumeService: volSvc,
            libraryService: libSvc,
            cacheDirectoryURL: testStorage
        )

        let snapshot = scanner.scanFast()
        XCTAssertLessThan(snapshot.scanDurationMs, 1000.0, "L1 极速扫描应在数毫秒至数百毫秒内完成")
        XCTAssertFalse(snapshot.packages.isEmpty)

        // 验证软链桥外接盘应用（如 wailbrew）被准确识别为外接盘而非系统盘
        if let wailbrew = snapshot.packages.first(where: { $0.token == "wailbrew" }) {
            XCTAssertEqual(wailbrew.kind, .caskApp)
            XCTAssertTrue(wailbrew.resolvedPhysicalPath.hasPrefix("/Volumes/SSD/"))
            XCTAssertFalse(wailbrew.isInternalVolume, "WailBrew 穿透软链后必须归属外接 SSD")
            XCTAssertEqual(wailbrew.configHealth, .pinnedExplicit)
        }

        // 验证 visual-studio-code 识别为标准桌面应用并关联了 /opt/homebrew/bin/code 子命令软链
        if let vscode = snapshot.packages.first(where: { $0.token == "visual-studio-code" }) {
            XCTAssertEqual(vscode.kind, .caskApp)
            XCTAssertFalse(vscode.isInternalVolume)
            XCTAssertTrue(vscode.subSymlinks.contains { $0.linkPath.hasSuffix("/bin/code") })
        }

        // 验证 PKG 安装包（如 tailscale-app）被安全锁定不可迁移
        if let tailscale = snapshot.packages.first(where: { $0.token == "tailscale-app" }) {
            XCTAssertEqual(tailscale.kind, .caskPkg)
            XCTAssertFalse(tailscale.migratability.canMigrateNow)
        }

        // 验证纯二进制 CLI Cask（如 claude-code）被准确识别并禁用迁移
        if let claude = snapshot.packages.first(where: { $0.token == "claude-code" }) {
            XCTAssertEqual(claude.kind, .caskBinary)
            XCTAssertFalse(claude.migratability.canMigrateNow)
        }
    }

    // MARK: - 模拟沙箱构造辅助

    private struct MockBrewEnv {
        let storageDir: URL
        let brewPrefix: String
        let sysAppsDir: String
        let ssdVolumeDir: String
        let ssdPhysicalAppsDir: String
        let ssdBridgePath: String
        let caskAppSymlinkPath: String
        let binSymlinkPath: String
        let manSymlinkPath: String
        let configPath: String
        let receiptPath: String

        func makeScanner() -> BrewScannerService {
            let volSvc = VolumeMonitorService(storageDirectoryURL: storageDir)
            let libSvc = LibraryManagerService(storageDirectoryURL: storageDir, applicationsRootPath: sysAppsDir)
            return BrewScannerService(
                customBrewPrefixes: [brewPrefix],
                volumeService: volSvc,
                libraryService: libSvc,
                cacheDirectoryURL: storageDir
            )
        }
    }

    private func buildMockBrewEnvironment() throws -> MockBrewEnv {
        let fm = FileManager.default
        let storageDir = tempRootURL.appendingPathComponent("AppSupport", isDirectory: true)
        let brewPrefix = tempRootURL.appendingPathComponent("homebrew", isDirectory: true).path
        let sysAppsDir = tempRootURL.appendingPathComponent("SystemApplications", isDirectory: true).path
        let ssdVolumeDir = tempRootURL.appendingPathComponent("MockExternalSSD", isDirectory: true).path
        let ssdPhysicalAppsDir = "\(ssdVolumeDir)/Applications"
        let ssdBridgePath = "\(sysAppsDir)/SSD-Apps"

        for dir in [
            storageDir.path,
            "\(brewPrefix)/bin",
            "\(brewPrefix)/share/man/man1",
            "\(brewPrefix)/Caskroom/demo-editor/2.1.0",
            "\(brewPrefix)/Caskroom/demo-editor/.metadata/2.1.0/20261126000000.000/Casks",
            "\(brewPrefix)/Cellar/demo-lib/1.0.0/bin",
            sysAppsDir,
            ssdPhysicalAppsDir
        ] {
            try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        }

        // 创建假 brew 可执行脚本
        let fakeBrew = "\(brewPrefix)/bin/brew"
        try "#!/bin/sh\necho '{}'\n".write(toFile: fakeBrew, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeBrew)

        // 创建软链桥 <sysAppsDir>/SSD-Apps -> <ssdPhysicalAppsDir>
        try fm.createSymbolicLink(atPath: ssdBridgePath, withDestinationPath: ssdPhysicalAppsDir)

        // 创建模拟 Demo Editor.app 包结构
        let appRoot = "\(sysAppsDir)/Demo Editor.app"
        try fm.createDirectory(atPath: "\(appRoot)/Contents/MacOS", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: "\(appRoot)/Contents/Resources/bin", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: "\(appRoot)/Contents/Resources/man", withIntermediateDirectories: true)

        let infoPlist: [String: Any] = [
            "CFBundleIdentifier": "com.example.demo-editor",
            "CFBundleName": "Demo Editor",
            "CFBundleDisplayName": "Demo Editor",
            "CFBundleShortVersionString": "2.1.0",
            "CFBundleVersion": "210"
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: infoPlist, format: .xml, options: 0)
        try plistData.write(to: URL(fileURLWithPath: "\(appRoot)/Contents/Info.plist"))

        try "#!/bin/sh\necho hi\n".write(toFile: "\(appRoot)/Contents/Resources/bin/demo-code", atomically: true, encoding: .utf8)
        try ".TH DEMO 1\n".write(toFile: "\(appRoot)/Contents/Resources/man/demo.1", atomically: true, encoding: .utf8)
        writeXattr(path: appRoot, name: "com.brewappscenter.testxattr", value: "preserved-ok")

        // Caskroom 回指软链与子制品软链
        let caskSymlink = "\(brewPrefix)/Caskroom/demo-editor/2.1.0/Demo Editor.app"
        try fm.createSymbolicLink(atPath: caskSymlink, withDestinationPath: appRoot)

        let binSymlink = "\(brewPrefix)/bin/demo-code"
        try fm.createSymbolicLink(atPath: binSymlink, withDestinationPath: "\(appRoot)/Contents/Resources/bin/demo-code")

        let manSymlink = "\(brewPrefix)/share/man/man1/demo.1"
        try fm.createSymbolicLink(atPath: manSymlink, withDestinationPath: "\(appRoot)/Contents/Resources/man/demo.1")

        // config.json 与 INSTALL_RECEIPT.json
        let configPath = "\(brewPrefix)/Caskroom/demo-editor/.metadata/config.json"
        let configJSON = """
        {"default":{"appdir":"\(sysAppsDir)"},"env":{},"explicit":{}}
        """
        try configJSON.write(toFile: configPath, atomically: true, encoding: .utf8)

        let receiptPath = "\(brewPrefix)/Caskroom/demo-editor/.metadata/INSTALL_RECEIPT.json"
        let receiptJSON = """
        {
          "installed_on_request": true,
          "source": { "tap": "homebrew/cask", "version": "2.1.0" },
          "uninstall_artifacts": [
            { "app": ["Demo Editor.app"] },
            { "binary": ["\(appRoot)/Contents/Resources/bin/demo-code"] },
            { "manpage": ["\(appRoot)/Contents/Resources/man/demo.1"] }
          ]
        }
        """
        try receiptJSON.write(toFile: receiptPath, atomically: true, encoding: .utf8)

        let caskfileJSONPath = "\(brewPrefix)/Caskroom/demo-editor/.metadata/2.1.0/20261126000000.000/Casks/demo-editor.json"
        try "{}".write(toFile: caskfileJSONPath, atomically: true, encoding: .utf8)

        return MockBrewEnv(
            storageDir: storageDir,
            brewPrefix: brewPrefix,
            sysAppsDir: sysAppsDir,
            ssdVolumeDir: ssdVolumeDir,
            ssdPhysicalAppsDir: ssdPhysicalAppsDir,
            ssdBridgePath: ssdBridgePath,
            caskAppSymlinkPath: caskSymlink,
            binSymlinkPath: binSymlink,
            manSymlinkPath: manSymlink,
            configPath: configPath,
            receiptPath: receiptPath
        )
    }

    private func writeXattr(path: String, name: String, value: String) {
        let data = Array(value.utf8)
        _ = setxattr(path, name, data, data.count, 0, XATTR_NOFOLLOW)
    }

    private func readXattr(path: String, name: String) -> String? {
        let length = getxattr(path, name, nil, 0, 0, XATTR_NOFOLLOW)
        guard length > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: length)
        let readLen = getxattr(path, name, &buffer, length, 0, XATTR_NOFOLLOW)
        guard readLen == length else { return nil }
        return String(bytes: buffer, encoding: .utf8)
    }
}
