import AppKit
import SwiftUI

public struct LibraryManagerSheet: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss

    @State private var newDisplayName: String = ""
    @State private var newPhysicalPath: String = ""
    @State private var usesSymlinkBridge: Bool = true
    @State private var customBridgeName: String = ""
    @State private var formError: String?

    public init(store: AppStore) {
        self.store = store
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "externaldrive.badge.plus")
                    .font(.system(size: 32))
                    .foregroundStyle(.teal)
                VStack(alignment: .leading, spacing: 4) {
                    Text("安装库与外接盘软链桥管理")
                        .font(.system(size: 18, weight: .semibold))
                    Text("默认采用软链桥模式（在 /Applications 下建立指向外接硬盘的目录软链），兼顾访达/启动器便捷检索与未来换盘零配置迁移。")
                        .font(.system(size: 13.5))
                        .foregroundStyle(.secondary)
                }
            }

            GroupBox("当前已识别的 Cask 应用安装库") {
                List(store.libraries.filter { $0.kind == .caskAppDir }) { lib in
                    HStack(spacing: 12) {
                        Image(systemName: lib.isSymlinkBridge ? "link.circle.fill" : "folder.circle.fill")
                            .font(.system(size: 20))
                            .foregroundStyle(lib.isVolumeMounted ? .teal : .gray)

                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(lib.displayName)
                                    .font(.system(size: 14.5, weight: .semibold))
                                if let vol = store.volume(for: lib.volumeID) {
                                    VolumePillView(
                                        volumeName: vol.name,
                                        isInternal: vol.isInternal,
                                        isMounted: vol.isMounted
                                    )
                                }
                            }
                            if lib.isSymlinkBridge {
                                Text("软链入口：\(lib.configuredPath) → 真实目录：\(lib.resolvedPhysicalPath)")
                                    .font(.system(size: 12.5, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            } else {
                                Text("目录路径：\(lib.configuredPath)")
                                    .font(.system(size: 12.5, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Spacer()

                        if lib.isVolumeMounted {
                            Button("打开") {
                                MacSystemIntegration.revealInFinder(path: lib.resolvedPhysicalPath)
                            }
                        }

                        if lib.isUserRegistered && store.packageCount(inLibrary: lib.id) == 0 {
                            Button(role: .destructive) {
                                store.deleteSavedLibrary(lib)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                            .help("移除此自定义库记录（不会删除硬盘上的文件）")
                        }
                    }
                    .padding(.vertical, 4)
                }
                .frame(height: 185)
            }

            GroupBox("添加新的外接硬盘安装库") {
                VStack(alignment: .leading, spacing: 11) {
                    HStack {
                        TextField("外接盘物理目录（如 /Volumes/SSD/Applications）", text: $newPhysicalPath)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 13.5))
                            .onChange(of: newPhysicalPath) { _, updated in
                                if customBridgeName.isEmpty && !updated.isEmpty {
                                    customBridgeName = LibraryManagerService.defaultBridgeFolderName(forPhysicalPath: updated)
                                }
                                if newDisplayName.isEmpty && !updated.isEmpty {
                                    let bridge = LibraryManagerService.defaultBridgeFolderName(forPhysicalPath: updated)
                                    newDisplayName = "\(bridge) 应用库"
                                }
                            }

                        Button("选择文件夹...") {
                            pickDirectory()
                        }
                    }

                    HStack(spacing: 12) {
                        TextField("显示名称（如 SSD 外接应用库）", text: $newDisplayName)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 13.5))

                        Toggle("创建 /Applications 软链桥（推荐）", isOn: $usesSymlinkBridge)
                            .toggleStyle(.checkbox)
                            .font(.system(size: 13.5))
                    }

                    if usesSymlinkBridge {
                        HStack {
                            Text("软链桥名称：/Applications/")
                                .font(.system(size: 13, design: .monospaced))
                                .foregroundStyle(.secondary)
                            TextField("SSD-Apps", text: $customBridgeName)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 13.5))
                                .frame(width: 190)
                            Spacer()
                        }
                    }

                    if let formError {
                        Text(formError)
                            .font(.system(size: 13))
                            .foregroundStyle(.red)
                    }

                    HStack {
                        Toggle("设为全局默认偏好（软链桥模式）", isOn: $store.preferSymlinkBridgeByDefault)
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("创建并添加安装库") {
                            submitNewLibrary()
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(newPhysicalPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .padding(8)
            }

            HStack {
                Spacer()
                Button("关闭") {
                    dismiss()
                }
            }
        }
        .padding(22)
        .frame(width: 680)
        .onAppear {
            usesSymlinkBridge = store.preferSymlinkBridgeByDefault
        }
    }

    private func pickDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: "/Volumes")
        panel.prompt = "选择作为应用库目录"
        if panel.runModal() == .OK, let url = panel.url {
            newPhysicalPath = url.path
        }
    }

    private func submitNewLibrary() {
        formError = nil
        do {
            try store.createNewExternalLibrary(
                displayName: newDisplayName,
                physicalTargetPath: newPhysicalPath,
                usesSymlinkBridge: usesSymlinkBridge,
                customBridgeName: customBridgeName
            )
            newPhysicalPath = ""
            newDisplayName = ""
            customBridgeName = ""
        } catch {
            formError = error.localizedDescription
        }
    }
}

public struct MigrationHistoryView: View {
    @Bindable var store: AppStore

    public init(store: AppStore) {
        self.store = store
    }

    public var body: some View {
        if store.journalHistory.isEmpty {
            ContentUnavailableView(
                "暂无迁移历史记录",
                systemImage: "clock.arrow.circlepath",
                description: Text("执行过跨硬盘无损迁移后，每次原子事务的状态与路径变更记录都会保存在这里。")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List(store.journalHistory) { item in
                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 8) {
                            Text(item.packageDisplayName)
                                .font(.system(size: 15, weight: .semibold))
                            Text("(\(item.packageToken))")
                                .font(.system(size: 12.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                            PhaseStatusBadge(phase: item.phase)
                        }
                        Text("\(item.sourceVolumeName) (\(item.sourceAppDir)) → \(item.targetVolumeName) (\(item.targetAppDir))")
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundStyle(.secondary)
                        if let err = item.errorMessage {
                            Text(err)
                                .font(.system(size: 13))
                                .foregroundStyle(.orange)
                        }
                    }

                    Spacer()

                    VStack(alignment: .trailing, spacing: 4) {
                        if item.estimatedSizeBytes > 0 {
                            Text(ByteCountFormatter.string(fromByteCount: item.estimatedSizeBytes, countStyle: .file))
                                .font(.system(size: 14, weight: .semibold).monospacedDigit())
                        }
                        Text(item.startedAt.formatted(date: .numeric, time: .standard))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 6)
            }
            .listStyle(.inset(alternatesRowBackgrounds: true))
        }
    }
}
