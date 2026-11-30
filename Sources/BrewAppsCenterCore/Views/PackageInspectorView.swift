import SwiftUI

public struct PackageInspectorView: View {
    @Bindable var store: AppStore
    public var onClose: (() -> Void)?

    public init(store: AppStore, onClose: (() -> Void)? = nil) {
        self.store = store
        self.onClose = onClose
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("软件包路径详情")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if let onClose {
                    Button(action: onClose) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 15))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("收起详情栏")
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)

            Divider()

            inspectorBody
        }
    }

    @ViewBuilder
    private var inspectorBody: some View {
        if let pkg = store.inspectorPackage {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // 头部信息
                    HStack(alignment: .top, spacing: 12) {
                        Image(nsImage: AppIconCache.shared.icon(for: pkg))
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 52, height: 52)

                        VStack(alignment: .leading, spacing: 5) {
                            Text(pkg.displayName)
                                .font(.system(size: 18, weight: .semibold))
                            Text("\(pkg.token) · v\(pkg.installedVersion)")
                                .font(.system(size: 13, design: .monospaced))
                                .foregroundStyle(.secondary)
                            if let desc = pkg.summaryDescription, !desc.isEmpty {
                                Text(desc)
                                    .font(.system(size: 13.5))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    Divider()

                    // 存储与物理硬盘穿透链路
                    GroupBox("所属磁盘与软链穿透路径") {
                        VStack(alignment: .leading, spacing: 9) {
                            InspectorKeyValueRow(
                                label: "所属物理盘",
                                value: "\(pkg.volumeName) (\(pkg.isInternalVolume ? "内置盘" : (pkg.isVolumeMounted ? "外接盘" : "未连接")))"
                            )
                            if let lib = store.library(for: pkg.libraryID) {
                                InspectorKeyValueRow(label: "所属安装库", value: lib.displayName)
                            }
                            if let size = pkg.diskSizeBytes {
                                InspectorKeyValueRow(label: "实际占用", value: ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                            }
                            if let aux = pkg.caskroomAuxBytes, aux > 0 {
                                InspectorKeyValueRow(
                                    label: "Caskroom 附加",
                                    value: "\(ByteCountFormatter.string(fromByteCount: aux, countStyle: .file)) (位于系统盘)"
                                )
                            }

                            Divider()

                            Text("符号链接解析跳数链：")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.secondary)

                            ForEach(Array(pkg.symlinkHops.enumerated()), id: \.offset) { idx, hop in
                                HStack(alignment: .top, spacing: 7) {
                                    Text(idx == 0 ? "起点" : (idx == pkg.symlinkHops.count - 1 ? "落盘" : "软链"))
                                        .font(.system(size: 11, weight: .bold))
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1.5)
                                        .background(
                                            RoundedRectangle(cornerRadius: 4)
                                                .fill(idx == pkg.symlinkHops.count - 1 ? Color.teal.opacity(0.2) : Color.secondary.opacity(0.15))
                                        )
                                        .foregroundStyle(idx == pkg.symlinkHops.count - 1 ? .teal : .secondary)
                                        .fixedSize()

                                    Text(hop)
                                        .font(.system(size: 12.5, design: .monospaced))
                                        .textSelection(.enabled)
                                }
                            }
                        }
                        .padding(6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    // WailBrew / CaskHub 更新路径健康态
                    if pkg.kind == .caskApp {
                        GroupBox("WailBrew / CaskHub 更新兼容性") {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack {
                                    HealthPillView(health: pkg.configHealth)
                                    Spacer()
                                    if let appDir = pkg.configuredAppDir {
                                        Text(appDir)
                                            .font(.system(size: 12.5, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                }

                                Text(pkg.configHealth.detailExplanation)
                                    .font(.system(size: 13))
                                    .foregroundStyle(.secondary)

                                if pkg.configHealth.needsPinning {
                                    Button {
                                        store.pinSinglePackage(pkg)
                                    } label: {
                                        Label("一键固化当前路径至 explicit.appdir", systemImage: "lock.shield.fill")
                                            .frame(maxWidth: .infinity)
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(.orange)
                                }
                            }
                            .padding(6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }

                    // 关联子命令与补全软链
                    if !pkg.subSymlinks.isEmpty {
                        GroupBox("关联终端命令与手册软链 (\(pkg.subSymlinks.count))") {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("跨盘迁移时将自动同步改写以下符号链接，确保终端命令零中断：")
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(.secondary)
                                ForEach(pkg.subSymlinks) { item in
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.linkPath)
                                            .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                                        Text("→ \(item.relativeSubpathInApp)")
                                            .font(.system(size: 11.5, design: .monospaced))
                                            .foregroundStyle(.tertiary)
                                    }
                                }
                            }
                            .padding(6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }

                    // 跨盘迁移操作面板
                    GroupBox("跨硬盘无损迁移") {
                        VStack(alignment: .leading, spacing: 10) {
                            if let warning = pkg.migratability.stabilityWarningText {
                                Label(warning, systemImage: "info.circle.fill")
                                    .font(.system(size: 13))
                                    .foregroundStyle(.blue)
                            }

                            if pkg.kind == .caskApp && pkg.migratability.canMigrateNow {
                                Button {
                                    store.presentMigrationSheet(for: [pkg])
                                } label: {
                                    Label("迁移至其他硬盘安装库...", systemImage: "arrow.left.arrow.right.square.fill")
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.borderedProminent)
                            } else if let reason = pkg.migratability.lockReasonText {
                                Label(reason, systemImage: "lock.fill")
                                    .font(.system(size: 13))
                                    .foregroundStyle(.secondary)
                            }

                            HStack(spacing: 8) {
                                if pkg.isVolumeMounted {
                                    Button("在访达中定位") {
                                        MacSystemIntegration.revealInFinder(path: pkg.resolvedPhysicalPath)
                                    }
                                }
                                Button("查看元数据目录") {
                                    MacSystemIntegration.revealInFinder(path: pkg.containerDirectoryPath)
                                }
                            }
                        }
                        .padding(6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(16)
            }
        } else {
            ContentUnavailableView(
                "未选择软件包",
                systemImage: "sidebar.right",
                description: Text("在列表中点击任一软件包，即可查看其软链穿透链路、Brew 配置状态与关联终端命令")
            )
        }
    }
}

private struct InspectorKeyValueRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack(alignment: .top) {
            Text(label)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .frame(width: 86, alignment: .leading)
            Text(value)
                .font(.system(size: 13.5, weight: .medium))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
