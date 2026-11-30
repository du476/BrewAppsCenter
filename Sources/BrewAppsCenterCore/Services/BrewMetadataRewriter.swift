import Foundation

public enum MetadataRewriteError: LocalizedError {
    case missingConfigPath(String)
    case invalidJSONFormat(String)
    case writeFailed(String)

    public var errorDescription: String? {
        switch self {
        case let .missingConfigPath(token):
            return "未找到软件包 \(token) 的元数据配置文件路径。"
        case let .invalidJSONFormat(path):
            return "无法解析 Homebrew 元数据 JSON：\(path)"
        case let .writeFailed(detail):
            return "写入 Homebrew 元数据或软链失败：\(detail)"
        }
    }
}

/// Homebrew Cask 元数据与符号链接原子重写器（严格使用 `.withoutEscapingSlashes` 对齐 Ruby JSON 格式）
public struct BrewMetadataRewriter: Sendable {
    public init() {}

    /// 单独固化 Cask 的 `explicit.appdir`（用于消除 WailBrew / CaskHub 更新串盘隐患，无需移动文件）
    public func pinExplicitAppDir(
        for package: BrewPackage,
        explicitAppDir: String? = nil
    ) throws {
        guard package.kind == .caskApp else { return }
        guard let configPath = package.metadataConfigPath else {
            throw MetadataRewriteError.missingConfigPath(package.token)
        }
        let targetDirRaw = explicitAppDir ?? package.configuredAppDir ?? "/Applications"
        let normalizedAppDir = SymlinkResolver.normalizeLexicalPath(targetDirRaw)
        try writeConfigExplicitAppDir(configPath: configPath, targetAppDir: normalizedAppDir)
    }

    /// 将 `explicit.appdir` 无损写入 `.metadata/config.json`（完整保留原有 default / env / languages 等键值）
    public func writeConfigExplicitAppDir(
        configPath: String,
        targetAppDir: String
    ) throws {
        let fm = FileManager.default
        let normalizedTarget = SymlinkResolver.normalizeLexicalPath(targetAppDir)
        let configURL = URL(fileURLWithPath: configPath)

        var rootDict: [String: Any]
        if fm.fileExists(atPath: configPath) {
            let rawData = try Data(contentsOf: configURL)
            guard let parsed = try JSONSerialization.jsonObject(with: rawData) as? [String: Any] else {
                throw MetadataRewriteError.invalidJSONFormat(configPath)
            }
            rootDict = parsed
        } else {
            try fm.createDirectory(
                at: configURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            rootDict = [
                "default": ["appdir": "/Applications"],
                "env": [String: Any](),
                "explicit": [String: Any]()
            ]
        }

        var explicitDict = (rootDict["explicit"] as? [String: Any]) ?? [:]
        explicitDict["appdir"] = normalizedTarget
        rootDict["explicit"] = explicitDict
        if rootDict["default"] == nil {
            rootDict["default"] = ["appdir": "/Applications"]
        }
        if rootDict["env"] == nil {
            rootDict["env"] = [String: Any]()
        }

        let outData = try JSONSerialization.data(
            withJSONObject: rootDict,
            options: [.withoutEscapingSlashes]
        )
        try outData.write(to: configURL, options: .atomic)
    }

    /// 在迁移切换前采集完整元数据与软链快照，供异常回滚 100% 还原
    public func captureRollbackSnapshot(
        for package: BrewPackage,
        into entry: inout MigrationJournalEntry
    ) throws {
        let fm = FileManager.default

        if let configPath = package.metadataConfigPath, fm.fileExists(atPath: configPath) {
            entry.configFilePath = configPath
            entry.originalConfigData = try Data(contentsOf: URL(fileURLWithPath: configPath))
        } else if let configPath = package.metadataConfigPath {
            entry.configFilePath = configPath
            entry.originalConfigData = nil
        }

        if let receiptPath = package.installReceiptPath, fm.fileExists(atPath: receiptPath) {
            entry.receiptFilePath = receiptPath
            entry.originalReceiptData = try Data(contentsOf: URL(fileURLWithPath: receiptPath))
        }

        if let caskfilePath = package.installedCaskfilePath,
           caskfilePath.hasSuffix(".json"),
           fm.fileExists(atPath: caskfilePath) {
            entry.caskfilePath = caskfilePath
            entry.originalCaskfileData = try Data(contentsOf: URL(fileURLWithPath: caskfilePath))
        }

        var snapshots: [SymlinkSnapshot] = []
        for mapping in entry.bundleMappings {
            if SymlinkResolver.isSymbolicLink(atPath: mapping.caskroomSymlinkPath, fileManager: fm),
               let dest = try? fm.destinationOfSymbolicLink(atPath: mapping.caskroomSymlinkPath) {
                snapshots.append(SymlinkSnapshot(linkPath: mapping.caskroomSymlinkPath, originalTargetPath: dest))
            }
        }
        for subLink in package.subSymlinks {
            if SymlinkResolver.isSymbolicLink(atPath: subLink.linkPath, fileManager: fm),
               let dest = try? fm.destinationOfSymbolicLink(atPath: subLink.linkPath) {
                snapshots.append(SymlinkSnapshot(linkPath: subLink.linkPath, originalTargetPath: dest))
            }
        }
        entry.symlinkSnapshots = snapshots
    }

    /// 同步执行 4 处 Homebrew 路径改写：
    /// 1) `.metadata/config.json` -> `explicit.appdir`
    /// 2) `Caskroom/<token>/<ver>/<App>.app` 回指软链
    /// 3) `/opt/homebrew/{bin,share,etc}` 指向包内的子软链
    /// 4) `INSTALL_RECEIPT.json` 与版本 JSON 中的固化路径前缀
    public func applyMigrationRewrite(
        for package: BrewPackage,
        journal: MigrationJournalEntry
    ) throws {
        let fm = FileManager.default

        // 1. 写入 config.json explicit.appdir
        guard let configPath = journal.configFilePath ?? package.metadataConfigPath else {
            throw MetadataRewriteError.missingConfigPath(package.token)
        }
        try writeConfigExplicitAppDir(configPath: configPath, targetAppDir: journal.targetAppDir)

        // 构造旧路径 -> 新配置路径的替换表
        var pathPrefixReplacements: [(oldPrefix: String, newPrefix: String)] = []
        var bundleTargetByName: [String: String] = [:]

        for mapping in journal.bundleMappings {
            bundleTargetByName[mapping.bundleName] = mapping.targetConfiguredPath
            pathPrefixReplacements.append((mapping.sourceConfiguredPath, mapping.targetConfiguredPath))
            if mapping.sourcePhysicalPath != mapping.sourceConfiguredPath {
                pathPrefixReplacements.append((mapping.sourcePhysicalPath, mapping.targetConfiguredPath))
            }

            // 2. 重建 Caskroom/<token>/<ver>/<App>.app 回指符号链接
            try replaceSymbolicLink(
                atPath: mapping.caskroomSymlinkPath,
                withDestinationPath: mapping.targetConfiguredPath,
                fileManager: fm
            )
        }

        // 3. 重建关联的子制品符号链接（如 /opt/homebrew/bin/code、man 手册、zsh/fish 补全）
        for sub in package.subSymlinks {
            let newBundleRoot = bundleTargetByName[sub.ownerAppBundleName]
                ?? "\(SymlinkResolver.normalizeLexicalPath(journal.targetAppDir))/\(sub.ownerAppBundleName)"
            let newSubTarget = "\(newBundleRoot)/\(sub.relativeSubpathInApp)"
            try replaceSymbolicLink(
                atPath: sub.linkPath,
                withDestinationPath: newSubTarget,
                fileManager: fm
            )
        }

        // 4. 更新 INSTALL_RECEIPT.json 与版本元数据 JSON 中的路径字符串
        if let receiptPath = journal.receiptFilePath ?? package.installReceiptPath,
           fm.fileExists(atPath: receiptPath) {
            try rewriteJSONFilePaths(
                atPath: receiptPath,
                replacements: pathPrefixReplacements,
                prettyPrinted: true
            )
        }

        if let caskfilePath = journal.caskfilePath ?? package.installedCaskfilePath,
           caskfilePath.hasSuffix(".json"),
           fm.fileExists(atPath: caskfilePath) {
            try rewriteJSONFilePaths(
                atPath: caskfilePath,
                replacements: pathPrefixReplacements,
                prettyPrinted: true
            )
        }
    }

    /// 从快照完整还原元数据文件与全部符号链接
    public func restoreRollbackSnapshot(from journal: MigrationJournalEntry) {
        let fm = FileManager.default

        if let configPath = journal.configFilePath {
            if let originalData = journal.originalConfigData {
                try? originalData.write(to: URL(fileURLWithPath: configPath), options: .atomic)
            } else {
                try? fm.removeItem(atPath: configPath)
            }
        }

        if let receiptPath = journal.receiptFilePath, let originalData = journal.originalReceiptData {
            try? originalData.write(to: URL(fileURLWithPath: receiptPath), options: .atomic)
        }

        if let caskfilePath = journal.caskfilePath, let originalData = journal.originalCaskfileData {
            try? originalData.write(to: URL(fileURLWithPath: caskfilePath), options: .atomic)
        }

        for snap in journal.symlinkSnapshots {
            try? replaceSymbolicLink(
                atPath: snap.linkPath,
                withDestinationPath: snap.originalTargetPath,
                fileManager: fm
            )
        }
    }

    // MARK: - 内部原子软链与 JSON 字符串前缀替换辅助

    private func replaceSymbolicLink(
        atPath linkPath: String,
        withDestinationPath destinationPath: String,
        fileManager: FileManager
    ) throws {
        let parentDir = (linkPath as NSString).deletingLastPathComponent
        let tempLinkPath = "\(parentDir)/.\((linkPath as NSString).lastPathComponent).tmp-\(UUID().uuidString.prefix(8))"
        do {
            if SymlinkResolver.isSymbolicLink(atPath: tempLinkPath, fileManager: fileManager) || fileManager.fileExists(atPath: tempLinkPath) {
                try? fileManager.removeItem(atPath: tempLinkPath)
            }
            try fileManager.createSymbolicLink(atPath: tempLinkPath, withDestinationPath: destinationPath)
            // 使用 POSIX rename 原子替换原符号链接（不中断任何并发读取）
            if Darwin.rename(tempLinkPath, linkPath) != 0 {
                // 回退为先删后建
                try? fileManager.removeItem(atPath: tempLinkPath)
                if SymlinkResolver.isSymbolicLink(atPath: linkPath, fileManager: fileManager) || fileManager.fileExists(atPath: linkPath) {
                    try fileManager.removeItem(atPath: linkPath)
                }
                try fileManager.createSymbolicLink(atPath: linkPath, withDestinationPath: destinationPath)
            }
        } catch {
            try? fileManager.removeItem(atPath: tempLinkPath)
            throw MetadataRewriteError.writeFailed("\(linkPath) -> \(destinationPath): \(error.localizedDescription)")
        }
    }

    private func rewriteJSONFilePaths(
        atPath jsonPath: String,
        replacements: [(oldPrefix: String, newPrefix: String)],
        prettyPrinted: Bool
    ) throws {
        guard !replacements.isEmpty else { return }
        let url = URL(fileURLWithPath: jsonPath)
        let rawData = try Data(contentsOf: url)
        let jsonObject = try JSONSerialization.jsonObject(with: rawData)
        let (transformed, changed) = Self.replacePrefixesRecursively(in: jsonObject, replacements: replacements)
        guard changed else { return }

        var options: JSONSerialization.WritingOptions = [.withoutEscapingSlashes]
        if prettyPrinted {
            options.insert(.prettyPrinted)
        }
        let updatedData = try JSONSerialization.data(withJSONObject: transformed, options: options)
        try updatedData.write(to: url, options: .atomic)
    }

    private static func replacePrefixesRecursively(
        in value: Any,
        replacements: [(oldPrefix: String, newPrefix: String)]
    ) -> (Any, Bool) {
        if let str = value as? String {
            for (oldPrefix, newPrefix) in replacements {
                if str == oldPrefix {
                    return (newPrefix, str != newPrefix)
                }
                if str.hasPrefix(oldPrefix + "/") {
                    let suffix = str.dropFirst(oldPrefix.count)
                    let updated = newPrefix + suffix
                    return (updated, updated != str)
                }
            }
            return (str, false)
        } else if let array = value as? [Any] {
            var anyChanged = false
            let mapped = array.map { elem -> Any in
                let (newElem, changed) = replacePrefixesRecursively(in: elem, replacements: replacements)
                if changed { anyChanged = true }
                return newElem
            }
            return (mapped, anyChanged)
        } else if let dict = value as? [String: Any] {
            var anyChanged = false
            var newDict: [String: Any] = [:]
            newDict.reserveCapacity(dict.count)
            for (k, v) in dict {
                let (newVal, changed) = replacePrefixesRecursively(in: v, replacements: replacements)
                if changed { anyChanged = true }
                newDict[k] = newVal
            }
            return (newDict, anyChanged)
        }
        return (value, false)
    }
}
