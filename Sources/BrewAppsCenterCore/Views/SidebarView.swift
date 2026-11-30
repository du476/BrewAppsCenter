import SwiftUI

public struct SidebarView: View {
    @Bindable var store: AppStore

    public init(store: AppStore) {
        self.store = store
    }

    public var body: some View {
        VStack(spacing: 0) {
            List(selection: $store.selectedSidebar) {
                Section("软件资产总览") {
                    SidebarRow(
                        title: "全部 Brew 软件",
                        icon: "square.grid.2x2.fill",
                        iconColor: .accentColor,
                        count: store.packages.count
                    )
                    .tag(SidebarDestination.allPackages)

                    SidebarRow(
                        title: "可迁移桌面应用",
                        icon: "macwindow.on.rectangle",
                        iconColor: .indigo,
                        count: store.packages.filter { $0.kind == .caskApp }.count
                    )
                    .tag(SidebarDestination.caskAppsOnly)

                    HStack(spacing: 8) {
                        Image(systemName: store.packagesNeedingPinning.isEmpty ? "checkmark.shield.fill" : "exclamationmark.shield.fill")
                            .foregroundStyle(store.packagesNeedingPinning.isEmpty ? .green : .orange)
                            .frame(width: 16)
                        Text("路径防串盘体检")
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 4)
                        if !store.packagesNeedingPinning.isEmpty {
                            Text("\(store.packagesNeedingPinning.count)")
                                .font(.caption2.weight(.bold).monospacedDigit())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.orange.opacity(0.22)))
                                .foregroundStyle(.orange)
                                .fixedSize()
                        } else {
                            Image(systemName: "checkmark")
                                .font(.caption2)
                                .foregroundStyle(.green)
                                .fixedSize()
                        }
                    }
                    .tag(SidebarDestination.healthPinningNeeded)
                }

                ForEach(store.volumes) { volume in
                    Section {
                        SidebarRow(
                            title: "整盘全部软件",
                            icon: volume.isInternal ? "internaldrive.fill" : "externaldrive.fill",
                            iconColor: volume.isMounted ? (volume.isInternal ? .blue : .teal) : .gray,
                            count: store.packageCount(inVolume: volume.id),
                            isBold: true
                        )
                        .tag(SidebarDestination.volume(volume.id))

                        let volumeLibs = store.libraries.filter { $0.volumeID == volume.id }
                        ForEach(volumeLibs) { lib in
                            HStack(spacing: 7) {
                                Image(systemName: iconName(for: lib))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 15)

                                VStack(alignment: .leading, spacing: 1) {
                                    HStack(spacing: 4) {
                                        Text(lib.displayName)
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                        if lib.isSymlinkBridge {
                                            Text("软链桥")
                                                .font(.system(size: 9, weight: .semibold))
                                                .padding(.horizontal, 4)
                                                .padding(.vertical, 1)
                                                .background(RoundedRectangle(cornerRadius: 3).fill(Color.teal.opacity(0.18)))
                                                .foregroundStyle(.teal)
                                                .fixedSize()
                                        }
                                    }
                                    Text(lib.configuredPath)
                                        .font(.system(size: 10))
                                        .foregroundStyle(.tertiary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)

                                Text("\(store.packageCount(inLibrary: lib.id))")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .fixedSize()
                            }
                            .tag(SidebarDestination.library(lib.id))
                        }
                    } header: {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(volume.isMounted ? Color.green : Color.gray)
                                .frame(width: 6, height: 6)
                            Text("\(volume.name) · \(volume.isInternal ? "系统盘" : (volume.isMounted ? "外接盘" : "未连接"))")
                                .lineLimit(1)
                        }
                    }
                }

                Section("操作记录") {
                    SidebarRow(
                        title: "迁移事务历史",
                        icon: "clock.arrow.circlepath",
                        iconColor: .secondary,
                        count: store.journalHistory.count
                    )
                    .tag(SidebarDestination.migrationHistory)
                }
            }
            .listStyle(.sidebar)

            Divider()

            Button {
                store.showingLibraryManagerSheet = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "plus.circle.fill")
                        .foregroundStyle(.teal)
                    Text("添加/管理外接安装库")
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
        }
    }

    private func iconName(for library: InstallLibrary) -> String {
        switch library.kind {
        case .caskAppDir:
            return library.isSymlinkBridge ? "folder.fill.badge.gearshape" : "folder.fill"
        case .brewCaskroom:
            return "archivebox.fill"
        case .brewCellar:
            return "terminal.fill"
        }
    }
}

private struct SidebarRow: View {
    let title: String
    let icon: String
    let iconColor: Color
    let count: Int
    var isBold: Bool = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(iconColor)
                .frame(width: 16)
            Text(title)
                .fontWeight(isBold ? .medium : .regular)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            if count > 0 {
                Text("\(count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
        }
    }
}
