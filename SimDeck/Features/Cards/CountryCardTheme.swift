import SwiftUI
import PhotosUI
import UIKit

/// Stores per-card visual customization (custom photo background, theme override, phone privacy mask)
/// without modifying the SwiftData schema.
@MainActor
final class CardVisualStore: ObservableObject {
    static let shared = CardVisualStore()

    @Published private(set) var revision: Int = 0
    private var memoryImages: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 40
        return cache
    }()
    private let themeStorageKey = "simdeck.card_theme_overrides.v1"
    private let maskedStorageKey = "simdeck.card_phone_masked.v1"
    private var themeOverrides: [String: String] = [:]
    private var maskedCardIDs: Set<String> = []
    private var writeGenerations: [String: UInt64] = [:]

    private let bgDir: URL = {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dir = docs.appendingPathComponent("CardBackgrounds", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private init() {
        if let data = UserDefaults.standard.data(forKey: themeStorageKey),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            themeOverrides = decoded
        }
        if let arr = UserDefaults.standard.stringArray(forKey: maskedStorageKey) {
            maskedCardIDs = Set(arr)
        }
    }

    func isPhoneMasked(for cardID: UUID) -> Bool {
        maskedCardIDs.contains(cardID.uuidString)
    }

    func togglePhoneMask(for cardID: UUID) {
        let key = cardID.uuidString
        if maskedCardIDs.contains(key) {
            maskedCardIDs.remove(key)
        } else {
            maskedCardIDs.insert(key)
        }
        UserDefaults.standard.set(Array(maskedCardIDs), forKey: maskedStorageKey)
        revision &+= 1
    }

    func themeOverride(for cardID: UUID) -> String? {
        themeOverrides[cardID.uuidString]
    }

    func setThemeOverride(_ themeID: String?, for cardID: UUID) {
        let key = cardID.uuidString
        if let themeID, !themeID.isEmpty {
            themeOverrides[key] = themeID
        } else {
            themeOverrides.removeValue(forKey: key)
        }
        if let data = try? JSONEncoder().encode(themeOverrides) {
            UserDefaults.standard.set(data, forKey: themeStorageKey)
        }
        revision &+= 1
    }

    func customBackgroundImage(for cardID: UUID) -> UIImage? {
        let key = cardID.uuidString
        let cacheKey = key as NSString
        if let cached = memoryImages.object(forKey: cacheKey) { return cached }
        let file = bgDir.appendingPathComponent("\(key).jpg")
        guard let data = try? Data(contentsOf: file), let img = UIImage(data: data) else {
            return nil
        }
        memoryImages.setObject(img, forKey: cacheKey)
        return img
    }

    func hasCustomBackground(for cardID: UUID) -> Bool {
        let key = cardID.uuidString
        let file = bgDir.appendingPathComponent("\(key).jpg")
        return memoryImages.object(forKey: key as NSString) != nil || FileManager.default.fileExists(atPath: file.path)
    }

    private func bumpGeneration(for key: String) -> UInt64 {
        let next = (writeGenerations[key] ?? 0) &+ 1
        writeGenerations[key] = next
        return next
    }

    func setCustomBackground(imageData: Data, for cardID: UUID) {
        let key = cardID.uuidString
        let gen = bumpGeneration(for: key)
        let file = bgDir.appendingPathComponent("\(key).jpg")
        let tempFile = bgDir.appendingPathComponent("\(key).\(gen).tmp")
        // Decode, downscale, encode, and stage to a temp file off the MainActor to keep UI silky smooth.
        Task.detached(priority: .userInitiated) { [weak self] in
            var resultImage: UIImage?
            var stagedData: Data?
            if let source = UIImage(data: imageData) {
                let resized = Self.downscaleOffMain(image: source, maxDimension: 1200)
                if let jpeg = resized.jpegData(compressionQuality: 0.82) {
                    stagedData = jpeg
                    resultImage = resized
                }
            }
            if resultImage == nil {
                stagedData = imageData
                resultImage = UIImage(data: imageData)
            }
            var wroteTemp = false
            if let stagedData {
                do {
                    try stagedData.write(to: tempFile, options: .atomic)
                    wroteTemp = true
                } catch {
                    wroteTemp = false
                }
            }
            let finalImg = resultImage
            let didWriteTemp = wroteTemp
            await MainActor.run {
                guard let self, self.writeGenerations[key] == gen else {
                    if didWriteTemp { try? FileManager.default.removeItem(at: tempFile) }
                    return
                }
                if didWriteTemp {
                    if FileManager.default.fileExists(atPath: file.path) {
                        do {
                            _ = try FileManager.default.replaceItemAt(file, withItemAt: tempFile)
                        } catch {
                            try? FileManager.default.removeItem(at: file)
                            try? FileManager.default.moveItem(at: tempFile, to: file)
                        }
                    } else {
                        try? FileManager.default.moveItem(at: tempFile, to: file)
                    }
                    if FileManager.default.fileExists(atPath: tempFile.path) {
                        try? FileManager.default.removeItem(at: tempFile)
                    }
                }
                if let finalImg {
                    self.memoryImages.setObject(finalImg, forKey: key as NSString)
                }
                self.revision &+= 1
            }
        }
    }

    func clearCustomBackground(for cardID: UUID) {
        let key = cardID.uuidString
        _ = bumpGeneration(for: key)
        let file = bgDir.appendingPathComponent("\(key).jpg")
        try? FileManager.default.removeItem(at: file)
        memoryImages.removeObject(forKey: key as NSString)
        revision &+= 1
    }

    /// Removes all persisted visual customization when a card is deleted.
    func removeAllData(for cardID: UUID) {
        let key = cardID.uuidString
        _ = bumpGeneration(for: key)
        let file = bgDir.appendingPathComponent("\(key).jpg")
        try? FileManager.default.removeItem(at: file)
        memoryImages.removeObject(forKey: key as NSString)
        themeOverrides.removeValue(forKey: key)
        if let data = try? JSONEncoder().encode(themeOverrides) {
            UserDefaults.standard.set(data, forKey: themeStorageKey)
        }
        if maskedCardIDs.remove(key) != nil {
            UserDefaults.standard.set(Array(maskedCardIDs), forKey: maskedStorageKey)
        }
        revision &+= 1
    }

    func exportThemeOverrides() -> [String: String] {
        themeOverrides
    }

    func exportMaskedCardIDs() -> [String] {
        Array(maskedCardIDs)
    }

    func mergeVisualPrefs(themes: [String: String], masked: [String]) {
        for (k, v) in themes {
            themeOverrides[k] = v
        }
        if let data = try? JSONEncoder().encode(themeOverrides) {
            UserDefaults.standard.set(data, forKey: themeStorageKey)
        }
        for id in masked {
            maskedCardIDs.insert(id)
        }
        UserDefaults.standard.set(Array(maskedCardIDs), forKey: maskedStorageKey)
        revision &+= 1
    }

    nonisolated private static func downscaleOffMain(image: UIImage, maxDimension: CGFloat) -> UIImage {
        let size = image.size
        let longest = max(size.width, size.height)
        guard longest > maxDimension, longest > 0 else { return image }
        let ratio = maxDimension / longest
        let targetSize = CGSize(width: size.width * ratio, height: size.height * ratio)
        let renderer = UIGraphicsImageRenderer(size: targetSize)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
    }
}

enum CountryCardTheme {
    struct Preset: Identifiable {
        let id: String
        let title: String
        let subtitle: String
    }

    static let selectablePresets: [Preset] = [
        Preset(id: "AUTO", title: "自动匹配", subtitle: "按号码/国家自动匹配国旗与地标卡面"),
        Preset(id: "GB", title: "英国 · 大本钟", subtitle: "米字旗色调 · 威斯敏斯特与泰晤士河"),
        Preset(id: "DE", title: "德国 · 勃兰登堡门", subtitle: "黑红金浪潮 · 柏林电视塔"),
        Preset(id: "PH", title: "菲律宾 · 马荣火山", subtitle: "蓝红金光芒 · 热带海湾"),
        Preset(id: "GE", title: "格鲁吉亚 · 圣三一教堂", subtitle: "红白十字丝带 · 卡兹别克雪山"),
        Preset(id: "JP", title: "日本 · 富士山与鸟居", subtitle: "和纸绯日 · 樱花湖畔"),
        Preset(id: "KR", title: "韩国 · 景福宫与南山塔", subtitle: "太极丝带 · 暮色宫檐"),
        Preset(id: "TW", title: "中国台湾 · 台北 101", subtitle: "蓝红暮光 · 阿里山云海"),
        Preset(id: "TH", title: "泰国 · 郑王庙", subtitle: "红白蓝旗带 · 湄南河暮色"),
        Preset(id: "MY", title: "马来西亚 · 双子塔", subtitle: "星月蓝红 · 热带倒影"),
        Preset(id: "US", title: "美国 · 自由女神像", subtitle: "星条暮光 · 曼哈顿天际线"),
        Preset(id: "CA", title: "加拿大 · 落基山与枫叶", subtitle: "枫红碧湖 · 国家电视塔"),
        Preset(id: "AU", title: "澳大利亚 · 悉尼歌剧院", subtitle: "南十字星 · 海港大桥暮色"),
        Preset(id: "HK", title: "中国香港 · 维多利亚港", subtitle: "紫荆绯红 · 金色帆影"),
        Preset(id: "CN", title: "中国 · 天坛与长城", subtitle: "漆红金云 · 远山暮辉"),
        Preset(id: "SG", title: "新加坡 · 滨海湾金沙", subtitle: "红白暮色 · 擎天树倒影"),
        Preset(id: "FR", title: "法国 · 埃菲尔铁塔", subtitle: "蓝白红水彩 · 塞纳河畔"),
        Preset(id: "NL", title: "荷兰 · 阿姆斯特丹运河", subtitle: "红白蓝暮色 · 风车与郁金香"),
        Preset(id: "ES", title: "西班牙 · 圣家族大教堂", subtitle: "红黄落日 · 地中海剪影"),
        Preset(id: "IT", title: "意大利 · 罗马斗兽场", subtitle: "绿白红水彩 · 托斯卡纳余晖"),
        Preset(id: "CH", title: "瑞士 · 马特洪峰", subtitle: "红白十字光晕 · 阿尔卑斯镜湖"),
        Preset(id: "PT", title: "葡萄牙 · 贝伦塔", subtitle: "绿红金浑天仪 · 特茹河暮色"),
        Preset(id: "SE", title: "瑞典 · 斯德哥尔摩市政厅", subtitle: "蓝金北欧暮辉 · 滨水倒影"),
        Preset(id: "GR", title: "希腊 · 圣托里尼", subtitle: "蓝白爱琴海 · 蓝顶教堂落日"),
        Preset(id: "IE", title: "爱尔兰 · 莫赫悬崖", subtitle: "绿白橙三色 · 大西洋暮色"),
        Preset(id: "AT", title: "奥地利 · 哈尔施塔特", subtitle: "红白笔触 · 阿尔卑斯镜湖"),
        Preset(id: "NO", title: "挪威 · 盖朗厄尔峡湾", subtitle: "红蓝极光 · 飞瀑峡湾"),
        Preset(id: "FI", title: "芬兰 · 赫尔辛基大教堂", subtitle: "蓝白极光 · 波罗的海雪夜"),
        Preset(id: "DK", title: "丹麦 · 哥本哈根新港", subtitle: "红白十字光晕 · 彩色帆船港"),
        Preset(id: "IS", title: "冰岛 · 斯科加瀑布", subtitle: "深蓝极光 · 火山玄武岩瀑布"),
        Preset(id: "CZ", title: "捷克 · 布拉格查理大桥", subtitle: "蓝白红暮色 · 城堡与伏尔塔瓦河"),
        Preset(id: "HU", title: "匈牙利 · 布达佩斯国会大厦", subtitle: "红白绿三色 · 多瑙河金辉"),
        Preset(id: "BE", title: "比利时 · 布鲁塞尔大广场", subtitle: "黑金红三色 · 镀金尖塔夜景"),
        Preset(id: "PL", title: "波兰 · 克拉科夫瓦维尔城堡", subtitle: "白红暮色 · 维斯瓦河倒影"),
        Preset(id: "AM", title: "亚美尼亚 · 亚拉腊山", subtitle: "红蓝橙霞光 · 深坑修道院"),
        Preset(id: "IN", title: "印度 · 泰姬陵", subtitle: "橙白绿暮色 · 镜池倒影"),
        Preset(id: "KZ", title: "哈萨克斯坦 · 巴伊杰列克塔", subtitle: "天蓝金芒 · 草原暮色"),
        Preset(id: "SA", title: "沙特阿拉伯 · 王国中心", subtitle: "皇家墨绿 · 沙漠金辉"),
        Preset(id: "MO", title: "中国澳门 · 大三巴牌坊", subtitle: "翠绿莲韵 · 暮色天际线"),
        Preset(id: "QA", title: "卡塔尔 · 多哈海湾", subtitle: "深栗暮色 · 伊斯兰艺术馆"),
        Preset(id: "IL", title: "以色列 · 耶路撒冷", subtitle: "蓝白晨曦 · 古城金辉"),
        Preset(id: "MX", title: "墨西哥 · 奇琴伊察", subtitle: "绿白红三色 · 玛雅金字塔"),
        Preset(id: "BR", title: "巴西 · 里约热内卢", subtitle: "翠绿金蓝 · 面包山与海湾"),
        Preset(id: "EG", title: "埃及 · 吉萨金字塔", subtitle: "红金落日 · 撒哈拉暮沙"),
        Preset(id: "ZA", title: "南非 · 开普敦桌山", subtitle: "彩虹旗韵 · 海湾余晖"),
        Preset(id: "EE", title: "爱沙尼亚 · 塔林老城", subtitle: "蓝黑雪夜 · 中世纪尖塔"),
        Preset(id: "LV", title: "拉脱维亚 · 里加老城", subtitle: "栗红银白 · 黑头宫夜景"),
        Preset(id: "LT", title: "立陶宛 · 特拉凯城堡", subtitle: "黄绿红三色 · 湖心古堡"),
        Preset(id: "RS", title: "塞尔维亚 · 贝尔格莱德堡", subtitle: "红蓝白暮色 · 两河交汇"),
        Preset(id: "RO", title: "罗马尼亚 · 布朗城堡", subtitle: "蓝黄红三色 · 山巅古堡"),
        Preset(id: "BG", title: "保加利亚 · 索非亚大教堂", subtitle: "白绿红暮色 · 金顶圣殿"),
        Preset(id: "HR", title: "克罗地亚 · 杜布罗夫尼克", subtitle: "亚得里亚蓝 · 红瓦海城"),
        Preset(id: "SK", title: "斯洛伐克 · 布拉迪斯拉发城堡", subtitle: "白蓝红暮色 · 多瑙河畔"),
        Preset(id: "SI", title: "斯洛文尼亚 · 布莱德湖", subtitle: "湖心教堂 · 阿尔卑斯倒影"),
        Preset(id: "UA", title: "乌克兰 · 基辅圣索非亚", subtitle: "蓝天金麦 · 金顶晨光"),
        Preset(id: "AZ", title: "阿塞拜疆 · 火焰塔", subtitle: "蓝红绿三色 · 里海暮色"),
        Preset(id: "MD", title: "摩尔多瓦 · 奥尔海修道院", subtitle: "蓝黄红三色 · 悬崖峡谷"),
        Preset(id: "AL", title: "阿尔巴尼亚 · 培拉特古城", subtitle: "绯红暮辉 · 石屋河影"),
        Preset(id: "ME", title: "黑山 · 科托尔湾", subtitle: "红金峡湾 · 中世纪古镇"),
        Preset(id: "CY", title: "塞浦路斯 · 爱神岩", subtitle: "铜金海岸 · 爱琴海浪"),
        Preset(id: "MT", title: "马耳他 · 瓦莱塔大港", subtitle: "红白暮色 · 蜜金堡垒"),
        Preset(id: "LU", title: "卢森堡 · 阿道夫大桥", subtitle: "红白蓝三色 · 峡谷石拱"),
        Preset(id: "AR", title: "阿根廷 · 菲茨罗伊峰", subtitle: "天蓝白雪 · 巴塔哥尼亚"),
        Preset(id: "CL", title: "智利 · 百内国家公园", subtitle: "蓝白红三色 · 花岗岩峰"),
        Preset(id: "CO", title: "哥伦比亚 · 卡塔赫纳古城", subtitle: "黄蓝红暮色 · 加勒比海港"),
        Preset(id: "PE", title: "秘鲁 · 马丘比丘", subtitle: "红白安第斯 · 云端梯田"),
        Preset(id: "MA", title: "摩洛哥 · 马拉喀什", subtitle: "绯红暮色 · 阿特拉斯雪山"),
        Preset(id: "KH", title: "柬埔寨 · 吴哥窟", subtitle: "蓝红晨曦 · 莲池塔影"),
        Preset(id: "LA", title: "老挝 · 塔銮金塔", subtitle: "深蓝绯红 · 热带夕照"),
        Preset(id: "MM", title: "缅甸 · 蒲甘佛塔", subtitle: "黄绿红朝雾 · 万塔晨光"),
        Preset(id: "NP", title: "尼泊尔 · 博达哈大佛塔", subtitle: "红蓝高原 · 喜马拉雅"),
        Preset(id: "LK", title: "斯里兰卡 · 狮子岩", subtitle: "栗红橙绿 · 丛林孤峰"),
        Preset(id: "MN", title: "蒙古 · 辽阔草原", subtitle: "红蓝金芒 · 山河暮色"),
        Preset(id: "UZ", title: "乌兹别克斯坦 · 撒马尔罕", subtitle: "青蓝翠绿 · 雷吉斯坦广场"),
        Preset(id: "KG", title: "吉尔吉斯斯坦 · 伊塞克湖", subtitle: "绯红金芒 · 天山镜湖"),
        Preset(id: "JO", title: "约旦 · 佩特拉古城", subtitle: "玫瑰砂岩 · 峡谷神殿"),
        Preset(id: "OM", title: "阿曼 · 苏丹卡布斯清真寺", subtitle: "白红绿暮色 · 沙漠海湾"),
        Preset(id: "KE", title: "肯尼亚 · 乞力马扎罗", subtitle: "非洲草原 · 金合欢日落"),
        Preset(id: "PR", title: "波多黎各 · 埃尔莫罗堡", subtitle: "蓝白红暮色 · 加勒比海角"),
        Preset(id: "TR", title: "土耳其 · 圣索菲亚大教堂", subtitle: "绯红星月 · 博斯普鲁斯与热气球"),
        Preset(id: "AE", title: "阿联酋 · 哈利法塔", subtitle: "红绿白丝带 · 迪拜天际线"),
        Preset(id: "VN", title: "越南 · 下龙湾", subtitle: "漆红金日 · 喀斯特海湾帆影"),
        Preset(id: "ID", title: "印度尼西亚 · 海神庙", subtitle: "红白海景落日 · 巴厘岛礁岩"),
        Preset(id: "NZ", title: "新西兰 · 米尔福德峡湾", subtitle: "极光南十字星 · 飞瀑镜海"),
        Preset(id: "OBSIDIAN", title: "曜石黑", subtitle: "极简深邃金属光泽"),
        Preset(id: "AURORA", title: "极光蓝", subtitle: "深蓝靛紫渐变光晕"),
        Preset(id: "EMERALD", title: "祖母绿", subtitle: "深林墨绿金属质感")
    ]

    /// All selectable presets: curated descriptions first, plus every remaining bundled `card_bg_<iso>` artwork
    /// detected dynamically from Assets.xcassets (so all 181+ countries appear in the manual picker automatically).
    static let allSelectablePresets: [Preset] = {
        let curated = selectablePresets
        let curatedIDs = Set(curated.map { $0.id.uppercased() })
        let tailIDs: Set<String> = ["OBSIDIAN", "AURORA", "EMERALD"]
        let head = curated.filter { !tailIDs.contains($0.id.uppercased()) }
        let tail = curated.filter { tailIDs.contains($0.id.uppercased()) }

        // Check every ISO in CountryLookup + +1 Caribbean territories that share calling code 1
        var candidateISOs = Set(CountryLookup.allCountries.map { $0.iso.uppercased() })
        candidateISOs.formUnion(["PR", "BS", "BB", "BM", "DO", "HT", "JM", "KY", "TT"])

        let extras: [Preset] = candidateISOs
            .filter { !curatedIDs.contains($0) && bundledArtworkName(forThemeKey: $0) != nil }
            .sorted { a, b in
                CountryLookup.name(forISO: a).localizedCompare(CountryLookup.name(forISO: b)) == .orderedAscending
            }
            .map { iso in
                let flag = CountryLookup.flag(forISO: iso)
                let zh = CountryLookup.name(forISO: iso)
                let en = englishName(forISO: iso)
                return Preset(
                    id: iso,
                    title: "\(flag) \(zh.isEmpty ? en : zh)",
                    subtitle: "\(en) · \(iso)"
                )
            }
        return head + extras + tail
    }()

    /// Maps any supported 2-letter ISO code automatically to its bundled `card_bg_<iso>` imageset in Assets.xcassets.
    static func bundledArtworkName(forThemeKey key: String) -> String? {
        let lower = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard lower.count == 2, lower.allSatisfy({ $0.isASCII && $0.isLetter }) else { return nil }
        let name = "card_bg_\(lower)"
        return UIImage(named: name) != nil ? name : nil
    }

    static func resolveISO(countryCode: String, phone: String, iccid: String) -> String? {
        let rawCC = countryCode.trimmingCharacters(in: .whitespacesAndNewlines)
        if !rawCC.isEmpty {
            let upper = rawCC.uppercased()
            if upper == "UK" { return "GB" }
            if upper.count == 2, upper.allSatisfy({ $0.isASCII && $0.isLetter }) {
                return upper
            }
            if let lookedUp = CountryLookup.iso(forCountryInput: rawCC) {
                return lookedUp
            }
        }
        if let iso = CountryLookup.iso(forPhoneNumber: phone) { return iso }
        if let iso = CountryLookup.iso(forICCID: iccid) { return iso }
        return nil
    }

    static func englishName(forISO iso: String?) -> String {
        guard let iso, iso.count == 2 else { return "GLOBAL" }
        let name = Locale(identifier: "en_US").localizedString(forRegionCode: iso.uppercased())
        return (name ?? iso).uppercased()
    }

    static func usesLightBackground(themeKey: String) -> Bool {
        themeKey == "JP" || themeKey == "KR"
    }

    static func timeZone(forISO iso: String?) -> TimeZone? {
        guard let iso = iso?.uppercased(), let id = isoToTimeZone[iso] else { return nil }
        return TimeZone(identifier: id)
    }

    private static let timeFormatterLock = NSLock()
    private static var cachedTimeFormatters: [String: DateFormatter] = [:]

    static func localTimeString(forISO iso: String?, at date: Date = Date()) -> String? {
        guard let tz = timeZone(forISO: iso) else { return nil }
        timeFormatterLock.lock()
        defer { timeFormatterLock.unlock() }
        let formatter: DateFormatter
        if let existing = cachedTimeFormatters[tz.identifier] {
            formatter = existing
        } else {
            let f = DateFormatter()
            f.timeZone = tz
            f.dateFormat = "HH:mm"
            cachedTimeFormatters[tz.identifier] = f
            formatter = f
        }
        return formatter.string(from: date)
    }

    static func maskPhoneNumber(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        // Preserve leading country code + two spaces when present
        if let range = trimmed.range(of: "  ") {
            let prefix = String(trimmed[..<range.upperBound])
            let body = String(trimmed[range.upperBound...])
            return prefix + maskDigits(body)
        }
        return maskDigits(trimmed)
    }

    private static func maskDigits(_ s: String) -> String {
        let chars = Array(s)
        guard chars.count > 4 else { return String(repeating: "•", count: chars.count) }
        let keepHead = min(2, max(1, chars.count / 4))
        let keepTail = min(4, max(2, chars.count / 3))
        if keepHead + keepTail >= chars.count {
            return String(chars.prefix(1)) + "•••" + String(chars.suffix(2))
        }
        let head = String(chars.prefix(keepHead))
        let tail = String(chars.suffix(keepTail))
        return "\(head)••••\(tail)"
    }

    private static let isoToTimeZone: [String: String] = [
        "GB": "Europe/London", "IE": "Europe/Dublin", "PT": "Europe/Lisbon",
        "DE": "Europe/Berlin", "FR": "Europe/Paris", "NL": "Europe/Amsterdam",
        "BE": "Europe/Brussels", "LU": "Europe/Luxembourg", "ES": "Europe/Madrid",
        "IT": "Europe/Rome", "CH": "Europe/Zurich", "AT": "Europe/Vienna",
        "PL": "Europe/Warsaw", "CZ": "Europe/Prague", "SK": "Europe/Bratislava",
        "HU": "Europe/Budapest", "SE": "Europe/Stockholm", "NO": "Europe/Oslo",
        "DK": "Europe/Copenhagen", "FI": "Europe/Helsinki", "IS": "Atlantic/Reykjavik",
        "GR": "Europe/Athens", "RO": "Europe/Bucharest", "BG": "Europe/Sofia",
        "HR": "Europe/Zagreb", "SI": "Europe/Ljubljana", "RS": "Europe/Belgrade",
        "UA": "Europe/Kyiv", "EE": "Europe/Tallinn", "LV": "Europe/Riga",
        "LT": "Europe/Vilnius", "TR": "Europe/Istanbul", "RU": "Europe/Moscow",
        "GE": "Asia/Tbilisi", "AM": "Asia/Yerevan", "AZ": "Asia/Baku",
        "KZ": "Asia/Almaty", "UZ": "Asia/Tashkent", "KG": "Asia/Bishkek",
        "AE": "Asia/Dubai", "SA": "Asia/Riyadh", "QA": "Asia/Qatar",
        "KW": "Asia/Kuwait", "IL": "Asia/Jerusalem", "OM": "Asia/Muscat",
        "IN": "Asia/Kolkata", "PK": "Asia/Karachi", "LK": "Asia/Colombo",
        "BD": "Asia/Dhaka", "NP": "Asia/Kathmandu",
        "TH": "Asia/Bangkok", "VN": "Asia/Ho_Chi_Minh", "KH": "Asia/Phnom_Penh",
        "LA": "Asia/Vientiane", "MY": "Asia/Kuala_Lumpur", "SG": "Asia/Singapore",
        "ID": "Asia/Jakarta", "PH": "Asia/Manila",
        "CN": "Asia/Shanghai", "HK": "Asia/Hong_Kong", "MO": "Asia/Macau",
        "TW": "Asia/Taipei", "JP": "Asia/Tokyo", "KR": "Asia/Seoul",
        "MN": "Asia/Ulaanbaatar",
        "AU": "Australia/Sydney", "NZ": "Pacific/Auckland", "FJ": "Pacific/Fiji",
        "US": "America/New_York", "CA": "America/Toronto", "MX": "America/Mexico_City",
        "BR": "America/Sao_Paulo", "AR": "America/Argentina/Buenos_Aires",
        "CL": "America/Santiago", "CO": "America/Bogota", "PE": "America/Lima",
        "EG": "Africa/Cairo", "ZA": "Africa/Johannesburg", "NG": "Africa/Lagos",
        "KE": "Africa/Nairobi", "MA": "Africa/Casablanca"
    ]
}

/// Crisp metallic gold EMV/SIM contact chip rendered in pure SwiftUI.
struct SimGoldChipView: View {
    var width: CGFloat = 44
    var height: CGFloat = 32

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.94, green: 0.81, blue: 0.50),
                            Color(red: 0.80, green: 0.62, blue: 0.30),
                            Color(red: 0.90, green: 0.74, blue: 0.42),
                            Color(red: 0.68, green: 0.50, blue: 0.22)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )

            // Contact pad grid lines
            GeometryReader { geo in
                let w = geo.size.width
                let h = geo.size.height
                Path { p in
                    // Horizontal dividers
                    p.move(to: CGPoint(x: 0, y: h * 0.34))
                    p.addLine(to: CGPoint(x: w, y: h * 0.34))
                    p.move(to: CGPoint(x: 0, y: h * 0.66))
                    p.addLine(to: CGPoint(x: w, y: h * 0.66))
                    // Vertical dividers
                    p.move(to: CGPoint(x: w * 0.34, y: 0))
                    p.addLine(to: CGPoint(x: w * 0.34, y: h))
                    p.move(to: CGPoint(x: w * 0.66, y: 0))
                    p.addLine(to: CGPoint(x: w * 0.66, y: h))
                }
                .stroke(Color(red: 0.38, green: 0.27, blue: 0.08).opacity(0.42), lineWidth: 0.9)

                // Center rounded contact pad
                RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.96, green: 0.84, blue: 0.55),
                                Color(red: 0.78, green: 0.60, blue: 0.28)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                            .stroke(Color(red: 0.38, green: 0.27, blue: 0.08).opacity(0.45), lineWidth: 0.9)
                    )
                    .frame(width: w * 0.36, height: h * 0.38)
                    .position(x: w * 0.5, y: h * 0.5)
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [Color.white.opacity(0.55), Color.black.opacity(0.28)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.8
                )
        )
        .shadow(color: Color.black.opacity(0.28), radius: 3, x: 0, y: 1.5)
    }
}

/// Full-bleed country card artwork: uses bundled flag-color + world-landmark art when available,
/// and falls back cleanly to rich procedural SwiftUI flag-color gradients for all other countries.
struct CountryCardArtwork: View {
    let themeKey: String
    let seed: String

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height

            ZStack {
                if let assetName = CountryCardTheme.bundledArtworkName(forThemeKey: themeKey),
                   let uiImg = UIImage(named: assetName) {
                    Image(uiImage: uiImg)
                        .resizable()
                        .scaledToFill()
                        .frame(width: w, height: h)
                        .clipped()

                    // Very light atmospheric edge vignette so landmark art stays vivid edge-to-edge
                    if !CountryCardTheme.usesLightBackground(themeKey: themeKey) {
                        LinearGradient(
                            colors: [
                                Color.black.opacity(0.14),
                                Color.clear,
                                Color.clear,
                                Color.black.opacity(0.24)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    } else {
                        LinearGradient(
                            colors: [Color.clear, Color.clear, Color.black.opacity(0.14)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    }
                } else {
                    baseLayer(w: w, h: h)

                    // Subtle specular top-left gloss across procedural cards
                    LinearGradient(
                        colors: [
                            Color.white.opacity(CountryCardTheme.usesLightBackground(themeKey: themeKey) ? 0.22 : 0.12),
                            Color.clear,
                            Color.black.opacity(CountryCardTheme.usesLightBackground(themeKey: themeKey) ? 0.06 : 0.22)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )

                    // Very subtle wireless/globe arc watermark on top-center
                    Circle()
                        .stroke(
                            (CountryCardTheme.usesLightBackground(themeKey: themeKey) ? Color.black : Color.white)
                                .opacity(0.06),
                            lineWidth: 1
                        )
                        .frame(width: w * 0.72, height: w * 0.72)
                        .offset(x: w * 0.28, y: -h * 0.26)

                    Circle()
                        .stroke(
                            (CountryCardTheme.usesLightBackground(themeKey: themeKey) ? Color.black : Color.white)
                                .opacity(0.05),
                            lineWidth: 1
                        )
                        .frame(width: w * 0.48, height: w * 0.48)
                        .offset(x: w * 0.28, y: -h * 0.26)
                }
            }
            .frame(width: w, height: h)
        }
    }

    @ViewBuilder
    private func baseLayer(w: CGFloat, h: CGFloat) -> some View {
        switch themeKey {
        case "GB":
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.05, green: 0.13, blue: 0.32), Color(red: 0.09, green: 0.19, blue: 0.44), Color(red: 0.04, green: 0.09, blue: 0.22)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
                // Stylish Union-inspired diagonal ribbons
                Rectangle()
                    .fill(Color.white.opacity(0.92))
                    .frame(width: w * 0.16, height: h * 2.2)
                    .rotationEffect(.degrees(-40))
                    .offset(x: -w * 0.30, y: -h * 0.20)
                Rectangle()
                    .fill(Color(red: 0.78, green: 0.08, blue: 0.19))
                    .frame(width: w * 0.09, height: h * 2.2)
                    .rotationEffect(.degrees(-40))
                    .offset(x: -w * 0.30, y: -h * 0.20)
                Rectangle()
                    .fill(Color.white.opacity(0.85))
                    .frame(width: w * 0.11, height: h * 2.2)
                    .rotationEffect(.degrees(50))
                    .offset(x: -w * 0.36, y: -h * 0.36)
                Rectangle()
                    .fill(Color(red: 0.78, green: 0.08, blue: 0.19))
                    .frame(width: w * 0.06, height: h * 2.2)
                    .rotationEffect(.degrees(50))
                    .offset(x: -w * 0.36, y: -h * 0.36)
                // Soft spotlight behind top-right label
                RadialGradient(
                    colors: [Color(red: 0.25, green: 0.45, blue: 0.85).opacity(0.32), .clear],
                    center: .topTrailing, startRadius: 8, endRadius: w * 0.65
                )
                // Subtle golden dusk glow on right horizon
                Ellipse()
                    .fill(Color(red: 0.96, green: 0.74, blue: 0.40).opacity(0.18))
                    .frame(width: w * 0.55, height: h * 0.55)
                    .offset(x: w * 0.28, y: h * 0.26)
                    .blur(radius: 26)
            }

        case "DE":
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.09, green: 0.09, blue: 0.12), Color(red: 0.14, green: 0.10, blue: 0.11), Color(red: 0.07, green: 0.07, blue: 0.09)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
                // Sweeping red & amber metallic bands
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [Color(red: 0.78, green: 0.10, blue: 0.16).opacity(0.75), Color(red: 0.96, green: 0.68, blue: 0.12).opacity(0.55)],
                            startPoint: .leading, endPoint: .trailing
                        )
                    )
                    .frame(width: w * 1.1, height: h * 0.34)
                    .rotationEffect(.degrees(-14))
                    .offset(x: w * 0.18, y: -h * 0.18)
                    .blur(radius: 22)
                // Crisp subtle tricolor accent line along top edge
                VStack(spacing: 0) {
                    Rectangle().fill(Color.black.opacity(0.55)).frame(height: 3)
                    Rectangle().fill(Color(red: 0.86, green: 0.12, blue: 0.16).opacity(0.85)).frame(height: 3)
                    Rectangle().fill(Color(red: 0.98, green: 0.78, blue: 0.18).opacity(0.90)).frame(height: 3)
                    Spacer()
                }
                RadialGradient(
                    colors: [Color(red: 0.95, green: 0.74, blue: 0.20).opacity(0.22), .clear],
                    center: .bottomTrailing, startRadius: 6, endRadius: w * 0.6
                )
            }

        case "JP":
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.96, green: 0.94, blue: 0.91), Color(red: 0.92, green: 0.87, blue: 0.84), Color(red: 0.86, green: 0.78, blue: 0.75)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
                // Crimson sun
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [Color(red: 0.84, green: 0.15, blue: 0.22), Color(red: 0.72, green: 0.10, blue: 0.16)],
                            center: .center, startRadius: 4, endRadius: w * 0.16
                        )
                    )
                    .frame(width: w * 0.24, height: w * 0.24)
                    .offset(x: w * 0.16, y: -h * 0.16)
                    .opacity(0.92)
                // Minimalist misty mountain arc
                Path { p in
                    p.move(to: CGPoint(x: -w * 0.05, y: h * 0.95))
                    p.addQuadCurve(to: CGPoint(x: w * 0.56, y: h * 0.36), control: CGPoint(x: w * 0.34, y: h * 0.66))
                    p.addQuadCurve(to: CGPoint(x: w * 1.10, y: h * 0.95), control: CGPoint(x: w * 0.78, y: h * 0.68))
                    p.closeSubpath()
                }
                .fill(
                    LinearGradient(
                        colors: [Color.white.opacity(0.85), Color(red: 0.56, green: 0.52, blue: 0.58).opacity(0.55)],
                        startPoint: .top, endPoint: .bottom
                    )
                )
                // Soft blossom blush top-right
                Circle()
                    .fill(Color(red: 0.95, green: 0.62, blue: 0.68).opacity(0.28))
                    .frame(width: w * 0.38, height: w * 0.38)
                    .offset(x: w * 0.42, y: h * 0.06)
                    .blur(radius: 18)
            }

        case "TH":
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.62, green: 0.10, blue: 0.14), Color(red: 0.11, green: 0.16, blue: 0.38), Color(red: 0.08, green: 0.10, blue: 0.24)],
                    startPoint: .top, endPoint: .bottom
                )
                VStack(spacing: 0) {
                    Color(red: 0.68, green: 0.10, blue: 0.15).frame(height: h * 0.17)
                    Color.white.opacity(0.92).frame(height: h * 0.12)
                    Color(red: 0.12, green: 0.18, blue: 0.42).frame(height: h * 0.38)
                    Color.white.opacity(0.92).frame(height: h * 0.12)
                    Color(red: 0.68, green: 0.10, blue: 0.15).frame(height: h * 0.21)
                }
                .opacity(0.85)
                RadialGradient(
                    colors: [Color(red: 0.98, green: 0.78, blue: 0.32).opacity(0.32), .clear],
                    center: .trailing, startRadius: 10, endRadius: w * 0.62
                )
            }

        case "PH":
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.04, green: 0.22, blue: 0.56), Color(red: 0.07, green: 0.16, blue: 0.40)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
                Path { p in
                    p.move(to: CGPoint(x: 0, y: h * 0.56))
                    p.addLine(to: CGPoint(x: w, y: h * 0.32))
                    p.addLine(to: CGPoint(x: w, y: h))
                    p.addLine(to: CGPoint(x: 0, y: h))
                    p.closeSubpath()
                }
                .fill(
                    LinearGradient(
                        colors: [Color(red: 0.78, green: 0.12, blue: 0.22), Color(red: 0.45, green: 0.06, blue: 0.14)],
                        startPoint: .topLeading, endPoint: .bottomTrailing
                    )
                )
                RadialGradient(
                    colors: [Color(red: 0.99, green: 0.84, blue: 0.24).opacity(0.34), .clear],
                    center: UnitPoint(x: 0.14, y: 0.22), startRadius: 6, endRadius: w * 0.46
                )
            }

        case "US":
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.06, green: 0.12, blue: 0.28), Color(red: 0.12, green: 0.15, blue: 0.36), Color(red: 0.32, green: 0.08, blue: 0.14)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
                ForEach(0..<4, id: \.self) { idx in
                    Capsule()
                        .fill(Color(red: 0.80, green: 0.12, blue: 0.20).opacity(0.32))
                        .frame(width: w * 0.9, height: h * 0.07)
                        .rotationEffect(.degrees(-18))
                        .offset(x: w * 0.22, y: CGFloat(idx - 1) * h * 0.17 - h * 0.10)
                }
                RadialGradient(
                    colors: [Color(red: 0.36, green: 0.56, blue: 0.98).opacity(0.28), .clear],
                    center: .topLeading, startRadius: 10, endRadius: w * 0.62
                )
            }

        case "HK", "CN", "MO", "TW":
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.58, green: 0.07, blue: 0.15), Color(red: 0.34, green: 0.04, blue: 0.10), Color(red: 0.16, green: 0.04, blue: 0.08)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
                Circle()
                    .fill(Color(red: 0.98, green: 0.78, blue: 0.32).opacity(0.24))
                    .frame(width: w * 0.58, height: w * 0.58)
                    .offset(x: w * 0.26, y: -h * 0.20)
                    .blur(radius: 24)
            }

        case "GE":
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.24, green: 0.08, blue: 0.15), Color(red: 0.12, green: 0.11, blue: 0.18), Color(red: 0.07, green: 0.07, blue: 0.12)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
                Rectangle()
                    .fill(Color.white.opacity(0.10))
                    .frame(width: w * 0.07, height: h * 1.4)
                    .offset(x: w * 0.24, y: 0)
                Rectangle()
                    .fill(Color.white.opacity(0.10))
                    .frame(width: w * 1.2, height: h * 0.11)
                    .offset(x: 0, y: -h * 0.16)
                RadialGradient(
                    colors: [Color(red: 0.88, green: 0.16, blue: 0.28).opacity(0.32), .clear],
                    center: .topTrailing, startRadius: 8, endRadius: w * 0.62
                )
            }

        case "FR", "NL", "IT", "ES", "PT", "IE", "BE":
            ZStack {
                let accents: [Color] = {
                    switch themeKey {
                    case "IT", "IE": return [Color(red: 0.06, green: 0.44, blue: 0.28), Color(red: 0.80, green: 0.14, blue: 0.18)]
                    case "ES", "PT": return [Color(red: 0.72, green: 0.10, blue: 0.18), Color(red: 0.96, green: 0.72, blue: 0.14)]
                    default: return [Color(red: 0.08, green: 0.24, blue: 0.60), Color(red: 0.78, green: 0.14, blue: 0.22)]
                    }
                }()
                LinearGradient(
                    colors: [Color(red: 0.08, green: 0.10, blue: 0.16), Color(red: 0.12, green: 0.14, blue: 0.20)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
                RadialGradient(colors: [accents[0].opacity(0.65), .clear], center: .topLeading, startRadius: 6, endRadius: w * 0.68)
                RadialGradient(colors: [accents[1].opacity(0.55), .clear], center: .trailing, startRadius: 6, endRadius: w * 0.62)
            }

        case "AURORA":
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.06, green: 0.10, blue: 0.24), Color(red: 0.12, green: 0.22, blue: 0.46), Color(red: 0.24, green: 0.12, blue: 0.42)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
                RadialGradient(
                    colors: [Color.cyan.opacity(0.32), .clear],
                    center: .topTrailing, startRadius: 10, endRadius: w * 0.68
                )
                RadialGradient(
                    colors: [Color.purple.opacity(0.28), .clear],
                    center: .bottomLeading, startRadius: 10, endRadius: w * 0.58
                )
            }

        case "EMERALD":
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.04, green: 0.18, blue: 0.15), Color(red: 0.06, green: 0.28, blue: 0.22), Color(red: 0.03, green: 0.10, blue: 0.10)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
                RadialGradient(
                    colors: [Color.mint.opacity(0.28), .clear],
                    center: .topTrailing, startRadius: 10, endRadius: w * 0.65
                )
            }

        case "OBSIDIAN":
            obsidianGradient(accent: Color(red: 0.72, green: 0.24, blue: 0.26))

        default:
            // Deterministic sleek dark metallic palette keyed off card seed (similar to minimalist Airalo style).
            let palette: [Color] = [
                Color(red: 0.68, green: 0.22, blue: 0.24),
                Color(red: 0.18, green: 0.44, blue: 0.76),
                Color(red: 0.14, green: 0.54, blue: 0.46),
                Color(red: 0.44, green: 0.26, blue: 0.68),
                Color(red: 0.74, green: 0.46, blue: 0.18)
            ]
            let idx = abs(seed.unicodeScalars.reduce(0) { $0 &+ Int($1.value) }) % palette.count
            obsidianGradient(accent: palette[idx])
        }
    }

    private func obsidianGradient(accent: Color) -> some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.07, green: 0.09, blue: 0.14), Color(red: 0.11, green: 0.13, blue: 0.19), Color(red: 0.05, green: 0.06, blue: 0.09)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
            RadialGradient(
                colors: [accent.opacity(0.44), .clear],
                center: .trailing, startRadius: 10, endRadius: 240
            )
            RadialGradient(
                colors: [Color.white.opacity(0.08), .clear],
                center: .topLeading, startRadius: 4, endRadius: 180
            )
        }
    }
}

/// Reusable sheet to pick a custom photo or preset gradient theme for any SIM card.
struct CardAppearanceSheet: View {
    @Environment(\.dismiss) private var dismiss
    let cardID: UUID
    let cardTitle: String
    let resolvedISO: String?
    @ObservedObject private var visualStore = CardVisualStore.shared
    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var searchText = ""

    private var currentOverride: String {
        visualStore.themeOverride(for: cardID) ?? "AUTO"
    }

    private var filteredPresets: [CountryCardTheme.Preset] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return CountryCardTheme.allSelectablePresets }
        return CountryCardTheme.allSelectablePresets.filter { p in
            p.id.localizedCaseInsensitiveContains(q) ||
            p.title.localizedCaseInsensitiveContains(q) ||
            p.subtitle.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("实时预览") {
                    let previewKey = currentOverride == "AUTO" ? (resolvedISO ?? "OBSIDIAN") : currentOverride
                    VStack {
                        HStack {
                            Spacer()
                            Text(CountryCardTheme.englishName(forISO: resolvedISO))
                                .font(.caption2.weight(.bold))
                                .tracking(1.2)
                                .foregroundStyle(
                                    visualStore.hasCustomBackground(for: cardID) || !CountryCardTheme.usesLightBackground(themeKey: previewKey)
                                        ? Color.white.opacity(0.92)
                                        : Color.black.opacity(0.68)
                                )
                        }
                        Spacer()
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity)
                    .frame(height: 156)
                    .background {
                        if let custom = visualStore.customBackgroundImage(for: cardID) {
                            GeometryReader { geo in
                                Image(uiImage: custom)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: geo.size.width, height: geo.size.height)
                                    .clipped()
                            }
                            .overlay {
                                LinearGradient(
                                    colors: [Color.black.opacity(0.32), .clear, Color.black.opacity(0.55)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            }
                        } else {
                            CountryCardArtwork(themeKey: previewKey, seed: cardTitle)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))
                    .listRowBackground(Color.clear)
                }

                Section("自定义相册图片") {
                    PhotosPicker(selection: $selectedPhotoItem, matching: .images) {
                        Label("从相册选择卡面背景", systemImage: "photo.on.rectangle.angled")
                    }
                    if visualStore.hasCustomBackground(for: cardID) {
                        Button(role: .destructive) {
                            visualStore.clearCustomBackground(for: cardID)
                        } label: {
                            Label("恢复预设卡面", systemImage: "arrow.counterclockwise")
                        }
                    }
                }

                Section("预设主题 (\(filteredPresets.count))") {
                    ForEach(filteredPresets) { preset in
                        Button {
                            visualStore.clearCustomBackground(for: cardID)
                            visualStore.setThemeOverride(preset.id == "AUTO" ? nil : preset.id, for: cardID)
                        } label: {
                            HStack(spacing: 12) {
                                CountryCardArtwork(
                                    themeKey: preset.id == "AUTO" ? (resolvedISO ?? "OBSIDIAN") : preset.id,
                                    seed: cardTitle
                                )
                                .frame(width: 48, height: 32)
                                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .stroke(Color.primary.opacity(0.12), lineWidth: 0.5)
                                )
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(preset.title)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                    Text(preset.subtitle)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if !visualStore.hasCustomBackground(for: cardID) && currentOverride == preset.id {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("卡面样式")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, prompt: "搜索国家名、英文或简写（如 马尔代夫 / MV）")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .onChange(of: selectedPhotoItem) { _, item in
                guard let item else { return }
                Task {
                    defer { selectedPhotoItem = nil }
                    if let data = try? await item.loadTransferable(type: Data.self) {
                        visualStore.setCustomBackground(imageData: data, for: cardID)
                    }
                }
            }
        }
    }
}
