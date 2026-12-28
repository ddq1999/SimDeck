import SwiftUI
import UIKit

struct AppIconOption: Identifiable, Equatable {
    let id: String
    /// `nil` means the primary default `AppIcon`.
    let alternateIconName: String?
    let previewAssetName: String
    let title: String
    let subtitle: String
    let styleBadge: String

    static let all: [AppIconOption] = [
        AppIconOption(
            id: "default",
            alternateIconName: nil,
            previewAssetName: "icon_preview_default",
            title: "经典默认",
            subtitle: "SimDeck 标志性原版图标",
            styleBadge: "经典"
        ),
        AppIconOption(
            id: "cyber",
            alternateIconName: "AppIconCyber",
            previewAssetName: "icon_preview_cyber",
            title: "赛博霓虹",
            subtitle: "深空靛紫玻璃折射与电光霓虹芯片",
            styleBadge: "赛博"
        ),
        AppIconOption(
            id: "ceramic",
            alternateIconName: "AppIconCeramic",
            previewAssetName: "icon_preview_ceramic",
            title: "包豪斯陶瓷",
            subtitle: "北欧温润哑光瓷白与撞色几何构成",
            styleBadge: "极简"
        ),
        AppIconOption(
            id: "obsidiangold",
            alternateIconName: "AppIconObsidianGold",
            previewAssetName: "icon_preview_obsidiangold",
            title: "黑金奢华",
            subtitle: "黑曜石碳纤维与拉丝 24K 金雕纹",
            styleBadge: "轻奢"
        ),
        AppIconOption(
            id: "retropixel",
            alternateIconName: "AppIconRetroPixel",
            previewAssetName: "icon_preview_retropixel",
            title: "蒸汽波像素",
            subtitle: "16-bit 复古落日网格与像素信号格",
            styleBadge: "像素"
        ),
        AppIconOption(
            id: "ukiyo",
            alternateIconName: "AppIconUkiyo",
            previewAssetName: "icon_preview_ukiyo",
            title: "浮世绘剪纸",
            subtitle: "普鲁士蓝海浪、旭日与和纸立体插画",
            styleBadge: "艺术"
        )
    ]
}

struct AppIconPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var currentIconName: String? = UIApplication.shared.alternateIconName
    @State private var errorMessage: String?
    @State private var isUpdating = false

    private let columns = [
        GridItem(.adaptive(minimum: 148, maximum: 200), spacing: 14)
    ]

    var body: some View {
        NavigationStack {
            ScrollView {
                SimDeckAdaptiveContainer(maxWidth: 760) {
                    VStack(alignment: .leading, spacing: 16) {
                        if !UIApplication.shared.supportsAlternateIcons {
                            Label("当前系统环境不支持动态更换桌面图标", systemImage: "exclamationmark.triangle")
                                .font(.footnote)
                                .foregroundStyle(.orange)
                                .padding(12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.orange.opacity(0.10))
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }

                        if let errorMessage {
                            Text(errorMessage)
                                .font(.caption)
                                .foregroundStyle(.red)
                                .padding(10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.red.opacity(0.08))
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }

                        LazyVGrid(columns: columns, spacing: 14) {
                            ForEach(AppIconOption.all) { option in
                                let isSelected = currentIconName == option.alternateIconName
                                Button {
                                    applyIcon(option)
                                } label: {
                                    VStack(spacing: 10) {
                                        ZStack(alignment: .topTrailing) {
                                            Image(option.previewAssetName)
                                                .resizable()
                                                .scaledToFill()
                                                .frame(width: 84, height: 84)
                                                .clipShape(RoundedRectangle(cornerRadius: 19, style: .continuous))
                                                .overlay(
                                                    RoundedRectangle(cornerRadius: 19, style: .continuous)
                                                        .stroke(isSelected ? Color.accentColor : Color.primary.opacity(0.08), lineWidth: isSelected ? 2.5 : 1)
                                                )
                                                .shadow(color: .black.opacity(0.14), radius: 6, y: 3)

                                            if isSelected {
                                                Image(systemName: "checkmark.circle.fill")
                                                    .font(.title3)
                                                    .foregroundStyle(.white, Color.accentColor)
                                                    .offset(x: 6, y: -6)
                                            }
                                        }

                                        VStack(spacing: 3) {
                                            HStack(spacing: 5) {
                                                Text(option.title)
                                                    .font(.subheadline.weight(.semibold))
                                                    .foregroundStyle(.primary)
                                                Text(option.styleBadge)
                                                    .font(.caption2.weight(.medium))
                                                    .foregroundStyle(isSelected ? .white : .secondary)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(isSelected ? Color.accentColor : Color(.tertiarySystemFill))
                                                    .clipShape(Capsule())
                                            }
                                            Text(option.subtitle)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                                .multilineTextAlignment(.center)
                                                .lineLimit(2)
                                                .fixedSize(horizontal: false, vertical: true)
                                        }
                                    }
                                    .padding(14)
                                    .frame(maxWidth: .infinity, minHeight: 164)
                                    .background(
                                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                                            .fill(Color(.secondarySystemGroupedBackground))
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                                            .stroke(isSelected ? Color.accentColor.opacity(0.75) : Color.clear, lineWidth: 1.5)
                                    )
                                }
                                .buttonStyle(.plain)
                                .disabled(isUpdating || !UIApplication.shared.supportsAlternateIcons)
                            }
                        }

                        Text("提示：更换后系统会弹出简短确认提示，主屏幕和 App 资源库图标将立即同步切换。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.top, 4)
                    }
                    .padding()
                }
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("更换 App 图标")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .onAppear {
                currentIconName = UIApplication.shared.alternateIconName
            }
        }
    }

    private func applyIcon(_ option: AppIconOption) {
        guard UIApplication.shared.supportsAlternateIcons else { return }
        guard currentIconName != option.alternateIconName else { return }
        isUpdating = true
        errorMessage = nil
        UIApplication.shared.setAlternateIconName(option.alternateIconName) { err in
            DispatchQueue.main.async {
                isUpdating = false
                if let err {
                    errorMessage = "切换失败：\(err.localizedDescription)"
                } else {
                    currentIconName = option.alternateIconName
                    let haptic = UINotificationFeedbackGenerator()
                    haptic.notificationOccurred(.success)
                }
            }
        }
    }
}
