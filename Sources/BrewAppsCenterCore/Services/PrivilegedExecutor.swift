import Foundation

public enum PrivilegedOperationError: LocalizedError {
    case appManagementPermissionDenied(path: String)
    case cloneFailed(detail: String)
    case signatureVerificationFailed(detail: String)
    case renameFailed(detail: String)
    case removeFailed(detail: String)
    case brewVerificationMismatch(expected: [String], actual: [String])

    public var errorDescription: String? {
        switch self {
        case let .appManagementPermissionDenied(path):
            return "macOS 阻止修改应用包（\(path)）。请在「系统设置 -> 隐私与安全性 -> App 管理」中开启 BrewAppsCenter 权限后重试。"
        case let .cloneFailed(detail):
            return "复制应用包失败：\(detail)"
        case let .signatureVerificationFailed(detail):
            return "目标应用包完整性或代码签名校验未通过：\(detail)"
        case let .renameFailed(detail):
            return "上架目标应用包重命名失败：\(detail)"
        case let .removeFailed(detail):
            return "清理源硬盘旧应用包失败：\(detail)"
        case let .brewVerificationMismatch(expected, actual):
            return "Homebrew 官方路径校验未匹配（预期：\(expected.joined(separator: ", "))，实际：\(actual.joined(separator: ", "))）。"
        }
    }
}

/// 封装跨卷无损克隆 (`ditto`)、代码签名校验 (`codesign`)、离线 Brew 校验及按需管理员提权
public struct PrivilegedExecutor: Sendable {
    public typealias BrewTargetVerifier = @Sendable (
        _ brewPrefix: String,
        _ token: String,
        _ expectedConfiguredPaths: [String]
    ) throws -> Void

    public var customBrewVerifier: BrewTargetVerifier?
    public var allowAdminPrompt: Bool

    public init(
        allowAdminPrompt: Bool = true,
        customBrewVerifier: BrewTargetVerifier? = nil
    ) {
        self.allowAdminPrompt = allowAdminPrompt
        self.customBrewVerifier = customBrewVerifier
    }

    /// 使用 `/usr/bin/ditto` 无损克隆整个 `.app` Bundle（完整保留 xattr、隔离属性、代码签名及内部软链）
    public func cloneAppBundle(sourcePhysicalPath: String, stagingPhysicalPath: String) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: stagingPhysicalPath) || SymlinkResolver.isSymbolicLink(atPath: stagingPhysicalPath) {
            try? removePath(stagingPhysicalPath)
        }

        let parentDir = (stagingPhysicalPath as NSString).deletingLastPathComponent
        try fm.createDirectory(atPath: parentDir, withIntermediateDirectories: true)

        let result = runProcess(
            executable: "/usr/bin/ditto",
            arguments: [sourcePhysicalPath, stagingPhysicalPath]
        )
        if result.exitCode != 0 {
            if allowAdminPrompt && isRootOwned(path: sourcePhysicalPath) {
                let cmd = "/usr/bin/ditto \(shellQuoted(sourcePhysicalPath)) \(shellQuoted(stagingPhysicalPath))"
                try runWithAdministratorPrivileges(shellCommand: cmd)
            } else {
                throw PrivilegedOperationError.cloneFailed(detail: result.stderr.isEmpty ? "ditto 退出码 \(result.exitCode)" : result.stderr)
            }
        }
    }

    /// 校验克隆后的 `.app` 完整性与代码签名（若源包原本具备有效签名，则目标包必须同样通过签名校验）
    public func verifyClonedBundle(stagingPhysicalPath: String, originalSourcePhysicalPath: String) throws {
        let fm = FileManager.default
        let sourcePlist = "\(originalSourcePhysicalPath)/Contents/Info.plist"
        let targetPlist = "\(stagingPhysicalPath)/Contents/Info.plist"

        if fm.fileExists(atPath: sourcePlist) && !fm.fileExists(atPath: targetPlist) {
            throw PrivilegedOperationError.signatureVerificationFailed(detail: "目标包缺失 Contents/Info.plist")
        }

        // 检查源应用包原本是否带有有效签名（兼容社区未签名开源应用，避免误杀）
        let sourceSignCheck = runProcess(
            executable: "/usr/bin/codesign",
            arguments: ["--verify", originalSourcePhysicalPath]
        )
        if sourceSignCheck.exitCode == 0 {
            let targetSignCheck = runProcess(
                executable: "/usr/bin/codesign",
                arguments: ["--verify", stagingPhysicalPath]
            )
            if targetSignCheck.exitCode != 0 {
                throw PrivilegedOperationError.signatureVerificationFailed(
                    detail: targetSignCheck.stderr.isEmpty ? "codesign 校验未通过" : targetSignCheck.stderr
                )
            }
        }
    }

    /// 原子上架：将 `.migrating` 临时包重命名为正式 `.app`
    public func promoteStagingBundle(stagingPhysicalPath: String, targetPhysicalPath: String) throws {
        if Darwin.rename(stagingPhysicalPath, targetPhysicalPath) == 0 {
            return
        }
        do {
            try FileManager.default.moveItem(atPath: stagingPhysicalPath, toPath: targetPhysicalPath)
        } catch {
            if allowAdminPrompt {
                let cmd = "/bin/mv \(shellQuoted(stagingPhysicalPath)) \(shellQuoted(targetPhysicalPath))"
                try runWithAdministratorPrivileges(shellCommand: cmd)
            } else {
                throw PrivilegedOperationError.renameFailed(detail: error.localizedDescription)
            }
        }
    }

    /// 安全移除路径（识别 macOS App Management TCC 拒绝 vs root 属主按需提权）
    public func removePath(_ path: String) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: path) || SymlinkResolver.isSymbolicLink(atPath: path, fileManager: fm) else {
            return
        }
        do {
            try fm.removeItem(atPath: path)
        } catch let nsError as NSError {
            if allowAdminPrompt && isRootOwned(path: path) {
                let cmd = "/bin/rm -rf \(shellQuoted(path))"
                try runWithAdministratorPrivileges(shellCommand: cmd)
                return
            }
            if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileWriteNoPermissionError {
                throw PrivilegedOperationError.appManagementPermissionDenied(path: path)
            }
            if nsError.domain == NSPOSIXErrorDomain && (nsError.code == Int(EPERM) || nsError.code == Int(EACCES)) {
                throw PrivilegedOperationError.appManagementPermissionDenied(path: path)
            }
            throw PrivilegedOperationError.removeFailed(detail: nsError.localizedDescription)
        }
    }

    /// 使用管理员权限创建 `/Applications/<Bridge>` 软链桥（仅当普通权限不足时回退使用）
    public func createSymlinkWithAdmin(bridgePath: String, targetPath: String) throws {
        let cmd = "/bin/ln -sfn \(shellQuoted(targetPath)) \(shellQuoted(bridgePath))"
        try runWithAdministratorPrivileges(shellCommand: cmd)
    }

    /// 执行 `HOMEBREW_NO_AUTO_UPDATE=1 brew info --json=v2 --cask <token>` 验证 Homebrew 官方解析出的 target 路径
    public func verifyBrewCaskTarget(
        brewPrefix: String,
        token: String,
        expectedConfiguredPaths: [String]
    ) throws {
        if let customBrewVerifier {
            try customBrewVerifier(brewPrefix, token, expectedConfiguredPaths)
            return
        }

        let brewBin = "\(brewPrefix)/bin/brew"
        guard FileManager.default.isExecutableFile(atPath: brewBin) else {
            return
        }

        var env = ProcessInfo.processInfo.environment
        env["HOMEBREW_NO_AUTO_UPDATE"] = "1"
        env["HOMEBREW_NO_ANALYTICS"] = "1"
        env["HOMEBREW_NO_ENV_HINTS"] = "1"
        // 关键测试点：故意清空进程环境变量中的 HOMEBREW_CASK_OPTS，模拟桌面启动的 WailBrew 环境，
        // 确保仅凭我们写入的 explicit.appdir 也能被 Homebrew 100% 识别到目标路径！
        env.removeValue(forKey: "HOMEBREW_CASK_OPTS")

        let result = runProcess(
            executable: brewBin,
            arguments: ["info", "--json=v2", "--cask", token],
            environment: env
        )
        guard result.exitCode == 0,
              let root = try? JSONSerialization.jsonObject(with: result.stdoutData) as? [String: Any],
              let casks = root["casks"] as? [[String: Any]],
              let firstCask = casks.first,
              let artifacts = firstCask["artifacts"] as? [[String: Any]] else {
            // 若该 Cask 来自本地私有/已移除 Tap 无法通过 API 加载，降级检查 config.json 已落盘即可
            return
        }

        var actualTargets: [String] = []
        for artifact in artifacts {
            if artifact["app"] != nil, let target = artifact["target"] as? String {
                actualTargets.append(SymlinkResolver.normalizeLexicalPath(target))
            }
        }
        guard !actualTargets.isEmpty else { return }

        let expectedSet = Set(expectedConfiguredPaths.map(SymlinkResolver.normalizeLexicalPath))
        let actualSet = Set(actualTargets)
        if expectedSet != actualSet {
            throw PrivilegedOperationError.brewVerificationMismatch(
                expected: Array(expectedSet).sorted(),
                actual: Array(actualSet).sorted()
            )
        }
    }

    // MARK: - 进程执行辅助

    private func isRootOwned(path: String) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let ownerID = attrs[.ownerAccountID] as? NSNumber else {
            return false
        }
        return ownerID.intValue == 0
    }

    private func shellQuoted(_ str: String) -> String {
        "'" + str.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func runWithAdministratorPrivileges(shellCommand: String) throws {
        let escapedForAppleScript = shellCommand
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(escapedForAppleScript)\" with administrator privileges"
        let res = runProcess(executable: "/usr/bin/osascript", arguments: ["-e", script])
        if res.exitCode != 0 {
            throw PrivilegedOperationError.removeFailed(
                detail: res.stderr.isEmpty ? "管理员授权取消或执行失败" : res.stderr
            )
        }
    }

    private func runProcess(
        executable: String,
        arguments: [String],
        environment: [String: String]? = nil
    ) -> (exitCode: Int32, stdoutData: Data, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment {
            process.environment = environment
        }

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        do {
            try process.run()
        } catch {
            return (-1, Data(), error.localizedDescription)
        }

        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let errString = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (process.terminationStatus, outData, errString)
    }
}
