import Foundation

public enum LibraryManagementError: LocalizedError {
    case targetVolumeNotMounted(String)
    case targetMustBeExternalOrApplications(String)
    case bridgePathOccupiedByNonSymlink(String)
    case creationFailed(String)

    public var errorDescription: String? {
        switch self {
        case let .targetVolumeNotMounted(path):
            return "目标外接磁盘未挂载或路径不可访问：\(path)"
        case let .targetMustBeExternalOrApplications(path):
            return "请选择有效的应用存放目录：\(path)"
        case let .bridgePathOccupiedByNonSymlink(bridgePath):
            return "软链桥路径 \(bridgePath) 已存在同名普通文件夹或文件，请更换桥接名称。"
        case let .creationFailed(reason):
            return "创建安装库或软链桥失败：\(reason)"
        }
    }
}

/// 安装库发现、持久化配置与 `/Applications/<Name>` 软链桥管理服务
public struct LibraryManagerService: Sendable {
    public let storageDirectoryURL: URL
    public let applicationsRootPath: String

    public init(
        storageDirectoryURL: URL? = nil,
        applicationsRootPath: String = "/Applications"
    ) {
        if let storageDirectoryURL {
            self.storageDirectoryURL = storageDirectoryURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
            self.storageDirectoryURL = appSupport.appendingPathComponent("BrewAppsCenter", isDirectory: true)
        }
        self.applicationsRootPath = SymlinkResolver.normalizeLexicalPath(applicationsRootPath)
    }

    private var savedLibrariesURL: URL {
        storageDirectoryURL.appendingPathComponent("saved_libraries.json")
    }

    public func loadSavedLibraries() -> [SavedLibraryConfig] {
        guard let data = try? Data(contentsOf: savedLibrariesURL),
              let list = try? JSONDecoder().decode([SavedLibraryConfig].self, from: data) else {
            return []
        }
        return list
    }

    public func saveLibraries(_ list: [SavedLibraryConfig]) throws {
        try FileManager.default.createDirectory(at: storageDirectoryURL, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(list)
        try data.write(to: savedLibrariesURL, options: .atomic)
    }

    /// 扫描 `/Applications` 下所有指向 `/Volumes/...` 的目录软链桥（如 `/Applications/SSD-Apps` -> `/Volumes/SSD/Applications`）
    public func discoverSymlinkBridgesInApplications() -> [(bridgePath: String, physicalPath: String)] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: applicationsRootPath) else {
            return []
        }
        var results: [(String, String)] = []
        for item in entries where !item.hasPrefix(".") && !item.hasSuffix(".app") {
            let candidate = "\(applicationsRootPath)/\(item)"
            guard SymlinkResolver.isSymbolicLink(atPath: candidate, fileManager: fm) else { continue }
            let chain = SymlinkResolver.resolveChain(candidate)
            if chain.finalPath.hasPrefix("/Volumes/") {
                results.append((candidate, chain.finalPath))
            }
        }
        return results.sorted { $0.0 < $1.0 }
    }

    /// 创建或登记外接硬盘 Cask 应用安装库（默认自动在 `/Applications` 下建立软链桥）
    public func registerExternalLibrary(
        displayName: String,
        physicalTargetPath: String,
        usesSymlinkBridge: Bool,
        customBridgeName: String? = nil,
        privilegedCreator: (@Sendable (_ bridgePath: String, _ targetPath: String) throws -> Void)? = nil
    ) throws -> SavedLibraryConfig {
        let fm = FileManager.default
        let normalizedPhysical = SymlinkResolver.normalizeLexicalPath(physicalTargetPath)
        guard !normalizedPhysical.isEmpty, normalizedPhysical.hasPrefix("/") else {
            throw LibraryManagementError.targetMustBeExternalOrApplications(physicalTargetPath)
        }

        // 确保外接盘物理目录存在
        do {
            try fm.createDirectory(atPath: normalizedPhysical, withIntermediateDirectories: true)
        } catch {
            throw LibraryManagementError.targetVolumeNotMounted("\(normalizedPhysical) (\(error.localizedDescription))")
        }

        let configuredPath: String
        if usesSymlinkBridge {
            let rawBridgeName = (customBridgeName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                ?? Self.defaultBridgeFolderName(forPhysicalPath: normalizedPhysical)
            let bridgePath = "\(applicationsRootPath)/\(rawBridgeName)"

            if SymlinkResolver.isSymbolicLink(atPath: bridgePath, fileManager: fm) {
                let existingChain = SymlinkResolver.resolveChain(bridgePath)
                if existingChain.finalPath != normalizedPhysical {
                    try updateOrCreateSymlink(
                        bridgePath: bridgePath,
                        targetPath: normalizedPhysical,
                        fileManager: fm,
                        privilegedCreator: privilegedCreator
                    )
                }
            } else if fm.fileExists(atPath: bridgePath) {
                throw LibraryManagementError.bridgePathOccupiedByNonSymlink(bridgePath)
            } else {
                try updateOrCreateSymlink(
                    bridgePath: bridgePath,
                    targetPath: normalizedPhysical,
                    fileManager: fm,
                    privilegedCreator: privilegedCreator
                )
            }
            configuredPath = bridgePath
        } else {
            configuredPath = normalizedPhysical
        }

        let trimmedTitle = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalTitle = trimmedTitle.isEmpty ? (configuredPath as NSString).lastPathComponent : trimmedTitle
        let newConfig = SavedLibraryConfig(
            displayName: finalTitle,
            configuredPath: configuredPath,
            physicalTargetPath: normalizedPhysical,
            usesSymlinkBridge: usesSymlinkBridge
        )

        var existing = loadSavedLibraries()
        existing.removeAll { $0.configuredPath == configuredPath || $0.physicalTargetPath == normalizedPhysical }
        existing.append(newConfig)
        try saveLibraries(existing)
        return newConfig
    }

    public func removeSavedLibrary(configuredPath: String) throws {
        var existing = loadSavedLibraries()
        existing.removeAll { $0.configuredPath == configuredPath }
        try saveLibraries(existing)
    }

    public static func defaultBridgeFolderName(forPhysicalPath physicalPath: String) -> String {
        let comps = physicalPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        if comps.count >= 2 && comps[0] == "Volumes" {
            let volName = comps[1].replacingOccurrences(of: "/", with: "-")
            return "\(volName)-Apps"
        }
        return ((physicalPath as NSString).lastPathComponent) + "-Bridge"
    }

    private func updateOrCreateSymlink(
        bridgePath: String,
        targetPath: String,
        fileManager: FileManager,
        privilegedCreator: (@Sendable (_ bridgePath: String, _ targetPath: String) throws -> Void)?
    ) throws {
        do {
            if SymlinkResolver.isSymbolicLink(atPath: bridgePath, fileManager: fileManager) {
                try fileManager.removeItem(atPath: bridgePath)
            }
            try fileManager.createSymbolicLink(atPath: bridgePath, withDestinationPath: targetPath)
        } catch {
            if let privilegedCreator {
                try privilegedCreator(bridgePath, targetPath)
            } else {
                throw LibraryManagementError.creationFailed(error.localizedDescription)
            }
        }
    }

    /// 构造标准库 ID
    public static func libraryID(kind: InstallLibraryKind, configuredPath: String) -> String {
        "\(kind.rawValue):\(SymlinkResolver.normalizeLexicalPath(configuredPath))"
    }
}
