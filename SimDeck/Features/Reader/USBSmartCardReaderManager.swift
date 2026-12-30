import Foundation
import CryptoTokenKit
import CryptoKit

struct SmartCardSlotItem: Identifiable, Hashable {
    var id: String { name }
    let name: String
}

enum EUICCError: LocalizedError {
    case noEntitlement
    case slotUnavailable
    case noCardInserted
    case sessionFailed(String)
    case apduError(UInt16)
    case selectISDRFailed(UInt16)
    case es10Error(String)
    case confirmationCodeRequired
    case downloadFailed(String)

    var errorDescription: String? {
        switch self {
        case .noEntitlement:
            return "未检测到 smartcard 权限（签名证书需包含 com.apple.security.smartcard）"
        case .slotUnavailable:
            return "无法打开 USB 读卡器卡槽"
        case .noCardInserted:
            return "卡槽已识别，但未检测到 SIM / eSIM 芯片（请检查插卡方向）"
        case .sessionFailed(let msg):
            return "建立智能卡会话失败：\(msg)"
        case .apduError(let sw):
            return String(format: "APDU 返回异常状态字：0x%04X", sw)
        case .selectISDRFailed(let sw):
            return String(format: "未找到 eUICC ISD-R 应用（SW=0x%04X），可能为普通实体 SIM 卡", sw)
        case .es10Error(let msg):
            return "eUICC 操作失败：\(msg)"
        case .confirmationCodeRequired:
            return "该 eSIM 需要填写确认码（Confirmation Code）"
        case .downloadFailed(let msg):
            return "下载写入失败：\(msg)"
        }
    }
}

struct SlotCachedSummary: Equatable {
    let slotName: String
    let eidTail: String
    let activeProfileTitle: String
    let activeFlag: String
    let profileCount: Int
    let plmn: String
    let lastReadAt: Date
}

@MainActor
final class USBSmartCardReaderManager: ObservableObject {
    @Published private(set) var isSupportedBySigning = false
    @Published private(set) var slots: [SmartCardSlotItem] = []
    @Published private(set) var connectedSlotName: String?
    @Published private(set) var slotSummaries: [String: SlotCachedSummary] = [:]
    @Published private(set) var slotAliases: [String: String] = UserDefaults.standard.dictionary(forKey: "simdeck.usb_slot_aliases.v1") as? [String: String] ?? [:]
    @Published private(set) var isBusy = false
    @Published private(set) var euiccInfo = EUICCInfo()
    @Published private(set) var usimIdentity: USIMIdentity?
    @Published private(set) var profiles: [EUICCProfile] = []
    @Published private(set) var atrHex: String?
    @Published private(set) var fallbackICCID: String?
    @Published private(set) var statusMessage: String = "请插入 USB 读卡器"
    @Published private(set) var lastError: String?
    @Published private(set) var debugLogs: [String] = []
    @Published private(set) var isDownloading = false
    @Published private(set) var downloadLogs: [String] = []
    @Published private(set) var downloadError: String?
    @Published private(set) var profilesStale = false
    @Published private(set) var downloadStage = 0
    @Published private(set) var downloadStageLabel = ""
    @Published private(set) var downloadSuccess = false
    @Published private(set) var downloadRefreshError: String?
    private var installedOn: DownloadTarget?

    struct DownloadTarget: Equatable {
        let slot: String
        let eid: String
        fileprivate let generation: UInt64
    }

    var downloadTarget: DownloadTarget? {
        guard !profilesStale, let slot = connectedSlotName, !euiccInfo.eid.isEmpty,
              slots.contains(where: { $0.name == slot }) else { return nil }
        return DownloadTarget(slot: slot, eid: euiccInfo.eid, generation: connectionGeneration)
    }
    @Published private(set) var notifications: [EUICCNotificationRecord] = []
    @Published private(set) var isRefreshingNotifications = false
    @Published private(set) var isBatchRemovingNotifications = false
    @Published private(set) var activeNotificationID: String?
    @Published var pendingNotificationPrompt: String?

    struct NotificationIdentityInfo: Equatable {
        let flag: String
        let title: String
        let phoneNumber: String
        let carrier: String
        let displayLabel: String
        let profilePresent: Bool
    }

    func notificationIdentity(for iccid: String, activeVoWiFiPhone: String = "") -> NotificationIdentityInfo {
        let clean = iccid.filter(\.isNumber)
        let meta = ProfileMetadataStore.shared.metadata(for: iccid)
        let matchedProfile = clean.isEmpty ? nil : profiles.first { $0.iccid.filter(\.isNumber) == clean }

        let metaFlag = meta?.flag.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let flag = !metaFlag.isEmpty
            ? metaFlag
            : (matchedProfile?.flagEmoji.isEmpty == false ? matchedProfile!.flagEmoji : EUICCHelper.flagEmoji(forICCID: iccid))

        let metaNick = meta?.nickname.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let profileTitle: String = {
            guard let p = matchedProfile else { return "" }
            let t = p.displayTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            return t == p.iccid ? "" : t
        }()
        let title = !metaNick.isEmpty ? metaNick : profileTitle

        let metaPhone = meta?.phoneNumber.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let livePhone = (matchedProfile?.isEnabled == true) ? activeVoWiFiPhone.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let phoneNumber = !metaPhone.isEmpty ? metaPhone : livePhone

        let metaCarrier = meta?.carrier.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let profileCarrier: String = {
            guard let p = matchedProfile else { return "" }
            if !p.serviceProviderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return p.serviceProviderName.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return p.profileName.trimmingCharacters(in: .whitespacesAndNewlines)
        }()
        let carrier = !metaCarrier.isEmpty ? metaCarrier : profileCarrier

        let displayLabel: String = {
            if !title.isEmpty && !phoneNumber.isEmpty {
                let tDigits = title.filter(\.isNumber)
                let pDigits = phoneNumber.filter(\.isNumber)
                if !tDigits.isEmpty && tDigits == pDigits {
                    return phoneNumber
                }
                return "\(title) · \(phoneNumber)"
            }
            if !phoneNumber.isEmpty { return phoneNumber }
            if !title.isEmpty { return title }
            return ""
        }()

        return NotificationIdentityInfo(
            flag: flag,
            title: title,
            phoneNumber: phoneNumber,
            carrier: carrier,
            displayLabel: displayLabel,
            profilePresent: matchedProfile != nil
        )
    }

    var pendingNotificationCount: Int {
        let currentEID = euiccInfo.eid
        guard !currentEID.isEmpty else { return 0 }
        return notifications.filter { $0.eid == currentEID && $0.isOnCard && $0.status == .pending }.count
    }

    var hasActiveCardOperation: Bool {
        isBusy || isDownloading || isBatchRemovingNotifications || isRefreshingNotifications || activeNotificationID != nil
    }

    func clearLastError() {
        lastError = nil
    }

    private let es9Client = ES9Client()
    private let notificationsStorageKey = "simdeck.euicc.notifications.v1"
    private var connectionGeneration: UInt64 = 0

    init() {
        loadNotificationsFromStorage()
    }

    private static let isdrAID = Data([
        0xA0, 0x00, 0x00, 0x05, 0x59, 0x10, 0x10, 0xFF,
        0xFF, 0xFF, 0xFF, 0x89, 0x00, 0x00, 0x01, 0x00
    ])
    private static let usimAID = Data([
        0xA0, 0x00, 0x00, 0x00, 0x87, 0x10, 0x02
    ])

    private var slotManager: TKSmartCardSlotManager?
    private var slotObservation: NSKeyValueObservation?
    private var didAutoReadSlot: String?

    func startMonitoring() {
        guard let manager = TKSmartCardSlotManager.default else {
            isSupportedBySigning = false
            slots = []
            statusMessage = "未检测到 smartcard 权限（签名证书需包含 com.apple.security.smartcard）"
            return
        }

        isSupportedBySigning = true
        slotManager = manager
        updateSlots(from: manager.slotNames)

        if slotObservation == nil {
            slotObservation = manager.observe(\.slotNames, options: [.new]) { [weak self] mgr, _ in
                let names = mgr.slotNames
                Task { @MainActor in
                    self?.updateSlots(from: names)
                }
            }
        }
    }

    func refresh() {
        guard !hasActiveCardOperation, !ProfilePatrolScheduler.shared.isPatrolling else { return }
        lastError = nil
        startMonitoring()
        let targetSlot = connectedSlotName.flatMap { name in
            slots.first(where: { $0.name == name })
        } ?? slots.first
        if let slot = targetSlot {
            didAutoReadSlot = slot.name
            Task { await readCard(slotName: slot.name) }
        }
    }

    func disconnect() {
        connectionGeneration &+= 1
        if let current = connectedSlotName {
            slotSummaries.removeValue(forKey: current)
        }
        connectedSlotName = nil
        euiccInfo = EUICCInfo()
        usimIdentity = nil
        profiles = []
        atrHex = nil
        fallbackICCID = nil
        lastError = nil
        pendingNotificationPrompt = nil
        statusMessage = slots.isEmpty ? "未检测到 USB 读卡器" : "已断开连接"
    }

    private func updateSlots(from names: [String]) {
        let nameSet = Set(names)
        slots = names.sorted().map { SmartCardSlotItem(name: $0) }
        for cachedName in Array(slotSummaries.keys) where !nameSet.contains(cachedName) {
            slotSummaries.removeValue(forKey: cachedName)
        }
        if slots.isEmpty {
            connectionGeneration &+= 1
            connectedSlotName = nil
            euiccInfo = EUICCInfo()
            usimIdentity = nil
            profiles = []
            atrHex = nil
            fallbackICCID = nil
            didAutoReadSlot = nil
            pendingNotificationPrompt = nil
            statusMessage = "未检测到 USB 读卡器，请确认已通过拓展坞/转接头连接。"
        } else {
            if let current = connectedSlotName, !nameSet.contains(current) {
                connectionGeneration &+= 1
                connectedSlotName = nil
                euiccInfo = EUICCInfo()
                usimIdentity = nil
                profiles = []
                atrHex = nil
                fallbackICCID = nil
                didAutoReadSlot = nil
                pendingNotificationPrompt = nil
            }
            statusMessage = "检测到 \(slots.count) 个 USB 读卡器卡槽"
            if connectedSlotName == nil, !hasActiveCardOperation, let first = slots.first, didAutoReadSlot != first.name {
                didAutoReadSlot = first.name
                Task { await readCard(slotName: first.name) }
            }
        }
    }

    // MARK: - High-level eUICC actions

    func displaySlotName(_ slotName: String) -> String {
        let alias = slotAliases[slotName]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return alias.isEmpty ? slotName : alias
    }

    func setSlotAlias(_ rawAlias: String, for slotName: String) {
        let clean = rawAlias.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.isEmpty {
            slotAliases.removeValue(forKey: slotName)
        } else {
            slotAliases[slotName] = clean
        }
        UserDefaults.standard.set(slotAliases, forKey: "simdeck.usb_slot_aliases.v1")
    }

    func switchToSlot(_ slotName: String) async {
        guard !hasActiveCardOperation, !ProfilePatrolScheduler.shared.isPatrolling, slotName != connectedSlotName else { return }
        await readCard(slotName: slotName)
    }

    func readCard(slotName: String) async {
        guard !hasActiveCardOperation else { return }
        isBusy = true
        defer { isBusy = false }
        lastError = nil
        _ = await performReadCard(slotName: slotName, appendLogs: false)
    }

    @discardableResult
    private func performReadCard(slotName: String, appendLogs: Bool, skipEUICCInfo2: Bool = false) async -> (succeeded: Bool, error: String?) {
        let gen = connectionGeneration
        let cachedInfo = self.euiccInfo
        statusMessage = "正在读取 eUICC 信息与 Profile 列表…"

        do {
            var logs: [String] = []
            let result = try await withCardSession(slotName: slotName) { card, atr in
                var info = EUICCInfo()
                var identity: USIMIdentity? = nil
                var fallbackICCID: String? = nil

                // 1. Optional: read active USIM identity (IMSI / MCC / MNC / PLMN)
                if let id = try? await Self.readUSIMIdentity(card: card) {
                    identity = id
                    info.activePLMN = id.plmn
                    logs.append("PLMN: \(id.plmn) (IMSI len=\(id.imsi.count))")
                }

                // 2. Optional: fallback EF_ICCID
                fallbackICCID = try? await Self.readEFICCID(card: card)
                if let fallbackICCID {
                    logs.append("EF_ICCID: \(fallbackICCID)")
                }

                // 3. Select ISD-R for SGP.22 ES10 operations (try P2=00, then P2=04)
                var selectResp = try await Self.transmit(
                    card: card, cla: 0x00, ins: 0xA4, p1: 0x04, p2: 0x00, data: Self.isdrAID, le: 0
                )
                logs.append(String(format: "SELECT ISD-R(00): SW=%04X len=%d", selectResp.sw, selectResp.data.count))
                if selectResp.sw != 0x9000 {
                    let retry = try await Self.transmit(
                        card: card, cla: 0x00, ins: 0xA4, p1: 0x04, p2: 0x04, data: Self.isdrAID, le: 0
                    )
                    logs.append(String(format: "SELECT ISD-R(04): SW=%04X len=%d", retry.sw, retry.data.count))
                    if retry.sw == 0x9000 { selectResp = retry }
                }
                if selectResp.sw != 0x9000 {
                    // Standard physical (non-eUICC) USIM card: preserve read identity & ICCID so VoWiFi and Toolbox work!
                    if (selectResp.sw == 0x6A82 || selectResp.sw == 0x6A86) && (identity != nil || fallbackICCID != nil) {
                        logs.append("ℹ️ 未检测到 ISD-R，按普通实体 USIM 卡处理（支持 VoWiFi 与 EF_SMS 工具箱）")
                        return (atr, info, identity, [EUICCProfile](), fallbackICCID)
                    }
                    throw EUICCError.selectISDRFailed(selectResp.sw)
                }

                // 4. GetEuiccData (EID: BF3E 03 5C 01 5A)
                let eidCmd = BERTLV.encode(tag: 0xBF3E, value: BERTLV.encode(tag: 0x5C, value: Data([0x5A])))
                do {
                    let eidResp = try await Self.sendES10(card: card, payload: eidCmd, label: "EID", logs: &logs)
                    let nodes = BERTLV.parse(eidResp)
                    if let eidData = nodes.first(where: { $0.tag == 0xBF3E })?.deepFirst(tag: 0x5A)?.value {
                        info.eid = EUICCHelper.decodeHex(eidData)
                    } else if !eidResp.isEmpty {
                        logs.append("EID parse miss: \(Self.hexPreview(eidResp))")
                    }
                } catch {
                    logs.append("EID err: \(error.localizedDescription)")
                }

                // 5. GetEUICCInfo2 (BF22 00) -> extCardResource (tag 84 in SGP.22)
                if skipEUICCInfo2 && !cachedInfo.eid.isEmpty && info.eid == cachedInfo.eid {
                    info.freeNonVolatileBytes = cachedInfo.freeNonVolatileBytes
                    info.freeVolatileBytes = cachedInfo.freeVolatileBytes
                    logs.append("Info2 skipped (cached chip metadata)")
                } else {
                    let info2Cmd = BERTLV.encode(tag: 0xBF22, value: Data())
                    do {
                        let info2Resp = try await Self.sendES10(card: card, payload: info2Cmd, label: "Info2", logs: &logs)
                        let nodes = BERTLV.parse(info2Resp)
                        if let extBytes = nodes.first(where: { $0.tag == 0xBF22 })?.first(tag: 0x84)?.value {
                            let extNodes = BERTLV.parse(extBytes)
                            // ETSI TS 102 226: 81=installedApp, 82=freeNonVolatileMemory, 83=freeVolatileMemory
                            if let freeNV = extNodes.first(where: { $0.tag == 0x82 })?.value {
                                info.freeNonVolatileBytes = BERTLV.parseUnsignedInt(freeNV)
                            }
                            if let freeV = extNodes.first(where: { $0.tag == 0x83 })?.value {
                                info.freeVolatileBytes = BERTLV.parseUnsignedInt(freeV)
                            }
                            logs.append("Info2 mem: NV=\(info.freeNonVolatileBytes ?? 0) RAM=\(info.freeVolatileBytes ?? 0)")
                        } else if !info2Resp.isEmpty {
                            logs.append("Info2 extCardResource(84) miss: \(Self.hexPreview(info2Resp))")
                        }
                    } catch {
                        logs.append("Info2 err: \(error.localizedDescription)")
                    }
                }

                // 6. GetProfilesInfo (BF2D 00)
                let listCmd = BERTLV.encode(tag: 0xBF2D, value: Data())
                let listResp = try await Self.sendES10(card: card, payload: listCmd, label: "Profiles", logs: &logs)
                let parsedProfiles = try Self.parseProfilesInfo(listResp)
                if parsedProfiles.isEmpty {
                    logs.append("Profiles raw(\(listResp.count)B): \(Self.hexPreview(listResp))")
                }

                return (atr, info, identity, parsedProfiles, fallbackICCID)
            }

            // Guard against stale in-flight readCard resurrecting disconnected/unplugged state
            guard gen == connectionGeneration, slots.contains(where: { $0.name == slotName }) else {
                return (false, nil)
            }

            if appendLogs {
                self.debugLogs.append(contentsOf: logs)
            } else {
                self.debugLogs = logs
            }
            self.connectedSlotName = slotName
            self.atrHex = result.0
            self.euiccInfo = result.1
            self.usimIdentity = result.2
            self.profilesStale = false
            self.profiles = result.3
            self.fallbackICCID = result.4
            let active = result.3.first(where: { $0.isEnabled })
            self.slotSummaries[slotName] = SlotCachedSummary(
                slotName: slotName,
                eidTail: result.1.eid.count >= 4 ? String(result.1.eid.suffix(4)) : result.1.eid,
                activeProfileTitle: active?.displayTitle ?? "",
                activeFlag: active?.flagEmoji ?? "",
                profileCount: result.3.count,
                plmn: result.2?.plmn ?? "",
                lastReadAt: Date()
            )
            self.statusMessage = "已读卡 · \(result.3.count) 个 Profile"
            return (true, nil)
        } catch {
            guard gen == connectionGeneration, slots.contains(where: { $0.name == slotName }) else {
                return (false, nil)
            }
            profilesStale = true
            let msg = "读卡失败，原列表已过期，请重新读取。" + error.localizedDescription
            self.lastError = msg
            self.statusMessage = msg
            return (false, msg)
        }
    }

    @discardableResult
    func setProfileEnabled(
        _ profile: EUICCProfile,
        enabled: Bool,
        allowDuringPatrol: Bool = false,
        refreshNotifications: Bool = true
    ) async -> Bool {
        guard let slotName = connectedSlotName else {
            lastError = "未连接 USB 读卡器"
            return false
        }
        guard !hasActiveCardOperation else {
            lastError = "读卡器正忙，请稍候再试"
            return false
        }
        guard !profilesStale, profiles.contains(where: { $0.iccid == profile.iccid }) else {
            lastError = "卡片列表已变化，请重新读取"
            return false
        }
        if !allowDuringPatrol && ProfilePatrolScheduler.shared.isPatrolling {
            lastError = "多卡巡检正在进行中，请先停止巡检后再切卡"
            return false
        }
        isBusy = true
        defer { isBusy = false }
        lastError = nil
        statusMessage = enabled ? "正在启用 \(profile.displayTitle)…" : "正在禁用 \(profile.displayTitle)…"
        var opLogs: [String] = []
        let currentlyEnabled = profiles.first(where: { $0.isEnabled && $0.iccid != profile.iccid })
        let switchTarget = downloadTarget
        let knownChip = !euiccInfo.eid.isEmpty

        do {
            try await withCardSession(slotName: slotName) { card, _ in
                try await Self.selectISDR(card: card)

                if let switchTarget { try await self.checkDownloadTarget(switchTarget, card: card, logs: &opLogs) }
                // Use refreshFlag = 0x00 for USB CCID readers (no modem CAT/STK refresh channel)
                let firstCode = try await Self.sendProfileStateCommand(
                    card: card,
                    target: profile,
                    enable: enabled,
                    refreshFlag: false,
                    logs: &opLogs
                )

                if firstCode != 0 {
                    // Fallback when switching directly from another active profile returns 2/5/7
                    if enabled, let active = currentlyEnabled, (firstCode == 2 || firstCode == 5 || firstCode == 7) {
                        opLogs.append("Switch fallback: disable active \(active.iccid.suffix(4)) first")
                        let disCode = try await Self.sendProfileStateCommand(
                            card: card,
                            target: active,
                            enable: false,
                            refreshFlag: false,
                            logs: &opLogs
                        )
                        guard disCode == 0 else {
                            throw EUICCError.es10Error(Self.describeResultCode(disCode, isEnable: false))
                        }
                        do {
                            let retryCode = try await Self.sendProfileStateCommand(
                                card: card,
                                target: profile,
                                enable: true,
                                refreshFlag: false,
                                logs: &opLogs
                            )
                            guard retryCode == 0 else {
                                throw EUICCError.es10Error(Self.describeResultCode(retryCode, isEnable: true))
                            }
                        } catch {
                            opLogs.append("Switch fallback enable failed (\(error.localizedDescription)); rolling back to \(active.iccid.suffix(4))")
                            let rbCode = try? await Self.sendProfileStateCommand(
                                card: card,
                                target: active,
                                enable: true,
                                refreshFlag: false,
                                logs: &opLogs
                            )
                            opLogs.append(rbCode == 0 ? "Rollback re-enabled \(active.iccid.suffix(4))" : "Rollback failed (rc=\(rbCode.map(String.init) ?? "err"))")
                            throw error
                        }
                    } else {
                        throw EUICCError.es10Error(Self.describeResultCode(firstCode, isEnable: enabled))
                    }
                }
            }
            self.debugLogs.append(contentsOf: opLogs)
            let readRes = await performReadCard(slotName: slotName, appendLogs: true, skipEUICCInfo2: knownChip)
            if refreshNotifications, let currentSlot = connectedSlotName, !euiccInfo.eid.isEmpty {
                await performRefreshNotifications(slotName: currentSlot, eid: euiccInfo.eid, updateLastError: false)
            }
            if !readRes.succeeded {
                let readErr = readRes.error ?? "切卡后重新读卡失败，无法确认目标 Profile 状态"
                lastError = readErr
                statusMessage = readErr
                return false
            }
            guard switchTarget == downloadTarget, let refreshed = profiles.first(where: { $0.iccid == profile.iccid }),
                  refreshed.isEnabled == enabled else {
                let err = enabled
                    ? "启用 \(profile.displayTitle) 后卡内状态未生效，请刷新卡片确认"
                    : "停用 \(profile.displayTitle) 后卡内状态未生效，请刷新卡片确认"
                lastError = err
                statusMessage = err
                return false
            }
            let pending = pendingNotificationCount
            if pending > 0 {
                pendingNotificationPrompt = "配置状态已切换，卡内有 \(pending) 条待发通知，建议发送给运营商同步状态"
            }
            return true
        } catch {
            let originalErr = error.localizedDescription
            self.debugLogs.append(contentsOf: opLogs)
            if connectedSlotName == slotName {
                _ = await performReadCard(slotName: slotName, appendLogs: true, skipEUICCInfo2: knownChip)
            }
            lastError = originalErr
            statusMessage = originalErr
            return false
        }
    }

    private static func sendProfileStateCommand(
        card: TKSmartCard,
        target: EUICCProfile,
        enable: Bool,
        refreshFlag: Bool,
        logs: inout [String]
    ) async throws -> UInt8 {
        let commandTag: UInt32 = enable ? 0xBF31 : 0xBF32
        let profileIdentifier = BERTLV.encode(
            tag: 0xA0,
            value: BERTLV.encode(tag: 0x5A, value: target.iccidBytes)
        )
        let flag = BERTLV.encode(tag: 0x81, value: Data([refreshFlag ? 0x01 : 0x00]))
        let cmd = BERTLV.encode(tag: commandTag, children: [profileIdentifier, flag])

        let label = enable ? "Enable" : "Disable"
        let resp = try await sendES10(card: card, payload: cmd, label: label, logs: &logs)
        let nodes = BERTLV.parse(resp)
        guard let resultCode = nodes.first(where: { $0.tag == commandTag })?.first(tag: 0x80)?.value.first else {
            throw EUICCError.es10Error("未收到切卡结果，请重新读取卡片")
        }
        logs.append("\(label)(\(target.iccid.suffix(4)), refresh=\(refreshFlag ? 1 : 0)): rc=\(resultCode)")
        return resultCode
    }

    private static func describeResultCode(_ code: UInt8, isEnable: Bool) -> String {
        switch code {
        case 1: return "未找到目标 ICCID / AID (rc=1)"
        case 2: return isEnable ? "目标 Profile 当前不是禁用状态 (rc=2)" : "目标 Profile 当前不是启用状态 (rc=2)"
        case 3: return "运营商策略禁止此操作 (rc=3)"
        case 4: return "错误的重新启用操作 (rc=4)"
        case 5: return "卡片 CAT 通道忙 (rc=5)"
        case 7: return "未定义错误 (rc=7)，请重试或拔插读卡器"
        case 127: return "eUICC 内部错误 (rc=127)"
        default: return "状态码 \(code)"
        }
    }

    @discardableResult
    func deleteProfile(_ profile: EUICCProfile) async -> Bool {
        guard let slotName = connectedSlotName else {
            lastError = "未连接 USB 读卡器"
            return false
        }
        guard !hasActiveCardOperation else {
            lastError = "读卡器正忙，请稍候再试"
            return false
        }
        guard !ProfilePatrolScheduler.shared.isPatrolling else {
            lastError = "多卡巡检正在进行中，请先停止巡检后再删卡"
            return false
        }
        guard let target = downloadTarget, let current = profiles.first(where: { $0.iccid == profile.iccid }) else {
            lastError = "请重新读取 eUICC 并确认删除目标"
            return false
        }
        if current.isEnabled || profile.isEnabled {
            lastError = "无法删除正在启用的 eSIM（\(profile.displayTitle)），请先关闭该号码及 Wi-Fi 通话后再删除"
            return false
        }
        isBusy = true
        defer { isBusy = false }
        lastError = nil
        statusMessage = "正在删除 \(profile.displayTitle)…"

        do {
            try await withCardSession(slotName: slotName) { card, _ in
                try await Self.selectISDR(card: card)

                var logs: [String] = []
                try await self.checkDownloadTarget(target, card: card, logs: &logs)
                let cmd = BERTLV.encode(tag: 0xBF33, value: BERTLV.encode(tag: 0x5A, value: profile.iccidBytes))
                let resp = try await Self.sendES10(card: card, payload: cmd)
                let nodes = BERTLV.parse(resp)
                let resultCode = nodes.first(where: { $0.tag == 0xBF33 })?.first(tag: 0x80)?.value.first
                guard let code = resultCode else {
                    throw EUICCError.es10Error("未收到删除确认，请重新读卡核实，勿重复删除")
                }
                if code != 0 {
                    let msg: String
                    switch code {
                    case 1: msg = "未找到对应 ICCID (rc=1)"
                    case 2: msg = "该 Profile 仍处于启用状态，请先停用后再删除 (rc=2)"
                    case 3: msg = "运营商策略不允许删除该 Profile (rc=3)"
                    case 127: msg = "eUICC 内部错误 (rc=127)"
                    default: msg = "状态码 \(code)"
                    }
                    throw EUICCError.es10Error("删除失败：\(msg)")
                }
            }
            let readRes = await performReadCard(slotName: slotName, appendLogs: true)
            if let currentSlot = connectedSlotName, !euiccInfo.eid.isEmpty {
                await performRefreshNotifications(slotName: currentSlot, eid: euiccInfo.eid, updateLastError: false)
            }
            if !readRes.succeeded {
                let readErr = readRes.error ?? "删卡后重新读卡失败，无法确认卡片状态"
                lastError = readErr
                statusMessage = readErr
                return false
            }
            guard downloadTarget == target, !profiles.contains(where: { $0.iccid == profile.iccid }) else {
                lastError = "未能确认原卡上的 Profile 已删除，请重新读取"
                statusMessage = lastError ?? "删除未确认"
                return false
            }
            let pending = pendingNotificationCount
            if pending > 0 {
                pendingNotificationPrompt = "删卡完成，卡内有 \(pending) 条待发通知，建议发送给运营商同步状态"
            }
            return true
        } catch {
            if connectedSlotName == slotName { profilesStale = true }
            lastError = error.localizedDescription
            statusMessage = error.localizedDescription
            return false
        }
    }

    func setNickname(_ nickname: String, for profile: EUICCProfile) async {
        guard let target = downloadTarget, profiles.contains(where: { $0.iccid == profile.iccid }),
              let slotName = connectedSlotName, !hasActiveCardOperation, !ProfilePatrolScheduler.shared.isPatrolling else {
            lastError = "卡片列表已变化或读卡器正在使用，请重新读卡后再修改昵称"
            return
        }
        isBusy = true
        defer { isBusy = false }
        lastError = nil
        statusMessage = "正在修改昵称…"

        do {
            try await withCardSession(slotName: slotName) { card, _ in
                try await Self.selectISDR(card: card)

                var logs: [String] = []
                try await self.checkDownloadTarget(target, card: card, logs: &logs)
                // Truncate at UTF-8 character boundaries so multi-byte CJK/emoji characters are never split
                var nickData = Data()
                for ch in nickname {
                    let bytes = Data(String(ch).utf8)
                    if nickData.count + bytes.count > 64 { break }
                    nickData.append(bytes)
                }
                let cmd = BERTLV.encode(
                    tag: 0xBF29,
                    children: [
                        BERTLV.encode(tag: 0x5A, value: profile.iccidBytes),
                        BERTLV.encode(tag: 0x90, value: nickData)
                    ]
                )
                let resp = try await Self.sendES10(card: card, payload: cmd)
                let nodes = BERTLV.parse(resp)
                let resultCode = nodes.first(where: { $0.tag == 0xBF29 })?.first(tag: 0x80)?.value.first
                guard let code = resultCode else {
                    throw EUICCError.es10Error("未收到昵称修改确认，请重新读卡核实")
                }
                if code != 0 {
                    throw EUICCError.es10Error("修改昵称失败，状态码 \(code)")
                }
            }
            _ = await performReadCard(slotName: slotName, appendLogs: true)
        } catch {
            if connectedSlotName == slotName { profilesStale = true }
            lastError = error.localizedDescription
            statusMessage = error.localizedDescription
        }
    }

    // MARK: - ES10b + ES9+ Profile Download

    func resetDownloadState() {
        downloadLogs = []
        downloadError = nil
        downloadSuccess = false
        downloadRefreshError = nil
        installedOn = nil
    }

    func retryDownloadRefresh() async {
        guard let target = installedOn, !hasActiveCardOperation,
              !ProfilePatrolScheduler.shared.isPatrolling else { return }
        guard euiccInfo.eid == target.eid, connectedSlotName == target.slot else {
            downloadRefreshError = "请先重新连接原 eUICC 并读取卡片。"
            return
        }
        isBusy = true
        defer { isBusy = false }
        await refreshAfterInstall(target)
    }

    private func refreshAfterInstall(_ target: DownloadTarget) async {
        let read = await performReadCard(slotName: target.slot, appendLogs: true)
        guard read.succeeded, downloadTarget?.eid == target.eid, connectedSlotName == target.slot else {
            downloadRefreshError = read.error ?? "无法确认原 eUICC 的 Profile 列表"
            return
        }
        downloadRefreshError = nil
        await performRefreshNotifications(slotName: target.slot, eid: target.eid, updateLastError: false)
    }

    private func checkDownloadTarget(_ target: DownloadTarget, card: TKSmartCard, logs: inout [String]) async throws {
        guard downloadTarget == target else { throw EUICCError.downloadFailed("写入目标已变化，请重新确认") }
        let cmd = BERTLV.encode(tag: 0xBF3E, value: BERTLV.encode(tag: 0x5C, value: Data([0x5A])))
        let response = try await Self.sendES10(card: card, payload: cmd, label: "Verify EID", logs: &logs)
        let eid = BERTLV.parse(response).first(where: { $0.tag == 0xBF3E })?.deepFirst(tag: 0x5A)?.value
        guard downloadTarget == target, eid.map(EUICCHelper.decodeHex) == target.eid else {
            throw EUICCError.downloadFailed("实体卡与确认的 EID 不一致，请重新读卡")
        }
    }

    func downloadProfile(lpa: LPAActivationCode, confirmationCode: String? = nil, target: DownloadTarget) async {
        guard !hasActiveCardOperation, !ProfilePatrolScheduler.shared.isPatrolling else {
            if !isDownloading {
                downloadError = ProfilePatrolScheduler.shared.isPatrolling
                    ? "多卡巡检正在进行中，请先停止巡检后再写入 eSIM。"
                    : "读卡器正忙，请稍候再试。"
            }
            return
        }
        guard downloadTarget == target else {
            downloadError = "目标 eUICC 不再可用，请重新连接并确认卡槽和 EID。"
            return
        }
        let slotName = target.slot
        let trimmedConfirmationCode = (confirmationCode ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if lpa.confirmationCodeRequired && trimmedConfirmationCode.isEmpty {
            downloadError = EUICCError.confirmationCodeRequired.localizedDescription
            return
        }

        isBusy = true
        isDownloading = true
        downloadError = nil
        downloadSuccess = false
        downloadRefreshError = nil
        installedOn = nil
        downloadLogs = []

        downloadStage = 0
        downloadStageLabel = "正在连接读卡器"
        func appendLog(_ line: String) {
            if line.dropFirst().hasPrefix("/7 "), let step = line.first?.wholeNumberValue {
                self.downloadStage = step
                self.downloadStageLabel = String(line.dropFirst(4))
            }
            let f = DateFormatter()
            f.dateFormat = "HH:mm:ss"
            let stamped = "[\(f.string(from: Date()))] \(line)"
            self.downloadLogs.append(stamped)
            self.debugLogs.append("[DL] \(stamped)")
        }

        es9Client.setLogHandler { [weak self] msg in
            Task { @MainActor [weak self] in
                self?.downloadLogs.append(msg)
                self?.debugLogs.append("[DL] \(msg)")
            }
        }

        var activeCard: TKSmartCard?
        var sessionActive = false
        var lockAcquired = false
        var activeTxId: String?
        var activeTxBytes: Data?
        var bppInstalled = false
        var cancelReason: UInt8 = 127 // undefinedReason by default (SGP.22 §5.7.17)
        defer {
            es9Client.setLogHandler(nil)
            if sessionActive {
                activeCard?.endSession()
                sessionActive = false
            }
            if lockAcquired {
                releaseCardSessionLock()
                lockAcquired = false
            }
            self.isDownloading = false
            self.isBusy = false
        }

        do {
            await acquireCardSessionLock()
            lockAcquired = true
            appendLog("目标 SM-DP+: \(lpa.smdpAddress)")
            let slot: TKSmartCardSlot = try await withCheckedThrowingContinuation { cont in
                guard let manager = slotManager ?? TKSmartCardSlotManager.default else {
                    cont.resume(throwing: EUICCError.noEntitlement)
                    return
                }
                manager.getSlot(withName: slotName) { s in
                    if let s { cont.resume(returning: s) }
                    else { cont.resume(throwing: EUICCError.slotUnavailable) }
                }
            }
            guard let card = slot.makeSmartCard() else {
                throw EUICCError.noCardInserted
            }
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                card.beginSession { ok, err in
                    if ok { cont.resume() }
                    else { cont.resume(throwing: EUICCError.sessionFailed(err?.localizedDescription ?? "未知错误")) }
                }
            }
            activeCard = card
            sessionActive = true

            var stepLogs: [String] = []

            // 1. Select ISD-R (P2=00 with P2=04 fallback for FCP-only chips)
            try await Self.selectISDR(card: card)
            try await checkDownloadTarget(target, card: card, logs: &stepLogs)

            // 2. GetEUICCChallenge (BF2E 00)
            appendLog("1/7 获取 eUICC Challenge…")
            let chalResp = try await Self.sendES10(card: card, payload: BERTLV.encode(tag: 0xBF2E, value: Data()), label: "Challenge", logs: &stepLogs)
            guard let challenge = BERTLV.parse(chalResp).first(where: { $0.tag == 0xBF2E })?.first(tag: 0x80)?.value else {
                throw EUICCError.downloadFailed("无法解析 eUICCChallenge")
            }

            // 3. GetEUICCInfo1 (BF20 00)
            appendLog("2/7 获取 eUICCInfo1…")
            let info1Resp = try await Self.sendES10(card: card, payload: BERTLV.encode(tag: 0xBF20, value: Data()), label: "Info1", logs: &stepLogs)
            guard !info1Resp.isEmpty else {
                throw EUICCError.downloadFailed("eUICCInfo1 返回为空")
            }
            let supportedCIs: [Data] = BERTLV.parse(info1Resp)
                .first(where: { $0.tag == 0xBF20 })?
                .first(tag: 0xA9)?
                .all(tag: 0x04)
                .map(\.value) ?? []
            if !supportedCIs.isEmpty {
                appendLog("   芯片支持 \(supportedCIs.count) 个 CI 根证书")
            }

            // 4. ES9+ initiateAuthentication
            appendLog("3/7 连接 SM-DP+ initiateAuthentication…")
            let initAuth = try await es9Client.initiateAuthentication(
                smdpHost: lpa.smdpAddress,
                euiccChallenge: challenge,
                euiccInfo1: info1Resp
            )
            activeTxId = initAuth.transactionId
            activeTxBytes = Self.hexToData(initAuth.transactionId)
            appendLog("   txId: \(initAuth.transactionId)")

            // Pre-check CI root certificate compatibility before invoking AuthenticateServer
            let wantedCI = BERTLV.parse(initAuth.euiccCiPKIdToBeUsed).first?.value ?? initAuth.euiccCiPKIdToBeUsed
            if !supportedCIs.isEmpty && !wantedCI.isEmpty && !supportedCIs.contains(wantedCI) {
                let wantedHex = Self.hexPreview(wantedCI, maxBytes: 8)
                let availHex = supportedCIs.prefix(3).map { Self.hexPreview($0, maxBytes: 4) }.joined(separator: ", ")
                appendLog("⚠️ CI 根证书不匹配：SM-DP+ 要求 \(wantedHex)，芯片仅有 [\(availHex)]")
                throw EUICCError.downloadFailed("当前 eSIM 芯片不含该运营商 SM-DP+ 要求的 CI 根证书（\(wantedHex)），可能为测试/非标准证书，无法写入此实体卡")
            }

            // 5. ES10b AuthenticateServer (BF38)
            appendLog("4/7 卡片认证 AuthenticateServer…")
            let tac = Data([0x35, 0x20, 0x82, 0x10]) // Standard generic 8-digit TAC in BCD
            let deviceInfo = BERTLV.encode(
                tag: 0xA1,
                children: [
                    BERTLV.encode(tag: 0x80, value: tac),
                    BERTLV.encode(tag: 0xA1, value: Data())
                ]
            )
            let ctxParams1 = BERTLV.encode(
                tag: 0xA0,
                children: [
                    BERTLV.encode(tag: 0x80, value: Data(lpa.matchingID.utf8)),
                    deviceInfo
                ]
            )
            let authServerCmd = BERTLV.encode(
                tag: 0xBF38,
                children: [
                    initAuth.serverSigned1,
                    initAuth.serverSignature1,
                    initAuth.euiccCiPKIdToBeUsed,
                    initAuth.serverCertificate,
                    ctxParams1
                ]
            )
            let authServerResp = try await Self.sendES10(card: card, payload: authServerCmd, label: "AuthSrv", logs: &stepLogs)
            for l in stepLogs.suffix(8) { appendLog("   \(l)") }
            appendLog("   AuthSrv head: \(Self.hexPreview(authServerResp, maxBytes: 24))")
            appendLog("   AuthSrv tail: \(authServerResp.suffix(8).map { String(format: "%02X", $0) }.joined(separator: " "))")
            let authRespNodes = BERTLV.parse(authServerResp)
            appendLog("   AuthSrv root tags: \(authRespNodes.map { String(format: "0x%X(%dB)", $0.tag, $0.value.count) }.joined(separator: ", "))")
            if let errNode = authRespNodes.first(where: { $0.tag == 0xBF38 })?.first(tag: 0xA1) {
                throw EUICCError.downloadFailed("AuthenticateServer 失败：\(Self.hexPreview(errNode.value))")
            }

            // 6. ES9+ authenticateClient
            appendLog("5/7 SM-DP+ authenticateClient…")
            let authClient = try await es9Client.authenticateClient(
                smdpHost: lpa.smdpAddress,
                transactionId: initAuth.transactionId,
                authenticateServerResponse: authServerResp
            )

            // Parse smdpSigned2 for transactionId & ccRequiredFlag (GSMA SGP.22 §5.7.15 Universal BOOLEAN 0x01, fallback 0x82)
            let smdpSigned2Nodes = BERTLV.parse(authClient.smdpSigned2)
            let signed2Root = smdpSigned2Nodes.first(where: { $0.tag == 0x30 }) ?? smdpSigned2Nodes.first
            let ccFlagByte = signed2Root?.first(tag: 0x01)?.value.first ?? signed2Root?.first(tag: 0x82)?.value.first ?? 0
            let ccRequired = ccFlagByte != 0
            let txBytes = signed2Root?.first(tag: 0x80)?.value ?? Self.hexToData(authClient.transactionId)
            activeTxId = authClient.transactionId
            activeTxBytes = txBytes

            var prepareChildren: [Data] = [
                authClient.smdpSigned2,
                authClient.smdpSignature2
            ]
            if ccRequired {
                let cc = (confirmationCode ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cc.isEmpty else {
                    cancelReason = 1 // postponed (user needs to enter confirmation code)
                    throw EUICCError.confirmationCodeRequired
                }
                let ccHash = Data(SHA256.hash(data: Data(cc.utf8)))
                var combined = Data()
                combined.append(ccHash)
                combined.append(txBytes)
                let finalHash = Data(SHA256.hash(data: combined))
                prepareChildren.append(BERTLV.encode(tag: 0x04, value: finalHash))
                appendLog("   已计算确认码哈希")
            }
            prepareChildren.append(authClient.smdpCertificate)

            // 7. ES10b PrepareDownload (BF21)
            appendLog("6/7 卡片准备下载 PrepareDownload…")
            let prepCmd = BERTLV.encode(tag: 0xBF21, children: prepareChildren)
            let prepResp = try await Self.sendES10(card: card, payload: prepCmd, label: "PrepDL", logs: &stepLogs)
            if let errNode = BERTLV.parse(prepResp).first(where: { $0.tag == 0xBF21 })?.first(tag: 0xA1) {
                throw EUICCError.downloadFailed("PrepareDownload 失败：\(Self.hexPreview(errNode.value))")
            }

            // 8. ES9+ getBoundProfilePackage
            appendLog("   从 SM-DP+ 拉取 Profile 数据包…")
            let bppResp = try await es9Client.getBoundProfilePackage(
                smdpHost: lpa.smdpAddress,
                transactionId: authClient.transactionId,
                prepareDownloadResponse: prepResp
            )
            appendLog("   BPP 大小: \(bppResp.boundProfilePackage.count) bytes")

            // 9. ES10b LoadBoundProfilePackage (BF36) streamed in SGP.22 §5.7.16 segments
            try await checkDownloadTarget(target, card: card, logs: &stepLogs)
            cancelReason = 5 // loadBppExecutionError if BPP streaming fails
            appendLog("7/7 写入 Profile 到 eSIM 芯片（请勿拔出读卡器）…")
            let loadResp = try await Self.streamBoundProfilePackage(
                card: card,
                bpp: bppResp.boundProfilePackage,
                appendLog: appendLog
            )

            // Inspect ProfileInstallationResult (BF37) -> ProfileInstallationResultData (BF27) -> finalResult (A2)
            let resNodes = BERTLV.parse(loadResp)
            let bf37 = resNodes.first(where: { $0.tag == 0xBF37 })
            let bf27 = bf37?.first(tag: 0xBF27) ?? bf37
            if let finalRes = bf27?.first(tag: 0xA2) {
                if finalRes.first(tag: 0xA0) != nil {
                    bppInstalled = true
                    appendLog("✅ 下载并写入成功！")
                } else if let errRes = finalRes.first(tag: 0xA1) {
                    throw EUICCError.downloadFailed("卡片安装报错：\(Self.hexPreview(errRes.value))")
                } else {
                    throw EUICCError.downloadFailed("卡片返回未知安装结果 (A2 len=\(finalRes.value.count))")
                }
            } else {
                throw EUICCError.downloadFailed("未收到卡片安装确认结果 (BF37, len=\(loadResp.count))")
            }

            self.debugLogs.append(contentsOf: stepLogs)
            // Release BOTH the TKSmartCard session AND cardSessionLock BEFORE calling performReadCard()
            // so we do not self-deadlock on acquireCardSessionLock().
            card.endSession()
            sessionActive = false
            if lockAcquired {
                releaseCardSessionLock()
                lockAcquired = false
            }
            // Keep isDownloading & isBusy true (cleaned up by defer) until post-install read & notification sync complete
            self.downloadStage = 8
            self.downloadStageLabel = "正在刷新列表与通知"
            self.downloadSuccess = true
            self.installedOn = target
            if downloadTarget == target {
                await refreshAfterInstall(target)
            } else {
                downloadRefreshError = "读卡器连接已变化，请重新连接原 eUICC 后读取。"
            }
            let pending = pendingNotificationCount
            if pending > 0, downloadRefreshError == nil {
                pendingNotificationPrompt = "下载写入成功，卡内有 \(pending) 条待发通知，建议发送给运营商同步状态"
            }
        } catch {
            appendLog("❌ \(error.localizedDescription)")
            // Best-effort SGP.22 ES10b CancelSession (BF41) + ES9+ cancelSession so strict SM-DP+ unlocks the QR code
            if sessionActive, let card = activeCard, let txId = activeTxId, let txBytes = activeTxBytes, !txBytes.isEmpty, !bppInstalled {
                appendLog("↺ 正在向 SM-DP+ 释放未完成的下载会话 (CancelSession)…")
                // SGP.22 §5.7.17: CancelSessionRequest ::= [65] { transactionId [0] OCTET STRING, reason [1] CancelSessionReason }
                let cancelReq = BERTLV.encode(
                    tag: 0xBF41,
                    children: [
                        BERTLV.encode(tag: 0x80, value: txBytes),
                        BERTLV.encode(tag: 0x81, value: Data([cancelReason]))
                    ]
                )
                var cancelLogs: [String] = []
                if let cancelResp = try? await Self.sendES10(card: card, payload: cancelReq, label: "CancelSession", logs: &cancelLogs),
                   let bf41 = BERTLV.parse(cancelResp).first(where: { $0.tag == 0xBF41 }),
                   bf41.first(tag: 0xA0) != nil {
                    let ok = await es9Client.cancelSession(smdpHost: lpa.smdpAddress, transactionId: txId, cancelSessionResponse: cancelResp)
                    if ok {
                        appendLog("   ✅ 已通知 SM-DP+ 取消会话，避免二维码锁死")
                    } else {
                        appendLog("   ⚠️ SM-DP+ cancelSession 通知未确认成功")
                    }
                } else {
                    appendLog("   ⚠️ 卡片未返回有效的 CancelSessionResponseOk (BF41->A0)")
                }
            }
            self.downloadError = error.localizedDescription
        }
    }

    /// Reads a raw BER-TLV element header at `offset` without re-encoding bytes.
    private static func readRawTLV(in data: Data, at offset: Int) -> (tag: UInt32, headerEnd: Int, totalEnd: Int)? {
        let count = data.count
        let b = [UInt8](data)
        guard offset < count else { return nil }
        var i = offset
        var tag: UInt32 = UInt32(b[i])
        i += 1
        if (tag & 0x1F) == 0x1F {
            while i < count {
                let next = b[i]
                i += 1
                tag = (tag << 8) | UInt32(next)
                if (next & 0x80) == 0 { break }
            }
        }
        guard i < count else { return nil }
        let lenByte = b[i]
        i += 1
        let valueLen: Int
        if (lenByte & 0x80) == 0 {
            valueLen = Int(lenByte)
        } else {
            let numLenBytes = Int(lenByte & 0x7F)
            guard numLenBytes > 0, numLenBytes <= 4, i + numLenBytes <= count else { return nil }
            var l = 0
            for _ in 0..<numLenBytes {
                l = (l << 8) | Int(b[i])
                i += 1
            }
            valueLen = l
        }
        let headerEnd = i
        let totalEnd = headerEnd + valueLen
        guard totalEnd <= count else { return nil }
        return (tag, headerEnd, totalEnd)
    }

    /// Streams a BoundProfilePackage (BF36) into the eUICC in exact GSMA SGP.22 §5.7.16 segments
    /// so the chip never runs out of APDU/RAM buffer (fixes SW=6A84).
    private static func streamBoundProfilePackage(
        card: TKSmartCard,
        bpp: Data,
        appendLog: (String) -> Void
    ) async throws -> Data {
        guard let root = readRawTLV(in: bpp, at: 0), root.tag == 0xBF36 else {
            throw EUICCError.downloadFailed("BPP 根节点不是 BF36")
        }

        // Collect direct children of BF36 with exact byte ranges
        var children: [(tag: UInt32, start: Int, headerEnd: Int, end: Int)] = []
        var cursor = root.headerEnd
        while cursor < root.totalEnd {
            guard let child = readRawTLV(in: bpp, at: cursor) else { break }
            children.append((child.tag, cursor, child.headerEnd, child.totalEnd))
            cursor = child.totalEnd
        }

        guard let initSC = children.first(where: { $0.tag == 0xBF23 }) else {
            throw EUICCError.downloadFailed("BPP 缺少 InitialiseSecureChannel (BF23)")
        }
        appendLog("   [BPP] 顶层段: " + children.map { String(format: "0x%X(%dB)", $0.tag, $0.end - $0.start) }.joined(separator: ", "))

        var dummyLogs: [String] = []
        var lastResult = Data()

        func sendSegment(_ seg: Data, label: String) async throws -> Data {
            dummyLogs.removeAll()
            do {
                // Use pure Case 3 (no Le) on BPP STORE DATA segments, matching lpac euicc.c exactly.
                let r = try await sendES10(card: card, payload: seg, label: label, logs: &dummyLogs, forceCase3: true)
                if !r.isEmpty { lastResult = r }
                return r
            } catch {
                appendLog("   [BPP] \(label) 失败 (\(seg.count)B) head=\(hexPreview(seg, maxBytes: 12)): \(dummyLogs.joined(separator: " | "))")
                throw error
            }
        }

        // 1. BF36 header + BF23
        let seg1 = bpp.subdata(in: 0..<initSC.end)
        let r1 = try await sendSegment(seg1, label: "BPP-BF23")
        appendLog("   [BPP] 1/5 BF23 完成 (\(seg1.count)B, resp=\(r1.count)B)")
        if !r1.isEmpty && BERTLV.parse(r1).contains(where: { $0.tag == 0xBF37 }) {
            return r1
        }

        // 2. A0: firstSequenceOf87 (sent whole)
        if let a0 = children.first(where: { $0.tag == 0xA0 }) {
            let seg = bpp.subdata(in: a0.start..<a0.end)
            let r = try await sendSegment(seg, label: "BPP-A0")
            appendLog("   [BPP] 2/5 A0 完成 (\(seg.count)B, resp=\(r.count)B)")
            if !r.isEmpty && BERTLV.parse(r).contains(where: { $0.tag == 0xBF37 }) {
                return r
            }
        }

        // 3. A1: sequenceOf88 (header first, then each 88 element individually)
        if let a1 = children.first(where: { $0.tag == 0xA1 }) {
            let hdr = bpp.subdata(in: a1.start..<a1.headerEnd)
            _ = try await sendSegment(hdr, label: "BPP-A1h")
            var c = a1.headerEnd
            var count88 = 0
            while c < a1.end {
                guard let elem = readRawTLV(in: bpp, at: c) else { break }
                let seg = bpp.subdata(in: c..<elem.totalEnd)
                let r = try await sendSegment(seg, label: "BPP-88")
                count88 += 1
                if !r.isEmpty && BERTLV.parse(r).contains(where: { $0.tag == 0xBF37 }) {
                    return r
                }
                c = elem.totalEnd
            }
            appendLog("   [BPP] 3/5 A1 完成 (\(count88) 个 88 段)")
        }

        // 4. A2: secondSequenceOf87 (optional, sent whole)
        if let a2 = children.first(where: { $0.tag == 0xA2 }) {
            let seg = bpp.subdata(in: a2.start..<a2.end)
            let r = try await sendSegment(seg, label: "BPP-A2")
            appendLog("   [BPP] 4/5 A2 完成 (\(seg.count)B, resp=\(r.count)B)")
            if !r.isEmpty && BERTLV.parse(r).contains(where: { $0.tag == 0xBF37 }) {
                return r
            }
        }

        // 5. A3: sequenceOf86 (header first, then each 86 element individually)
        if let a3 = children.first(where: { $0.tag == 0xA3 }) {
            let hdr = bpp.subdata(in: a3.start..<a3.headerEnd)
            _ = try await sendSegment(hdr, label: "BPP-A3h")
            var c = a3.headerEnd
            var count86 = 0
            while c < a3.end {
                guard let elem = readRawTLV(in: bpp, at: c) else { break }
                let seg = bpp.subdata(in: c..<elem.totalEnd)
                let r = try await sendSegment(seg, label: "BPP-86")
                count86 += 1
                if !r.isEmpty {
                    appendLog("   [BPP] 5/5 A3 第 \(count86) 段返回 resp=\(r.count)B")
                    if BERTLV.parse(r).contains(where: { $0.tag == 0xBF37 }) {
                        return r
                    }
                }
                c = elem.totalEnd
            }
            appendLog("   [BPP] 5/5 A3 完成 (共 \(count86) 段)")
        }

        return lastResult
    }

    private static func hexToData(_ hex: String) -> Data {
        let cleaned = hex.replacingOccurrences(of: " ", with: "")
        var data = Data()
        var idx = cleaned.startIndex
        while idx < cleaned.endIndex {
            let next = cleaned.index(idx, offsetBy: 2, limitedBy: cleaned.endIndex) ?? cleaned.endIndex
            if let byte = UInt8(cleaned[idx..<next], radix: 16) {
                data.append(byte)
            }
            idx = next
        }
        return data
    }

    // MARK: - USIM EAP-AKA AUTHENTICATE APDU (00 88 00 81)

    func performUSIMAuthenticate(rand: Data, autn: Data) async throws -> USIMAuthResult {
        guard !isDownloading else {
            throw EUICCError.es10Error("当前正在写入 eSIM，暂不执行 USIM 鉴权以防冲突")
        }
        guard let slotName = connectedSlotName ?? slots.first?.name else {
            throw EUICCError.slotUnavailable
        }
        return try await withCardSession(slotName: slotName) { card, _ in
            let sel = try await Self.transmit(
                card: card, cla: 0x00, ins: 0xA4, p1: 0x04, p2: 0x04, data: Self.usimAID, le: nil
            )
            guard sel.sw == 0x9000 || (sel.sw & 0xFF00) == 0x6100 else {
                throw EUICCError.apduError(sel.sw)
            }

            var payload = Data([UInt8(rand.count)])
            payload.append(rand)
            payload.append(UInt8(autn.count))
            payload.append(autn)

            let resp = try await Self.transmit(
                card: card, cla: 0x00, ins: 0x88, p1: 0x00, p2: 0x81, data: payload, le: 0
            )
            guard resp.sw == 0x9000, let tag = resp.data.first else {
                throw EUICCError.apduError(resp.sw)
            }

            if tag == 0xDB {
                var idx = 1
                guard idx < resp.data.count else { throw EUICCError.es10Error("USIM AUTH 响应截断 (RES len)") }
                let resLen = Int(resp.data[idx]); idx += 1
                guard idx + resLen <= resp.data.count else { throw EUICCError.es10Error("USIM AUTH 响应截断 (RES)") }
                let res = resp.data.subdata(in: idx..<(idx + resLen)); idx += resLen
                guard idx < resp.data.count else { throw EUICCError.es10Error("USIM AUTH 响应截断 (CK len)") }
                let ckLen = Int(resp.data[idx]); idx += 1
                guard idx + ckLen <= resp.data.count else { throw EUICCError.es10Error("USIM AUTH 响应截断 (CK)") }
                let ck = resp.data.subdata(in: idx..<(idx + ckLen)); idx += ckLen
                guard idx < resp.data.count else { throw EUICCError.es10Error("USIM AUTH 响应截断 (IK len)") }
                let ikLen = Int(resp.data[idx]); idx += 1
                guard idx + ikLen <= resp.data.count else { throw EUICCError.es10Error("USIM AUTH 响应截断 (IK)") }
                let ik = resp.data.subdata(in: idx..<(idx + ikLen))
                return .success(res: res, ck: ck, ik: ik)
            } else if tag == 0xDC {
                guard resp.data.count >= 2 else { throw EUICCError.es10Error("USIM AUTH 响应截断 (AUTS len)") }
                let autsLen = Int(resp.data[1])
                guard 2 + autsLen <= resp.data.count else { throw EUICCError.es10Error("USIM AUTH 响应截断 (AUTS)") }
                let auts = resp.data.subdata(in: 2..<(2 + autsLen))
                return .syncFailure(auts: auts)
            } else {
                throw EUICCError.es10Error(String(format: "未知 USIM AUTH 标签 0x%02X", tag))
            }
        }
    }

    // MARK: - Session & APDU helpers (Async FIFO serializer prevents concurrent TKSmartCard.beginSession collisions)

    private var cardSessionActive = false
    private var cardSessionWaiters: [CheckedContinuation<Void, Never>] = []

    private func acquireCardSessionLock() async {
        if !cardSessionActive {
            cardSessionActive = true
            return
        }
        await withCheckedContinuation { cont in
            cardSessionWaiters.append(cont)
        }
    }

    private func releaseCardSessionLock() {
        if !cardSessionWaiters.isEmpty {
            let next = cardSessionWaiters.removeFirst()
            next.resume()
        } else {
            cardSessionActive = false
        }
    }

    private func withCardSession<T>(
        slotName: String,
        operation: @escaping (TKSmartCard, String?) async throws -> T
    ) async throws -> T {
        await acquireCardSessionLock()
        defer { releaseCardSessionLock() }

        guard let manager = slotManager ?? TKSmartCardSlotManager.default else {
            throw EUICCError.noEntitlement
        }

        let slot: TKSmartCardSlot = try await withCheckedThrowingContinuation { cont in
            manager.getSlot(withName: slotName) { s in
                if let s {
                    cont.resume(returning: s)
                } else {
                    cont.resume(throwing: EUICCError.slotUnavailable)
                }
            }
        }

        let atr = slot.atr.map { $0.bytes.map { String(format: "%02X", $0) }.joined(separator: " ") }
        guard let card = slot.makeSmartCard() else {
            throw EUICCError.noCardInserted
        }

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            card.beginSession { ok, err in
                if ok {
                    cont.resume()
                } else {
                    cont.resume(throwing: EUICCError.sessionFailed(err?.localizedDescription ?? "未知错误"))
                }
            }
        }

        defer { card.endSession() }
        return try await operation(card, atr)
    }

    private struct RawAPDUResponse {
        let data: Data
        let sw: UInt16
    }

    private static func transmit(
        card: TKSmartCard,
        cla: UInt8,
        ins: UInt8,
        p1: UInt8,
        p2: UInt8,
        data: Data?,
        le: Int?
    ) async throws -> RawAPDUResponse {
        card.cla = cla
        let first = try await sendSingle(card: card, ins: ins, p1: p1, p2: p2, data: data, le: le)
        var sw = first.sw
        var fullData = first.data

        // 6C XX: wrong Le -> retry immediately with exact Le
        if (sw & 0xFF00) == 0x6C00 {
            let exactLe = Int(sw & 0x00FF)
            let retry = try await sendSingle(card: card, ins: ins, p1: p1, p2: p2, data: data, le: exactLe == 0 ? 256 : exactLe)
            sw = retry.sw
            fullData = retry.data
        }

        // 61 XX: more response bytes available via GET RESPONSE (00 C0 00 00 XX)
        var safety = 0
        while (sw & 0xFF00) == 0x6100 && safety < 64 {
            safety += 1
            let avail = Int(sw & 0x00FF)
            card.cla = 0x00
            let next = try await sendSingle(card: card, ins: 0xC0, p1: 0x00, p2: 0x00, data: nil, le: avail == 0 ? 256 : avail)
            fullData.append(next.data)
            sw = next.sw
        }

        return RawAPDUResponse(data: fullData, sw: sw)
    }

    private static func sendSingle(
        card: TKSmartCard,
        ins: UInt8,
        p1: UInt8,
        p2: UInt8,
        data: Data?,
        le: Int?
    ) async throws -> RawAPDUResponse {
        try await withCheckedThrowingContinuation { cont in
            card.send(ins: ins, p1: p1, p2: p2, data: data, le: le) { respData, sw, err in
                if let err {
                    cont.resume(throwing: err)
                } else {
                    cont.resume(returning: RawAPDUResponse(data: respData ?? Data(), sw: sw))
                }
            }
        }
    }

    private static func sendES10(card: TKSmartCard, payload: Data) async throws -> Data {
        var dummyLogs: [String] = []
        return try await sendES10(card: card, payload: payload, label: "ES10", logs: &dummyLogs)
    }

    private static func sendES10(
        card: TKSmartCard,
        payload: Data,
        label: String,
        logs: inout [String],
        forceCase3: Bool = false
    ) async throws -> Data {
        let maxChunk = 120 // Matches lpac default es10x_mss for broad eUICC compatibility
        var offset = 0
        var seq: UInt8 = 0
        var response = Data()

        repeat {
            let end = min(offset + maxChunk, payload.count)
            let chunk = payload.subdata(in: offset..<end)
            let isLast = end >= payload.count
            let p1: UInt8 = isLast ? 0x91 : 0x11

            // Intermediate chunks (p1=0x11) must NOT carry Le (Case 3) per GSMA SGP.22;
            // only the final chunk (p1=0x91) requests response data unless forceCase3 is set (lpac BPP).
            var resp: RawAPDUResponse
            if isLast && !forceCase3 {
                do {
                    resp = try await transmit(
                        card: card, cla: 0x80, ins: 0xE2, p1: p1, p2: seq, data: chunk, le: 0
                    )
                    if resp.sw == 0x6700 || resp.sw == 0x6985 || resp.sw == 0x6A86 || resp.sw == 0x6E00 {
                        resp = try await transmit(
                            card: card, cla: 0x80, ins: 0xE2, p1: p1, p2: seq, data: chunk, le: nil
                        )
                    }
                } catch {
                    let msg = error.localizedDescription
                    if msg.contains("6700") || msg.contains("6985") || msg.contains("6a86") || msg.contains("6A86") || msg.contains("6E00") {
                        resp = try await transmit(
                            card: card, cla: 0x80, ins: 0xE2, p1: p1, p2: seq, data: chunk, le: nil
                        )
                    } else {
                        throw error
                    }
                }
            } else {
                do {
                    resp = try await transmit(
                        card: card, cla: 0x80, ins: 0xE2, p1: p1, p2: seq, data: chunk, le: nil
                    )
                } catch {
                    logs.append(String(format: "%@[%d] p1=%02X p2=%02X len=%d le=nil ERR=%@", label, seq, p1, seq, chunk.count, error.localizedDescription))
                    throw error
                }
            }
            logs.append(String(format: "%@[%d] p1=%02X p2=%02X len=%d: SW=%04X rlen=%d", label, seq, p1, seq, chunk.count, resp.sw, resp.data.count))
            response.append(resp.data)

            if resp.sw == 0x6310 {
                var moreSeq: UInt8 = 0
                var currentSW = resp.sw
                while currentSW == 0x6310 && moreSeq < 64 {
                    moreSeq &+= 1
                    let contResp = try await transmit(
                        card: card, cla: 0x80, ins: 0xE2, p1: 0x91, p2: moreSeq, data: nil, le: 0
                    )
                    response.append(contResp.data)
                    currentSW = contResp.sw
                }
                if currentSW != 0x9000 {
                    throw EUICCError.apduError(currentSW)
                }
            } else if resp.sw != 0x9000 {
                throw EUICCError.apduError(resp.sw)
            }

            offset = end
            seq &+= 1
        } while offset < payload.count

        return response
    }

    private static func hexPreview(_ data: Data, maxBytes: Int = 40) -> String {
        guard !data.isEmpty else { return "<empty>" }
        let slice = data.prefix(maxBytes)
        let hex = slice.map { String(format: "%02X", $0) }.joined(separator: " ")
        return data.count > maxBytes ? "\(hex) …" : hex
    }

    static func parseProfilesInfo(_ data: Data) throws -> [EUICCProfile] {
        guard let root = BERTLV.parseComplete(data), root.count == 1,
              let bf2d = root.first(where: { $0.tag == 0xBF2D }), bf2d.children.count == 1,
              let listNode = bf2d.first(tag: 0xA0),
              listNode.children.allSatisfy({ $0.tag == 0xE3 }) else {
            throw EUICCError.es10Error("无法解析 Profile 列表")
        }

        var result: [EUICCProfile] = []
        for entry in listNode.all(tag: 0xE3) {
            guard entry.all(tag: 0x5A).count == 1, entry.all(tag: 0x9F70).count == 1,
                  let iccidNode = entry.first(tag: 0x5A), (9...10).contains(iccidNode.value.count),
                  entry.first(tag: 0x9F70)?.value.count == 1,
                  let stateByte = entry.first(tag: 0x9F70)?.value.first, stateByte <= 1 else {
                throw EUICCError.es10Error("Profile 标识或启用状态不完整")
            }
            let iccidBytes = iccidNode.value
            let iccid = EUICCHelper.decodeICCID(iccidBytes)
            guard !iccid.isEmpty, !result.contains(where: { $0.iccid == iccid }) else {
                throw EUICCError.es10Error("Profile 标识无效或重复")
            }
            let nickname = entry.first(tag: 0x90).flatMap { String(data: $0.value, encoding: .utf8) } ?? ""
            let spn = entry.first(tag: 0x91).flatMap { String(data: $0.value, encoding: .utf8) } ?? ""
            let profileName = entry.first(tag: 0x92).flatMap { String(data: $0.value, encoding: .utf8) } ?? ""
            let profileClass = entry.first(tag: 0x95)?.value.first

            result.append(EUICCProfile(
                iccid: iccid,
                iccidBytes: iccidBytes,
                isEnabled: stateByte == 0x01,
                nickname: nickname,
                serviceProviderName: spn,
                profileName: profileName,
                profileClass: profileClass
            ))
        }
        return result
    }

    private static func readEFICCID(card: TKSmartCard) async throws -> String? {
        let mf = try await transmit(card: card, cla: 0x00, ins: 0xA4, p1: 0x00, p2: 0x0C, data: Data([0x3F, 0x00]), le: nil)
        guard mf.sw == 0x9000 else { return nil }
        let ef = try await transmit(card: card, cla: 0x00, ins: 0xA4, p1: 0x00, p2: 0x0C, data: Data([0x2F, 0xE2]), le: nil)
        guard ef.sw == 0x9000 else { return nil }
        let bin = try await transmit(card: card, cla: 0x00, ins: 0xB0, p1: 0x00, p2: 0x00, data: nil, le: 10)
        guard bin.sw == 0x9000, bin.data.count >= 9 else { return nil }
        return EUICCHelper.decodeICCID(bin.data)
    }

    private static func readUSIMIdentity(card: TKSmartCard) async throws -> USIMIdentity? {
        let sel = try await transmit(card: card, cla: 0x00, ins: 0xA4, p1: 0x04, p2: 0x04, data: Self.usimAID, le: nil)
        guard sel.sw == 0x9000 || (sel.sw & 0xFF00) == 0x6100 else { return nil }
        let imsiEF = try await transmit(card: card, cla: 0x00, ins: 0xA4, p1: 0x00, p2: 0x0C, data: Data([0x6F, 0x07]), le: nil)
        guard imsiEF.sw == 0x9000 else { return nil }
        let bin = try await transmit(card: card, cla: 0x00, ins: 0xB0, p1: 0x00, p2: 0x00, data: nil, le: 9)
        guard bin.sw == 0x9000, bin.data.count >= 5 else { return nil }

        let byteLen = min(Int(bin.data[0]), bin.data.count - 1)
        guard byteLen >= 4 else { return nil }

        // First digit is high nibble of byte 1; remaining digits are swapped nibbles of bytes 2...byteLen
        var digits = ""
        digits.append(String((bin.data[1] >> 4) & 0x0F))
        for i in 2...byteLen {
            let low = bin.data[i] & 0x0F
            let high = (bin.data[i] >> 4) & 0x0F
            if low <= 9 { digits.append(String(low)) }
            if high <= 9 { digits.append(String(high)) }
        }
        guard digits.count >= 6 else { return nil }
        let mcc = String(digits.prefix(3))
        let mncLen = await readMNCLength(card: card, mcc: mcc)
        let mnc = String(digits.dropFirst(3).prefix(mncLen))
        let smsc = (try? await readSMSC(card: card)) ?? ""
        return USIMIdentity(imsi: digits, mcc: mcc, mnc: mnc, smsc: smsc)
    }

    /// Reads MNC digit length (2 or 3) from USIM EF_AD (6FAD, byte 4 low nibble) per 3GPP TS 31.102 §4.2.18,
    /// falling back to known 3-digit MNC MCCs (North America / Caribbean / select LATAM).
    private static func readMNCLength(card: TKSmartCard, mcc: String) async -> Int {
        if let sel = try? await transmit(card: card, cla: 0x00, ins: 0xA4, p1: 0x00, p2: 0x0C, data: Data([0x6F, 0xAD]), le: nil),
           sel.sw == 0x9000 || (sel.sw & 0xFF00) == 0x6100,
           let bin = try? await transmit(card: card, cla: 0x00, ins: 0xB0, p1: 0x00, p2: 0x00, data: nil, le: 4),
           bin.sw == 0x9000, bin.data.count >= 4 {
            let len = Int(bin.data[3] & 0x0F)
            if len == 2 || len == 3 {
                return len
            }
        }
        return Self.threeDigitMNCMCCs.contains(mcc) ? 3 : 2
    }

    static let threeDigitMNCMCCs: Set<String> = [
        "302", // Canada
        "310", "311", "312", "313", "314", "315", "316", // United States
        "330", // Puerto Rico
        "334", // Mexico
        "338", // Jamaica
        "342", // Barbados
        "344", "346", "348", "350", "352", "354", "356", "358", "360", "364", "365", "366", // Caribbean
        "368", "370", "372", "374", "376",
        "722", // Argentina
        "732"  // Colombia
    ]

    /// Reads the default SMSC address from USIM EF_SMSP (6F42, record 1) per 3GPP TS 31.102 §4.2.28.
    private static func readSMSC(card: TKSmartCard) async throws -> String {
        let sel = try await transmit(card: card, cla: 0x00, ins: 0xA4, p1: 0x00, p2: 0x04, data: Data([0x6F, 0x42]), le: nil)
        guard sel.sw == 0x9000 || (sel.sw & 0xFF00) == 0x6100 else { return "" }

        // Try to parse record length from FCP tag 0x82 inside 0x62
        var recordLen = 0
        if sel.data.count >= 6 {
            let b = [UInt8](sel.data)
            var i = 0
            while i + 2 < b.count {
                if b[i] == 0x82 {
                    let l = Int(b[i + 1])
                    if l >= 4 && i + 2 + l <= b.count {
                        recordLen = (Int(b[i + 4]) << 8) | Int(b[i + 5])
                    }
                    break
                }
                i += 1
            }
        }
        let tryLens: [UInt8] = recordLen >= 28 && recordLen <= 255
            ? [UInt8(recordLen)]
            : [0x28, 0x20, 0x1C]

        var rec = Data()
        for le in tryLens {
            let r = try await transmit(card: card, cla: 0x00, ins: 0xB2, p1: 0x01, p2: 0x04, data: nil, le: Int(le))
            if r.sw == 0x9000, r.data.count >= 28 {
                rec = r.data
                break
            }
        }
        guard rec.count >= 28 else { return "" }

        let b = [UInt8](rec)
        let base = b.count - 28
        let paramIndicators = b[base]
        // Bit 2 (0x02) == 0 means TP-Service Centre Address is present
        guard (paramIndicators & 0x02) == 0 else { return "" }
        let scStart = base + 13
        guard scStart + 2 <= b.count else { return "" }
        let scLen = Int(b[scStart])
        guard scLen >= 2 && scLen <= 11 && scStart + 1 + scLen <= b.count else { return "" }
        let toa = b[scStart + 1]
        var num = ""
        for i in (scStart + 2)..<(scStart + 1 + scLen) {
            let low = b[i] & 0x0F
            let high = (b[i] >> 4) & 0x0F
            if low <= 9 { num.append(String(low)) }
            if high <= 9 { num.append(String(high)) }
        }
        guard !num.isEmpty else { return "" }
        let isIntl = ((toa >> 4) & 0x07) == 0x01
        return isIntl ? "+\(num)" : num
    }

    // MARK: - SGP.22 ES10b Notifications (BF28 / BF2B / BF30)

    private func loadNotificationsFromStorage() {
        guard let data = UserDefaults.standard.data(forKey: notificationsStorageKey),
              let decoded = try? JSONDecoder().decode([EUICCNotificationRecord].self, from: data) else {
            return
        }
        notifications = decoded.sorted { $0.seqNumber > $1.seqNumber }
    }

    private func saveNotificationsToStorage() {
        guard let encoded = try? JSONEncoder().encode(notifications) else { return }
        UserDefaults.standard.set(encoded, forKey: notificationsStorageKey)
    }

    /// Encodes a non-negative integer as ASN.1 BER/DER INTEGER content bytes (GSMA SGP.22 `seqNumber [0] INTEGER`).
    /// Prepends `0x00` whenever the MSB is set (`>= 128`) so the eUICC does not decode it as a negative two's-complement value.
    static func encodeASN1UnsignedInt(_ value: UInt64) -> Data {
        if value == 0 { return Data([0x00]) }
        var v = value
        var bytes: [UInt8] = []
        while v > 0 {
            bytes.append(UInt8(v & 0xFF))
            v >>= 8
        }
        bytes.reverse()
        if let first = bytes.first, (first & 0x80) != 0 {
            bytes.insert(0x00, at: 0)
        }
        return Data(bytes)
    }

    private static func selectISDR(card: TKSmartCard) async throws {
        var sel = try await Self.transmit(card: card, cla: 0x00, ins: 0xA4, p1: 0x04, p2: 0x00, data: Self.isdrAID, le: 0)
        if sel.sw != 0x9000 && (sel.sw & 0xFF00) != 0x6100 {
            sel = try await Self.transmit(card: card, cla: 0x00, ins: 0xA4, p1: 0x04, p2: 0x04, data: Self.isdrAID, le: 0)
        }
        if sel.sw != 0x9000 && (sel.sw & 0xFF00) != 0x6100 && sel.sw != 0x6A82 {
            let retry = try await Self.transmit(card: card, cla: 0x00, ins: 0xA4, p1: 0x04, p2: 0x04, data: Self.isdrAID, le: nil)
            if retry.sw == 0x9000 || (retry.sw & 0xFF00) == 0x6100 { sel = retry }
        }
        guard sel.sw == 0x9000 || (sel.sw & 0xFF00) == 0x6100 else {
            throw EUICCError.selectISDRFailed(sel.sw)
        }
    }

    func refreshNotifications() async {
        guard !hasActiveCardOperation, !ProfilePatrolScheduler.shared.isPatrolling else { return }
        guard let slotName = connectedSlotName, !euiccInfo.eid.isEmpty else { return }
        lastError = nil
        await performRefreshNotifications(slotName: slotName, eid: euiccInfo.eid, updateLastError: true)
    }

    private func performRefreshNotifications(slotName: String, eid: String, updateLastError: Bool) async {
        let gen = connectionGeneration
        isRefreshingNotifications = true
        defer { isRefreshingNotifications = false }

        do {
            let fetched: [EUICCNotificationRecord] = try await withCardSession(slotName: slotName) { card, _ in
                try await Self.selectISDR(card: card)
                let req = BERTLV.encode(tag: 0xBF28, value: Data())
                let resp = try await Self.sendES10(card: card, payload: req)
                let rootNodes = BERTLV.parse(resp)
                let listNode = rootNodes.first(where: { $0.tag == 0xBF28 })
                let metaContainer = listNode?.children.first(where: { $0.tag == 0xA0 }) ?? listNode
                var items: [EUICCNotificationRecord] = []
                for child in metaContainer?.children ?? [] where child.tag == 0xBF2F {
                    var seq: UInt64?
                    var op: EUICCNotificationOperation = .other
                    var addr = ""
                    var iccid = ""
                    for field in child.children {
                        switch field.tag {
                        case 0x80: seq = BERTLV.parseUnsignedInt(field.value)
                        case 0x81: op = EUICCNotificationOperation.from(bitString: field.value)
                        case 0x0C: addr = String(data: field.value, encoding: .utf8) ?? ""
                        case 0x5A: iccid = EUICCHelper.decodeICCID(field.value)
                        default: break
                        }
                    }
                    if let seq {
                        items.append(EUICCNotificationRecord(
                            eid: eid,
                            seqNumber: seq,
                            operation: op,
                            address: addr,
                            iccid: iccid,
                            status: .pending,
                            lastError: nil,
                            timestamp: Date(),
                            isOnCard: true
                        ))
                    }
                }
                return items
            }

            guard gen == connectionGeneration, connectedSlotName == slotName, euiccInfo.eid == eid else { return }

            // Merge card notifications with local history (preserve sent/timestamp status)
            var merged = notifications
            let onCardIDs = Set(fetched.map(\.id))
            for idx in merged.indices where merged[idx].eid == eid && !onCardIDs.contains(merged[idx].id) {
                merged[idx].isOnCard = false
            }
            for item in fetched {
                if let idx = merged.firstIndex(where: { $0.id == item.id }) {
                    merged[idx].isOnCard = true
                    merged[idx].operation = item.operation
                    if !item.address.isEmpty { merged[idx].address = item.address }
                    if !item.iccid.isEmpty { merged[idx].iccid = item.iccid }
                } else {
                    merged.append(item)
                }
            }
            let currentEID = euiccInfo.eid
            notifications = merged.sorted { a, b in
                let aCur = !currentEID.isEmpty && a.eid == currentEID
                let bCur = !currentEID.isEmpty && b.eid == currentEID
                if aCur != bCur { return aCur }
                if a.eid == b.eid && a.seqNumber != b.seqNumber { return a.seqNumber > b.seqNumber }
                if a.timestamp != b.timestamp { return a.timestamp > b.timestamp }
                return a.seqNumber > b.seqNumber
            }
            saveNotificationsToStorage()
            debugLogs.append("通知记录刷新完成：卡内 \(fetched.count) 条，本地共 \(notifications.count) 条")
        } catch {
            if updateLastError && gen == connectionGeneration {
                lastError = "读取通知记录失败：\(error.localizedDescription)"
            }
            debugLogs.append("❌ 读取通知记录失败：\(error.localizedDescription)")
        }
    }

    func clearDebugLogs() {
        debugLogs = []
    }

    private func appendDebugLog(_ line: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        debugLogs.append("[\(f.string(from: Date()))] \(line)")
    }

    func sendNotification(_ record: EUICCNotificationRecord, removeAfterSend: Bool = false) async {
        guard !hasActiveCardOperation, !ProfilePatrolScheduler.shared.isPatrolling else {
            lastError = "读卡器正忙，请稍候再试"
            return
        }
        lastError = nil
        _ = await performSendNotification(record, removeAfterSend: removeAfterSend, updateLastError: true)
    }

    private func performSendNotification(
        _ record: EUICCNotificationRecord,
        removeAfterSend: Bool,
        updateLastError: Bool
    ) async -> String? {
        guard let slotName = connectedSlotName else {
            let msg = "未连接读卡器"
            if updateLastError { lastError = msg }
            return msg
        }
        guard !euiccInfo.eid.isEmpty, record.eid == euiccInfo.eid else {
            let msg = "该通知属于另一张 eSIM 芯片（EID 不匹配），请先切回对应读卡器/芯片后再发送"
            if updateLastError { lastError = msg }
            return msg
        }
        guard !record.address.isEmpty else {
            let msg = "通知缺少 SM-DP+ 地址"
            if updateLastError { lastError = msg }
            return msg
        }
        activeNotificationID = record.id
        defer {
            es9Client.setLogHandler(nil)
            activeNotificationID = nil
        }

        es9Client.setLogHandler { [weak self] msg in
            Task { @MainActor [weak self] in
                self?.appendDebugLog(msg)
            }
        }
        appendDebugLog("开始发送通知 #\(record.seqNumber) (\(record.operation.rawValue)) → \(record.address)")

        do {
            let (pendingTLV, modeUsed): (Data, String) = try await withCardSession(slotName: slotName) { card, _ in
                try await Self.selectISDR(card: card)
                let search = BERTLV.encode(tag: 0xA0, children: [
                    BERTLV.encode(tag: 0x80, value: Self.encodeASN1UnsignedInt(record.seqNumber))
                ])
                let reqBySeq = BERTLV.encode(tag: 0xBF2B, children: [search])
                let resp = try await Self.sendES10(card: card, payload: reqBySeq)
                let nodes = BERTLV.parse(resp)
                if let root = nodes.first(where: { $0.tag == 0xBF2B }),
                   let listNode = root.children.first(where: { $0.tag == 0xA0 }),
                   let notifNode = listNode.children.first {
                    return (BERTLV.encode(tag: notifNode.tag, value: notifNode.value), "BF2B(bySeq)")
                }

                // Fallback: fetch all pending notifications via BF2B 00 and locate matching seqNumber
                let reqAll = BERTLV.encode(tag: 0xBF2B, value: Data())
                let respAll = try await Self.sendES10(card: card, payload: reqAll)
                let allNodes = BERTLV.parse(respAll)
                if let rootAll = allNodes.first(where: { $0.tag == 0xBF2B }),
                   let listAll = rootAll.children.first(where: { $0.tag == 0xA0 }) {
                    for notifNode in listAll.children {
                        let seqNode = notifNode.deepFirst(tag: 0xBF2F)?.first(tag: 0x80) ?? notifNode.deepFirst(tag: 0x80)
                        if let seqNode,
                           BERTLV.parseUnsignedInt(seqNode.value) == record.seqNumber {
                            return (BERTLV.encode(tag: notifNode.tag, value: notifNode.value), "BF2B(all)")
                        }
                    }
                }

                if let root = nodes.first(where: { $0.tag == 0xBF2B }),
                   let errNode = root.children.first(where: { $0.tag == 0x81 }) {
                    let code = errNode.value.first ?? 0
                    throw EUICCError.es10Error("卡内取不出完整内容 (错误码 \(code))")
                }
                throw EUICCError.es10Error("卡内未找到通知 #\(record.seqNumber)")
            }

            appendDebugLog("已取出通知 #\(record.seqNumber) 载荷 \(pendingTLV.count)B（\(modeUsed)）")
            try await es9Client.handleNotification(smdpHost: record.address, pendingNotification: pendingTLV) { [weak self] msg in
                Task { @MainActor [weak self] in
                    self?.appendDebugLog(msg)
                }
            }
            if let idx = notifications.firstIndex(where: { $0.id == record.id }) {
                notifications[idx].status = .sent
                notifications[idx].lastError = nil
                saveNotificationsToStorage()
            }
            appendDebugLog("✅ 通知 #\(record.seqNumber) (\(record.operation.rawValue)) 已发给 \(record.address)")
            if removeAfterSend, let updatedRec = notifications.first(where: { $0.id == record.id }) {
                let rmRes = await performRemoveNotification(updatedRec, forceLocalOnly: false, updateLastError: updateLastError)
                if !rmRes.removed {
                    return rmRes.error
                }
            }
            return nil
        } catch {
            if let idx = notifications.firstIndex(where: { $0.id == record.id }) {
                let msg = error.localizedDescription
                notifications[idx].status = msg.contains("取不出") ? .unretrievable : .failed
                notifications[idx].lastError = msg
                saveNotificationsToStorage()
            }
            let fullMsg = "发送通知 #\(record.seqNumber) 失败：\(error.localizedDescription)"
            if updateLastError { lastError = fullMsg }
            appendDebugLog("❌ \(fullMsg)")
            return fullMsg
        }
    }

    @discardableResult
    func removeNotification(_ record: EUICCNotificationRecord, forceLocalOnly: Bool = false) async -> (removed: Bool, error: String?) {
        guard !hasActiveCardOperation, !ProfilePatrolScheduler.shared.isPatrolling else {
            let msg = "读卡器正忙，请稍候再试"
            lastError = msg
            return (false, msg)
        }
        lastError = nil
        return await performRemoveNotification(record, forceLocalOnly: forceLocalOnly, updateLastError: true)
    }

    private func performRemoveNotification(
        _ record: EUICCNotificationRecord,
        forceLocalOnly: Bool,
        updateLastError: Bool
    ) async -> (removed: Bool, error: String?) {
        let prevActiveID = activeNotificationID
        activeNotificationID = record.id
        defer { activeNotificationID = prevActiveID }

        if !forceLocalOnly && record.isOnCard {
            let chipMissingOrMismatch = connectedSlotName == nil ||
                euiccInfo.eid.isEmpty ||
                (!record.eid.isEmpty && record.eid != euiccInfo.eid)
            if chipMissingOrMismatch {
                let msg = "当前未连接对应 eUICC 芯片，无法从卡内删除该通知"
                if updateLastError { lastError = msg }
                if let idx = notifications.firstIndex(where: { $0.id == record.id }) {
                    notifications[idx].lastError = msg
                    saveNotificationsToStorage()
                }
                debugLogs.append("⚠️ \(msg) (#\(record.seqNumber))")
                return (false, msg)
            }
            guard let slotName = connectedSlotName else {
                let msg = "当前未连接对应 eUICC 芯片，无法从卡内删除该通知"
                if updateLastError { lastError = msg }
                return (false, msg)
            }
            do {
                let resp = try await withCardSession(slotName: slotName) { card, _ in
                    try await Self.selectISDR(card: card)
                    let req = BERTLV.encode(tag: 0xBF30, children: [
                        BERTLV.encode(tag: 0x80, value: Self.encodeASN1UnsignedInt(record.seqNumber))
                    ])
                    return try await Self.sendES10(card: card, payload: req)
                }
                let rc = BERTLV.parse(resp).first(where: { $0.tag == 0xBF30 })?.first(tag: 0x80)?.value.first
                if let rc, rc != 0 && rc != 1 {
                    let msg = "卡内删除通知 #\(record.seqNumber) 被拒绝 (rc=\(rc))"
                    if updateLastError { lastError = msg }
                    if let idx = notifications.firstIndex(where: { $0.id == record.id }) {
                        notifications[idx].lastError = msg
                        saveNotificationsToStorage()
                    }
                    debugLogs.append("⚠️ \(msg)")
                    return (false, msg)
                }
                debugLogs.append("已从卡内删除通知 #\(record.seqNumber)")
            } catch {
                let msg = "从卡内删除通知 #\(record.seqNumber) 失败：\(error.localizedDescription)"
                if updateLastError { lastError = msg }
                if let idx = notifications.firstIndex(where: { $0.id == record.id }) {
                    notifications[idx].lastError = msg
                    saveNotificationsToStorage()
                }
                debugLogs.append("⚠️ \(msg)")
                return (false, msg)
            }
        } else if forceLocalOnly {
            debugLogs.append("ℹ️ 仅从本机移除通知 #\(record.seqNumber)")
        }
        notifications.removeAll { $0.id == record.id }
        saveNotificationsToStorage()
        return (true, nil)
    }

    /// Removes multiple notifications efficiently inside a single smartcard session (one SELECT ISD-R + sequential BF30 APDUs).
    @discardableResult
    func removeNotifications(_ records: [EUICCNotificationRecord], forceLocalOnly: Bool = false) async -> (removedCount: Int, failedCount: Int, error: String?) {
        guard !records.isEmpty else { return (0, 0, nil) }
        guard !hasActiveCardOperation, !ProfilePatrolScheduler.shared.isPatrolling else {
            let msg = "读卡器正忙，请稍候再试"
            lastError = msg
            return (0, records.count, msg)
        }
        lastError = nil
        isBatchRemovingNotifications = true
        defer { isBatchRemovingNotifications = false }

        let currentEID = euiccInfo.eid
        var onCardTargets: [EUICCNotificationRecord] = []
        var localOnlyIDs = Set<String>()
        var failedErrors: [String: String] = [:]
        var lastErrMsg: String?

        for rec in records {
            if forceLocalOnly || !rec.isOnCard {
                localOnlyIDs.insert(rec.id)
            } else {
                let chipMissingOrMismatch = connectedSlotName == nil ||
                    currentEID.isEmpty ||
                    (!rec.eid.isEmpty && rec.eid != currentEID)
                if chipMissingOrMismatch {
                    let msg = "当前未连接对应 eUICC 芯片，无法从卡内删除该通知"
                    failedErrors[rec.id] = msg
                    lastErrMsg = msg
                } else {
                    onCardTargets.append(rec)
                }
            }
        }

        var removedIDs = localOnlyIDs

        if !onCardTargets.isEmpty, let slotName = connectedSlotName {
            do {
                let batchResults: [(id: String, seq: UInt64, ok: Bool, error: String?)] = try await withCardSession(slotName: slotName) { card, _ in
                    try await Self.selectISDR(card: card)
                    var results: [(id: String, seq: UInt64, ok: Bool, error: String?)] = []
                    for rec in onCardTargets {
                        do {
                            let req = BERTLV.encode(tag: 0xBF30, children: [
                                BERTLV.encode(tag: 0x80, value: Self.encodeASN1UnsignedInt(rec.seqNumber))
                            ])
                            let resp = try await Self.sendES10(card: card, payload: req)
                            let rc = BERTLV.parse(resp).first(where: { $0.tag == 0xBF30 })?.first(tag: 0x80)?.value.first
                            if let rc, rc != 0 && rc != 1 {
                                results.append((rec.id, rec.seqNumber, false, "卡内删除 #\(rec.seqNumber) 被拒绝 (rc=\(rc))"))
                            } else {
                                results.append((rec.id, rec.seqNumber, true, nil))
                            }
                        } catch {
                            results.append((rec.id, rec.seqNumber, false, "卡内删除 #\(rec.seqNumber) 失败：\(error.localizedDescription)"))
                        }
                    }
                    return results
                }
                for item in batchResults {
                    if item.ok {
                        removedIDs.insert(item.id)
                    } else if let err = item.error {
                        failedErrors[item.id] = err
                        lastErrMsg = err
                    }
                }
            } catch {
                let msg = "批量清理卡内通知失败：\(error.localizedDescription)"
                lastErrMsg = msg
                for rec in onCardTargets {
                    failedErrors[rec.id] = msg
                }
            }
        }

        if !removedIDs.isEmpty {
            notifications.removeAll { removedIDs.contains($0.id) }
        }
        if !failedErrors.isEmpty {
            for idx in notifications.indices {
                if let err = failedErrors[notifications[idx].id] {
                    notifications[idx].lastError = err
                }
            }
        }
        saveNotificationsToStorage()

        if let lastErrMsg {
            lastError = lastErrMsg
            debugLogs.append("⚠️ 批量清理通知：成功 \(removedIDs.count) 条，失败 \(failedErrors.count) 条（\(lastErrMsg)）")
        } else {
            debugLogs.append("🧹 已批量清理 \(removedIDs.count) 条通知记录")
        }
        return (removedIDs.count, failedErrors.count, lastErrMsg)
    }

    /// Sequentially sends each eligible notification on the current chip to SM-DP+ and optionally removes it from the card upon success.
    @discardableResult
    func sendNotificationsBatch(_ records: [EUICCNotificationRecord], removeAfterSend: Bool = true) async -> (succeeded: Int, failed: Int, error: String?) {
        guard !hasActiveCardOperation, !ProfilePatrolScheduler.shared.isPatrolling else {
            let msg = "读卡器正忙，请稍候再试"
            lastError = msg
            return (0, records.count, msg)
        }
        let currentEID = euiccInfo.eid
        let eligible = records.filter {
            !currentEID.isEmpty && $0.eid == currentEID && $0.isOnCard && $0.status != .sent && !$0.address.isEmpty
        }
        guard !eligible.isEmpty else { return (0, 0, nil) }

        lastError = nil
        isBatchRemovingNotifications = true
        defer { isBatchRemovingNotifications = false }

        var okCount = 0
        var failCount = 0
        var lastErr: String?
        for rec in eligible {
            let stepErr = await performSendNotification(rec, removeAfterSend: removeAfterSend, updateLastError: false)
            let remaining = notifications.first(where: { $0.id == rec.id })
            if removeAfterSend {
                if remaining == nil {
                    okCount += 1
                } else {
                    failCount += 1
                    lastErr = stepErr ?? remaining?.lastError ?? lastErr ?? "上报或删除 #\(rec.seqNumber) 失败"
                }
            } else {
                if remaining?.status == .sent {
                    okCount += 1
                } else {
                    failCount += 1
                    lastErr = stepErr ?? remaining?.lastError ?? lastErr ?? "上报 #\(rec.seqNumber) 失败"
                }
            }
        }
        if let lastErr {
            lastError = lastErr
        }
        return (okCount, failCount, lastErr)
    }

    // MARK: - eUICC Advanced Toolbox (Info2 / EF_SMS / APDU Console)

    struct EUICCInfo2Report: Equatable {
        let atr: String
        let profileVersion: String
        let svn: String
        let firmwareVersion: String
        let freeNonVolatileBytes: Int?
        let freeVolatileBytes: Int?
        let ciPKIDsForSigning: [String]
        let ciPKIDsForVerification: [String]
        let rawHex: String
    }

    struct StoredSIMSMSItem: Identifiable, Equatable {
        let id: Int
        let statusByte: UInt8
        let sender: String
        let text: String
    }

    struct APDUConsoleResult: Identifiable, Equatable {
        let id = UUID()
        let timestamp = Date()
        let commandHex: String
        let responseHex: String
        let swHex: String
        let swMeaning: String
        let isSuccess: Bool
    }

    func readEUICCInfo2() async throws -> EUICCInfo2Report {
        guard let slotName = connectedSlotName else {
            throw EUICCError.slotUnavailable
        }
        guard !hasActiveCardOperation, !ProfilePatrolScheduler.shared.isPatrolling else {
            throw EUICCError.es10Error("读卡器正忙，请稍候再试")
        }
        isBusy = true
        defer { isBusy = false }
        return try await withCardSession(slotName: slotName) { card, atr in
            try await Self.selectISDR(card: card)
            let req = Data([0xBF, 0x22, 0x00]) // ES10b GetEUICCInfo2
            let resp = try await Self.sendES10(card: card, payload: req)
            let nodes = BERTLV.parse(resp)
            let root = nodes.first(where: { $0.tag == 0xBF22 }) ?? nodes.first

            func versionStr(_ data: Data?) -> String {
                guard let d = data, !d.isEmpty else { return "—" }
                return d.map { String($0) }.joined(separator: ".")
            }
            func hexStr(_ data: Data) -> String {
                data.map { String(format: "%02X", $0) }.joined()
            }
            func parseUInt(_ data: Data) -> Int {
                var val = 0
                for b in data { val = (val << 8) | Int(b) }
                return val
            }

            let profileVer = versionStr(root?.first(tag: 0x81)?.value)
            let svn = versionStr(root?.first(tag: 0x82)?.value)
            let fwVer = versionStr(root?.first(tag: 0x83)?.value)

            var freeNV: Int? = nil
            var freeRAM: Int? = nil
            if let extNode = root?.first(tag: 0x84) {
                let inner = BERTLV.parse(extNode.value)
                if let nv = inner.first(where: { $0.tag == 0x82 }) {
                    freeNV = parseUInt(nv.value)
                }
                if let ram = inner.first(where: { $0.tag == 0x83 }) {
                    freeRAM = parseUInt(ram.value)
                }
            }

            let signCIs = (root?.first(tag: 0xAA)?.children ?? []).map { hexStr($0.value) }
            let verifyCIs = (root?.first(tag: 0xA9)?.children ?? []).map { hexStr($0.value) }

            return EUICCInfo2Report(
                atr: atr ?? "—",
                profileVersion: profileVer,
                svn: svn,
                firmwareVersion: fwVer,
                freeNonVolatileBytes: freeNV,
                freeVolatileBytes: freeRAM,
                ciPKIDsForSigning: signCIs,
                ciPKIDsForVerification: verifyCIs,
                rawHex: resp.map { String(format: "%02X", $0) }.joined(separator: " ")
            )
        }
    }

    func readCardStoredSMS() async throws -> [StoredSIMSMSItem] {
        guard let slotName = connectedSlotName else {
            throw EUICCError.slotUnavailable
        }
        guard !hasActiveCardOperation, !ProfilePatrolScheduler.shared.isPatrolling else {
            throw EUICCError.es10Error("读卡器正忙，请稍候再试")
        }
        isBusy = true
        defer { isBusy = false }
        return try await withCardSession(slotName: slotName) { card, _ in
            let selUSIM = try await Self.transmit(card: card, cla: 0x00, ins: 0xA4, p1: 0x04, p2: 0x04, data: Self.usimAID, le: nil)
            guard selUSIM.sw == 0x9000 || (selUSIM.sw & 0xFF00) == 0x6100 else {
                throw EUICCError.apduError(selUSIM.sw)
            }
            let selSMS = try await Self.transmit(card: card, cla: 0x00, ins: 0xA4, p1: 0x00, p2: 0x04, data: Data([0x6F, 0x3C]), le: nil)
            guard selSMS.sw == 0x9000 || (selSMS.sw & 0xFF00) == 0x6100 else {
                throw EUICCError.apduError(selSMS.sw)
            }

            var items: [StoredSIMSMSItem] = []
            for rec in 1...40 {
                let r = try await Self.transmit(card: card, cla: 0x00, ins: 0xB2, p1: UInt8(rec), p2: 0x04, data: nil, le: 176)
                if r.sw == 0x6A83 { break } // Record not found -> end of EF_SMS
                guard r.sw == 0x9000, r.data.count >= 4 else { continue }
                let status = r.data[0]
                // 3GPP TS 31.102 §4.2.25 EF_SMS status byte:
                // 0x01 = MT read, 0x03 = MT unread; 0x05/0x07 = MO (SMS-SUBMIT), 0x00 = free/deleted
                let statusLow = status & 0x07
                guard statusLow == 0x01 || statusLow == 0x03 else { continue }
                let smscLen = Int(r.data[1])
                let tpduStart = 2 + smscLen
                guard tpduStart < r.data.count else { continue }
                let tpdu = Data(r.data[tpduStart..<r.data.count])
                if let decoded = SMSPDU.decodeDeliver(tpdu: tpdu), !decoded.text.isEmpty {
                    items.append(StoredSIMSMSItem(
                        id: rec,
                        statusByte: status,
                        sender: decoded.sender,
                        text: decoded.text
                    ))
                }
            }
            return items
        }
    }

    func sendRawAPDUHex(_ rawHex: String) async throws -> APDUConsoleResult {
        guard let slotName = connectedSlotName else {
            throw EUICCError.slotUnavailable
        }
        guard !hasActiveCardOperation, !ProfilePatrolScheduler.shared.isPatrolling else {
            throw EUICCError.es10Error("读卡器正忙，请稍候再试")
        }
        let cleaned = rawHex
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .joined()
            .uppercased()
        guard cleaned.count >= 8, cleaned.count % 2 == 0 else {
            throw EUICCError.es10Error("APDU 需为至少 4 字节（8 位）的偶数长度十六进制字符串")
        }
        var bytes: [UInt8] = []
        var idx = cleaned.startIndex
        while idx < cleaned.endIndex {
            let next = cleaned.index(idx, offsetBy: 2)
            guard let b = UInt8(cleaned[idx..<next], radix: 16) else {
                throw EUICCError.es10Error("包含无效十六进制字符：\(cleaned[idx..<next])")
            }
            bytes.append(b)
            idx = next
        }

        let cla = bytes[0]
        let ins = bytes[1]
        let p1 = bytes[2]
        let p2 = bytes[3]
        var data: Data? = nil
        var le: Int? = nil
        if bytes.count == 5 {
            le = bytes[4] == 0 ? 256 : Int(bytes[4])
        } else if bytes.count > 5 {
            let lc = Int(bytes[4])
            guard 5 + lc <= bytes.count else {
                throw EUICCError.es10Error("Lc=\(lc) 超出实际数据长度 (\(bytes.count - 5)B)")
            }
            data = Data(bytes[5..<(5 + lc)])
            if 5 + lc < bytes.count {
                let rawLe = bytes[5 + lc]
                le = rawLe == 0 ? 256 : Int(rawLe)
            }
        }

        isBusy = true
        defer { isBusy = false }
        let resp = try await withCardSession(slotName: slotName) { card, _ in
            try await Self.transmit(card: card, cla: cla, ins: ins, p1: p1, p2: p2, data: data, le: le)
        }
        let cmdFormatted = bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
        let respFormatted = resp.data.map { String(format: "%02X", $0) }.joined(separator: " ")
        let swHex = String(format: "%04X", resp.sw)
        return APDUConsoleResult(
            commandHex: cmdFormatted,
            responseHex: respFormatted.isEmpty ? "(空)" : respFormatted,
            swHex: swHex,
            swMeaning: Self.describeSW(resp.sw),
            isSuccess: resp.sw == 0x9000 || (resp.sw & 0xFF00) == 0x6100
        )
    }

    static func describeSW(_ sw: UInt16) -> String {
        switch sw {
        case 0x9000: return "成功 (Normal Processing)"
        case 0x6700: return "长度错误 (Wrong Length)"
        case 0x6982: return "安全条件不满足 (Security Status Not Satisfied)"
        case 0x6985: return "使用条件不满足 (Conditions of Use Not Satisfied)"
        case 0x6A80: return "数据域参数错误 (Incorrect Parameters in Data)"
        case 0x6A82: return "文件或应用未找到 (File / AID Not Found)"
        case 0x6A83: return "记录未找到 (Record Not Found)"
        case 0x6A86: return "P1/P2 参数错误 (Incorrect P1-P2)"
        case 0x6D00: return "指令不支持 (INS Not Supported)"
        case 0x6E00: return "CLA 类型不支持 (CLA Not Supported)"
        default:
            if (sw & 0xFF00) == 0x6100 { return "仍有 \(sw & 0xFF) 字节可读 (More Data)" }
            if (sw & 0xFF00) == 0x6C00 { return "期望 Le=\(sw & 0xFF) (Wrong Le)" }
            return "状态字 0x\(String(format: "%04X", sw))"
        }
    }
}
