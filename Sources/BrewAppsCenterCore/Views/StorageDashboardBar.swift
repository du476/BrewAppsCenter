import SwiftUI

public struct StorageDashboardBar: View {
    @Bindable var store: AppStore

    public init(store: AppStore) {
        self.store = store
    }

    public var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                ForEach(store.volumes) { volume in
                    VolumeCardView(
                        volume: volume,
                        packageCount: store.packageCount(inVolume: volume.id),
                        isSelected: store.selectedSidebar == .volume(volume.id)
                    ) {
                        if store.selectedSidebar == .volume(volume.id) {
                            store.selectedSidebar = .allPackages
                        } else {
                            store.selectedSidebar = .volume(volume.id)
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
        }
        .background(.bar)
    }
}

private struct VolumeCardView: View {
    let volume: StorageVolume
    let packageCount: Int
    let isSelected: Bool
    let onTap: () -> Void

    private var accentColor: Color {
        if !volume.isMounted { return .gray }
        return volume.isInternal ? .blue : .teal
    }

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Image(systemName: volume.isInternal ? "internaldrive.fill" : "externaldrive.fill")
                        .foregroundStyle(accentColor)
                        .font(.system(size: 20, weight: .semibold))

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(volume.name)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Circle()
                                .fill(volume.isMounted ? Color.green : Color.gray)
                                .frame(width: 7, height: 7)
                        }
                        Text("\(volume.roleLabel) · \(packageCount) 项")
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 14)

                    VStack(alignment: .trailing, spacing: 2) {
                        Text("Brew 占 \(Self.formatBytes(volume.brewAllocatedBytes))")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(accentColor)
                            .lineLimit(1)
                        if volume.isMounted && volume.totalBytes > 0 {
                            Text("可用 \(Self.formatBytes(volume.availableBytes)) / \(Self.formatBytes(volume.totalBytes))")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        } else if !volume.isMounted {
                            Text("外接盘未连接")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }

                GeometryReader { geo in
                    let totalW = max(1, geo.size.width)
                    let usedW = totalW * volume.usedFraction
                    let brewW = min(usedW, max(volume.brewAllocatedBytes > 0 ? 5 : 0, totalW * volume.brewFractionOfTotal))

                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.secondary.opacity(0.16))
                        if volume.isMounted && volume.totalBytes > 0 {
                            Capsule()
                                .fill(Color.secondary.opacity(0.36))
                                .frame(width: usedW)
                            Capsule()
                                .fill(accentColor)
                                .frame(width: brewW)
                        }
                    }
                }
                .frame(height: 7)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(minWidth: 310, idealWidth: 360, maxWidth: 430)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(isSelected ? accentColor.opacity(0.12) : Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(isSelected ? accentColor : Color.secondary.opacity(0.22), lineWidth: isSelected ? 1.5 : 1)
            )
        }
        .buttonStyle(.plain)
    }

    private static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
