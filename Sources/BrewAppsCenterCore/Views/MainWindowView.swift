import SwiftUI

public struct MainWindowView: View {
    @Bindable var store: AppStore
    @State private var showingInspector: Bool = false

    public init(store: AppStore) {
        self.store = store
    }

    public var body: some View {
        NavigationSplitView {
            SidebarView(store: store)
                .navigationSplitViewColumnWidth(min: 185, ideal: 225, max: 270)
        } detail: {
            GeometryReader { geo in
                let canFitSideBySideInspector = geo.size.width >= 720

                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        if let notice = store.bannerNotice {
                            BannerNoticeBar(notice: notice) {
                                store.bannerNotice = nil
                            }
                        }

                        StorageDashboardBar(store: store)

                        Divider()

                        if store.selectedSidebar == .migrationHistory {
                            MigrationHistoryView(store: store)
                        } else {
                            PackageTableView(store: store, showingInspector: $showingInspector)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if showingInspector && canFitSideBySideInspector {
                        Divider()
                        PackageInspectorView(
                            store: store,
                            onClose: { showingInspector = false }
                        )
                        .frame(width: min(320, max(265, geo.size.width * 0.32)))
                        .background(Color(nsColor: .windowBackgroundColor))
                        .transition(.move(edge: .trailing))
                    }
                }
                .overlay(alignment: .trailing) {
                    // 当窗口拉得很窄 (< 720pt Detail 宽度) 且用户打开了详情栏时，自动切换为悬浮抽屉，绝不挤压主列表或顶出左侧边栏
                    if showingInspector && !canFitSideBySideInspector {
                        HStack(spacing: 0) {
                            Divider()
                            PackageInspectorView(
                                store: store,
                                onClose: { showingInspector = false }
                            )
                            .frame(width: min(310, max(250, geo.size.width * 0.78)))
                            .background(.regularMaterial)
                            .shadow(color: .black.opacity(0.16), radius: 12, x: -4, y: 0)
                        }
                        .transition(.move(edge: .trailing))
                    }
                }
                .animation(.easeInOut(duration: 0.18), value: showingInspector)
            }
            .navigationSplitViewColumnWidth(min: 440, ideal: 880)
        }
        .navigationSubtitle("共 \(store.packages.count) 个 Brew 软件包")
        .searchable(text: $store.searchText, placement: .toolbar, prompt: "搜索软件、Token 或磁盘...")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if !store.packagesNeedingPinning.isEmpty {
                    Button {
                        store.showingHealthSheet = true
                    } label: {
                        Label("路径固化 (\(store.packagesNeedingPinning.count))", systemImage: "exclamationmark.shield.fill")
                    }
                    .tint(.orange)
                    .help("检测到 \(store.packagesNeedingPinning.count) 款应用的路径未显式固化，使用 WailBrew 更新可能串盘")
                }

                Button {
                    store.showingLibraryManagerSheet = true
                } label: {
                    Label("安装库", systemImage: "externaldrive.badge.plus")
                }
                .help("管理外接硬盘安装库与 /Applications 软链桥")

                Button {
                    store.refreshAll(enrichDescriptions: true)
                } label: {
                    if store.isScanningFast || store.isEnrichingSizes {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Label("刷新", systemImage: "arrow.clockwise")
                    }
                }
                .help("重新扫描本机所有磁盘与 Brew 软件状态")

                Button {
                    showingInspector.toggle()
                } label: {
                    Label("详情栏", systemImage: "sidebar.trailing")
                }
                .help("展开或收起右侧软件路径详情抽屉")
            }
        }
        .sheet(isPresented: $store.showingHealthSheet) {
            HealthPinningSheet(store: store)
        }
        .sheet(isPresented: $store.showingLibraryManagerSheet) {
            LibraryManagerSheet(store: store)
        }
        .sheet(isPresented: $store.showingMigrationSheet) {
            MigrationSheetView(store: store)
        }
        .task {
            if store.packages.isEmpty {
                store.refreshAll(enrichDescriptions: true)
            }
        }
    }
}

private struct BannerNoticeBar: View {
    let notice: BannerNotice
    let onDismiss: () -> Void

    private var iconAndColor: (String, Color) {
        switch notice.level {
        case .info: return ("info.circle.fill", .blue)
        case .success: return ("checkmark.circle.fill", .green)
        case .warning: return ("exclamationmark.triangle.fill", .orange)
        case .error: return ("xmark.octagon.fill", .red)
        }
    }

    var body: some View {
        let (icon, color) = iconAndColor
        HStack(spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(color)
            Text(notice.message)
                .font(.callout)
                .lineLimit(2)
            Spacer(minLength: 8)
            if notice.showOpenAppManagementButton {
                Button("前往开启「App 管理」权限") {
                    MacSystemIntegration.openAppManagementPrivacySettings()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(color.opacity(0.10))
    }
}
