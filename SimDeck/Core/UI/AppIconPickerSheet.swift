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
            id: "sculpteds",
            alternateIconName: "AppIconSculptedS",
            previewAssetName: "icon_preview_sculpted_s",
            title: "液态金属 S",
            subtitle: "午夜靛蓝底与立体流光金属丝带徽标",
            styleBadge: "徽标"
        ),
        AppIconOption(
            id: "swissdeck",
            alternateIconName: "AppIconSwissDeck",
            previewAssetName: "icon_preview_swiss_deck",
            title: "瑞士画廊几何",
            subtitle: "暖瓷白底与碳黑国际橙极简层叠",
            styleBadge: "极简"
        ),
        AppIconOption(
            id: "graphitesketch",
            alternateIconName: "AppIconGraphiteSketch",
            previewAssetName: "icon_preview_graphite_sketch",
            title: "手绘铅笔素描",
            subtitle: "暖白棉纸与建筑手绘铅笔排线质感",
            styleBadge: "素描"
        ),
        AppIconOption(
            id: "impressionistsea",
            alternateIconName: "AppIconImpressionistSea",
            previewAssetName: "icon_preview_impressionist_sea",
            title: "印象派海光",
            subtitle: "厚涂油画海天光影与跨洋金色声波",
            styleBadge: "印象派"
        ),
        AppIconOption(
            id: "starryvortex",
            alternateIconName: "AppIconStarryVortex",
            previewAssetName: "icon_preview_starry_vortex",
            title: "星夜涡旋",
            subtitle: "后印象派梵高旋涡笔触与璀璨电波环",
            styleBadge: "后印象"
        ),
        AppIconOption(
            id: "pointillistdeck",
            alternateIconName: "AppIconPointillistDeck",
            previewAssetName: "icon_preview_pointillist_deck",
            title: "点彩叠阵",
            subtitle: "修拉分色点彩三层悬浮卡阵与彩虹电波",
            styleBadge: "点彩"
        ),
        AppIconOption(
            id: "moonlitportal",
            alternateIconName: "AppIconMoonlitPortal",
            previewAssetName: "icon_preview_moonlit_portal",
            title: "皎月拱门",
            subtitle: "浪漫主义月夜静湖石拱与私有安全网关",
            styleBadge: "浪漫"
        ),
        AppIconOption(
            id: "rothkostack",
            alternateIconName: "AppIconRothkoStack",
            previewAssetName: "icon_preview_rothko_stack",
            title: "罗斯科色域",
            subtitle: "三块呼吸感发光色幕提纯极简叠层意象",
            styleBadge: "抽象"
        ),
        AppIconOption(
            id: "ceramic",
            alternateIconName: "AppIconCeramic",
            previewAssetName: "icon_preview_ceramic",
            title: "包豪斯陶瓷",
            subtitle: "北欧温润哑光瓷白与撞色几何构成",
            styleBadge: "包豪斯"
        )
    ]
}

struct AppIconPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var currentIconName: String? = UIApplication.shared.alternateIconName
    @State private var pendingIconID: String?
    @State private var errorMessage: String?
    @State private var isUpdating = false

    private let columns = [
        GridItem(.adaptive(minimum: 148, maximum: 200), spacing: 14)
    ]

    private var resolvedCurrentIconName: String? {
        guard let currentIconName else { return nil }
        let known = AppIconOption.all.contains { $0.alternateIconName == currentIconName }
        return known ? currentIconName : nil
    }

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
                                let isSelected = resolvedCurrentIconName == option.alternateIconName
                                let isSwitchingThis = pendingIconID == option.id
                                Button {
                                    applyIcon(option)
                                } label: {
                                    VStack(spacing: 10) {
                                        ZStack(alignment: .bottomTrailing) {
                                            Image(option.previewAssetName)
                                                .resizable()
                                                .scaledToFill()
                                                .frame(width: 86, height: 86)
                                                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                                                .overlay(
                                                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                                                        .stroke(isSelected ? Color.accentColor : Color.primary.opacity(0.08), lineWidth: isSelected ? 2.5 : 1)
                                                )
                                                .overlay {
                                                    if isSwitchingThis {
                                                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                                                            .fill(.ultraThinMaterial)
                                                            .overlay(ProgressView().controlSize(.small))
                                                    }
                                                }
                                                .shadow(color: .black.opacity(0.14), radius: 6, y: 3)

                                            if isSelected {
                                                Text("使用中")
                                                    .font(.system(size: 10, weight: .bold))
                                                    .foregroundStyle(.white)
                                                    .padding(.horizontal, 7)
                                                    .padding(.vertical, 3)
                                                    .background(Color.green, in: Capsule())
                                                    .overlay(
                                                        Capsule()
                                                            .stroke(Color(.secondarySystemGroupedBackground), lineWidth: 2)
                                                    )
                                                    .shadow(color: Color.black.opacity(0.18), radius: 3, y: 1)
                                                    .offset(x: 6, y: 5)
                                                    .transition(.scale(scale: 0.7).combined(with: .opacity))
                                            }
                                        }
                                        .animation(reduceMotion ? nil : SimDeckMotion.spring, value: isSelected)

                                        VStack(spacing: 3) {
                                            HStack(spacing: 5) {
                                                Text(option.title)
                                                    .font(.subheadline.weight(.semibold))
                                                    .foregroundStyle(.primary)
                                                    .lineLimit(1)
                                                    .minimumScaleFactor(0.82)
                                                Text(option.styleBadge)
                                                    .font(.caption2.weight(.medium))
                                                    .foregroundStyle(isSelected ? .white : .secondary)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(isSelected ? Color.accentColor : Color(.tertiarySystemFill))
                                                    .clipShape(Capsule())
                                                    .fixedSize()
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
                                    .frame(maxWidth: .infinity, minHeight: 168)
                                    .background(
                                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                                            .fill(Color(.secondarySystemGroupedBackground))
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                                            .stroke(isSelected ? Color.accentColor.opacity(0.75) : Color.clear, lineWidth: 1.5)
                                    )
                                }
                                .buttonStyle(SimDeckPressButtonStyle(scale: 0.96))
                                .accessibilityAddTraits(isSelected ? .isSelected : [])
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
        SimDeckHaptics.medium()
        isUpdating = true
        pendingIconID = option.id
        errorMessage = nil
        UIApplication.shared.setAlternateIconName(option.alternateIconName) { err in
            DispatchQueue.main.async {
                isUpdating = false
                pendingIconID = nil
                if let err {
                    SimDeckHaptics.error()
                    errorMessage = "切换失败：\(err.localizedDescription)"
                } else {
                    withAnimation(reduceMotion ? nil : SimDeckMotion.spring) {
                        currentIconName = option.alternateIconName
                    }
                    SimDeckHaptics.success()
                }
            }
        }
    }
}
