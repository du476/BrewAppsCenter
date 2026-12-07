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

    /// 注销已移除的旧物理路径在 LaunchServices 中的残留记录。
    /// 注意：`lsregister -u` 会跟随符号链接解析到真实物理包，因此绝不能对指向当前存活实体的软链桥路径（如 `/Applications/SSD-Apps/<App>.app`）执行 `-u`，
    /// 否则会把外接盘上唯一有效的物理应用从 LaunchServices 误注销！
    public func unregisterLaunchServicesPaths(_ paths: [String], garbageCollect: Bool = false) {
        let lsregisterPath = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: lsregisterPath) else { return }

        var unregisteredAny = false
        for path in Set(paths) where !path.isEmpty {
            // 安全防护：仅注销磁盘上已不存在（或指向死目标）的旧路径，避免误注销仍存活的实体应用
            let resolved = SymlinkResolver.resolveChain(path)
            if fm.fileExists(atPath: resolved.finalPath) {
                continue
            }

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: lsregisterPath)
            proc.arguments = ["-u", path]
            proc.standardOutput = Pipe()
            proc.standardError = Pipe()
            try? proc.run()
            proc.waitUntilExit()
            unregisteredAny = true
        }

        if garbageCollect && unregisteredAny {
            let gcProc = Process()
            gcProc.executableURL = URL(fileURLWithPath: lsregisterPath)
            gcProc.arguments = ["-gc"]
            gcProc.standardOutput = Pipe()
            gcProc.standardError = Pipe()
            try? gcProc.run()
            gcProc.waitUntilExit()
        }
    }

    /// 仅对唯一规范物理路径调用 `lsregister -f` 与 `mdimport`，交由 Spotlight 对外接盘物理包直接建索引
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

    /// 清理 `/Applications/<App>.app` 处指向外接盘旧/新物理路径的冗余顶层软链：
    /// 在 macOS 26/27 中，Spotlight 同时合并 `/Applications` VNODE 扫描与外接盘 `mdquery` 索引，
    /// 若保留 `/Applications/<App>.app` 顶层软链会导致聚焦搜索出现两个相同应用图标；跨外接盘迁移时也可能残留悬空软链。
    @discardableResult
    public func removeRedundantApplicationsLauncherSymlink(
        bundleName: String,
        matchingTargetPhysicalPaths targetPaths: [String],
        applicationsRootPath: String = "/Applications"
    ) -> Bool {
        let fm = FileManager.default
        let normRoot = SymlinkResolver.normalizeLexicalPath(applicationsRootPath)
        let launcherLinkPath = "\(normRoot)/\(bundleName)"
        guard SymlinkResolver.isSymbolicLink(atPath: launcherLinkPath, fileManager: fm) else {
            return false
        }

        let normalizedTargets = Set(targetPaths.map(SymlinkResolver.normalizeLexicalPath))
        let chain = SymlinkResolver.resolveChain(launcherLinkPath)
        guard normalizedTargets.contains(chain.finalPath) else {
            return false
        }

        do {
            try fm.removeItem(atPath: launcherLinkPath)
            return true
        } catch {
            return false
        }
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
                    var newURLString = URL(fileURLWithPath: mapping.targetPhysicalPath).absoluteString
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
