import Foundation

/// 逐跳符号链接解析结果（即使外接硬盘未挂载也可完整还原路径跳变链条）
public struct SymlinkResolutionResult: Hashable, Sendable {
    public let inputPath: String
    public let finalPath: String
    /// 从起始路径到最终物理路径的完整跳变记录（含起止路径）
    public let hops: [String]
    public let targetExists: Bool

    public init(inputPath: String, finalPath: String, hops: [String], targetExists: Bool) {
        self.inputPath = inputPath
        self.finalPath = finalPath
        self.hops = hops
        self.targetExists = targetExists
    }
}

public struct SymlinkResolver: Sendable {
    public init() {}

    /// 标准化路径表示（展开 ~，消解 . 与 ..，去除非根路径末尾斜杠，但不穿透符号链接）
    public static func normalizeLexicalPath(_ rawPath: String) -> String {
        let expanded = (rawPath as NSString).expandingTildeInPath
        guard !expanded.isEmpty else { return "/" }
        let isAbsolute = expanded.hasPrefix("/")
        let parts = expanded.split(separator: "/", omittingEmptySubsequences: true)
        var stack: [Substring] = []
        for part in parts {
            if part == "." {
                continue
            } else if part == ".." {
                if !stack.isEmpty {
                    stack.removeLast()
                }
            } else {
                stack.append(part)
            }
        }
        let joined = stack.joined(separator: "/")
        if isAbsolute {
            return "/" + joined
        }
        return joined.isEmpty ? "." : joined
    }

    /// 逐跳解析路径及任意父目录中的符号链接，支持目标外接卷离线未挂载场景
    public static func resolveChain(_ rawPath: String, maxHops: Int = 16) -> SymlinkResolutionResult {
        let fm = FileManager.default
        let startPath = normalizeLexicalPath(rawPath)
        var currentPath = startPath
        var hops: [String] = [startPath]
        var visited = Set<String>([startPath])

        for _ in 0..<maxHops {
            guard let nextHop = expandFirstSymlinkComponent(in: currentPath, fileManager: fm) else {
                break
            }
            let normalizedNext = normalizeLexicalPath(nextHop)
            if normalizedNext == currentPath || visited.contains(normalizedNext) {
                break
            }
            visited.insert(normalizedNext)
            hops.append(normalizedNext)
            currentPath = normalizedNext
        }

        // 注意：对 macOS 系统预置的 /var -> private/var, /tmp -> private/tmp, /etc -> private/etc 保持友好可读性
        var exists = false
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: currentPath, isDirectory: &isDir) {
            exists = true
        }

        return SymlinkResolutionResult(
            inputPath: startPath,
            finalPath: currentPath,
            hops: hops,
            targetExists: exists
        )
    }

    /// 从根向叶逐级检查路径前缀是否包含符号链接，命中第一处符号链接即展开并与剩余子路径拼接
    private static func expandFirstSymlinkComponent(in path: String, fileManager: FileManager) -> String? {
        guard path.hasPrefix("/") else { return nil }
        let components = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !components.isEmpty else { return nil }

        // 跳过 macOS 系统顶层兼容性软链（/var, /etc, /tmp），避免把系统路径冗余展示为 /private/...
        let systemCompatRoots: Set<String> = ["var", "etc", "tmp"]

        var prefix = ""
        for idx in components.indices {
            let comp = components[idx]
            if idx == 0 && systemCompatRoots.contains(comp) {
                prefix = "/" + comp
                continue
            }
            prefix += "/" + comp

            guard isSymbolicLink(atPath: prefix, fileManager: fileManager),
                  let rawDest = try? fileManager.destinationOfSymbolicLink(atPath: prefix) else {
                continue
            }

            let resolvedPrefix: String
            if rawDest.hasPrefix("/") {
                resolvedPrefix = normalizeLexicalPath(rawDest)
            } else {
                let parentDir = (prefix as NSString).deletingLastPathComponent
                resolvedPrefix = normalizeLexicalPath((parentDir as NSString).appendingPathComponent(rawDest))
            }

            let remainingTail = components[(idx + 1)...]
            if remainingTail.isEmpty {
                return resolvedPrefix
            } else {
                let tailJoined = remainingTail.joined(separator: "/")
                return resolvedPrefix == "/" ? "/\(tailJoined)" : "\(resolvedPrefix)/\(tailJoined)"
            }
        }
        return nil
    }

    /// 使用 lstat 语义判断某路径本身是否为符号链接（不跟随目标，外接盘拔出依然返回 true）
    public static func isSymbolicLink(atPath path: String, fileManager: FileManager = .default) -> Bool {
        guard let attrs = try? fileManager.attributesOfItem(atPath: path),
              let fileType = attrs[.type] as? FileAttributeType else {
            return false
        }
        return fileType == .typeSymbolicLink
    }
}
