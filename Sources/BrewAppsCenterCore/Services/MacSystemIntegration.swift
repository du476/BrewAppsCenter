import AppKit
import Foundation

/// 运行中的进程描述（供跨线程安全传递）
public struct RunningProcessDescriptor: Identifiable, Hashable, Sendable {
    public var id: pid_t { pid }
    public let pid: pid_t
    public let localizedName: String
    public let bundleIdentifier: String?

    public init(pid: pid_t, localizedName: String, bundleIdentifier: String?) {
        self.pid = pid
        self.localizedName = localizedName
        self.bundleIdentifier = bundleIdentifier
    }
}

/// 负责 macOS 运行进程检测、优雅关闭、LaunchServices 注册表刷新、Dock 栏图标同步与系统设置跳转
public struct MacSystemIntegration: Sendable {
    public init() {}

    /// 检测某软件包当前是否有正在运行的应用实例
    public func findRunningProcesses(for package: BrewPackage) -> [RunningProcessDescriptor] {
        guard !package.appBundles.isEmpty else { return [] }
        let targetBundleIDs = Set(package.appBundles.compactMap(\.bundleIdentifier))
        let targetPaths = Set(
            package.appBundles.flatMap { [
                SymlinkResolver.normalizeLexicalPath($0.configuredTargetPath),
                SymlinkResolver.normalizeLexicalPath($0.resolvedPhysicalPath)
            ] }
        )

        var matches: [RunningProcessDescriptor] = []
        for running in NSWorkspace.shared.runningApplications {
            guard !running.isTerminated else { continue }
            var matched = false
            if let bid = running.bundleIdentifier, targetBundleIDs.contains(bid) {
                matched = true
            } else if let url = running.bundleURL {
                let normPath = SymlinkResolver.normalizeLexicalPath(url.path)
                let resolvedPath = SymlinkResolver.resolveChain(normPath).finalPath
                if targetPaths.contains(normPath) || targetPaths.contains(resolvedPath) {
                    matched = true
                }
            }
            if matched {
                matches.append(
                    RunningProcessDescriptor(
                        pid: running.processIdentifier,
                        localizedName: running.localizedName ?? package.displayName,
                        bundleIdentifier: running.bundleIdentifier
                    )
                )
            }
        }
        return matches
    }

    /// 请求目标应用优雅退出并等待最多 timeoutSeconds 秒
    public func requestGracefulQuit(pids: [pid_t], timeoutSeconds: TimeInterval = 6.0) async -> Bool {
        let pidSet = Set(pids)
        guard !pidSet.isEmpty else { return true }

        for app in NSWorkspace.shared.runningApplications where pidSet.contains(app.processIdentifier) {
            _ = app.terminate()
        }

        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            let stillAlive = NSWorkspace.shared.runningApplications.contains {
                pidSet.contains($0.processIdentifier) && !$0.isTerminated
            }
            if !stillAlive {
                return true
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }

        return !NSWorkspace.shared.runningApplications.contains {
            pidSet.contains($0.processIdentifier) && !$0.isTerminated
        }
    }

    /// 注销非规范路径（如 `/Applications/SSD-Apps/<App>.app` 父目录软链桥路径或已迁走的旧路径），
    /// 防止 LaunchServices 将软链桥路径与真实物理路径当成两个独立应用导致「应用 / 聚焦搜索」出现双图标！
    public func unregisterLaunchServicesPaths(_ paths: [String], garbageCollect: Bool = false) {
        let lsregisterPath = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
        guard FileManager.default.isExecutableFile(atPath: lsregisterPath) else { return }

        for path in Set(paths) where !path.isEmpty {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: lsregisterPath)
            proc.arguments = ["-u", path]
            proc.standardOutput = Pipe()
            proc.standardError = Pipe()
            try? proc.run()
            proc.waitUntilExit()
        }

        if garbageCollect {
            let gcProc = Process()
            gcProc.executableURL = URL(fileURLWithPath: lsregisterPath)
            gcProc.arguments = ["-gc"]
            gcProc.standardOutput = Pipe()
            gcProc.standardError = Pipe()
            try? gcProc.run()
            gcProc.waitUntilExit()

            // 同步通知 macOS Tahoe 应用启动台同步守护进程刷新缓存（无界面闪烁）
            let syncProc = Process()
            syncProc.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
            syncProc.arguments = ["appplaceholdersyncd"]
            syncProc.standardOutput = Pipe()
            syncProc.standardError = Pipe()
            try? syncProc.run()
            syncProc.waitUntilExit()
        }
    }

    /// 仅对唯一规范物理路径调用 `lsregister -f` 与 `mdimport`（绝不对软链桥路径重复注册）
    public func refreshLaunchServices(forCanonicalPhysicalAppPaths appPaths: [String]) {
        let lsregisterPath = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
        let mdimportPath = "/usr/bin/mdimport"

        for path in Set(appPaths) where FileManager.default.fileExists(atPath: path) {
            if FileManager.default.isExecutableFile(atPath: lsregisterPath) {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: lsregisterPath)
                proc.arguments = ["-f", path]
                proc.standardOutput = Pipe()
                proc.standardError = Pipe()
                try? proc.run()
                proc.waitUntilExit()
            }
            if FileManager.default.isExecutableFile(atPath: mdimportPath) {
                let mdProc = Process()
                mdProc.executableURL = URL(fileURLWithPath: mdimportPath)
                mdProc.arguments = [path]
                mdProc.standardOutput = Pipe()
                mdProc.standardError = Pipe()
                try? mdProc.run()
                mdProc.waitUntilExit()
            }
        }
    }

    /// 为位于外接硬盘（非 `/Applications` 直属）的应用在 `/Applications/<App>.app` 建立顶层启动软链，
    /// 使 macOS「应用 (Apps.app)」与聚焦搜索能够直接发现（注意：lsregister 对顶层 .app 软链会自动解析到真实物理路径，不会产生双图标）
    @discardableResult
    public func ensureApplicationsLauncherSymlink(
        bundleName: String,
        targetPhysicalAppPath: String,
        applicationsRootPath: String = "/Applications"
    ) -> String? {
        let fm = FileManager.default
        let normRoot = SymlinkResolver.normalizeLexicalPath(applicationsRootPath)
        let normTarget = SymlinkResolver.normalizeLexicalPath(targetPhysicalAppPath)
        let launcherLinkPath = "\(normRoot)/\(bundleName)"

        if normTarget == launcherLinkPath {
            return nil
        }
        guard fm.fileExists(atPath: normTarget) else {
            return nil
        }

        if SymlinkResolver.isSymbolicLink(atPath: launcherLinkPath, fileManager: fm) {
            let chain = SymlinkResolver.resolveChain(launcherLinkPath)
            if chain.finalPath == normTarget {
                return launcherLinkPath
            }
            if !chain.targetExists || (chain.finalPath as NSString).lastPathComponent == bundleName {
                try? fm.removeItem(atPath: launcherLinkPath)
            } else {
                return nil
            }
        } else if fm.fileExists(atPath: launcherLinkPath) {
            return nil
        }

        do {
            try fm.createSymbolicLink(atPath: launcherLinkPath, withDestinationPath: normTarget)
            return launcherLinkPath
        } catch {
            return nil
        }
    }

    /// 扫描所有已挂载的外接盘 Cask 应用：
    /// 1) 自动补齐缺失的 `/Applications/<App>.app` 顶层软链；
    /// 2) 自动注销 `/Applications/SSD-Apps/<App>.app` 等父目录软链桥重复注册项并执行 `-gc`，彻底消除聚焦搜索双图标！
    @discardableResult
    public func syncAllExternalAppLauncherSymlinks(
        packages: [BrewPackage],
        applicationsRootPath: String = "/Applications"
    ) -> Int {
        let fm = FileManager.default
        let normRoot = SymlinkResolver.normalizeLexicalPath(applicationsRootPath)
        var newlyCreatedCount = 0
        var canonicalPhysicalPathsToRegister: [String] = []
        var duplicateBridgePathsToUnregister: [String] = []

        for pkg in packages where pkg.kind == .caskApp && pkg.isVolumeMounted {
            for bundle in pkg.appBundles {
                let normPhysical = SymlinkResolver.normalizeLexicalPath(bundle.resolvedPhysicalPath)
                let normConfigured = SymlinkResolver.normalizeLexicalPath(bundle.configuredTargetPath)
                let expectedLauncher = "\(normRoot)/\(bundle.bundleName)"

                // 凡是通过软链桥（如 /Applications/SSD-Apps/Motrix.app）配置的包，注销该桥接路径在 LaunchServices 中的独立重复记录
                if normConfigured != normPhysical {
                    duplicateBridgePathsToUnregister.append(normConfigured)
                }

                guard normPhysical != expectedLauncher else { continue }

                let alreadyLinked = SymlinkResolver.isSymbolicLink(atPath: expectedLauncher, fileManager: fm)
                    && SymlinkResolver.resolveChain(expectedLauncher).finalPath == normPhysical
                if !alreadyLinked {
                    if ensureApplicationsLauncherSymlink(
                        bundleName: bundle.bundleName,
                        targetPhysicalAppPath: normPhysical,
                        applicationsRootPath: normRoot
                    ) != nil {
                        newlyCreatedCount += 1
                        canonicalPhysicalPathsToRegister.append(normPhysical)
                    }
                }
            }
        }

        if !duplicateBridgePathsToUnregister.isEmpty {
            unregisterLaunchServicesPaths(duplicateBridgePathsToUnregister, garbageCollect: true)
        }
        if !canonicalPhysicalPathsToRegister.isEmpty {
            refreshLaunchServices(forCanonicalPhysicalAppPaths: canonicalPhysicalPathsToRegister)
        }
        return newlyCreatedCount
    }

    /// 检查用户 macOS Dock（程序坞）是否固定了旧路径下的应用，若命中则无感更新至新路径避免出现问号图标
    public func syncDockIconIfPinned(mappings: [BundleMigrationMapping]) {
        guard !mappings.isEmpty else { return }
        let dockPlistPath = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Preferences/com.apple.dock.plist")
        guard FileManager.default.fileExists(atPath: dockPlistPath),
              let rawData = try? Data(contentsOf: URL(fileURLWithPath: dockPlistPath)),
              var plist = (try? PropertyListSerialization.propertyList(
                from: rawData,
                options: [.mutableContainersAndLeaves],
                format: nil
              )) as? [String: Any],
              var persistentApps = plist["persistent-apps"] as? [[String: Any]] else {
            return
        }

        var modified = false
        for idx in persistentApps.indices {
            guard var tileData = persistentApps[idx]["tile-data"] as? [String: Any],
                  var fileData = tileData["file-data"] as? [String: Any],
                  let urlString = fileData["_CFURLString"] as? String,
                  let existingURL = URL(string: urlString),
                  existingURL.isFileURL else {
                continue
            }

            let existingNorm = SymlinkResolver.normalizeLexicalPath(existingURL.path)
            let existingReal = SymlinkResolver.resolveChain(existingNorm).finalPath

            for mapping in mappings {
                if existingNorm == mapping.sourceConfiguredPath
                    || existingNorm == mapping.sourcePhysicalPath
                    || existingReal == mapping.sourcePhysicalPath {
                    var newURLString = URL(fileURLWithPath: mapping.targetConfiguredPath).absoluteString
                    if !newURLString.hasSuffix("/") {
                        newURLString += "/"
                    }
                    fileData["_CFURLString"] = newURLString
                    tileData["file-data"] = fileData
                    persistentApps[idx]["tile-data"] = tileData
                    modified = true
                    break
                }
            }
        }

        guard modified else { return }
        plist["persistent-apps"] = persistentApps
        if let outData = try? PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0) {
            do {
                try outData.write(to: URL(fileURLWithPath: dockPlistPath), options: .atomic)
                let killDock = Process()
                killDock.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
                killDock.arguments = ["Dock"]
                try? killDock.run()
                killDock.waitUntilExit()
            } catch {
                // 忽略非关键 Dock 同步异常
            }
        }
    }

    @MainActor
    public static func revealInFinder(path: String) {
        let url = URL(fileURLWithPath: path)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    @MainActor
    public static func openAppManagementPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AppBundles") {
            NSWorkspace.shared.open(url)
        }
    }
}
