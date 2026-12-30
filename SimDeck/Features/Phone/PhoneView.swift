import SwiftUI

struct PhoneView: View {
    @EnvironmentObject private var container: AppContainer
    @ObservedObject var voWiFiManager: VoWiFiManager
    @ObservedObject private var metadataStore = ProfileMetadataStore.shared
    @ObservedObject private var contacts = ContactLookupStore.shared
    @ObservedObject private var privacyManager = PrivacyManager.shared
    @ObservedObject private var callRecorder = CallRecorder.shared
    @ObservedObject private var callTranslator = CallTranslator.shared
    @Environment(\.horizontalSizeClass) private var sizeClass

    @State private var dialError: String?
    @State private var dialedNumber: String = ""
    @State private var showCallLogs: Bool = false
    @State private var showInCallDTMF: Bool = false
    @State private var dtmfInput: String = ""
    @State private var showRecordings: Bool = false
    @State private var showTranslatorSettings: Bool = false
    @State private var showLiveSystemTranslation: Bool = false
    @State private var showClearHistoryConfirm: Bool = false
    @State private var lastZeroLongPressAt: Date = .distantPast
    private static let shortTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()
    private let lightImpact = UIImpactFeedbackGenerator(style: .light)
    private let mediumImpact = UIImpactFeedbackGenerator(style: .medium)

    private let keypadRows: [[(digit: String, letters: String)]] = [
        [("1", ""), ("2", "ABC"), ("3", "DEF")],
        [("4", "GHI"), ("5", "JKL"), ("6", "MNO")],
        [("7", "PQRS"), ("8", "TUV"), ("9", "WXYZ")],
        [("*", ""), ("0", "+"), ("#", "")]
    ]

    var body: some View {
        NavigationStack {
            ScrollView {
                SimDeckAdaptiveContainer(maxWidth: 960) {
                    VStack(spacing: 16) {
                        statusHeader

                        if case .incoming(let caller) = voWiFiManager.callState {
                            incomingCallCard(caller: caller)
                        } else if voWiFiManager.callState.isActive {
                            activeCallCard
                        } else if case .ended(let reason) = voWiFiManager.callState {
                            endedBanner(reason: reason)
                        }

                        if sizeClass == .regular {
                            HStack(alignment: .top, spacing: 20) {
                                dialerCard
                                    .frame(maxWidth: 420)
                                VStack(spacing: 16) {
                                    recentCallsCard
                                    callLogsCard
                                }
                                .frame(maxWidth: .infinity)
                            }
                        } else {
                            dialerCard
                            if !voWiFiManager.callHistory.isEmpty {
                                recentCallsCard
                            }
                            callLogsCard
                        }
                    }
                }
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("电话")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 14) {
                        Button {
                            showTranslatorSettings = true
                        } label: {
                            Image(systemName: "globe")
                        }
                        .accessibilityLabel("通话翻译设置")

                        Button {
                            showRecordings = true
                        } label: {
                            Image(systemName: callRecorder.isRecording ? "record.circle.fill" : "waveform")
                                .foregroundStyle(callRecorder.isRecording ? Color.red : Color.accentColor)
                        }
                        .accessibilityLabel("通话录音")
                    }
                }
            }
            .sheet(isPresented: $showRecordings) {
                CallRecordingsSheet()
            }
            .sheet(isPresented: $showTranslatorSettings) {
                CallTranslatorSettingsSheet()
            }
            .confirmationDialog(
                "确定清空全部通话记录吗？",
                isPresented: $showClearHistoryConfirm,
                titleVisibility: .visible
            ) {
                Button("清空全部通话记录", role: .destructive) {
                    voWiFiManager.clearCallHistory()
                }
                Button("取消", role: .cancel) {}
            }
            .modifier(OptionalSystemTranslationModifier(isPresented: $showLiveSystemTranslation, text: callTranslator.liveTranscript))
            .onChange(of: voWiFiManager.callState.isActive) { _, active in
                if !active {
                    showInCallDTMF = false
                    dtmfInput = ""
                    callRecorder.stopRecording(
                        finalTranscript: callTranslator.liveTranscript,
                        finalTranslation: callTranslator.liveTranslation
                    )
                    callTranslator.stopLive()
                }
            }
            .onAppear {
                consumePendingDial()
            }
            .onChange(of: container.pendingDialNumber) { _, _ in
                consumePendingDial()
            }
        }
    }

    private func consumePendingDial() {
        guard let num = container.pendingDialNumber, !num.isEmpty else { return }
        dialedNumber = num
        container.pendingDialNumber = nil
    }

    private var statusHeader: some View {
        HStack(spacing: 12) {
            SimDeckIconBadge(
                systemImage: "phone.fill",
                colors: voWiFiManager.isReady ? [.green, .teal] : (voWiFiManager.isRunning ? [.blue, .cyan] : [.gray, .secondary]),
                size: 42
            )
            VStack(alignment: .leading, spacing: 2) {
                let displaySelfNum = privacyManager.isPrivacyMaskEnabled
                    ? CountryCardTheme.maskPhoneNumber(voWiFiManager.currentPhoneNumber)
                    : voWiFiManager.currentPhoneNumber
                let activeBadge = metadataStore.lineBadge(
                    forPhoneNumber: voWiFiManager.currentPhoneNumber,
                    fallbackDisplay: displaySelfNum
                )
                Text(activeBadge.isEmpty ? "Wi-Fi Calling 语音" : activeBadge)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text(voWiFiManager.isReady ? "AMR-WB / AMR / G.711 已就绪" : (voWiFiManager.isRunning ? "正在连接 Wi-Fi 通话…" : "请先在「读卡器」开启 Wi-Fi 通话"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            SimDeckStatusPill(
                title: voWiFiManager.isReady ? "已连接" : (voWiFiManager.isRunning ? "连接中" : "未连接"),
                color: voWiFiManager.isReady ? .green : (voWiFiManager.isRunning ? .blue : .secondary),
                isPulsing: voWiFiManager.isRunning
            )
        }
        .padding(14)
        .simDeckCard()
        .contentShape(Rectangle())
        .onTapGesture {
            if !voWiFiManager.isReady && !voWiFiManager.isRunning {
                SimDeckHaptics.selection()
                container.selectedTab = .reader
            }
        }
    }

    private func incomingCallCard(caller: String) -> some View {
        let contactName = contacts.displayName(forPhoneNumber: caller)
        let displayNumber = privacyManager.isPrivacyMaskEnabled
            ? CountryCardTheme.maskPhoneNumber(caller)
            : caller
        return VStack(spacing: 14) {
            Text("来电")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.green)
            if let contactName {
                VStack(spacing: 4) {
                    Text(contactName)
                        .font(.title2.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    if !displayNumber.isEmpty {
                        Text(displayNumber)
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                }
            } else {
                Text(displayNumber)
                    .font(.title2.weight(.semibold).monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            HStack(spacing: 24) {
                Button {
                    SimDeckHaptics.medium()
                    Task { await voWiFiManager.hangupCall() }
                } label: {
                    Label("拒接", systemImage: "phone.down.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)

                Button {
                    SimDeckHaptics.success()
                    Task { await voWiFiManager.answerCall() }
                } label: {
                    Label("接听", systemImage: "phone.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
            }
        }
        .padding(18)
        .simDeckCard(borderColor: .green.opacity(0.45), borderWidth: 1.5)
    }

    private var activeCallCard: some View {
        VStack(spacing: 16) {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                VStack(spacing: 6) {
                    let subtitle = activeCallSubtitle(at: context.date)
                    HStack(spacing: 6) {
                        Circle()
                            .fill(voWiFiManager.callState.isActive ? Color.green : Color.secondary)
                            .frame(width: 8, height: 8)
                        Text(subtitle)
                            .font(.subheadline.weight(.medium))
                            .simDeckNumericFlow(value: subtitle)
                            .foregroundStyle(.secondary)
                    }
                    let remoteNumber = voWiFiManager.callState.remoteNumber
                    let contactName = contacts.displayName(forPhoneNumber: remoteNumber)
                    let displayNumber = privacyManager.isPrivacyMaskEnabled
                        ? CountryCardTheme.maskPhoneNumber(remoteNumber)
                        : remoteNumber
                    if let contactName {
                        Text(contactName)
                            .font(.title2.weight(.semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                        if !displayNumber.isEmpty {
                            Text(displayNumber)
                                .font(.subheadline.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                        }
                    } else {
                        Text(displayNumber)
                            .font(.title2.weight(.semibold).monospacedDigit())
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }

                    let q = VoWiFiPacketTracer.shared.snapshotQuality()
                    if q.sampleRate > 0 {
                        HStack(spacing: 10) {
                            Label("\(q.codecName)", systemImage: "waveform.path.ecg")
                            Text("RX \(q.rxPackets) / TX \(q.txPackets)")
                            Text("抖动 \(q.jitterDepth)")
                            if q.gapSkips > 0 {
                                Text("跳帧 \(q.gapSkips)").foregroundStyle(.orange)
                            }
                        }
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Color(.tertiarySystemFill))
                        .clipShape(Capsule())
                    }
                }
            }

            HStack(spacing: 16) {
                callControlButton(
                    icon: voWiFiManager.isCallMuted ? "mic.slash.fill" : "mic.fill",
                    label: "静音",
                    active: voWiFiManager.isCallMuted
                ) {
                    SimDeckHaptics.light()
                    voWiFiManager.toggleMute()
                }

                callControlButton(
                    icon: "circle.grid.3x3.fill",
                    label: "按键",
                    active: showInCallDTMF
                ) {
                    SimDeckHaptics.light()
                    withAnimation(SimDeckMotion.springSoft) {
                        showInCallDTMF.toggle()
                    }
                }

                callControlButton(
                    icon: voWiFiManager.isCallSpeaker ? "speaker.wave.3.fill" : "speaker.wave.2.fill",
                    label: "免提",
                    active: voWiFiManager.isCallSpeaker
                ) {
                    SimDeckHaptics.light()
                    voWiFiManager.toggleSpeaker()
                }

                Button {
                    SimDeckHaptics.medium()
                    Task { await voWiFiManager.hangupCall() }
                } label: {
                    VStack(spacing: 6) {
                        Circle()
                            .fill(Color.red)
                            .frame(width: 56, height: 56)
                            .overlay(
                                Image(systemName: "phone.down.fill")
                                    .font(.title3)
                                    .foregroundStyle(.white)
                            )
                        Text("挂断")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(SimDeckPressButtonStyle())
            }

            // Secondary row: local recording & live speech caption/translation
            HStack(spacing: 12) {
                Button {
                    SimDeckHaptics.medium()
                    if callRecorder.isRecording {
                        callRecorder.stopRecording(
                            finalTranscript: callTranslator.liveTranscript,
                            finalTranslation: callTranslator.liveTranslation
                        )
                    } else {
                        let peer = voWiFiManager.callState.remoteNumber.isEmpty ? dialedNumber : voWiFiManager.callState.remoteNumber
                        callRecorder.startRecording(phoneNumber: peer)
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: callRecorder.isRecording ? "stop.circle.fill" : "record.circle")
                        if callRecorder.isRecording {
                            let s = Int(callRecorder.recordingDuration)
                            let recTime = String(format: "停止 %02d:%02d", s / 60, s % 60)
                            Text(recTime)
                                .simDeckNumericFlow(value: recTime)
                        } else {
                            Text("本地录音")
                        }
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(callRecorder.isRecording ? Color.white : Color.red)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(callRecorder.isRecording ? Color.red : Color.red.opacity(0.12))
                    .clipShape(Capsule())
                }
                .buttonStyle(SimDeckPressButtonStyle(scale: 0.95))

                Button {
                    SimDeckHaptics.light()
                    if callTranslator.isLiveActive {
                        callTranslator.stopLive()
                    } else {
                        callTranslator.startLive()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "captions.bubble")
                        Text(callTranslator.isLiveActive ? "关闭字幕" : "字幕翻译")
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(callTranslator.isLiveActive ? Color.white : Color.blue)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(callTranslator.isLiveActive ? Color.blue : Color.blue.opacity(0.12))
                    .clipShape(Capsule())
                }
                .buttonStyle(SimDeckPressButtonStyle(scale: 0.95))
            }
            .padding(.top, 2)

            if callTranslator.isLiveActive || !callTranslator.statusText.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Label(callTranslator.statusText.isEmpty ? "实时字幕" : callTranslator.statusText, systemImage: "waveform.and.magnifyingglass")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if #available(iOS 18.0, *), !callTranslator.liveTranscript.isEmpty {
                            Button("系统翻译") {
                                showLiveSystemTranslation = true
                            }
                            .font(.caption2.weight(.semibold))
                        }
                    }
                    if !callTranslator.liveTranscript.isEmpty {
                        Text(callTranslator.liveTranscript)
                            .font(.footnote)
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if !callTranslator.liveTranslation.isEmpty {
                        Divider()
                        Text(callTranslator.liveTranslation)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(Color.accentColor)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(10)
                .background(Color(.tertiarySystemFill).opacity(0.7))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            if showInCallDTMF {
                VStack(spacing: 10) {
                    if !dtmfInput.isEmpty {
                        Text(dtmfInput)
                            .font(.headline.monospacedDigit())
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                    ForEach(0..<keypadRows.count, id: \.self) { rowIdx in
                        HStack(spacing: 14) {
                            ForEach(keypadRows[rowIdx], id: \.digit) { key in
                                Button {
                                    lightImpact.impactOccurred()
                                    if let ch = key.digit.first {
                                        dtmfInput.append(ch)
                                        voWiFiManager.sendDTMF(ch)
                                    }
                                } label: {
                                    Text(key.digit)
                                        .font(.title3.weight(.medium))
                                        .frame(width: 52, height: 52)
                                        .background(Color(.tertiarySystemFill))
                                        .clipShape(Circle())
                                }
                                .buttonStyle(SimDeckPressButtonStyle(scale: 0.90))
                            }
                        }
                    }
                }
                .padding(.top, 6)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(20)
        .simDeckCard(borderColor: Color.green.opacity(0.35), borderWidth: 1.2)
    }

    private func activeCallSubtitle(at date: Date) -> String {
        if case .connected(_, let start) = voWiFiManager.callState {
            let elapsed = max(0, Int(date.timeIntervalSince(start)))
            return String(format: "%02d:%02d · VoWiFi RTP", elapsed / 60, elapsed % 60)
        }
        return voWiFiManager.callState.statusLabel
    }

    private func callControlButton(icon: String, label: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Circle()
                    .fill(active ? Color.accentColor : Color(.tertiarySystemFill))
                    .frame(width: 58, height: 58)
                    .overlay(
                        Image(systemName: icon)
                            .font(.title3)
                            .foregroundStyle(active ? .white : .primary)
                    )
                Text(label)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
    }

    private func endedBanner(reason: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "phone.down.circle.fill")
                .foregroundStyle(.secondary)
            Text(reason)
                .font(.footnote)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .simDeckCard()
    }

    private var dialerCard: some View {
        VStack(spacing: 14) {
            HStack(spacing: 8) {
                TextField("输入电话号码（如 +44...）", text: $dialedNumber)
                    .font(.title2.weight(.medium).monospacedDigit())
                    .multilineTextAlignment(.center)
                    .keyboardType(.phonePad)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if !dialedNumber.isEmpty {
                    Button {
                        if !dialedNumber.isEmpty {
                            dialedNumber.removeLast()
                        }
                    } label: {
                        Image(systemName: "delete.left.fill")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                    }
                    .simultaneousGesture(LongPressGesture().onEnded { _ in
                        dialedNumber = ""
                    })
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)

            VStack(spacing: 12) {
                ForEach(0..<keypadRows.count, id: \.self) { rowIdx in
                    HStack(spacing: 18) {
                        ForEach(keypadRows[rowIdx], id: \.digit) { key in
                            Button {
                                if key.digit == "0" && Date().timeIntervalSince(lastZeroLongPressAt) < 0.6 {
                                    lastZeroLongPressAt = .distantPast
                                    return
                                }
                                lightImpact.impactOccurred()
                                dialedNumber.append(key.digit)
                            } label: {
                                VStack(spacing: 1) {
                                    Text(key.digit)
                                        .font(.title2.weight(.regular))
                                    if !key.letters.isEmpty {
                                        Text(key.letters)
                                            .font(.system(size: 9, weight: .semibold))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .frame(width: 68, height: 68)
                                .background(Color(.tertiarySystemFill))
                                .clipShape(Circle())
                            }
                            .buttonStyle(SimDeckPressButtonStyle(scale: 0.90))
                            .simultaneousGesture(
                                LongPressGesture(minimumDuration: 0.45).onEnded { _ in
                                    if key.digit == "0" {
                                        lastZeroLongPressAt = Date()
                                        mediumImpact.impactOccurred()
                                        dialedNumber.append("+")
                                    }
                                }
                            )
                        }
                    }
                }
            }

            Button {
                mediumImpact.impactOccurred()
                let target = dialedNumber
                Task { dialError = await voWiFiManager.makeCall(to: target) }
            } label: {
                Circle()
                    .fill(canDial ? Color.green : Color(.tertiarySystemFill))
                    .frame(width: 68, height: 68)
                    .overlay(
                        Image(systemName: "phone.fill")
                            .font(.title2)
                            .foregroundStyle(canDial ? .white : .secondary)
                    )
                    .shadow(color: canDial ? Color.green.opacity(0.32) : .clear, radius: 10, x: 0, y: 4)
            }
            .buttonStyle(SimDeckPressButtonStyle(scale: 0.92))
            .disabled(!canDial)
            .padding(.top, 4)
            .onChange(of: dialedNumber) { _, _ in dialError = nil }
            if voWiFiManager.isCallActionInProgress {
                ProgressView("正在检查麦克风权限并连接…")
            } else if !dialedNumber.isEmpty && DialAddress.normalize(dialedNumber) == nil {
                Text("号码格式无效，支持国际号码和 *、# 短码").font(.caption).foregroundStyle(.orange)
            } else if let dialError {
                Text(dialError).font(.caption).foregroundStyle(.orange)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(18)
        .simDeckCard()
    }

    private var canDial: Bool {
        DialAddress.normalize(dialedNumber) != nil && !voWiFiManager.isCallActionInProgress &&
        voWiFiManager.isReady &&
        !voWiFiManager.callState.isActive
    }

    private var recentCallsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("最近通话")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if contacts.authorizationStatus == .notDetermined {
                    Button("匹配通讯录") {
                        Task { await contacts.requestAccessAndLoad() }
                    }
                    .font(.caption)
                }
                if !voWiFiManager.callHistory.isEmpty {
                    Button("清空") {
                        showClearHistoryConfirm = true
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }

            if voWiFiManager.callHistory.isEmpty {
                Text("暂无通话记录")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 24)
            } else {
                ForEach(voWiFiManager.callHistory) { rec in
                    Button {
                        dialedNumber = rec.number
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: directionIcon(rec.direction))
                                .font(.footnote)
                                .foregroundStyle(rec.direction == .missed ? .red : .secondary)
                                .frame(width: 20)
                            VStack(alignment: .leading, spacing: 2) {
                                let contactName = contacts.displayName(forPhoneNumber: rec.number)
                                let displayNum = privacyManager.isPrivacyMaskEnabled
                                    ? CountryCardTheme.maskPhoneNumber(rec.number)
                                    : rec.number
                                Text(contactName.map { "\($0) · \(displayNum)" } ?? displayNum)
                                    .font(.subheadline.weight(.medium).monospacedDigit())
                                    .foregroundStyle(rec.direction == .missed ? .red : .primary)
                                Text(recordSubtitle(rec))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(shortTime(rec.timestamp))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(.plain)
                    if rec.id != voWiFiManager.callHistory.last?.id {
                        Divider()
                    }
                }
            }
        }
        .padding(16)
        .simDeckCard()
    }

    private var callLogsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showCallLogs.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: showCallLogs ? "chevron.down" : "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text("通话与信令日志 (\(voWiFiManager.logs.count))")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                    }
                }
                .buttonStyle(.plain)

                Spacer()

                if !voWiFiManager.logs.isEmpty {
                    Button("复制") {
                        UIPasteboard.general.string = voWiFiManager.formattedLogs()
                    }
                    .font(.caption)
                    Button("清空") {
                        voWiFiManager.clearLogs()
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }

            if showCallLogs {
                if voWiFiManager.logs.isEmpty {
                    Text("暂无日志，发起或接听通话后会在这里显示 SIP 与 RTP 诊断信息。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 8)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 4) {
                                ForEach(Array(voWiFiManager.logs.enumerated()), id: \.offset) { idx, line in
                                    Text(line)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .id(idx)
                                }
                            }
                            .padding(8)
                        }
                        .frame(maxHeight: 240)
                        .background(Color(.tertiarySystemGroupedBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .onChange(of: voWiFiManager.logs.count) { _, newCount in
                            if newCount > 0 {
                                withAnimation(.easeOut(duration: 0.15)) {
                                    proxy.scrollTo(newCount - 1, anchor: .bottom)
                                }
                            }
                        }
                    }
                }
            }
        }
        .padding(16)
        .simDeckCard()
    }

    private func directionIcon(_ dir: VoWiFiCallRecord.Direction) -> String {
        switch dir {
        case .outgoing: return "phone.arrow.up.right"
        case .incoming: return "phone.arrow.down.left"
        case .missed: return "phone.arrow.down.left.fill"
        }
    }

    private func recordSubtitle(_ rec: VoWiFiCallRecord) -> String {
        let durText = rec.durationSeconds > 0
            ? String(format: "%d:%02d", rec.durationSeconds / 60, rec.durationSeconds % 60)
            : (rec.direction == .missed ? "未接" : "未接通")
        let displayLocalLine = privacyManager.isPrivacyMaskEnabled
            ? CountryCardTheme.maskPhoneNumber(rec.localLine)
            : rec.localLine
        let badge = metadataStore.lineBadge(forPhoneNumber: rec.localLine, fallbackDisplay: displayLocalLine)
        return badge.isEmpty ? durText : "\(durText) · \(badge)"
    }

    private func shortTime(_ date: Date) -> String {
        Self.shortTimeFormatter.string(from: date)
    }
}
