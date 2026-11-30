import SwiftUI

public struct MigrationSheetView: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var selectedTargetLibraryID: String = ""
    @State private var autoQuitRunningApps: Bool = true

    public init(store: AppStore) {
        self.store = store
    }

    private var candidateLibraries: [InstallLibrary] {
        let sourceLibIDs = Set(store.pendingMigrationPackages.map(\.libraryID))
        return store.availableTargetAppLibraries.filter { lib in
            if sourceLibIDs.count == 1, let onlySource = sourceLibIDs.first {
                return lib.id != onlySource
            }
            return true
        }
    }

    private var selectedTargetLibrary: InstallLibrary? {
        candidateLibraries.first { $0.id == selectedTargetLibraryID } ?? candidateLibraries.first
    }

    private var totalSelectedBytes: Int64 {
        store.pendingMigrationPackages.reduce(Int64(0)) { $0 + ($1.diskSizeBytes ?? 0) }
    }

    private var packagesWithStabilityNotes: [BrewPackage] {
        store.pendingMigrationPackages.filter { $0.migratability.stabilityWarningText != nil }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "externaldrive.fill.badge.timemachine")
                    .font(.system(size: 32))
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 4) {
                    Text(store.liveMigrationEntries.isEmpty ? "跨硬盘无损迁移向导" : "迁移事务执行进度")
                        .font(.system(size: 18, weight: .semibold))
                    Text("完整保留代码签名与 ~/Library 用户数据，同步改写 4 处 Brew 元数据与终端软链，保障 WailBrew 更新零异常。")
                        .font(.system(size: 13.5))
                        .foregroundStyle(.secondary)
                }
            }

            if store.liveMigrationEntries.isEmpty {
                configurationContent
            } else {
                liveProgressContent
            }
        }
        .padding(22)
        .frame(width: 670)
        .onAppear {
            if selectedTargetLibraryID.isEmpty, let first = candidateLibraries.first {
                selectedTargetLibraryID = first.id
            }
        }
    }

    @ViewBuilder
    private var configurationContent: some View {
        if candidateLibraries.isEmpty {
            ContentUnavailableView(
                "暂无可用的目标安装库",
                systemImage: "externaldrive.badge.plus",
                description: Text("请先连接外接 SSD，或点击下方按钮添加新的外接盘安装库。")
            )
            .frame(height: 180)

            HStack {
                Button("取消") { dismiss() }
                Spacer()
                Button("前往添加外接安装库...") {
                    dismiss()
                    store.showingLibraryManagerSheet = true
                }
                .buttonStyle(.borderedProminent)
            }
        } else {
            GroupBox("1. 选择目标安装库") {
                VStack(alignment: .leading, spacing: 9) {
                    Picker("目标安装库", selection: $selectedTargetLibraryID) {
                        ForEach(candidateLibraries) { lib in
                            let volName = store.volume(for: lib.volumeID)?.name ?? "磁盘"
                            Text("\(lib.displayName) — [\(volName)] \(lib.configuredPath)")
                                .tag(lib.id)
                        }
                    }
                    .font(.system(size: 13.5))

                    if let targetLib = selectedTargetLibrary,
                       let targetVol = store.volume(for: targetLib.volumeID) {
                        HStack(spacing: 12) {
                            Label("真实落盘目录：\(targetLib.resolvedPhysicalPath)", systemImage: "folder.fill")
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("目标盘可用：\(ByteCountFormatter.string(fromByteCount: targetVol.availableBytes, countStyle: .file))")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(targetVol.availableBytes > totalSelectedBytes + 200 * 1024 * 1024 ? .teal : .red)
                        }
                    }
                }
                .padding(8)
            }

            GroupBox("2. 待迁移应用清单（共 \(store.pendingMigrationPackages.count) 款，合计 \(ByteCountFormatter.string(fromByteCount: totalSelectedBytes, countStyle: .file))）") {
                List(store.pendingMigrationPackages) { pkg in
                    HStack(spacing: 10) {
                        Image(nsImage: AppIconCache.shared.icon(for: pkg))
                            .resizable()
                            .frame(width: 28, height: 28)
                        Text(pkg.displayName)
                            .font(.system(size: 14.5, weight: .medium))
                        Text("(\(pkg.volumeName))")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if !pkg.subSymlinks.isEmpty {
                            Text("含 \(pkg.subSymlinks.count) 个命令软链")
                                .font(.system(size: 12))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.indigo.opacity(0.15)))
                                .foregroundStyle(.indigo)
                        }
                        if let bytes = pkg.diskSizeBytes {
                            Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                                .font(.system(size: 13.5, weight: .medium).monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .frame(minHeight: 140, maxHeight: 210)
            }

            if let targetLib = selectedTargetLibrary,
               let targetVol = store.volume(for: targetLib.volumeID),
               !targetVol.isInternal,
               !packagesWithStabilityNotes.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "bolt.shield.fill")
                        .foregroundStyle(.blue)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("运行稳定性提醒（含 \(packagesWithStabilityNotes.map(\.displayName).joined(separator: "、"))）")
                            .font(.system(size: 13.5, weight: .semibold))
                        Text("所选应用含开机自启或常驻后台特性。迁往外接 SSD 功能与数据不受影响，但若拔掉 SSD 开机将无法自动启动。")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(11)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.blue.opacity(0.10)))
            }

            Toggle("若目标应用正在运行，自动请求优雅退出后再迁移", isOn: $autoQuitRunningApps)
                .font(.system(size: 13.5))

            HStack {
                Button("取消") {
                    dismiss()
                }
                Spacer()
                if let targetLib = selectedTargetLibrary {
                    Button {
                        store.startMigration(
                            targetLibrary: targetLib,
                            autoQuitRunningApps: autoQuitRunningApps
                        )
                    } label: {
                        Label("开始无损迁移", systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
    }

    @ViewBuilder
    private var liveProgressContent: some View {
        List(store.liveMigrationEntries) { entry in
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text(entry.packageDisplayName)
                        .font(.system(size: 14.5, weight: .semibold))
                    Text("\(entry.sourceVolumeName) → \(entry.targetVolumeName)")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                    Spacer()
                    PhaseStatusBadge(phase: entry.phase)
                }

                ProgressView(value: entry.phase.stepProgress)
                    .tint(color(for: entry.phase))

                if let err = entry.errorMessage {
                    Text(err)
                        .font(.system(size: 13))
                        .foregroundStyle(.red)
                }
            }
            .padding(.vertical, 5)
        }
        .frame(minHeight: 220, maxHeight: 320)

        HStack {
            if store.isExecutingMigration {
                ProgressView()
                    .controlSize(.small)
                Text("正在执行原子迁移事务，请勿拔出外接硬盘...")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            } else {
                Text("全部迁移队列处理完毕。")
                    .font(.system(size: 13.5))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("完成") {
                dismiss()
            }
            .buttonStyle(.borderedProminent)
            .disabled(store.isExecutingMigration)
        }
    }

    private func color(for phase: MigrationPhase) -> Color {
        switch phase {
        case .completed: return .green
        case .rolledBackSafe, .rollingBack: return .orange
        case .failed: return .red
        default: return .accentColor
        }
    }
}

struct PhaseStatusBadge: View {
    let phase: MigrationPhase

    var body: some View {
        let color: Color = {
            switch phase {
            case .completed: return .green
            case .rolledBackSafe, .rollingBack: return .orange
            case .failed: return .red
            default: return .blue
            }
        }()

        Text(phase.rawValue)
            .font(.system(size: 12, weight: .semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 2.5)
            .background(Capsule().fill(color.opacity(0.16)))
            .foregroundStyle(color)
    }
}
