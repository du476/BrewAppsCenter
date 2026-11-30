import SwiftUI

public struct HealthPinningSheet: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss

    public init(store: AppStore) {
        self.store = store
    }

    public var body: some View {
        let targets = store.packagesNeedingPinning
        let highRisks = store.highRiskEnvOnlyPackages

        VStack(alignment: .leading, spacing: 15) {
            HStack(spacing: 12) {
                Image(systemName: "shield.lefthalf.filled.badge.checkmark")
                    .font(.system(size: 32))
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 4) {
                    Text("WailBrew / CaskHub 更新防串盘体检")
                        .font(.system(size: 18, weight: .semibold))
                    Text("Homebrew 升级 Cask 时会丢弃安装环境变量 env.appdir，仅保留 explicit.appdir。将当前路径显式固化后，无论在何种工具中更新都绝不串盘。")
                        .font(.system(size: 13.5))
                        .foregroundStyle(.secondary)
                }
            }

            if !highRisks.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text("发现 \(highRisks.count) 款高风险应用仅靠环境变量记录了外接路径，在桌面端更新会直接串回系统盘！")
                        .font(.system(size: 13.5, weight: .medium))
                }
                .padding(11)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.12)))
            }

            if targets.isEmpty {
                ContentUnavailableView(
                    "所有桌面应用路径均已安全固化",
                    systemImage: "checkmark.seal.fill",
                    description: Text("全部 Cask 应用的 explicit.appdir 均已锁定，使用 WailBrew / CaskHub 更新不会发生位置漂移。")
                )
                .frame(height: 220)
            } else {
                List(targets) { pkg in
                    HStack(spacing: 12) {
                        Image(nsImage: AppIconCache.shared.icon(for: pkg))
                            .resizable()
                            .frame(width: 32, height: 32)

                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(pkg.displayName)
                                    .font(.system(size: 14.5, weight: .semibold))
                                HealthPillView(health: pkg.configHealth)
                            }
                            Text("将锁定至：\(pkg.configuredAppDir ?? "/Applications")（物理盘：\(pkg.volumeName)）")
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                        }

                        Spacer()

                        Button("单独固化") {
                            store.pinSinglePackage(pkg)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .frame(minHeight: 250, maxHeight: 350)
            }

            HStack {
                Button("关闭") {
                    dismiss()
                }
                Spacer()
                if !targets.isEmpty {
                    Button {
                        store.pinBatchPackages(targets)
                        dismiss()
                    } label: {
                        Label("一键全部固化 (\(targets.count) 款，无需搬移文件)", systemImage: "lock.shield.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                }
            }
        }
        .padding(22)
        .frame(width: 660)
    }
}
