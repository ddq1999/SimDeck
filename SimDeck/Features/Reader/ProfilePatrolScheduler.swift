import Foundation
import SwiftUI

struct KeepAliveSMSRule: Codable, Equatable {
    var enabled: Bool = false
    var recipient: String = ""
    var body: String = ""
    var minDaysBetweenSends: Int = 25
    var lastSentAt: Date? = nil
}

struct PatrolCardResult: Identifiable, Codable, Equatable {
    let id: UUID
    let iccid: String
    let title: String
    let registered: Bool
    let phoneNumber: String
    let newSMSCount: Int
    let keepAliveSMSSent: Bool
    let note: String

    init(
        id: UUID = UUID(),
        iccid: String,
        title: String,
        registered: Bool,
        phoneNumber: String,
        newSMSCount: Int,
        keepAliveSMSSent: Bool,
        note: String
    ) {
        self.id = id
        self.iccid = iccid
        self.title = title
        self.registered = registered
        self.phoneNumber = phoneNumber
        self.newSMSCount = newSMSCount
        self.keepAliveSMSSent = keepAliveSMSSent
        self.note = note
    }
}

struct PatrolRunReport: Identifiable, Codable, Equatable {
    let id: UUID
    let startedAt: Date
    let finishedAt: Date
    let trigger: String
    let results: [PatrolCardResult]
    let wasCancelled: Bool
    var restoration: String? = nil
    var restorationPending: Bool? = nil

    var totalNewSMS: Int {
        results.reduce(0) { $0 + $1.newSMSCount }
    }

    var registeredCount: Int {
        results.filter(\.registered).count
    }

    func formattedTelegramSummary() -> String {
        let dur = max(1, Int(finishedAt.timeIntervalSince(startedAt)))
        var lines = [
            restorationPending == true ? "⚠️ 多卡巡检结束，主卡待恢复（\(trigger)）" : (wasCancelled ? "⏹ 多卡巡检已中止（\(trigger)）" : "🛰 多卡巡检完成（\(trigger)）"),
            "巡检：\(results.count) 张 · 成功注册 \(registeredCount) 张 · 收到积压短信 \(totalNewSMS) 条 · 用时 \(dur)s",
            ""
        ]
        if let restoration { lines.append(restoration) }
        for r in results {
            let icon = r.registered ? "✅" : "⚠️"
            let num = r.phoneNumber.isEmpty ? "" : " (\(r.phoneNumber))"
            let smsTag = r.newSMSCount > 0 ? " · 📩+\(r.newSMSCount)" : ""
            let kaTag = r.keepAliveSMSSent ? " · 🛡️已发保号短信" : ""
            lines.append("\(icon) \(r.title)\(num)\(smsTag)\(kaTag)\(r.note.isEmpty ? "" : " — \(r.note)")")
        }
        return lines.joined(separator: "\n")
    }
}

/// Automated multi-profile VoWiFi patrol scheduler:
/// Cycles through selected eSIM profiles, registers VoWiFi to harvest queued SMS (auto-forwarded to TG),
/// optionally sends scheduled keep-alive SMS, then restores the primary profile & VoWiFi session.
@MainActor
final class ProfilePatrolScheduler: ObservableObject {
    static let shared = ProfilePatrolScheduler()

    @Published var excludedICCIDs: Set<String> {
        didSet { saveSelection() }
    }
    @Published var dwellSeconds: Int {
        didSet {
            let clamped = max(20, min(120, dwellSeconds))
            if dwellSeconds != clamped { dwellSeconds = clamped; return }
            UserDefaults.standard.set(clamped, forKey: Keys.dwellSeconds)
        }
    }
    @Published var dailyScheduleEnabled: Bool {
        didSet {
            UserDefaults.standard.set(dailyScheduleEnabled, forKey: Keys.dailyEnabled)
            if dailyScheduleEnabled {
                ensureScheduleTimerRunning()
            } else {
                scheduleTask?.cancel()
                scheduleTask = nil
            }
        }
    }
    @Published var scheduleHour: Int {
        didSet { UserDefaults.standard.set(scheduleHour, forKey: Keys.scheduleHour) }
    }
    @Published var scheduleMinute: Int {
        didSet { UserDefaults.standard.set(scheduleMinute, forKey: Keys.scheduleMinute) }
    }
    @Published var restorePrimaryCard: Bool {
        didSet { UserDefaults.standard.set(restorePrimaryCard, forKey: Keys.restorePrimary) }
    }
    @Published var keepAliveRules: [String: KeepAliveSMSRule] {
        didSet { saveKeepAliveRules() }
    }

    @Published private(set) var isPatrolling = false
    @Published private(set) var stopping = false
    @Published private(set) var restoring = false
    @Published private(set) var dwellRemaining = 0
    @Published private(set) var receivedCount = 0
    var originalLine: String? { pendingRestore.map { "…" + $0.iccid.suffix(4) } }
    var estimatedSeconds: Int { max(0, totalCount - currentIndex) * dwellSeconds + dwellRemaining }
    @Published private(set) var currentStepText = ""
    @Published private(set) var currentIndex = 0
    @Published private(set) var totalCount = 0
    @Published private(set) var reports: [PatrolRunReport] = []
    @Published private(set) var scheduleStatus = UserDefaults.standard.string(forKey: Keys.scheduleStatus) ?? "尚无执行记录" {
        didSet { UserDefaults.standard.set(scheduleStatus, forKey: Keys.scheduleStatus) }
    }
    private struct Restoration: Codable {
        let reportID: UUID
        let iccid: String
        let eid: String
        let reconnect: Bool
        var startedAt: Date? = nil
        var completed: Int? = nil
    }
    @Published private var pendingRestore: Restoration? {
        didSet {
            if let pendingRestore, let data = try? JSONEncoder().encode(pendingRestore) {
                UserDefaults.standard.set(data, forKey: Keys.pendingRestore)
            } else { UserDefaults.standard.removeObject(forKey: Keys.pendingRestore) }
        }
    }
    var interruptedSummary: String? {
        guard let request = pendingRestore else { return nil }
        return "原主卡 …\(request.iccid.suffix(4)) 待恢复 · 已处理 \(request.completed ?? 0) 张"
    }
    var needsRestore: Bool { pendingRestore != nil }
    var nextRun: Date? {
        Calendar.current.nextDate(after: Date(), matching: DateComponents(hour: scheduleHour, minute: scheduleMinute), matchingPolicy: .nextTime)
    }

    private weak var usbReader: USBSmartCardReaderManager?
    private weak var voWiFiManager: VoWiFiManager?
    private var patrolTask: Task<Void, Never>?
    private var scheduleTask: Task<Void, Never>?

    private enum Keys {
        static let excludedICCIDs = "simdeck.patrol.excluded_iccids.v1"
        static let dwellSeconds = "simdeck.patrol.dwell_seconds.v1"
        static let dailyEnabled = "simdeck.patrol.daily_enabled.v1"
        static let scheduleHour = "simdeck.patrol.hour.v1"
        static let scheduleMinute = "simdeck.patrol.minute.v1"
        static let restorePrimary = "simdeck.patrol.restore_primary.v1"
        static let keepAliveRules = "simdeck.patrol.keepalive_rules.v1"
        static let reports = "simdeck.patrol.reports.v1"
        static let pendingRestore = "simdeck.patrol.pending_restore.v1"
        static let scheduleStatus = "simdeck.patrol.schedule_status.v1"
        static let lastRunDate = "simdeck.patrol.last_run_date.v1"
    }

    private init() {
        excludedICCIDs = Set(UserDefaults.standard.stringArray(forKey: Keys.excludedICCIDs) ?? [])
        let savedDwell = UserDefaults.standard.integer(forKey: Keys.dwellSeconds)
        dwellSeconds = (20...120).contains(savedDwell) ? savedDwell : 45
        dailyScheduleEnabled = UserDefaults.standard.bool(forKey: Keys.dailyEnabled)
        if UserDefaults.standard.object(forKey: Keys.scheduleHour) == nil {
            scheduleHour = 3
        } else {
            scheduleHour = UserDefaults.standard.integer(forKey: Keys.scheduleHour)
        }
        scheduleMinute = UserDefaults.standard.integer(forKey: Keys.scheduleMinute)
        if UserDefaults.standard.object(forKey: Keys.restorePrimary) == nil {
            restorePrimaryCard = true
        } else {
            restorePrimaryCard = UserDefaults.standard.bool(forKey: Keys.restorePrimary)
        }
        if let data = UserDefaults.standard.data(forKey: Keys.keepAliveRules),
           let decoded = try? JSONDecoder().decode([String: KeepAliveSMSRule].self, from: data) {
            keepAliveRules = decoded
        } else {
            keepAliveRules = [:]
        }
        if let data = UserDefaults.standard.data(forKey: Keys.pendingRestore) {
            pendingRestore = try? JSONDecoder().decode(Restoration.self, from: data)
        }
        if let data = UserDefaults.standard.data(forKey: Keys.reports),
           let decoded = try? JSONDecoder().decode([PatrolRunReport].self, from: data) {
            reports = decoded
        }
    }

    func attach(usbReader: USBSmartCardReaderManager, voWiFiManager: VoWiFiManager) {
        self.usbReader = usbReader
        self.voWiFiManager = voWiFiManager
        if dailyScheduleEnabled {
            ensureScheduleTimerRunning()
        }
    }

    func isProfileSelected(iccid: String) -> Bool {
        !excludedICCIDs.contains(iccid)
    }

    func effectiveTargets(from profiles: [EUICCProfile]) -> [EUICCProfile] {
        profiles.filter { !excludedICCIDs.contains($0.iccid) }
    }

    func selectAllProfiles(_ profiles: [EUICCProfile]) {
        for profile in profiles {
            excludedICCIDs.remove(profile.iccid)
        }
    }

    func toggleProfileSelection(iccid: String) {
        if excludedICCIDs.contains(iccid) {
            excludedICCIDs.remove(iccid)
        } else {
            excludedICCIDs.insert(iccid)
        }
    }

    func keepAliveRule(for iccid: String) -> KeepAliveSMSRule {
        keepAliveRules[iccid] ?? KeepAliveSMSRule()
    }

    func setKeepAliveRule(_ rule: KeepAliveSMSRule, for iccid: String) {
        var rule = rule
        rule.lastSentAt = keepAliveRules[iccid]?.lastSentAt ?? rule.lastSentAt
        if !rule.enabled && rule.recipient.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && rule.lastSentAt == nil {
            keepAliveRules.removeValue(forKey: iccid)
        } else {
            keepAliveRules[iccid] = rule
        }
    }

    @discardableResult
    func startPatrol(trigger: String = "手动") -> String {
        guard !isPatrolling else { return "巡检正在进行中" }
        guard !needsRestore else { return "上次巡检的主卡尚未恢复，请先重试或明确保留当前卡。" }
        guard let reader = usbReader, let manager = voWiFiManager else {
            return "读卡器或 VoWiFi 服务未就绪"
        }
        if manager.callState != .idle {
            let msg = "正在通话中，已暂停自动巡检"
            currentStepText = msg
            return msg
        }
        guard reader.connectedSlotName != nil else {
            return "USB 读卡器未连接，无法巡检"
        }
        guard !reader.hasActiveCardOperation else {
            return "读卡器正忙或正在写卡，请稍后再启动巡检"
        }
        guard !reader.profilesStale, !reader.euiccInfo.eid.isEmpty else { return "请先重新读取卡片和 EID" }
        let allProfiles = reader.profiles
        guard !allProfiles.isEmpty else {
            return "当前卡内未读取到任何 eSIM Profile"
        }
        let targets = effectiveTargets(from: allProfiles)
        guard !targets.isEmpty else {
            return "请至少勾选 1 张需要巡检的卡片"
        }

        isPatrolling = true
        receivedCount = 0
        dwellRemaining = 0
        currentIndex = 0
        totalCount = targets.count
        currentStepText = "准备巡检 \(targets.count) 张卡…"

        patrolTask = Task { [weak self] in
            await self?.runPatrol(targets: targets, reader: reader, manager: manager, trigger: trigger)
        }
        return "已启动多卡巡检（共 \(targets.count) 张，每张驻留 \(dwellSeconds)s）"
    }

    @discardableResult
    func stopPatrol() -> String {
        guard isPatrolling else { return "当前没有巡检任务" }
        guard !restoring else { return "正在恢复主卡，请稍候" }
        guard !stopping else { return "正在停止巡检，请稍候" }
        stopping = true
        currentStepText = "正在停止巡检…"
        patrolTask?.cancel()
        patrolTask = nil
        if isPatrolling, let manager = voWiFiManager, manager.callState == .idle, manager.isRunning || manager.isAutoReconnecting {
            manager.stop()
        }
        return "正在停止巡检，最终状态请查看巡检报告"
    }

    private func runPatrol(
        targets: [EUICCProfile],
        reader: USBSmartCardReaderManager,
        manager: VoWiFiManager,
        trigger: String
    ) async {
        let startedAt = Date()
        let originalPrimary = reader.profiles.first(where: \.isEnabled)
        let originalEID = reader.euiccInfo.eid
        let shouldRestore = restorePrimaryCard
        let wasVoWiFiOnline = manager.isToggleOn
        let reportID = UUID()
        if shouldRestore, let primary = originalPrimary {
            pendingRestore = Restoration(reportID: reportID, iccid: primary.iccid, eid: originalEID,
                                         reconnect: wasVoWiFiOnline, startedAt: startedAt, completed: 0)
        }
        var results: [PatrolCardResult] = []
        var cancelled = false
        var pausedForCall = false

        // Keep background audio keep-alive active across card switches so iOS does not suspend patrol mid-run
        BackgroundKeepAlive.shared.start()

        defer {
            stopping = false
            restoring = false
            dwellRemaining = 0
            isPatrolling = false
            currentStepText = pausedForCall ? "正在通话中，已暂停自动巡检" : ""
            patrolTask = nil
            BackgroundKeepAlive.stopIfAllSubsystemsIdle(voWiFiManager: manager)
        }

        for (idx, profile) in targets.enumerated() {
            if Task.isCancelled {
                cancelled = true
                break
            }
            if manager.callState != .idle {
                cancelled = true
                pausedForCall = true
                currentStepText = "正在通话中，已暂停自动巡检"
                break
            }
            guard reader.euiccInfo.eid == originalEID, !reader.profilesStale else { cancelled = true; break }
            currentIndex = idx + 1
            dwellRemaining = dwellSeconds
            defer {
                if pendingRestore != nil { pendingRestore?.completed = results.count }
                receivedCount = results.reduce(0) { $0 + $1.newSMSCount }
            }
            let title = ProfileMetadataStore.shared.displayTitle(for: profile)
            currentStepText = "[\(idx + 1)/\(targets.count)] 正在切换到 \(title)…"

            // Disconnect previous temporary tunnel cleanly before switching card
            if manager.isToggleOn {
                manager.stop()
                try? await Task.sleep(nanoseconds: 600_000_000)
            }
            if Task.isCancelled { cancelled = true; break }

            // Switch profile if not already enabled, and strictly verify switch succeeded
            let currentlyEnabled = reader.profiles.first(where: \.isEnabled)?.iccid == profile.iccid
            if !currentlyEnabled {
                let switched = await reader.setProfileEnabled(profile, enabled: true, allowDuringPatrol: true, refreshNotifications: false)
                if switched {
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                }
            }
            if Task.isCancelled { cancelled = true; break }

            let activeAfterSwitch = reader.profiles.first(where: \.isEnabled)?.iccid
            guard reader.euiccInfo.eid == originalEID, !reader.profilesStale, activeAfterSwitch == profile.iccid else {
                results.append(PatrolCardResult(
                    iccid: profile.iccid,
                    title: title,
                    registered: false,
                    phoneNumber: "",
                    newSMSCount: 0,
                    keepAliveSMSSent: false,
                    note: reader.lastError ?? "切卡未生效，已跳过防错卡操作"
                ))
                continue
            }

            guard let identity = reader.usimIdentity else {
                results.append(PatrolCardResult(
                    iccid: profile.iccid,
                    title: title,
                    registered: false,
                    phoneNumber: "",
                    newSMSCount: 0,
                    keepAliveSMSSent: false,
                    note: "未读到 USIM IMSI"
                ))
                continue
            }

            // Load per-card policy & cached ePDG IP synchronously before handshaking
            manager.loadPolicy(iccid: profile.iccid, identity: identity)
            manager.loadCachedRealEPDGIP(for: identity)

            let existingSMSIDs = Set(manager.smsStore.messages.map(\.id))
            currentStepText = "[\(idx + 1)/\(targets.count)] 正在为 \(title) 拉起 VoWiFi…"
            await manager.startHandshake(
                identity: identity,
                usimAuth: { rand, autn in
                    try await reader.performUSIMAuthenticate(rand: rand, autn: autn)
                }
            )
            if Task.isCancelled { cancelled = true; break }

            if manager.imsRegistration != nil, let patrolLine = manager.currentSMSLineID {
                var kaSent = false
                var note = ""
                let rule = keepAliveRule(for: profile.iccid)
                let cleanDest = rule.recipient.trimmingCharacters(in: .whitespacesAndNewlines)
                let cleanBody = rule.body.trimmingCharacters(in: .whitespacesAndNewlines)
                if rule.enabled && !cleanDest.isEmpty && !cleanBody.isEmpty {
                    let minInterval = TimeInterval(max(1, rule.minDaysBetweenSends)) * 86400
                    let due = rule.lastSentAt.map { Date().timeIntervalSince($0) >= minInterval } ?? true
                    if due {
                        currentStepText = "[\(idx + 1)/\(targets.count)] \(title) 发送自动保号短信…"
                        guard !reader.profilesStale, manager.currentSMSLineID == patrolLine, reader.euiccInfo.eid == originalEID,
                              reader.profiles.first(where: { $0.isEnabled })?.iccid == profile.iccid else {
                            cancelled = true
                            break
                        }
                        let result = await manager.sendSMS(to: cleanDest, text: rule.body, expectedLineID: patrolLine)
                        if result.accepted {
                            // Edits made during the network wait must survive this acknowledgement.
                            keepAliveRules[profile.iccid]?.lastSentAt = Date()
                            kaSent = true
                        } else {
                            note = "自动保号短信：\(result.status)"
                        }
                    }
                }

                // Wait dwellSeconds so SMSC pushes queued offline SMS
                let dwell = dwellSeconds
                for sec in stride(from: dwell, through: 1, by: -1) {
                    if Task.isCancelled {
                        cancelled = true
                        break
                    }
                    if manager.callState != .idle {
                        cancelled = true
                        pausedForCall = true
                        break
                    }
                    dwellRemaining = sec
                    receivedCount = results.reduce(0) { $0 + $1.newSMSCount } + manager.smsStore.messages.filter {
                        $0.direction == .incoming && $0.localLineID == patrolLine && !existingSMSIDs.contains($0.id)
                    }.count
                    currentStepText = "[\(idx + 1)/\(targets.count)] \(title) 监听积压短信中（剩余 \(sec)s）"
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
                let receivedDelta = manager.smsStore.messages.filter {
                    $0.direction == .incoming && $0.localLineID == patrolLine && !existingSMSIDs.contains($0.id)
                }.count
                if pausedForCall {
                    note = note.isEmpty ? "检测到通话已暂停" : "\(note)；检测到通话已暂停"
                } else if cancelled {
                    note = note.isEmpty ? "已中止" : "\(note)；已中止"
                }
                results.append(PatrolCardResult(
                    iccid: profile.iccid,
                    title: title,
                    registered: true,
                    phoneNumber: manager.currentPhoneNumber,
                    newSMSCount: receivedDelta,
                    keepAliveSMSSent: kaSent,
                    note: note
                ))
                if pausedForCall { break }
            } else {
                results.append(PatrolCardResult(
                    iccid: profile.iccid,
                    title: title,
                    registered: false,
                    phoneNumber: "",
                    newSMSCount: 0,
                    keepAliveSMSSent: false,
                    note: manager.statusSummary
                ))
            }
        }

        var restoration: String?
        if let request = pendingRestore {
            restoring = true
            currentStepText = "正在恢复主力卡…"
            // Cancellation of the patrol must not cancel the restoration itself.
            restoration = await Task { @MainActor in
                await self.restore(request, reader: reader, manager: manager)
            }.value
        } else {
            restoration = shouldRestore ? "巡检前无已启用主卡" : "按设置保留当前线路"
        }

        let report = PatrolRunReport(
            id: reportID, startedAt: startedAt, finishedAt: Date(), trigger: trigger,
            results: results, wasCancelled: cancelled || Task.isCancelled,
            restoration: restoration, restorationPending: needsRestore
        )
        if trigger == "每日定时" || trigger == "手动补跑" {
            scheduleStatus = "\(startedAt.formatted(date: .abbreviated, time: .shortened)) · \(report.wasCancelled ? "已中止" : "已执行") · \(restoration ?? "")"
        }
        reports.insert(report, at: 0)
        if reports.count > 10 {
            reports = Array(reports.prefix(10))
        }
        saveReports()

        TelegramBotController.shared.broadcastPatrolReport(report.formattedTelegramSummary())
    }

    private func restore(_ request: Restoration, reader: USBSmartCardReaderManager, manager: VoWiFiManager) async -> String {
        let label = "原主卡 …" + request.iccid.suffix(4)
        let deferred = "\(label) · 通话中，已延期恢复，请在结束通话后重试"
        let disconnected = "\(label) · 原卡不可用，请连接原读卡器并重新读卡"
        func matches() -> Bool {
            !reader.profilesStale && !request.eid.isEmpty && reader.connectedSlotName != nil && reader.euiccInfo.eid == request.eid &&
                reader.profiles.contains(where: { $0.iccid == request.iccid })
        }
        guard manager.callState == .idle else { return deferred }
        guard matches(), !reader.hasActiveCardOperation else { return disconnected }
        if manager.isToggleOn {
            manager.stop()
            try? await Task.sleep(for: .milliseconds(600))
        }
        guard manager.callState == .idle else { return deferred }
        guard matches(), let profile = reader.profiles.first(where: { $0.iccid == request.iccid }) else { return disconnected }
        if !profile.isEnabled {
            guard await reader.setProfileEnabled(profile, enabled: true, allowDuringPatrol: true, refreshNotifications: false) else {
                return "\(label) · 切回失败：\(reader.lastError ?? "请重新读卡并重试")"
            }
            try? await Task.sleep(for: .milliseconds(1500))
        }
        guard matches(), reader.profiles.first(where: \.isEnabled)?.iccid == request.iccid else { return disconnected }
        guard manager.callState == .idle else { return deferred }
        if let identity = reader.usimIdentity {
            manager.loadPolicy(iccid: request.iccid, identity: identity)
            manager.loadCachedRealEPDGIP(for: identity)
            if request.reconnect {
                await manager.startHandshake(identity: identity, usimAuth: { rand, autn in
                    try await reader.performUSIMAuthenticate(rand: rand, autn: autn)
                })
                guard matches(), reader.profiles.first(where: \.isEnabled)?.iccid == request.iccid,
                      manager.imsRegistration != nil else {
                    return "\(label) 已切回，VoWiFi 重连失败：\(manager.statusSummary)"
                }
            }
        } else if request.reconnect {
            return "\(label) 已切回，缺少 USIM 身份，VoWiFi 未重连"
        }
        pendingRestore = nil
        return "\(label) 已切回 · " + (request.reconnect ? "VoWiFi 已恢复" : "按原设置保持离线")
    }

    func retryRestore() async {
        guard !isPatrolling, let request = pendingRestore, let reader = usbReader, let manager = voWiFiManager else { return }
        isPatrolling = true
        restoring = true
        currentStepText = "正在重试恢复主卡…"
        defer { restoring = false; isPatrolling = false; currentStepText = "" }
        let message = await restore(request, reader: reader, manager: manager)
        updateRestoreReport(id: request.reportID, message: message)
    }

    func keepCurrentCard() {
        guard !isPatrolling, let request = pendingRestore else { return }
        pendingRestore = nil
        updateRestoreReport(id: request.reportID, message: "用户选择保留当前卡，已取消恢复")
    }

    private func updateRestoreReport(id: UUID, message: String) {
        if !reports.contains(where: { $0.id == id }) {
            reports.insert(PatrolRunReport(id: id, startedAt: Date(), finishedAt: Date(), trigger: "中断后恢复", results: [], wasCancelled: true), at: 0)
            reports = Array(reports.prefix(10))
        }
        guard let idx = reports.firstIndex(where: { $0.id == id }) else { return }
        reports[idx].restoration = message
        reports[idx].restorationPending = needsRestore
        saveReports()
        TelegramBotController.shared.broadcastPatrolReport(reports[idx].formattedTelegramSummary())
    }

    private func ensureScheduleTimerRunning() {
        guard scheduleTask == nil else { return }
        scheduleTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                if self.dailyScheduleEnabled && !self.isPatrolling {
                    self.checkDailySchedule()
                }
                try? await Task.sleep(nanoseconds: 45_000_000_000)
            }
            if !Task.isCancelled {
                self?.scheduleTask = nil
            }
        }
    }

    func checkDailySchedule() {
        guard dailyScheduleEnabled, !isPatrolling else { return }
        let now = Date()
        let cal = Calendar.current
        guard let target = cal.date(bySettingHour: scheduleHour, minute: scheduleMinute, second: 0, of: now),
              now >= target else { return }
        let today = Self.dayKey(now)
        guard UserDefaults.standard.string(forKey: Keys.lastRunDate) != today else { return }
        if now.timeIntervalSince(target) > 900 {
            if !scheduleStatus.hasPrefix(today + " · 已错过") {
                let detail = scheduleStatus.hasPrefix(today + " · 等待") ? scheduleStatus : "应用可能被系统挂起或未运行"
                scheduleStatus = "\(today) · 已错过今日时段，可手动补跑。\(detail)"
            }
            return
        }
        let result = startPatrol(trigger: "每日定时")
        if isPatrolling {
            UserDefaults.standard.set(today, forKey: Keys.lastRunDate)
            scheduleStatus = "\(today) · 正在执行"
        } else {
            let status = "\(today) · 等待：\(result)"
            if scheduleStatus != status { scheduleStatus = status }
        }
    }

    private static func dayKey(_ date: Date) -> String {
        let fmt = DateFormatter()
        fmt.calendar = Calendar.current
        fmt.dateFormat = "yyyy-MM-dd"
        return fmt.string(from: date)
    }

    func catchUp() -> String {
        guard !isPatrolling else { return "巡检正在进行中" }
        let result = startPatrol(trigger: "手动补跑")
        if isPatrolling && patrolTask != nil && scheduleStatus.contains("已错过") {
            UserDefaults.standard.set(Self.dayKey(Date()), forKey: Keys.lastRunDate)
            scheduleStatus = "正在补跑"
        }
        return result
    }

    private func saveSelection() {
        UserDefaults.standard.set(Array(excludedICCIDs), forKey: Keys.excludedICCIDs)
    }

    private func saveKeepAliveRules() {
        if let data = try? JSONEncoder().encode(keepAliveRules) {
            UserDefaults.standard.set(data, forKey: Keys.keepAliveRules)
        }
    }

    private func saveReports() {
        if let data = try? JSONEncoder().encode(reports) {
            UserDefaults.standard.set(data, forKey: Keys.reports)
        }
    }
}

struct ProfilePatrolSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var usbReader: USBSmartCardReaderManager
    @ObservedObject private var scheduler = ProfilePatrolScheduler.shared
    @ObservedObject private var metadataStore = ProfileMetadataStore.shared
    @State private var editingKeepAliveProfile: EUICCProfile?
    @State private var toast: String?

    private var effectiveTargets: [EUICCProfile] {
        scheduler.effectiveTargets(from: usbReader.profiles)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if scheduler.isPatrolling {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                ProgressView().controlSize(.small)
                                Text(scheduler.currentStepText)
                                    .font(.subheadline.weight(.medium))
                            }
                            if scheduler.totalCount > 0 {
                                ProgressView(value: Double(scheduler.currentIndex), total: Double(scheduler.totalCount))
                            }
                            if !scheduler.restoring && !scheduler.stopping {
                                Text("第 \(scheduler.currentIndex)/\(scheduler.totalCount) 张 · 待处理 \(max(0, scheduler.totalCount - scheduler.currentIndex)) 张 · 已收 \(scheduler.receivedCount) 条")
                                Text("预计剩余驻留 \(scheduler.estimatedSeconds) 秒（不含注册时间）").font(.caption)
                            }
                            if let line = scheduler.originalLine { LabeledContent("原主卡", value: line) }
                            Button(role: .destructive) {
                                _ = scheduler.stopPatrol()
                            } label: {
                                Label("中止本次巡检", systemImage: "stop.circle.fill")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .disabled(scheduler.stopping || scheduler.restoring)
                        }
                        .padding(.vertical, 4)
                    } else {
                        Button {
                            toast = scheduler.startPatrol(trigger: "手动")
                        } label: {
                            Label("立即开始多卡巡检", systemImage: "play.circle.fill")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(usbReader.connectedSlotName == nil || effectiveTargets.isEmpty || usbReader.hasActiveCardOperation)
                        if usbReader.connectedSlotName != nil && !usbReader.profiles.isEmpty && effectiveTargets.isEmpty {
                            Text("请先在下方至少勾选 1 张需要巡检的卡片")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                    if scheduler.needsRestore && !scheduler.isPatrolling {
                        Text(scheduler.interruptedSummary ?? "主卡尚未恢复").foregroundStyle(.orange)
                        Button("重试恢复原主卡与 VoWiFi") { Task { await scheduler.retryRestore() } }
                        Button("保留当前卡并取消恢复", role: .destructive) { scheduler.keepCurrentCard() }
                    }
                    if let toast {
                        Text(toast).font(.caption).foregroundStyle(.secondary)
                    }
                } header: {
                    Text("多卡巡检收割")
                } footer: {
                    Text("依次切卡并短暂拉起 VoWiFi 收取各沉睡号码的积压离线短信（自动触发 TG 转发），结束后自动切回主力卡。也可通过 Telegram 发送 /patrol 远程启动。")
                }

                Section("巡检策略") {
                    Stepper("每张卡驻留：\(scheduler.dwellSeconds) 秒", value: $scheduler.dwellSeconds, in: 20...120, step: 5)
                    Toggle("巡检完自动恢复原主力卡与 VoWiFi", isOn: $scheduler.restorePrimaryCard)
                    Toggle("每日定时尝试巡检", isOn: $scheduler.dailyScheduleEnabled)
                    if scheduler.dailyScheduleEnabled {
                        Text("仅在应用运行、读卡器就绪且没有通话时尝试。iOS 挂起或关闭应用时无法保证准点执行，超过 15 分钟需手动补跑。")
                            .font(.caption).foregroundStyle(.secondary)
                        if let next = scheduler.nextRun {
                            LabeledContent("预计下次", value: next.formatted(date: .abbreviated, time: .shortened))
                        }
                        Text(scheduler.scheduleStatus).font(.caption)
                        if scheduler.scheduleStatus.contains("已错过") && !scheduler.isPatrolling {
                            Button("手动补跑") { toast = scheduler.catchUp() }
                        }
                        HStack {
                            Text("定时时间")
                            Spacer()
                            Picker("时", selection: $scheduler.scheduleHour) {
                                ForEach(0..<24, id: \.self) { h in
                                    Text(String(format: "%02d时", h)).tag(h)
                                }
                            }
                            .labelsHidden()
                            Picker("分", selection: $scheduler.scheduleMinute) {
                                ForEach([0, 15, 30, 45], id: \.self) { m in
                                    Text(String(format: "%02d分", m)).tag(m)
                                }
                            }
                            .labelsHidden()
                        }
                    }
                }

                Section {
                    if usbReader.profiles.isEmpty {
                        Text("连接 USB 读卡器并读取 eSIM 后可勾选需要巡检的卡片。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(usbReader.profiles) { profile in
                            let selected = scheduler.isProfileSelected(iccid: profile.iccid)
                            let ka = scheduler.keepAliveRule(for: profile.iccid)
                            HStack(spacing: 10) {
                                Button {
                                    scheduler.toggleProfileSelection(iccid: profile.iccid)
                                } label: {
                                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(selected ? Color.accentColor : .secondary)
                                }
                                .buttonStyle(.plain)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\(profile.flagEmoji) \(metadataStore.displayTitle(for: profile))")
                                        .font(.subheadline.weight(.medium))
                                    Text(ka.enabled ? "自动保号短信：→ \(ka.recipient)（每 \(ka.minDaysBetweenSends) 天）" : "仅监听积压短信")
                                        .font(.caption2)
                                        .foregroundStyle(ka.enabled ? .green : .secondary)
                                }
                                Spacer()
                                Button {
                                    editingKeepAliveProfile = profile
                                } label: {
                                    Image(systemName: ka.enabled ? "shield.checkered" : "slider.horizontal.3")
                                        .font(.caption)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }
                        }
                    }
                } header: {
                    HStack {
                        Text("巡检卡片队列（已选 \(effectiveTargets.count)/\(usbReader.profiles.count)）")
                        Spacer()
                        if effectiveTargets.count < usbReader.profiles.count {
                            Button("全选") { scheduler.selectAllProfiles(usbReader.profiles) }
                                .font(.caption)
                        }
                    }
                }

                if !scheduler.reports.isEmpty {
                    Section("最近巡检战报") {
                        ForEach(scheduler.reports.prefix(5)) { report in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text("\(report.startedAt.formatted(date: .abbreviated, time: .shortened)) · \(report.trigger)")
                                        .font(.caption.weight(.semibold))
                                    Spacer()
                                    Text("成功 \(report.registeredCount)/\(report.results.count) · 📩+\(report.totalNewSMS)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                if let restoration = report.restoration {
                                    Text(restoration).font(.caption)
                                        .foregroundStyle(report.restorationPending == true ? Color.orange : Color.secondary)
                                }
                                ForEach(report.results) { r in
                                    Text("\(r.registered ? "✅" : "⚠️") \(r.title) \(r.newSMSCount > 0 ? "📩+\(r.newSMSCount)" : "") \(r.keepAliveSMSSent ? "🛡️" : "") \(r.note)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
            .navigationTitle("多卡定时巡检")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .sheet(item: $editingKeepAliveProfile) { profile in
                PatrolKeepAliveRuleEditor(profile: profile)
            }
        }
    }
}

private struct PatrolKeepAliveRuleEditor: View {
    @Environment(\.dismiss) private var dismiss
    let profile: EUICCProfile
    @ObservedObject private var scheduler = ProfilePatrolScheduler.shared
    @State private var rule = KeepAliveSMSRule()

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("巡检到此卡时自动发保号短信", isOn: $rule.enabled)
                    TextField("接收号码（如运营商查询短号或自己号码）", text: $rule.recipient)
                        .keyboardType(.phonePad)
                    TextField("短信内容（如 BAL 或 Hi）", text: $rule.body)
                    Stepper("最小发送间隔：\(rule.minDaysBetweenSends) 天", value: $rule.minDaysBetweenSends, in: 1...180)
                    if let last = rule.lastSentAt {
                        LabeledContent("上次自动发送", value: last.formatted(date: .abbreviated, time: .shortened))
                    }
                } header: {
                    Text(ProfileMetadataStore.shared.displayTitle(for: profile))
                } footer: {
                    Text("仅在巡检成功注册 VoWiFi 且距离上次发送已满设定天数时自动发送一次，避免重复扣费。")
                }
            }
            .navigationTitle("自动保号短信设置")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                rule = scheduler.keepAliveRule(for: profile.iccid)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        scheduler.setKeepAliveRule(rule, for: profile.iccid)
                        dismiss()
                    }
                    .disabled(rule.enabled && !SMSPDU.canSubmit(to: rule.recipient, text: rule.body))
                }
            }
        }
        .presentationDetents([.medium])
    }
}
