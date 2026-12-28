import SwiftUI
import SwiftData

struct CarrierGuideEntry: Identifiable {
    let id = UUID()
    let iso: String
    let country: String
    let carrier: String
    let plmn: String
    let vowifiHint: String
    let keepAliveDays: Int
    let keepAliveTip: String
    let balanceCheckTip: String
    let extraNote: String

    var flag: String {
        CountryLookup.flag(forISO: iso)
    }
}

struct CarrierGuideSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var container: AppContainer
    @State private var searchText = ""
    @State private var addedToast: String?

    private static let entries: [CarrierGuideEntry] = [
        .init(
            iso: "GB", country: "英国", carrier: "Lebara UK", plmn: "23487",
            vowifiHint: "通常支持（公共 ePDG）", keepAliveDays: 90,
            keepAliveTip: "常见为 90 天内有付费或充值/套餐活动",
            balanceCheckTip: "App / MyLebara 或短信查询",
            extraNote: "SimDeck 实测支持 VoWiFi 收发短信与通话"
        ),
        .init(
            iso: "GB", country: "英国", carrier: "VOXI", plmn: "23415",
            vowifiHint: "部分支持（Vodafone UK 网络）", keepAliveDays: 90,
            keepAliveTip: "长期停套餐需留意账户保留规则",
            balanceCheckTip: "网页端 voxi.co.uk 查看",
            extraNote: "走 Vodafone UK 核心网"
        ),
        .init(
            iso: "GB", country: "英国", carrier: "giffgaff", plmn: "23410",
            vowifiHint: "逐步开放（以官方为准）", keepAliveDays: 180,
            keepAliveTip: "常见为 180 天内有一次收费通话/短信/流量/充值",
            balanceCheckTip: "拨打 *100# 或 App 查询",
            extraNote: "英国老牌保号卡，短信接收友好"
        ),
        .init(
            iso: "DE", country: "德国", carrier: "Vodafone DE", plmn: "26202",
            vowifiHint: "支持（视套餐而定）", keepAliveDays: 90,
            keepAliveTip: "预付费 CallYa 建议定期充值或发信保持活跃",
            balanceCheckTip: "拨打 *100# 或 MeinVodafone App",
            extraNote: "欧盟漫游友好"
        ),
        .init(
            iso: "DE", country: "德国", carrier: "Telekom DE", plmn: "26201",
            vowifiHint: "支持（以具体套餐为准）", keepAliveDays: 365,
            keepAliveTip: "长期不充值可能进入提醒回收流程",
            balanceCheckTip: "拨打 *100# 或 MeinMagenta App",
            extraNote: "网络覆盖稳定"
        ),
        .init(
            iso: "PH", country: "菲律宾", carrier: "DITO", plmn: "51566",
            vowifiHint: "视地区与套餐", keepAliveDays: 90,
            keepAliveTip: "需实名注册，定期充值保持号码有效",
            balanceCheckTip: "DITO App 查询",
            extraNote: "菲律宾新兴运营商，支持 eSIM"
        ),
        .init(
            iso: "PH", country: "菲律宾", carrier: "Globe", plmn: "51502",
            vowifiHint: "支持（需开通）", keepAliveDays: 365,
            keepAliveTip: "通常一年内需有充值记录",
            balanceCheckTip: "GlobeOne App 或 *143#",
            extraNote: "注意菲律宾 SIM 实名法规"
        ),
        .init(
            iso: "GE", country: "格鲁吉亚", carrier: "Cellfie", plmn: "28204",
            vowifiHint: "需实测 ePDG / 地区策略", keepAliveDays: 90,
            keepAliveTip: "建议留意 App 内套餐与号码有效期",
            balanceCheckTip: "Cellfie App 查询",
            extraNote: "欧洲小众低成本保号热门选择"
        ),
        .init(
            iso: "JP", country: "日本", carrier: "Rakuten Mobile", plmn: "44011",
            vowifiHint: "主要通过 Rakuten Link", keepAliveDays: 180,
            keepAliveTip: "按月账单自动扣费即可",
            balanceCheckTip: "my 楽天モバイル App",
            extraNote: "海外漫游流量额度方便"
        ),
        .init(
            iso: "JP", country: "日本", carrier: "povo 2.0", plmn: "44051",
            vowifiHint: "部分受限（以官方为准）", keepAliveDays: 180,
            keepAliveTip: "常见为 180 天内购买一次付费 Topping",
            balanceCheckTip: "povo 2.0 App 查询",
            extraNote: "无月租保号热门"
        ),
        .init(
            iso: "US", country: "美国", carrier: "Tello", plmn: "310260",
            vowifiHint: "支持（需填 E911 地址）", keepAliveDays: 30,
            keepAliveTip: "按月续费套餐即可",
            balanceCheckTip: "Tello 网页/App 查看",
            extraNote: "T-Mobile 网络，海外收银行短信稳定"
        ),
        .init(
            iso: "US", country: "美国", carrier: "Ultra Mobile PayGo", plmn: "310260",
            vowifiHint: "支持（需填 E911 地址）", keepAliveDays: 30,
            keepAliveTip: "月租低，保持账户余额充足自动扣款",
            balanceCheckTip: "Ultra Mobile App / 网页",
            extraNote: "经典美国保号神卡"
        ),
        .init(
            iso: "HK", country: "中国香港", carrier: "Club SIM", plmn: "45400",
            vowifiHint: "支持（CSL 网络）", keepAliveDays: 365,
            keepAliveTip: "常见为一年内购买一次任意服务包延长有效期",
            balanceCheckTip: "Club SIM App 查看",
            extraNote: "香港低成本保号常用"
        ),
        .init(
            iso: "HK", country: "中国香港", carrier: "CMHK", plmn: "45412",
            vowifiHint: "支持（视卡种）", keepAliveDays: 180,
            keepAliveTip: "需实名，定期充值或延长有效期",
            balanceCheckTip: "MyLink App 查询",
            extraNote: "可留意储值卡有效期提示"
        ),
        .init(
            iso: "NZ", country: "新西兰", carrier: "Skinny", plmn: "53005",
            vowifiHint: "部分支持（Spark 网络）", keepAliveDays: 365,
            keepAliveTip: "常见为 12 个月内充值一次即可保号",
            balanceCheckTip: "Skinny App 查询",
            extraNote: "新西兰热门低成本保号卡"
        )
    ]

    private var filtered: [CarrierGuideEntry] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return Self.entries }
        return Self.entries.filter {
            $0.country.localizedCaseInsensitiveContains(q) ||
            $0.carrier.localizedCaseInsensitiveContains(q) ||
            $0.plmn.localizedCaseInsensitiveContains(q) ||
            $0.iso.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(filtered) { item in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) {
                                Text(item.flag)
                                    .font(.title3)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.carrier)
                                        .font(.subheadline.weight(.semibold))
                                    Text("\(item.country) · PLMN \(item.plmn)")
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                SimDeckStatusPill(title: "约\(item.keepAliveDays)天", color: .blue)
                            }

                            VStack(alignment: .leading, spacing: 3) {
                                Text("VoWiFi：\(item.vowifiHint)")
                                Text("保号：\(item.keepAliveTip)")
                                Text("查余额：\(item.balanceCheckTip)")
                                if !item.extraNote.isEmpty {
                                    Text("备注：\(item.extraNote)")
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)

                            HStack(spacing: 10) {
                                Button {
                                    UIPasteboard.general.string = item.plmn
                                    showToast("已复制 PLMN \(item.plmn)")
                                } label: {
                                    Label("复制 PLMN", systemImage: "doc.on.doc")
                                        .font(.caption.weight(.medium))
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)

                                Button {
                                    let expiry = Calendar.current.date(byAdding: .day, value: item.keepAliveDays, to: Date())
                                    let card = SimCardRecord(
                                        nickname: item.carrier,
                                        iccid: "",
                                        carrier: item.carrier,
                                        countryCode: item.iso,
                                        kind: .eSIM,
                                        expiryDate: expiry,
                                        renewalCycleDays: item.keepAliveDays,
                                        notes: item.keepAliveTip
                                    )
                                    modelContext.insert(card)
                                    Task { await container.reminderScheduler.scheduleReminder(for: card) }
                                    showToast("已添加「\(item.carrier)」到我的卡片")
                                } label: {
                                    Label("加入卡片", systemImage: "plus.circle")
                                        .font(.caption.weight(.medium))
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.mini)
                            }
                            .padding(.top, 2)
                        }
                        .padding(.vertical, 4)
                    }
                } footer: {
                    Text("以上为常见海外保号卡经验速查，仅供参考；实际 VoWiFi 支持、保号周期和资费请以各运营商官方最新条款为准。")
                }
            }
            .overlay(alignment: .top) {
                if let addedToast {
                    Text(addedToast)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Color.black.opacity(0.84))
                        .clipShape(Capsule())
                        .padding(.top, 8)
                }
            }
            .searchable(text: $searchText, prompt: "搜索国家、运营商或 PLMN")
            .navigationTitle("海外保号卡速查")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func showToast(_ text: String) {
        withAnimation { addedToast = text }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            if addedToast == text {
                withAnimation { addedToast = nil }
            }
        }
    }
}
