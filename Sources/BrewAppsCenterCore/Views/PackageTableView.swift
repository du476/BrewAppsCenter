import SwiftUI

public struct PackageTableView: View {
    @Bindable var store: AppStore
    @Binding var showingInspector: Bool

    public init(store: AppStore, showingInspector: Binding<Bool>) {
        self.store = store
        self._showingInspector = showingInspector
    }

    public var body: some View {
        let packages = store.filteredPackages

        VStack(spacing: 0) {
            // 自适应顶部过滤栏
            ResponsiveFilterHeaderBar(store: store, resultCount: packages.count)

            // 多选批量操作栏
            if !store.selectedPackageIDs.isEmpty {
                BatchSelectionToolbar(store: store)
            }

            Divider()

            if packages.isEmpty {
                ContentUnavailableView(
                    store.isScanningFast ? "正在扫描本机 Homebrew 软件库..." : "没有匹配的软件包",
                    systemImage: store.isScanningFast ? "magnifyingglass.circle" : "tray",
                    description: Text(store.searchText.isEmpty ? "可尝试切换左侧磁盘分类或取消过滤条件" : "请尝试其他搜索关键词")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                GeometryReader { geo in
                    let isCompactWidth = geo.size.width < 740

                    List(packages, selection: $store.selectedPackageIDs) { pkg in
                        PackageRowView(
                            package: pkg,
                            library: store.library(for: pkg.libraryID),
                            isCompactWidth: isCompactWidth,
                            onMigrateTap: {
                                store.presentMigrationSheet(for: [pkg])
                            },
                            onPinTap: {
                                store.pinSinglePackage(pkg)
                            },
                            onInspectTap: {
                                store.inspectorPackageID = pkg.id
                                showingInspector = true
                            }
                        )
                        .tag(pkg.id)
                        .contextMenu {
                            Button {
                                store.inspectorPackageID = pkg.id
                                showingInspector = true
                            } label: {
                                Label("查看软链穿透与配置详情", systemImage: "info.circle")
                            }

                            if pkg.kind == .caskApp && pkg.migratability.canMigrateNow {
                                Button {
                                    store.presentMigrationSheet(for: [pkg])
                                } label: {
                                    Label("迁移至其他硬盘安装库...", systemImage: "arrow.left.arrow.right.square")
                                }
                            }

                            if pkg.configHealth.needsPinning {
                                Button {
                                    store.pinSinglePackage(pkg)
                                } label: {
                                    Label("固化当前 Brew 路径 (防 WailBrew 串盘)", systemImage: "lock.shield")
                                }
                            }

                            Divider()

                            if pkg.isVolumeMounted {
                                Button {
                                    MacSystemIntegration.revealInFinder(path: pkg.resolvedPhysicalPath)
                                } label: {
                                    Label("在访达 (Finder) 中显示实际位置", systemImage: "folder")
                                }
                            }

                            Button {
                                MacSystemIntegration.revealInFinder(path: pkg.containerDirectoryPath)
                            } label: {
                                Label("打开 Brew 元数据/版本目录", systemImage: "shippingbox")
                            }

                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(pkg.resolvedPhysicalPath, forType: .string)
                            } label: {
                                Label("复制真实物理路径", systemImage: "doc.on.doc")
                            }
                        }
                    }
                    .listStyle(.inset(alternatesRowBackgrounds: true))
                }
                .onChange(of: store.selectedPackageIDs) { _, newValue in
                    if newValue.count == 1, let single = newValue.first {
                        store.inspectorPackageID = single
                    }
                }
            }
        }
    }
}

/// 自适应筛选控制栏（舒适桌面字号 13.5pt，窄屏自动折为双行不重叠）
private struct ResponsiveFilterHeaderBar: View {
    @Bindable var store: AppStore
    let resultCount: Int

    var body: some View {
        ViewThatFits(in: .horizontal) {
            // 宽屏单行模式
            HStack(spacing: 14) {
                FilterTabPillGroup(selection: $store.kindFilter)
                activeOnlyToggle
                Spacer(minLength: 10)
                countLabel
                sortMenu
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 9)

            // 窄屏双行模式
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    FilterTabPillGroup(selection: $store.kindFilter)
                    Spacer(minLength: 6)
                    countLabel
                }
                HStack(spacing: 12) {
                    activeOnlyToggle
                    Spacer(minLength: 6)
                    sortMenu
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var activeOnlyToggle: some View {
        Toggle("仅主动安装", isOn: $store.onlyInstalledOnRequest)
            .toggleStyle(.checkbox)
            .font(.system(size: 13.5))
            .fixedSize()
            .help("隐藏作为底层依赖自动安装的 Formula 库")
    }

    private var countLabel: some View {
        Text("共 \(resultCount) 项")
            .font(.system(size: 13).monospacedDigit())
            .foregroundStyle(.secondary)
            .fixedSize()
    }

    private var sortMenu: some View {
        Menu {
            Picker("排序方式", selection: $store.sortField) {
                ForEach(PackageSortField.allCases) { field in
                    Text(field.rawValue).tag(field)
                }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.system(size: 12, weight: .medium))
                Text(store.sortField.rawValue)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
            }
            .fixedSize()
        }
        .menuStyle(.borderlessButton)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.secondary.opacity(0.12))
        )
        .fixedSize()
    }
}

/// 自绘舒适字号胶囊 Tab 组
private struct FilterTabPillGroup: View {
    @Binding var selection: PackageKindFilter

    var body: some View {
        HStack(spacing: 4) {
            ForEach(PackageKindFilter.allCases) { item in
                let isSelected = selection == item
                Button {
                    selection = item
                } label: {
                    Text(item.rawValue)
                        .font(.system(size: 13.5, weight: isSelected ? .semibold : .regular))
                        .foregroundStyle(isSelected ? Color.white : Color.primary)
                        .lineLimit(1)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(isSelected ? Color.accentColor : Color.clear)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .fixedSize()
            }
        }
        .padding(3.5)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color.secondary.opacity(0.12))
        )
        .fixedSize()
    }
}

private struct BatchSelectionToolbar: View {
    @Bindable var store: AppStore

    var body: some View {
        let selectedAll = store.packages.filter { store.selectedPackageIDs.contains($0.id) }
        let migratable = store.selectedMigratablePackages
        let pinnable = selectedAll.filter { $0.configHealth.needsPinning }
        let totalBytes = migratable.reduce(Int64(0)) { $0 + ($1.diskSizeBytes ?? 0) }

        HStack(spacing: 12) {
            Text("已选中 \(selectedAll.count) 项")
                .font(.system(size: 13.5, weight: .semibold))
                .fixedSize()

            if !migratable.isEmpty {
                Text("可迁移 \(migratable.count) 项（合计 \(ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file))）")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if !pinnable.isEmpty {
                Button {
                    store.pinBatchPackages(pinnable)
                } label: {
                    Label("固化路径 (\(pinnable.count))", systemImage: "lock.shield")
                }
                .fixedSize()
            }

            if !migratable.isEmpty {
                Button {
                    store.presentMigrationSheet(for: migratable)
                } label: {
                    Label("批量迁移 (\(migratable.count))...", systemImage: "externaldrive.fill.badge.timemachine")
                }
                .buttonStyle(.borderedProminent)
                .fixedSize()
            }

            Button("取消") {
                store.selectedPackageIDs.removeAll()
            }
            .buttonStyle(.plain)
            .font(.system(size: 13))
            .foregroundStyle(.secondary)
            .fixedSize()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color.accentColor.opacity(0.08))
    }
}

private struct PackageRowView: View {
    let package: BrewPackage
    let library: InstallLibrary?
    let isCompactWidth: Bool
    let onMigrateTap: () -> Void
    let onPinTap: () -> Void
    let onInspectTap: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            PackageRowIconView(package: package)

            // 左侧：名称 (15pt) + 版本 (12pt) + 类型标签 (12pt) + 简介 (13pt)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 7) {
                    Text(package.displayName)
                        .font(.system(size: 15, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Text(package.installedVersion)
                        .font(.system(size: 12, design: .monospaced))
                        .lineLimit(1)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(RoundedRectangle(cornerRadius: 4).fill(Color.secondary.opacity(0.14)))
                        .foregroundStyle(.secondary)

                    KindTagView(kind: package.kind)

                    if package.migratability.stabilityWarningText != nil {
                        Image(systemName: "bolt.shield.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.blue)
                            .help(package.migratability.stabilityWarningText ?? "")
                    }
                }

                HStack(spacing: 6) {
                    if isCompactWidth {
                        VolumePillView(
                            volumeName: package.volumeName,
                            isInternal: package.isInternalVolume,
                            isMounted: package.isVolumeMounted
                        )
                        if package.kind == .caskApp {
                            HealthPillView(health: package.configHealth)
                        }
                    } else {
                        Text(package.token)
                            .font(.system(size: 12.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if let desc = package.summaryDescription, !desc.isEmpty {
                            Text("· \(desc)")
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary.opacity(0.85))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                }
            }
            .frame(minWidth: 150, maxWidth: .infinity, alignment: .leading)
            .layoutPriority(1)

            // 中右列：所属物理硬盘胶丸 + 健康态 + 真实物理路径 (12.5pt)
            if !isCompactWidth {
                VStack(alignment: .trailing, spacing: 5) {
                    HStack(spacing: 6) {
                        VolumePillView(
                            volumeName: package.volumeName,
                            isInternal: package.isInternalVolume,
                            isMounted: package.isVolumeMounted
                        )

                        if package.kind == .caskApp {
                            HealthPillView(health: package.configHealth)
                        }
                    }

                    HStack(spacing: 4) {
                        if let lib = library, lib.isSymlinkBridge {
                            Image(systemName: "link")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.teal)
                        }
                        Text(package.resolvedPhysicalPath)
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .frame(minWidth: 165, idealWidth: 255, maxWidth: 330, alignment: .trailing)
            }

            // 磁盘空间大小列 (14.5pt 醒目等宽数字)
            VStack(alignment: .trailing, spacing: 3) {
                if let size = package.diskSizeBytes {
                    Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                        .font(.system(size: 14.5, weight: .semibold).monospacedDigit())
                        .lineLimit(1)
                        .fixedSize()
                } else if !package.isVolumeMounted {
                    Text("未挂载")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .fixedSize()
                } else {
                    ProgressView()
                        .controlSize(.small)
                }

                if let aux = package.caskroomAuxBytes, aux > 1024 * 1024 {
                    Text("+\(ByteCountFormatter.string(fromByteCount: aux, countStyle: .file))")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                        .help("系统盘 Caskroom 内还包含 \(ByteCountFormatter.string(fromByteCount: aux, countStyle: .file)) 附加安装文件")
                }
            }
            .frame(minWidth: 80, alignment: .trailing)

            // 行内快捷操作区（标准桌面按钮尺寸）
            HStack(spacing: 6) {
                if case .driftRiskEnvOnly = package.configHealth {
                    Button("固化", action: onPinTap)
                        .buttonStyle(.bordered)
                        .tint(.orange)
                        .fixedSize()
                        .help("将路径显式写入 explicit.appdir，防止 WailBrew 更新串盘")
                } else if case .mismatch = package.configHealth {
                    Button("修复", action: onPinTap)
                        .buttonStyle(.bordered)
                        .tint(.red)
                        .fixedSize()
                }

                if package.kind == .caskApp && package.migratability.canMigrateNow {
                    Button("迁移...", action: onMigrateTap)
                        .buttonStyle(.bordered)
                        .fixedSize()
                } else {
                    Button(action: onInspectTap) {
                        Image(systemName: package.isVolumeMounted ? "info.circle" : "eject.circle")
                            .font(.system(size: 16))
                            .foregroundStyle(.secondary)
                            .frame(width: 32, height: 26)
                    }
                    .buttonStyle(.plain)
                    .help(package.migratability.lockReasonText ?? "查看详情")
                }
            }
            .fixedSize()
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
    }
}

/// 38x38 清晰应用图标或类型方块图标
private struct PackageRowIconView: View {
    let package: BrewPackage

    var body: some View {
        if let path = package.iconSourcePath, FileManager.default.fileExists(atPath: path) {
            Image(nsImage: AppIconCache.shared.icon(for: package))
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 38, height: 38)
                .opacity(package.isVolumeMounted ? 1.0 : 0.45)
        } else {
            let (symbol, tint): (String, Color) = {
                switch package.kind {
                case .caskApp:
                    return ("externaldrive.badge.xmark", .gray)
                case .caskBinary:
                    return ("apple.terminal.fill", .purple)
                case .caskPkg:
                    return ("shippingbox.fill", .brown)
                case .formula:
                    return ("cube.fill", .blue)
                }
            }()
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(tint.opacity(0.14))
                Image(systemName: symbol)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(tint)
            }
            .frame(width: 38, height: 38)
        }
    }
}

struct KindTagView: View {
    let kind: BrewPackageKind

    private var color: Color {
        switch kind {
        case .caskApp: return .indigo
        case .caskBinary: return .purple
        case .caskPkg: return .brown
        case .formula: return .secondary
        }
    }

    var body: some View {
        Text(kind.shortLabel)
            .font(.system(size: 12, weight: .medium))
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 5).fill(color.opacity(0.14)))
            .foregroundStyle(color)
            .fixedSize()
    }
}

struct VolumePillView: View {
    let volumeName: String
    let isInternal: Bool
    let isMounted: Bool

    var body: some View {
        let color: Color = !isMounted ? .gray : (isInternal ? .blue : .teal)
        HStack(spacing: 4) {
            Image(systemName: isInternal ? "internaldrive.fill" : "externaldrive.fill")
                .font(.system(size: 11))
            Text("\(isInternal ? "内置" : (isMounted ? "外接" : "离线")) · \(volumeName)")
                .font(.system(size: 12, weight: .semibold))
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 2.5)
        .background(Capsule().fill(color.opacity(0.15)))
        .foregroundStyle(color)
        .fixedSize()
    }
}

struct HealthPillView: View {
    let health: CaskConfigHealth

    var body: some View {
        Group {
            switch health {
            case .pinnedExplicit:
                HStack(spacing: 3) {
                    Image(systemName: "checkmark.shield.fill")
                        .font(.system(size: 11))
                    Text("已固化")
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                }
                .foregroundStyle(.green)
            case .driftRiskEnvOnly:
                HStack(spacing: 3) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                    Text("易串盘")
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule().fill(Color.orange.opacity(0.18)))
                .foregroundStyle(.orange)
            case .driftRiskImplicitDefault:
                Text("未固化")
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
            case .mismatch, .brokenSymlink:
                HStack(spacing: 3) {
                    Image(systemName: "xmark.octagon.fill")
                        .font(.system(size: 11))
                    Text(health.badgeTitle)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(.red)
            case .notApplicable:
                EmptyView()
            }
        }
        .fixedSize()
    }
}
