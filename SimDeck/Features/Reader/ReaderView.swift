import SwiftUI
import SwiftData

struct ReaderView: View {
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var container: AppContainer
    @Query private var savedCards: [SimCardRecord]
    @ObservedObject var bleReader: BLEReaderManager
    @ObservedObject var usbReader: USBSmartCardReaderManager
    @ObservedObject var voWiFiManager: VoWiFiManager

    @State private var showingScanner = false
    @State private var showFullEID = false
    @State private var lastScannedRaw: String = ""
    @State private var parsedLPA: LPAActivationCode?
    @State private var renamingProfile: EUICCProfile?
    @State private var renameText = ""
    @State private var renamingSlotName: String?
    @State private var slotAliasDraft = ""
    @State private var deletingProfile: EUICCProfile?
    @State private var showAdvancedBLE = false
    @State private var showDebugLog = false
    @State private var showVoWiFiLog = false
    @State private var showVoWiFiConfig = false
    @State private var showVoWiFiDiagnostics = false
    @State private var showEPDGChecker = false
    @State private var showNotifications = false
    @State private var showLPAVault = false
    @State private var showPatrolSheet = false
    @State private var showToolboxSheet = false
    @State private var pendingVaultLPA = ""
    @State private var pendingVaultCC = ""
    @State private var shouldOpenScannerAfterVault = false
    @State private var editingMetadataProfile: EUICCProfile?
    @State private var switchingProfileICCID: String?
    @State private var cardSyncToast: String?
    @State private var toastDismissTask: Task<Void, Never>?
    @ObservedObject private var metadataStore = ProfileMetadataStore.shared
    @ObservedObject private var patrolScheduler = ProfilePatrolScheduler.shared
    @ObservedObject private var voDiag = VoWiFiDiagnosticsTracker.shared

    @Environment(\.horizontalSizeClass) private var sizeClass

    private var gridColumns: [GridItem] {
        if sizeClass == .regular {
            return [GridItem(.adaptive(minimum: 270, maximum: 440), spacing: 12)]
        }
        return [GridItem(.flexible(), spacing: 12)]
    }

    private var isCardControlLocked: Bool {
        usbReader.hasActiveCardOperation || switchingProfileICCID != nil || patrolScheduler.isPatrolling
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                SimDeckAdaptiveContainer {
                    VStack(alignment: .leading, spacing: 14) {
                        if usbReader.slots.count > 1 {
                            multiSlotSwitcherStrip
                        }

                        readerHeaderCard

                        if patrolScheduler.isPatrolling {
                            patrolActiveBanner
                        }

                        if usbReader.connectedSlotName != nil {
                            voWiFiStatusStrip
                            profilesSection
                        } else if !usbReader.slots.isEmpty {
                            slotPickerCard
                        }

                        if let prompt = usbReader.pendingNotificationPrompt {
                            notificationPromptBanner(prompt)
                        }

                        if usbReader.profilesStale {
                            Label("卡片信息已过期，请重新读卡后操作", systemImage: "arrow.clockwise.circle").foregroundStyle(.orange)
                        }
                        if let err = usbReader.lastError {
                            errorBanner(err)
                        }

                        if parsedLPA != nil || !lastScannedRaw.isEmpty {
                            scannedLPACard
                        }

                        if !usbReader.debugLogs.isEmpty {
                            debugLogSection
                        }

                        bleSection

                        if let ver = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
                           let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String {
                            Text("SimDeck v\(ver) (\(build))")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding(.top, 6)
                        }
                    }
                }
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("读卡器")
        .overlay(alignment: .top) {
            ZStack {
                if let toast = cardSyncToast {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.green)
                        Text(toast)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .simDeckGlass(cornerRadius: 999)
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity).combined(with: .scale(scale: 0.94)))
                }
            }
            .animation(SimDeckMotion.springSoft, value: cardSyncToast)
        }
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        usbReader.pendingNotificationPrompt = nil
                        showNotifications = true
                    } label: {
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: "bell")
                            if usbReader.pendingNotificationCount > 0 {
                                Circle()
                                    .fill(Color.red)
                                    .frame(width: 8, height: 8)
                                    .offset(x: 3, y: -2)
                            }
                        }
                    }
                    .disabled(usbReader.connectedSlotName == nil && usbReader.notifications.isEmpty)

                    Button {
                        usbReader.refresh()
                    } label: {
                        if usbReader.isBusy || usbReader.isDownloading {
                            ProgressView()
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .disabled(isCardControlLocked)

                    Menu {
                        Button {
                            showPatrolSheet = true
                        } label: {
                            Label("多卡定时巡检（收积压短信）", systemImage: "antenna.radiowaves.left.and.right")
                        }
                        Button {
                            showToolboxSheet = true
                        } label: {
                            Label("eUICC 工程箱（Info2 / 卡内短信 / APDU）", systemImage: "wrench.and.screwdriver")
                        }
                        Button {
                            showLPAVault = true
                        } label: {
                            Label("未启用激活码库 & LPA 解析", systemImage: "tray.full")
                        }
                    } label: {
                        Image(systemName: patrolScheduler.isPatrolling ? "dot.radiowaves.left.and.right" : "ellipsis.circle")
                            .foregroundStyle(patrolScheduler.isPatrolling ? Color.green : Color.accentColor)
                    }
                    .accessibilityLabel("更多读卡器工具")

                    Button {
                        pendingVaultLPA = ""
                        pendingVaultCC = ""
                        showingScanner = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .disabled(isCardControlLocked)
                }
            }
            .onAppear {
                usbReader.startMonitoring()
                bleReader.ensureInitialized()
            }
            .onChange(of: usbReader.usimIdentity) { _, newIdentity in
                if let newIdentity {
                    Task { await voWiFiManager.refreshRealEPDGIP(for: newIdentity) }
                }
            }
            .onChange(of: voWiFiManager.isReady) { wasReady, nowReady in
                if !wasReady && nowReady {
                    SimDeckHaptics.success()
                }
            }
            .onChange(of: voWiFiManager.failedStage) { oldStage, newStage in
                if oldStage == nil && newStage != nil {
                    SimDeckHaptics.error()
                }
            }
            .sheet(isPresented: $showingScanner) {
                DownloadESIMSheet(
                    usbReader: usbReader,
                    initialLPA: pendingVaultLPA,
                    initialConfirmationCode: pendingVaultCC
                )
            }
            .sheet(isPresented: $showLPAVault, onDismiss: {
                if shouldOpenScannerAfterVault {
                    shouldOpenScannerAfterVault = false
                    showingScanner = true
                }
            }) {
                LPAVaultView { item in
                    pendingVaultLPA = item.lpaString
                    pendingVaultCC = item.confirmationCode
                    shouldOpenScannerAfterVault = true
                }
            }
            .sheet(isPresented: $showPatrolSheet) {
                ProfilePatrolSheet(usbReader: usbReader)
            }
            .sheet(isPresented: $showToolboxSheet) {
                EUICCToolboxSheet(usbReader: usbReader, voWiFiManager: voWiFiManager)
            }
            .sheet(isPresented: $showVoWiFiConfig) {
                VoWiFiConfigSheet(voWiFiManager: voWiFiManager, identity: usbReader.usimIdentity)
            }
            .sheet(isPresented: $showEPDGChecker) {
                EPDGCheckSheet(voWiFiManager: voWiFiManager, activeIdentity: usbReader.usimIdentity)
            }
            .sheet(isPresented: $showNotifications) {
                NotificationsSheet(usbReader: usbReader)
            }
            .sheet(item: $editingMetadataProfile) { profile in
                ProfileMetadataEditorSheet(
                    iccid: profile.iccid,
                    fallbackTitle: profile.displayTitle,
                    fallbackCarrier: profile.displaySubtitle,
                    fallbackFlag: profile.flagEmoji,
                    store: metadataStore
                )
            }
            .navigationDestination(isPresented: $showVoWiFiDiagnostics) {
                VoWiFiView(usbReader: usbReader, voWiFiManager: voWiFiManager)
            }
            .alert("重命名读卡器备注", isPresented: Binding(
                get: { renamingSlotName != nil },
                set: { if !$0 { renamingSlotName = nil } }
            )) {
                TextField("如：主力槽 / 英国卡槽", text: $slotAliasDraft)
                Button("清除备注", role: .destructive) {
                    if let target = renamingSlotName {
                        usbReader.setSlotAlias("", for: target)
                    }
                    renamingSlotName = nil
                }
                Button("取消", role: .cancel) { renamingSlotName = nil }
                Button("保存") {
                    if let target = renamingSlotName {
                        usbReader.setSlotAlias(slotAliasDraft, for: target)
                    }
                    renamingSlotName = nil
                }
            } message: {
                Text("仅保存在本机，方便区分拓展坞上的多个 USB 读卡器。")
            }
            .alert("修改 Profile 昵称", isPresented: Binding(
                get: { renamingProfile != nil },
                set: { if !$0 { renamingProfile = nil } }
            )) {
                TextField("输入新昵称", text: $renameText)
                Button("取消", role: .cancel) { renamingProfile = nil }
                Button("保存") {
                    if let target = renamingProfile {
                        let newName = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                        renamingProfile = nil
                        guard !isCardControlLocked, !usbReader.profilesStale else { return }
                        Task { await usbReader.setNickname(newName, for: target) }
                    }
                }
            } message: {
                Text("昵称会直接写入 eSIM 卡内，更换设备后仍会保留。")
            }
            .confirmationDialog(
                "确定删除这个 Profile 吗？",
                isPresented: Binding(
                    get: { deletingProfile != nil },
                    set: { if !$0 { deletingProfile = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("永久删除", role: .destructive) {
                    if let target = deletingProfile {
                        deletingProfile = nil
                        guard !isCardControlLocked, !usbReader.profilesStale else { return }
                        Task { _ = await usbReader.deleteProfile(target) }
                    }
                }
                Button("取消", role: .cancel) { deletingProfile = nil }
            } message: {
                Text("删除后无法恢复，可能需要联系运营商重新补发二维码。")
            }
        }
    }

    // MARK: - Header Card

    private var readerHeaderCard: some View {
        VStack(spacing: 12) {
            HStack(spacing: 14) {
                SimDeckIconBadge(
                    systemImage: usbReader.connectedSlotName != nil ? "simcard.fill" : "cable.connector",
                    colors: usbReader.connectedSlotName != nil ? [.blue, .cyan] : [.gray, .secondary],
                    size: 46
                )

                VStack(alignment: .leading, spacing: 3) {
                    let rawTitle = usbReader.connectedSlotName ?? usbReader.slots.first?.name
                    Text(rawTitle.map { usbReader.displaySlotName($0) } ?? "未检测到 USB 读卡器")
                        .font(.headline)
                        .lineLimit(1)
                    if let rawTitle, usbReader.slotAliases[rawTitle] != nil {
                        Text(rawTitle)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }

                    if !usbReader.euiccInfo.eid.isEmpty {
                        HStack(spacing: 6) {
                            Button {
                                withAnimation(SimDeckMotion.springSoft) {
                                    showFullEID.toggle()
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Text("EID \(showFullEID ? usbReader.euiccInfo.eid : usbReader.euiccInfo.maskedEID)")
                                        .font(.caption.monospaced())
                                        .lineLimit(showFullEID ? 2 : 1)
                                        .minimumScaleFactor(0.82)
                                    Image(systemName: showFullEID ? "eye.slash" : "eye")
                                        .font(.caption2)
                                }
                                .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            SimDeckCopyButton(textToCopy: usbReader.euiccInfo.eid)
                                .fixedSize()
                        }
                    } else if let fallback = usbReader.fallbackICCID, !fallback.isEmpty {
                        Text("ICCID \(fallback)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    } else {
                        Text(usbReader.statusMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }

                Spacer(minLength: 6)

                if usbReader.connectedSlotName != nil {
                    Button {
                        usbReader.disconnect()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.red)
                            .frame(width: 30, height: 30)
                            .background(Color.red.opacity(0.12))
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isCardControlLocked)
                    .opacity(isCardControlLocked ? 0.4 : 1)
                } else {
                    SimDeckStatusPill(
                        title: usbReader.isSupportedBySigning ? "就绪" : "未授权",
                        color: usbReader.isSupportedBySigning ? .green : .orange
                    )
                }
            }

            if usbReader.connectedSlotName != nil {
                Divider()
                HStack(spacing: 0) {
                    HStack(spacing: 8) {
                        Image(systemName: "externaldrive.fill")
                            .font(.caption)
                            .foregroundStyle(Color.accentColor)
                        Text("可用空间")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        Text(usbReader.euiccInfo.formattedFreeSpace)
                            .font(.subheadline.weight(.semibold))
                            .simDeckNumericFlow(value: usbReader.euiccInfo.formattedFreeSpace)
                    }
                    .frame(maxWidth: .infinity)

                    Divider()
                        .frame(height: 18)
                        .padding(.horizontal, 12)

                    HStack(spacing: 8) {
                        Image(systemName: "memorychip.fill")
                            .font(.caption)
                            .foregroundStyle(.indigo)
                        Text("RAM")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        Text(usbReader.euiccInfo.formattedRAM)
                            .font(.subheadline.weight(.semibold))
                            .simDeckNumericFlow(value: usbReader.euiccInfo.formattedRAM)
                    }
                    .frame(maxWidth: .infinity)
                }

                if let freeBytes = usbReader.euiccInfo.freeNonVolatileBytes {
                    let freeKB = Double(freeBytes) / 1024.0
                    let profileCount = usbReader.profiles.count
                    let estTotalKB: Double = {
                        let usedEst = Double(profileCount) * 40.0
                        let needed = freeKB + usedEst
                        if needed <= 512 { return 512 }
                        if needed <= 1024 { return 1024 }
                        if needed <= 1536 { return 1536 }
                        return 2048
                    }()
                    let freeRatio = max(0.03, min(1.0, freeKB / estTotalKB))
                    let barColor: Color = freeKB < 100 ? .red : (freeKB < 300 ? .orange : .green)
                    let estSlots = max(0, Int(freeKB / 40.0))

                    VStack(alignment: .leading, spacing: 5) {
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule()
                                    .fill(Color(.tertiarySystemFill))
                                Capsule()
                                    .fill(barColor.gradient)
                                    .frame(width: geo.size.width * freeRatio)
                                    .simDeckShimmer(active: usbReader.isBusy)
                                    .clipShape(Capsule())
                                    .animation(SimDeckMotion.outExpo, value: freeRatio)
                            }
                        }
                        .frame(height: 6)

                        HStack {
                            Text("已有 \(profileCount) 张 Profile · 估算还可写约 \(estSlots) 张")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("参考容量 ~\(Int(estTotalKB)) KB")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .padding(.top, 2)
                }
            }
        }
        .padding(14)
        .simDeckCard()
    }

    // MARK: - Memory Summary Card

    private var memorySummaryCard: some View {
        HStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "externaldrive")
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text("可用空间")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(usbReader.euiccInfo.formattedFreeSpace)
                        .font(.headline.monospacedDigit())
                        .foregroundStyle(Color.accentColor)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Divider()
                .frame(height: 36)
                .padding(.horizontal, 12)

            HStack(spacing: 10) {
                Image(systemName: "memorychip")
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text("RAM")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(usbReader.euiccInfo.formattedRAM)
                        .font(.headline.monospacedDigit())
                        .foregroundStyle(Color.accentColor)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(14)
        .simDeckCard()
    }

    // MARK: - Wi-Fi Calling Strip

    private var voWiFiStatusStrip: some View {
        let isReady = voWiFiManager.isReady
        let isRunning = voWiFiManager.isRunning
        let isAutoReconnecting = voWiFiManager.isAutoReconnecting
        let isFailed = !isRunning && !isReady && !isAutoReconnecting && voWiFiManager.failedStage != nil

        let pillTitle: String = {
            if isRunning { return voWiFiManager.activeStage?.progressLabel ?? "连接中" }
            if isAutoReconnecting { return "重连中" }
            if isReady { return "已就绪" }
            if isFailed { return "失败" }
            return "待开启"
        }()
        let pillColor: Color = {
            if isRunning { return .blue }
            if isAutoReconnecting { return .orange }
            if isReady { return .green }
            if isFailed { return .red }
            return .secondary
        }()
        let badgeColors: [Color] = isReady
            ? [.green, .mint]
            : (isFailed ? [.red, .orange] : (isAutoReconnecting ? [.orange, .yellow] : [.blue, .teal]))

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                SimDeckIconBadge(
                    systemImage: isFailed ? "wifi.exclamationmark" : "wifi",
                    colors: badgeColors,
                    size: 36
                )
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("Wi-Fi 通话")
                            .font(.subheadline.weight(.semibold))
                        SimDeckStatusPill(
                            title: pillTitle,
                            color: pillColor,
                            isPulsing: isRunning || isAutoReconnecting
                        )
                    }
                    if let identity = usbReader.usimIdentity {
                        Text("PLMN \(identity.plmn) · \(voWiFiManager.effectiveEPDGHost(for: identity))")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else if let plmn = usbReader.euiccInfo.activePLMN {
                        Text("PLMN \(plmn)")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    } else {
                        Text(voWiFiManager.statusSummary)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                if isRunning {
                    ProgressView().controlSize(.small)
                }
                Button {
                    showEPDGChecker = true
                } label: {
                    Image(systemName: "antenna.radiowaves.left.and.right")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(6)
                        .background(Color(.tertiarySystemFill))
                        .clipShape(Circle())
                }
                .buttonStyle(SimDeckPressButtonStyle())
                .accessibilityLabel("检测 ePDG 可用性")
                Menu {
                    Button {
                        showVoWiFiConfig = true
                    } label: {
                        Label("查看 / 修改配置", systemImage: "slider.horizontal.3")
                    }
                    Button {
                        showVoWiFiLog = true
                    } label: {
                        Label("连接日志", systemImage: "doc.text")
                    }
                    Button {
                        showEPDGChecker = true
                    } label: {
                        Label("检测 ePDG / VoWiFi 可用性", systemImage: "antenna.radiowaves.left.and.right")
                    }
                    Button {
                        showVoWiFiDiagnostics = true
                    } label: {
                        Label("VoWiFi 诊断详情", systemImage: "phone.badge.waveform")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
                Toggle("", isOn: Binding(
                    get: { voWiFiManager.isToggleOn },
                    set: { newVal in
                        SimDeckHaptics.medium()
                        voWiFiManager.toggle(
                            enabled: newVal,
                            identity: usbReader.usimIdentity,
                            usimAuth: { rand, autn in
                                try await usbReader.performUSIMAuthenticate(rand: rand, autn: autn)
                            }
                        )
                    }
                ))
                .labelsHidden()
                .disabled(!voWiFiManager.isToggleOn && usbReader.usimIdentity == nil)
            }

            // 6-stage visual stepper with checkmark / active pulse / failure xmark
            HStack(spacing: 0) {
                ForEach(VoWiFiStage.allCases, id: \.rawValue) { stage in
                    let isStageDone = stage.rawValue <= voWiFiManager.completedStageIndex
                    let isStageActive = voWiFiManager.activeStage == stage
                    let isStageFailed = voWiFiManager.failedStage == stage
                    let leftLineColor: Color = {
                        guard stage.rawValue > 0 else { return .clear }
                        if isStageFailed { return .red.opacity(0.65) }
                        if isStageDone || isStageActive { return .green.opacity(0.65) }
                        return Color(.separator).opacity(0.35)
                    }()
                    let rightLineColor: Color = {
                        guard stage.rawValue < VoWiFiStage.allCases.count - 1 else { return .clear }
                        if voWiFiManager.failedStage?.rawValue == stage.rawValue + 1 { return .red.opacity(0.65) }
                        if stage.rawValue < voWiFiManager.completedStageIndex { return .green.opacity(0.65) }
                        if stage.rawValue == voWiFiManager.completedStageIndex && voWiFiManager.activeStage != nil {
                            return Color.accentColor.opacity(0.55)
                        }
                        return Color(.separator).opacity(0.35)
                    }()

                    VStack(spacing: 5) {
                        HStack(spacing: 0) {
                            Rectangle()
                                .fill(leftLineColor)
                                .frame(height: 2)

                            ZStack {
                                if isStageFailed {
                                    Circle()
                                        .fill(Color.red)
                                        .frame(width: 18, height: 18)
                                    Image(systemName: "xmark")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(.white)
                                } else if isStageDone {
                                    Circle()
                                        .fill(Color.green)
                                        .frame(width: 18, height: 18)
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(.white)
                                } else if isStageActive {
                                    SimDeckSonarRing(color: Color.accentColor, size: 18)
                                    Circle()
                                        .fill(Color.accentColor.opacity(0.16))
                                        .frame(width: 20, height: 20)
                                    Circle()
                                        .stroke(Color.accentColor, lineWidth: 2)
                                        .frame(width: 16, height: 16)
                                    Circle()
                                        .fill(Color.accentColor)
                                        .frame(width: 7, height: 7)
                                } else {
                                    Circle()
                                        .fill(Color(.tertiarySystemFill))
                                        .frame(width: 14, height: 14)
                                }
                            }
                            .frame(width: 20, height: 20)

                            Rectangle()
                                .fill(rightLineColor)
                                .frame(height: 2)
                        }

                        Text(stage.shortLabel)
                            .font(.caption2.weight(isStageActive || isStageFailed ? .semibold : .regular))
                            .foregroundStyle(isStageFailed ? .red : (isStageActive ? Color.accentColor : (isStageDone ? .primary : .secondary)))
                    }
                }
            }
            .animation(SimDeckMotion.spring, value: voWiFiManager.completedStageIndex)
            .animation(SimDeckMotion.spring, value: voWiFiManager.activeStage)
            .animation(SimDeckMotion.spring, value: voWiFiManager.failedStage)

            if isReady {
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    let uptime = voDiag.formattedUptime(at: ctx.date)
                    HStack(spacing: 8) {
                        HStack(spacing: 4) {
                            Text("已注册")
                                .lineLimit(1)
                            Text(uptime)
                                .simDeckNumericFlow(value: uptime)
                                .fixedSize()
                                .layoutPriority(2)
                            Text("· 重连 \(voDiag.reconnectCount)")
                                .simDeckNumericFlow(value: voDiag.reconnectCount)
                                .lineLimit(1)
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .minimumScaleFactor(0.85)
                        Spacer(minLength: 4)
                        HStack(spacing: 6) {
                            Label("语音", systemImage: "phone.fill")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.green)
                            Label("短信", systemImage: "message.fill")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.green)
                        }
                        .fixedSize()
                    }
                    .padding(.top, 2)
                }
            }

            if isFailed, let failed = voWiFiManager.failedStage {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                            .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("在「\(failed.detailName)」阶段中断，开关已自动复位")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.red)
                            Text(voWiFiManager.statusSummary)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    HStack(spacing: 8) {
                        Button {
                            SimDeckHaptics.medium()
                            voWiFiManager.toggle(
                                enabled: true,
                                identity: usbReader.usimIdentity,
                                usimAuth: { rand, autn in
                                    try await usbReader.performUSIMAuthenticate(rand: rand, autn: autn)
                                }
                            )
                        } label: {
                            Label("重新连接", systemImage: "arrow.clockwise")
                                .font(.caption.weight(.medium))
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .controlSize(.mini)
                        .disabled(usbReader.usimIdentity == nil)

                        Button {
                            withAnimation(SimDeckMotion.springSoft) {
                                showVoWiFiLog = true
                            }
                        } label: {
                            Label("查看日志", systemImage: "doc.text")
                                .font(.caption.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        Spacer()
                    }
                }
                .padding(10)
                .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .transition(.opacity.combined(with: .move(edge: .top)))
            } else if voWiFiManager.needsReconnectAfterSwitch && !voWiFiManager.isToggleOn, usbReader.usimIdentity != nil {
                Button {
                    SimDeckHaptics.medium()
                    voWiFiManager.toggle(
                        enabled: true,
                        identity: usbReader.usimIdentity,
                        usimAuth: { rand, autn in
                            try await usbReader.performUSIMAuthenticate(rand: rand, autn: autn)
                        }
                    )
                } label: {
                    Label("检测到切卡，点此一键重连 VoWiFi", systemImage: "arrow.triangle.2.circlepath")
                        .font(.caption.weight(.medium))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .transition(.opacity.combined(with: .move(edge: .top)))
            } else if voWiFiManager.statusSummary != "未启动" {
                Text(voWiFiManager.statusSummary)
                    .font(.caption2)
                    .foregroundStyle(isReady ? .green : .secondary)
            }

            if !voWiFiManager.logs.isEmpty {
                DisclosureGroup("开启过程日志（\(voWiFiManager.logs.count)）", isExpanded: $showVoWiFiLog) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Spacer()
                            SimDeckCopyButton(textToCopy: voWiFiManager.formattedLogs(), label: "复制日志")
                        }
                        ForEach(Array(voWiFiManager.logs.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(.top, 4)
                }
                .font(.caption)
            }
        }
        .padding(14)
        .simDeckCard(
            cornerRadius: 18,
            borderColor: isReady
                ? Color.green.opacity(0.35)
                : (isFailed ? Color.red.opacity(0.32) : (isRunning ? Color.accentColor.opacity(0.35) : Color.primary.opacity(0.06))),
            borderWidth: (isReady || isFailed || isRunning) ? 1.2 : 0.75
        )
    }

    // MARK: - Profile Grid

    private var patrolActiveBanner: some View {
        HStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
            VStack(alignment: .leading, spacing: 2) {
                Text("多卡巡检进行中")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                if !patrolScheduler.currentStepText.isEmpty {
                    Text(patrolScheduler.currentStepText)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 4)
            Button("停止巡检", role: .destructive) {
                SimDeckHaptics.light()
                patrolScheduler.stopPatrol()
            }
            .font(.caption.weight(.semibold))
            .buttonStyle(.bordered)
            .controlSize(.mini)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color.green.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.green.opacity(0.32), lineWidth: 0.75)
        )
    }

    private func notificationPromptBanner(_ message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "bell.badge.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.caption)
                .foregroundStyle(.primary)
            Spacer(minLength: 4)
            Button("查看") {
                usbReader.pendingNotificationPrompt = nil
                showNotifications = true
            }
            .font(.caption.weight(.semibold))
            Button {
                usbReader.pendingNotificationPrompt = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color.orange.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.orange.opacity(0.28), lineWidth: 0.75)
        )
    }

    private var profilesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("卡内 Profile · \(usbReader.profiles.count)")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if usbReader.isBusy {
                    Text(usbReader.statusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if usbReader.profiles.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "tray")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text("未读取到 eSIM Profile")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
                .simDeckCard()
            } else {
                LazyVGrid(columns: gridColumns, spacing: 12) {
                    ForEach(usbReader.profiles) { profile in
                        ProfileTileView(
                            profile: profile,
                            metadataStore: metadataStore,
                            isBusy: isCardControlLocked || usbReader.profilesStale,
                            isSwitchingThis: switchingProfileICCID == profile.iccid,
                            onToggle: { newState in
                                guard !isCardControlLocked, !usbReader.profilesStale else { return }
                                SimDeckHaptics.medium()
                                withAnimation(SimDeckMotion.springSoft) {
                                    switchingProfileICCID = profile.iccid
                                }
                                Task {
                                    let ok = await usbReader.setProfileEnabled(profile, enabled: newState)
                                    await MainActor.run {
                                        withAnimation(SimDeckMotion.springSoft) {
                                            if switchingProfileICCID == profile.iccid {
                                                switchingProfileICCID = nil
                                            }
                                        }
                                        if ok {
                                            SimDeckHaptics.success()
                                            showReaderToast(newState ? "已切换至「\(metadataStore.displayTitle(for: profile))」" : "已停用「\(metadataStore.displayTitle(for: profile))」")
                                        } else {
                                            SimDeckHaptics.error()
                                        }
                                    }
                                }
                            }
                        )
                        .contextMenu {
                            let cleanICCID = profile.iccid.trimmingCharacters(in: .whitespacesAndNewlines)
                            let alreadySaved = savedCards.contains {
                                !$0.iccid.isEmpty && $0.iccid.trimmingCharacters(in: .whitespacesAndNewlines) == cleanICCID
                            }
                            if !alreadySaved {
                                Button {
                                    importProfileToCards(profile)
                                } label: {
                                    Label("一键加入我的卡片", systemImage: "plus.rectangle.on.rectangle")
                                }
                            } else {
                                Label("已在「我的卡片」中", systemImage: "checkmark.circle")
                            }

                            Button {
                                UIPasteboard.general.string = profile.iccid
                                SimDeckHaptics.light()
                                showReaderToast("已复制 ICCID")
                            } label: {
                                Label("复制 ICCID", systemImage: "doc.on.doc")
                            }

                            Button {
                                editingMetadataProfile = profile
                            } label: {
                                Label("编辑备注与元数据", systemImage: "note.text")
                            }

                            Button {
                                renameText = profile.nickname.isEmpty ? profile.profileName : profile.nickname
                                renamingProfile = profile
                            } label: {
                                Label("修改卡内昵称", systemImage: "pencil")
                            }
                            .disabled(isCardControlLocked || usbReader.profilesStale)

                            Divider()

                            Button(role: .destructive) {
                                deletingProfile = profile
                            } label: {
                                Label("删除 Profile", systemImage: "trash")
                            }
                            .disabled(isCardControlLocked || usbReader.profilesStale)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Auxiliary Cards

    private var multiSlotSwitcherStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(Array(usbReader.slots.enumerated()), id: \.element.id) { idx, slot in
                    let isSelected = usbReader.connectedSlotName == slot.name
                    let summary = usbReader.slotSummaries[slot.name]
                    let title = usbReader.displaySlotName(slot.name)

                    Button {
                        SimDeckHaptics.selection()
                        Task { await usbReader.switchToSlot(slot.name) }
                    } label: {
                        HStack(spacing: 8) {
                            Circle()
                                .fill(isSelected ? Color.green : Color.secondary.opacity(0.4))
                                .frame(width: 8, height: 8)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(title == slot.name ? "卡槽 \(idx + 1) · \(title)" : title)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(isSelected ? Color.white : Color.primary)
                                    .lineLimit(1)
                                if let summary {
                                    let sub = summary.activeProfileTitle.isEmpty
                                        ? "\(summary.profileCount) 张 Profile"
                                        : "\(summary.activeFlag) \(summary.activeProfileTitle) · \(summary.profileCount) 张"
                                    Text(sub)
                                        .font(.caption2)
                                        .foregroundStyle(isSelected ? Color.white.opacity(0.85) : Color.secondary)
                                        .lineLimit(1)
                                } else {
                                    Text(isSelected ? "已连接" : "点击切换并读卡")
                                        .font(.caption2)
                                        .foregroundStyle(isSelected ? Color.white.opacity(0.82) : Color.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(isSelected ? Color.accentColor : Color(.secondarySystemGroupedBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(isSelected ? Color.accentColor : Color.secondary.opacity(0.18), lineWidth: 0.75)
                        )
                    }
                    .buttonStyle(SimDeckPressButtonStyle(scale: 0.96))
                    .disabled(isCardControlLocked)
                    .contextMenu {
                        Button {
                            renamingSlotName = slot.name
                            slotAliasDraft = usbReader.slotAliases[slot.name] ?? ""
                        } label: {
                            Label("重命名此读卡器备注", systemImage: "pencil")
                        }
                    }
                }
            }
            .padding(.horizontal, 1)
        }
    }

    private var slotPickerCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(usbReader.slots.count > 1 ? "检测到 \(usbReader.slots.count) 个读卡器卡槽（点击读取，长按可备注）" : "检测到读卡器卡槽")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(Array(usbReader.slots.enumerated()), id: \.element.id) { idx, slot in
                let summary = usbReader.slotSummaries[slot.name]
                HStack(spacing: 12) {
                    SimDeckIconBadge(systemImage: "simcard", colors: [.blue, .cyan], size: 34)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(usbReader.displaySlotName(slot.name))
                            .font(.body.weight(.medium))
                            .lineLimit(1)
                        if let summary {
                            let label = summary.activeProfileTitle.isEmpty
                                ? "已缓存 \(summary.profileCount) 张 Profile"
                                : "\(summary.activeFlag) \(summary.activeProfileTitle) · \(summary.profileCount) 张"
                            Text(label)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        } else {
                            Text("卡槽 #\(idx + 1) · \(slot.name)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer()
                    Button("读取卡片") {
                        Task { await usbReader.readCard(slotName: slot.name) }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(isCardControlLocked)
                }
                .padding(14)
                .simDeckCard()
                .contextMenu {
                    Button {
                        renamingSlotName = slot.name
                        slotAliasDraft = usbReader.slotAliases[slot.name] ?? ""
                    } label: {
                        Label("重命名备注", systemImage: "pencil")
                    }
                }
            }
        }
    }

    private func errorBanner(_ text: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(text)
                .font(.footnote)
                .foregroundStyle(.primary)
            Spacer()
        }
        .padding(12)
        .background(Color.orange.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.orange.opacity(0.28), lineWidth: 0.75)
        )
    }

    private var scannedLPACard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("最近扫码的激活码")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button("清除") {
                    parsedLPA = nil
                    lastScannedRaw = ""
                }
                .font(.caption)
            }
            if let lpa = parsedLPA {
                LabeledContent("SM-DP+", value: lpa.smdpAddress).font(.caption)
                LabeledContent("Matching ID", value: lpa.matchingID.isEmpty ? "—" : lpa.matchingID).font(.caption)
                Text("点击右上角 + 可直接扫码、选图或粘贴 LPA 下载写入此 eSIM。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                Text(lastScannedRaw)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
            }
        }
        .padding(14)
        .simDeckCard()
    }

    private var debugLogSection: some View {
        DisclosureGroup("APDU 诊断日志（\(usbReader.debugLogs.count)）", isExpanded: $showDebugLog) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 12) {
                    SimDeckCopyButton(textToCopy: usbReader.debugLogs.joined(separator: "\n"), label: "复制日志")
                    Button(role: .destructive) {
                        SimDeckHaptics.light()
                        usbReader.clearDebugLogs()
                    } label: {
                        Label("清空", systemImage: "trash")
                            .font(.caption)
                    }
                    Spacer()
                }
                .padding(.top, 4)

                ForEach(Array(usbReader.debugLogs.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.top, 4)
        }
        .padding(14)
        .simDeckCard()
    }

    private func showReaderToast(_ message: String) {
        toastDismissTask?.cancel()
        cardSyncToast = message
        toastDismissTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            if cardSyncToast == message {
                cardSyncToast = nil
            }
        }
    }

    private func importProfileToCards(_ profile: EUICCProfile) {
        let meta = metadataStore.metadata(for: profile.iccid)
        let nickname = metadataStore.displayTitle(for: profile)
        let carrier: String = {
            if let mc = meta?.carrier.trimmingCharacters(in: .whitespacesAndNewlines), !mc.isEmpty { return mc }
            if !profile.serviceProviderName.isEmpty { return profile.serviceProviderName }
            return profile.profileName
        }()
        let iso = CountryLookup.iso(forPhoneNumber: meta?.phoneNumber ?? "") ?? CountryLookup.iso(forICCID: profile.iccid) ?? ""
        let phone: String = {
            if let mp = meta?.phoneNumber.trimmingCharacters(in: .whitespacesAndNewlines), !mp.isEmpty {
                return CountryLookup.formatPhoneWithTwoSpaces(mp)
            }
            if !iso.isEmpty, let dial = CountryLookup.callingCode(forISO: iso) {
                return "+\(dial)  "
            }
            return ""
        }()
        let newCard = SimCardRecord(
            nickname: nickname,
            iccid: profile.iccid,
            carrier: carrier,
            countryCode: iso,
            phoneNumber: phone,
            kind: .removableESIM,
            expiryDate: Calendar.current.date(byAdding: .day, value: 90, to: Date()),
            renewalCycleDays: 90,
            autoRenewReminderEnabled: true,
            reminderLeadDays: 7
        )
        modelContext.insert(newCard)
        SimDeckHaptics.success()
        showReaderToast("已将「\(nickname)」加入我的卡片")
        Task { @MainActor in
            await container.reminderScheduler.scheduleReminder(for: newCard)
            if !carrier.isEmpty {
                await CarrierIconStore.shared.fetchAndAssignIfNeeded(
                    forKey: newCard.id.uuidString,
                    carrier: carrier,
                    countryCode: iso
                )
            }
        }
    }

    private var bleSection: some View {
        DisclosureGroup("BLE 蓝牙读卡器（\(bleReader.stateDescription)）", isExpanded: $showAdvancedBLE) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(bleReader.statusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if let connected = bleReader.connectedReader {
                        Button("断开 \(connected.name)", role: .destructive) {
                            bleReader.disconnect()
                        }
                        .font(.caption)
                    } else {
                        Button(bleReader.isScanning ? "停止扫描" : "扫描 BLE") {
                            if bleReader.isScanning { bleReader.stopScanning() }
                            else { bleReader.startScanning() }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                ForEach(bleReader.discoveredReaders) { reader in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(reader.name).font(.subheadline)
                            Text("RSSI: \(reader.rssi) dBm").font(.caption2).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("连接") { bleReader.connect(to: reader) }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.mini)
                    }
                }
            }
            .padding(.top, 8)
        }
        .padding(14)
        .simDeckCard()
    }
}

private struct ProfileTileView: View {
    let profile: EUICCProfile
    @ObservedObject var metadataStore: ProfileMetadataStore
    let isBusy: Bool
    var isSwitchingThis: Bool = false
    let onToggle: (Bool) -> Void

    var body: some View {
        let subtitle = metadataStore.displaySubtitle(for: profile)
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(profile.isEnabled ? Color.green.opacity(0.10) : Color(.tertiarySystemFill))
                    .frame(width: 44, height: 44)
                Text(metadataStore.displayFlag(for: profile))
                    .font(.system(size: 25))
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(metadataStore.displayTitle(for: profile))
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    if isSwitchingThis {
                        SimDeckStatusPill(title: "切换中", color: .blue, isPulsing: true)
                    } else if profile.isEnabled {
                        SimDeckStatusPill(title: "使用中", color: .green)
                    }
                }
                Text(profile.maskedICCID)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            if isSwitchingThis {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 51, height: 31)
            } else {
                Toggle("", isOn: Binding(
                    get: { profile.isEnabled },
                    set: { newValue in
                        guard newValue != profile.isEnabled else { return }
                        onToggle(newValue)
                    }
                ))
                .labelsHidden()
                .disabled(isBusy)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .simDeckCard(
            cornerRadius: 18,
            borderColor: isSwitchingThis ? Color.accentColor.opacity(0.5) : (profile.isEnabled ? Color.green.opacity(0.45) : nil),
            borderWidth: (isSwitchingThis || profile.isEnabled) ? 1.4 : 0.75
        )
        .animation(SimDeckMotion.springSoft, value: isSwitchingThis)
        .animation(SimDeckMotion.springSoft, value: profile.isEnabled)
    }
}
