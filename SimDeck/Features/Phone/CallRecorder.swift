import Foundation
import SwiftUI
import AVFoundation

extension Notification.Name {
    static let simDeckVoiceCallBecameActive = Notification.Name("com.example.simdeck.voiceCallBecameActive")
}

struct CallRecordingItem: Identifiable, Codable, Equatable {
    let id: UUID
    var phoneNumber: String
    let createdAt: Date
    var durationSeconds: Double
    let fileName: String
    var sampleRate: Int
    var transcript: String
    var translation: String

    init(
        id: UUID = UUID(),
        phoneNumber: String,
        createdAt: Date = Date(),
        durationSeconds: Double,
        fileName: String,
        sampleRate: Int,
        transcript: String = "",
        translation: String = ""
    ) {
        self.id = id
        self.phoneNumber = phoneNumber
        self.createdAt = createdAt
        self.durationSeconds = durationSeconds
        self.fileName = fileName
        self.sampleRate = sampleRate
        self.transcript = transcript
        self.translation = translation
    }

    var formattedDuration: String {
        let total = max(0, Int(durationSeconds.rounded()))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}

/// Thread-safe local PCM WAV call recorder fed directly from `G711RTPEngine`.
/// Mixes decoded remote RX and local mic TX into a single mono 16-bit PCM WAV file in `Documents/CallRecordings/`.
final class CallRecorder: ObservableObject, @unchecked Sendable {
    static let shared = CallRecorder()

    @Published private(set) var isRecording = false
    @Published private(set) var recordingDuration: TimeInterval = 0
    @Published private(set) var recordings: [CallRecordingItem] = []

    @Published private(set) var unindexedFiles: [String] = []
    @Published private(set) var storageWarning: String?
    private let writerQueue = DispatchQueue(label: "com.example.simdeck.callrecorder", qos: .utility)
    private let stateLock = NSLock()
    private var recordingFlag = false
    private var recordingSessionID: UUID?
    private var activeURL: URL?
    private var activeHandle: FileHandle?
    private var activeID: UUID?
    private var activePhone = ""
    private var activeStart = Date()
    private var activeSampleRate = 16000
    private var bytesWritten: UInt32 = 0
    private var remoteQueue: ArraySlice<Int16> = []
    private var localQueue: ArraySlice<Int16> = []
    private var durationTimer: Timer?

    private let storageKey = "simdeck.call_recordings.v1"

    private let dirURL: URL = {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dir = docs.appendingPathComponent("CallRecordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private init() {
        if let data = UserDefaults.standard.data(forKey: storageKey) {
            if let decoded = try? JSONDecoder().decode([CallRecordingItem].self, from: data) {
                recordings = decoded
            } else {
                UserDefaults.standard.set(data, forKey: storageKey + ".unreadable")
                storageWarning = "录音索引读取失败，原文件已保留，请检查待恢复录音。"
            }
        }
        let known = Set(recordings.map(\.fileName))
        let dir = dirURL
        writerQueue.async { [weak self] in
            guard let files = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return }
            let missing = files.filter { $0.hasPrefix("call_") && $0.hasSuffix(".wav") && !known.contains($0) }
            Task { @MainActor [weak self] in self?.unindexedFiles = missing.sorted() }
        }
    }

    // Recover only the mono PCM format emitted by this recorder. Never rewrite an unknown file.
    static func recoverWAV(at url: URL) throws -> CallRecordingItem {
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        let header = try handle.read(upToCount: 44) ?? Data()
        let size = try handle.seekToEnd()
        guard header.count == 44, size > 44, size <= UInt64(UInt32.max), size.isMultiple(of: 2) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let rate = header.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 24, as: UInt32.self)) }
        guard (8000...192000).contains(rate) else { throw CocoaError(.fileReadCorruptFile) }
        let length = UInt32(size - 44)
        let expected = makeWAVHeader(dataSize: length, sampleRate: rate, channels: 1, bitsPerSample: 16)
        if header != expected {
            guard header == makeWAVHeader(dataSize: 0, sampleRate: rate, channels: 1, bitsPerSample: 16) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            try handle.seek(toOffset: 0)
            try handle.write(contentsOf: expected)
        }
        let date = (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
        return CallRecordingItem(phoneNumber: "已恢复录音", createdAt: date,
            durationSeconds: Double(length) / Double(rate * 2), fileName: url.lastPathComponent, sampleRate: Int(rate))
    }

    func unindexedURL(_ name: String) -> URL { dirURL.appendingPathComponent(name) }

    @MainActor func recover(_ name: String, delete: Bool = false) {
        guard unindexedFiles.contains(name) else { return }
        let url = dirURL.appendingPathComponent(name)
        do {
            if delete { try FileManager.default.removeItem(at: url) }
            else {
                let item = try Self.recoverWAV(at: url)
                recordings.insert(item, at: 0)
                saveMetadata()
            }
            unindexedFiles.removeAll { $0 == name }
            storageWarning = nil
        } catch {
            storageWarning = "处理录音失败，原文件已保留：\(error.localizedDescription)"
        }
    }

    private func isSessionActive(_ sessionID: UUID) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return recordingFlag && recordingSessionID == sessionID
    }

    func fileURL(for item: CallRecordingItem) -> URL {
        dirURL.appendingPathComponent(item.fileName)
    }

    func startRecording(phoneNumber: String, sampleRate: Int = 16000) {
        let id = UUID()
        let fileName = "call_\(Int(Date().timeIntervalSince1970))_\(id.uuidString.prefix(6)).wav"
        let url = dirURL.appendingPathComponent(fileName)
        let sr = max(8000, sampleRate)

        stateLock.lock()
        guard !recordingFlag else {
            stateLock.unlock()
            return
        }
        recordingFlag = true
        recordingSessionID = id
        stateLock.unlock()

        writerQueue.async { [weak self] in
            guard let self else { return }
            guard self.isSessionActive(id) else { return }
            FileManager.default.createFile(atPath: url.path, contents: nil)
            guard let handle = try? FileHandle(forWritingTo: url) else {
                self.stateLock.lock()
                if self.recordingSessionID == id {
                    self.recordingFlag = false
                    self.recordingSessionID = nil
                }
                self.stateLock.unlock()
                return
            }
            do {
                try handle.write(contentsOf: Self.makeWAVHeader(dataSize: 0, sampleRate: UInt32(sr), channels: 1, bitsPerSample: 16))
            } catch {
                try? handle.close()
                try? FileManager.default.removeItem(at: url)
                self.stateLock.lock()
                if self.recordingSessionID == id {
                    self.recordingFlag = false
                    self.recordingSessionID = nil
                }
                self.stateLock.unlock()
                return
            }
            self.activeURL = url
            self.activeHandle = handle
            self.activeID = id
            self.activePhone = phoneNumber
            self.activeStart = Date()
            self.activeSampleRate = sr
            self.bytesWritten = 0
            self.remoteQueue.removeAll(keepingCapacity: true)
            self.localQueue.removeAll(keepingCapacity: true)

            Task { @MainActor [weak self] in
                guard let self, self.isSessionActive(id) else { return }
                self.isRecording = true
                self.recordingDuration = 0
                self.durationTimer?.invalidate()
                self.durationTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                    Task { @MainActor in
                        guard let self, self.isSessionActive(id) else { return }
                        self.recordingDuration += 1
                    }
                }
            }
        }
    }

    func appendRemotePCM(_ samples: [Int16], sampleRate: Int) {
        stateLock.lock()
        let active = recordingFlag
        stateLock.unlock()
        guard active, !samples.isEmpty else { return }

        let copy = samples
        writerQueue.async { [weak self] in
            guard let self, self.activeHandle != nil else { return }
            if sampleRate != self.activeSampleRate && self.bytesWritten == 0 && sampleRate >= 8000 {
                self.activeSampleRate = sampleRate
                try? self.activeHandle?.seek(toOffset: 0)
                try? self.activeHandle?.write(contentsOf: Self.makeWAVHeader(dataSize: 0, sampleRate: UInt32(sampleRate), channels: 1, bitsPerSample: 16))
            }
            self.remoteQueue.append(contentsOf: copy)
            self.drainMixedFrames(flushAll: false)
        }
    }

    func appendLocalPCM(_ samples: [Int16], sampleRate: Int) {
        stateLock.lock()
        let active = recordingFlag
        stateLock.unlock()
        guard active, !samples.isEmpty else { return }

        let copy = samples
        writerQueue.async { [weak self] in
            guard let self, self.activeHandle != nil else { return }
            if sampleRate != self.activeSampleRate && self.bytesWritten == 0 && sampleRate >= 8000 {
                self.activeSampleRate = sampleRate
                try? self.activeHandle?.seek(toOffset: 0)
                try? self.activeHandle?.write(contentsOf: Self.makeWAVHeader(dataSize: 0, sampleRate: UInt32(sampleRate), channels: 1, bitsPerSample: 16))
            }
            self.localQueue.append(contentsOf: copy)
            self.drainMixedFrames(flushAll: false)
        }
    }

    func stopRecording(finalTranscript: String = "", finalTranslation: String = "") {
        stateLock.lock()
        guard recordingFlag else {
            stateLock.unlock()
            return
        }
        recordingFlag = false
        let stoppingID = recordingSessionID
        recordingSessionID = nil
        stateLock.unlock()

        let savedTranscript = finalTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let savedTranslation = finalTranslation.trimmingCharacters(in: .whitespacesAndNewlines)

        Task { @MainActor [weak self] in
            guard let self else { return }
            // Only clear UI recording state if a brand-new recording hasn't started in the meantime
            self.stateLock.lock()
            let stillStopped = !self.recordingFlag || self.recordingSessionID == stoppingID
            self.stateLock.unlock()
            if stillStopped {
                self.durationTimer?.invalidate()
                self.durationTimer = nil
                self.isRecording = false
            }
        }

        writerQueue.async { [weak self] in
            guard let self, let handle = self.activeHandle, let url = self.activeURL, let id = self.activeID else { return }
            self.drainMixedFrames(flushAll: true)

            let totalDataBytes = self.bytesWritten
            let header = Self.makeWAVHeader(dataSize: totalDataBytes, sampleRate: UInt32(self.activeSampleRate), channels: 1, bitsPerSample: 16)
            var finalized = false
            do {
                try handle.seek(toOffset: 0)
                try handle.write(contentsOf: header)
                try handle.close()
                finalized = true
            } catch { try? handle.close() }

            let duration = Double(totalDataBytes) / Double(max(1, self.activeSampleRate * 2))
            let item = CallRecordingItem(
                id: id,
                phoneNumber: self.activePhone.isEmpty ? "未知号码" : self.activePhone,
                createdAt: self.activeStart,
                durationSeconds: duration,
                fileName: url.lastPathComponent,
                sampleRate: self.activeSampleRate,
                transcript: savedTranscript,
                translation: savedTranslation
            )

            self.activeHandle = nil
            self.activeURL = nil
            self.activeID = nil
            self.bytesWritten = 0
            self.remoteQueue.removeAll()
            self.localQueue.removeAll()

            if !finalized {
                Task { @MainActor [weak self] in
                    self?.unindexedFiles.append(url.lastPathComponent)
                    self?.storageWarning = "录音未能正常结束，原文件已保留，请尝试恢复。"
                }
                return
            }
            if totalDataBytes == 0 {
                try? FileManager.default.removeItem(at: url)
                return
            }

            Task { @MainActor [weak self] in
                guard let self else { return }
                self.recordings.insert(item, at: 0)
                self.saveMetadata()
            }
        }
    }

    @MainActor
    func deleteRecording(id: UUID) {
        if let item = recordings.first(where: { $0.id == id }) {
            do { try FileManager.default.removeItem(at: fileURL(for: item)) }
            catch { storageWarning = error.localizedDescription; return }
        }
        recordings.removeAll { $0.id == id }
        saveMetadata()
    }

    @MainActor
    func updateText(id: UUID, transcript: String? = nil, translation: String? = nil) {
        guard let idx = recordings.firstIndex(where: { $0.id == id }) else { return }
        if let transcript { recordings[idx].transcript = transcript }
        if let translation { recordings[idx].translation = translation }
        saveMetadata()
    }

    private func drainMixedFrames(flushAll: Bool) {
        guard let handle = activeHandle else { return }
        let count: Int
        if flushAll {
            count = max(remoteQueue.count, localQueue.count)
        } else {
            // Mix overlapping samples; if one side uses DTX/silence (>200ms lag), drain excess smoothly so A/V stays aligned
            let overlap = min(remoteQueue.count, localQueue.count)
            let maxLag = max(1600, activeSampleRate / 5)
            if overlap > 0 {
                count = overlap
            } else if max(remoteQueue.count, localQueue.count) > maxLag {
                count = max(remoteQueue.count, localQueue.count) - maxLag / 2
            } else {
                return
            }
        }
        guard count > 0 else { return }

        var mixed = [Int16](repeating: 0, count: count)
        for i in 0..<count {
            let r = i < remoteQueue.count ? Int32(remoteQueue[remoteQueue.startIndex + i]) : 0
            let l = i < localQueue.count ? Int32(localQueue[localQueue.startIndex + i]) : 0
            let sum = r + l
            mixed[i] = Int16(max(Int32(Int16.min), min(Int32(Int16.max), sum)))
        }
        if count <= remoteQueue.count {
            remoteQueue.removeFirst(count)
        } else {
            remoteQueue.removeAll(keepingCapacity: true)
        }
        if count <= localQueue.count {
            localQueue.removeFirst(count)
        } else {
            localQueue.removeAll(keepingCapacity: true)
        }

        // Compact occasionally, without shifting every frame on the audio path.
        if remoteQueue.startIndex > 32768 { remoteQueue = ArraySlice(Array(remoteQueue)) }
        if localQueue.startIndex > 32768 { localQueue = ArraySlice(Array(localQueue)) }
        let data = mixed.withUnsafeBufferPointer { Data(buffer: $0) }
        let maxWavData = UInt32.max - 44
        guard bytesWritten < maxWavData else { return }
        let allowed = Int(min(UInt32(data.count), maxWavData - bytesWritten))
        let slice = allowed == data.count ? data : data.prefix(allowed)
        if (try? handle.write(contentsOf: slice)) != nil {
            bytesWritten &+= UInt32(slice.count)
        } else {
            Task { @MainActor [weak self] in self?.storageWarning = "写入录音失败，录音可能不完整，请检查存储空间。" }
        }
    }

    private func saveMetadata() {
        if let encoded = try? JSONEncoder().encode(recordings) {
            UserDefaults.standard.set(encoded, forKey: storageKey)
        }
    }

    private static func makeWAVHeader(dataSize: UInt32, sampleRate: UInt32, channels: UInt16, bitsPerSample: UInt16) -> Data {
        var header = Data(capacity: 44)
        let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)
        func appendLE<T: FixedWidthInteger>(_ val: T) {
            var le = val.littleEndian
            withUnsafeBytes(of: &le) { header.append(contentsOf: $0) }
        }
        header.append("RIFF".data(using: .ascii)!)
        appendLE(dataSize &+ 36)
        header.append("WAVE".data(using: .ascii)!)
        header.append("fmt ".data(using: .ascii)!)
        appendLE(UInt32(16))
        appendLE(UInt16(1)) // PCM
        appendLE(channels)
        appendLE(sampleRate)
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        header.append("data".data(using: .ascii)!)
        appendLE(dataSize)
        return header
    }
}

struct CallRecordingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var recorder = CallRecorder.shared
    @ObservedObject private var contacts = ContactLookupStore.shared
    @State private var selectedItem: CallRecordingItem?
    @State private var deletingFile: String?
    @State private var deletingItem: CallRecordingItem?
    @State private var showingSettings = false

    var body: some View {
        NavigationStack {
            List {
                if let warning = recorder.storageWarning { Text(warning).foregroundStyle(.orange) }
                if !recorder.unindexedFiles.isEmpty {
                    Section("未关联录音 · 恢复时将检查并修复中断的文件头") {
                        ForEach(recorder.unindexedFiles, id: \.self) { name in
                            VStack(alignment: .leading) {
                                Text(name).font(.caption)
                                HStack {
                                    Button("恢复") { recorder.recover(name) }
                                    ShareLink(item: recorder.unindexedURL(name)) { Text("导出原件") }
                                    Button("删除", role: .destructive) { deletingFile = name }
                                }.buttonStyle(.borderless)
                            }
                        }
                    }
                }
                if recorder.recordings.isEmpty && recorder.unindexedFiles.isEmpty {
                    ContentUnavailableView(
                        "暂无通话录音",
                        systemImage: "waveform",
                        description: Text("通话接通后点击「录音」按钮即可保存本地 WAV 录音，并支持转写与翻译。")
                    )
                    .listRowBackground(Color.clear)
                } else {
                    ForEach(recorder.recordings) { item in
                        Button {
                            selectedItem = item
                        } label: {
                            HStack(spacing: 12) {
                                SimDeckIconBadge(systemImage: "waveform", colors: [.red, .orange], size: 36)
                                VStack(alignment: .leading, spacing: 3) {
                                    let name = contacts.displayName(forPhoneNumber: item.phoneNumber)
                                    Text(name.map { "\($0) · \(item.phoneNumber)" } ?? item.phoneNumber)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    HStack(spacing: 6) {
                                        Text(item.createdAt.formatted(date: .abbreviated, time: .shortened))
                                        Text("· \(item.formattedDuration)")
                                            .monospacedDigit()
                                        if !item.transcript.isEmpty {
                                            Text("· 已转写")
                                                .foregroundStyle(Color.accentColor)
                                        }
                                    }
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, 2)
                        }
                        .buttonStyle(.plain)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                deletingItem = item
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                }
            }
            .navigationTitle("通话录音 (\(recorder.recordings.count))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingSettings = true
                    } label: {
                        Image(systemName: "globe")
                    }
                    .accessibilityLabel("翻译设置")
                }
            }
            .sheet(item: $selectedItem) { item in
                CallRecordingDetailSheet(item: item)
            }
            .sheet(isPresented: $showingSettings) {
                CallTranslatorSettingsSheet()
            }
            .alert("永久删除未关联录音？", isPresented: Binding(get: { deletingFile != nil }, set: { if !$0 { deletingFile = nil } }), presenting: deletingFile) { name in
                Button("删除", role: .destructive) { recorder.recover(name, delete: true) }
                Button("取消", role: .cancel) {}
            } message: { name in Text(name) }
            .confirmationDialog(
                "删除通话录音？",
                isPresented: Binding(
                    get: { deletingItem != nil },
                    set: { if !$0 { deletingItem = nil } }
                ),
                titleVisibility: .visible,
                presenting: deletingItem
            ) { item in
                Button("删除「\(item.phoneNumber)」(\(item.formattedDuration))", role: .destructive) {
                    recorder.deleteRecording(id: item.id)
                    deletingItem = nil
                }
                Button("取消", role: .cancel) {
                    deletingItem = nil
                }
            } message: { _ in
                Text("删除后本地 WAV 音频及转写记录无法恢复。")
            }
        }
    }
}

private struct CallRecordingDetailSheet: View {
    let item: CallRecordingItem
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var recorder = CallRecorder.shared
    @ObservedObject private var translator = CallTranslator.shared

    @State private var audioPlayer: AVAudioPlayer?
    @State private var isPlaying = false
    @State private var playbackTime: TimeInterval = 0
    @State private var progressTimer: Timer?
    @State private var isTranscribing = false
    @State private var isTranslating = false
    @State private var transcribeTask: Task<Void, Never>?
    @State private var translateTask: Task<Void, Never>?
    @State private var statusMessage: String?
    @State private var showSystemTranslation = false

    private var liveItem: CallRecordingItem {
        recorder.recordings.first(where: { $0.id == item.id }) ?? item
    }

    private var fileURL: URL {
        recorder.fileURL(for: liveItem)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("录音播放") {
                    LabeledContent("号码", value: liveItem.phoneNumber)
                    LabeledContent("时长", value: liveItem.formattedDuration)
                    LabeledContent("时间", value: liveItem.createdAt.formatted(date: .abbreviated, time: .shortened))

                    HStack(spacing: 14) {
                        Button {
                            togglePlayback()
                        } label: {
                            Image(systemName: isPlaying ? "pause.circle.fill" : "play.circle.fill")
                                .font(.system(size: 36))
                                .foregroundStyle(Color.accentColor)
                        }
                        .buttonStyle(.plain)

                        VStack(alignment: .leading, spacing: 4) {
                            ProgressView(value: min(playbackTime, max(0.1, liveItem.durationSeconds)), total: max(0.1, liveItem.durationSeconds))
                            Text("\(formatTime(playbackTime)) / \(liveItem.formattedDuration)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }

                        ShareLink(item: fileURL) {
                            Image(systemName: "square.and.arrow.up")
                                .font(.title3)
                        }
                    }
                    .padding(.vertical, 4)
                }

                Section {
                    Picker("识别语言", selection: $translator.sourceLocaleID) {
                        ForEach(CallTranslator.supportedSourceLocales, id: \.id) { opt in
                            Text(opt.label).tag(opt.id)
                        }
                    }

                    Button {
                        runTranscribe()
                    } label: {
                        HStack {
                            Image(systemName: "text.bubble")
                            Text(isTranscribing ? "正在转写…" : (liveItem.transcript.isEmpty ? "语音转文字" : "重新转写"))
                            Spacer()
                            if isTranscribing { ProgressView() }
                        }
                    }
                    .disabled(isTranscribing)

                    if !liveItem.transcript.isEmpty {
                        Text(liveItem.transcript)
                            .font(.subheadline)
                            .textSelection(.enabled)
                    }
                } header: {
                    Text("转写原文")
                }

                if !liveItem.transcript.isEmpty {
                    Section("翻译（目标：\(translator.targetLanguage)）") {
                        if #available(iOS 18.0, *) {
                            Button {
                                showSystemTranslation = true
                            } label: {
                                Label("系统离线翻译（免 Key）", systemImage: "translate")
                            }
                        }

                        Button {
                            runAPITranslate()
                        } label: {
                            HStack {
                                Image(systemName: "sparkles")
                                Text(isTranslating ? "正在调用翻译 API…" : "使用翻译 API 翻译")
                                Spacer()
                                if isTranslating { ProgressView() }
                            }
                        }
                        .disabled(isTranslating || !translator.hasAPIConfig)

                        if !translator.hasAPIConfig {
                            Text("如需 API 翻译或通话实时字幕翻译，可在翻译设置中填写兼容 OpenAI 格式的接口。")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }

                        if !liveItem.translation.isEmpty {
                            Text(liveItem.translation)
                                .font(.subheadline)
                                .foregroundStyle(Color.accentColor)
                                .textSelection(.enabled)
                        }
                    }
                }

                if let statusMessage {
                    Section {
                        Text(statusMessage)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            }
            .navigationTitle("录音详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        stopPlayback()
                        dismiss()
                    }
                }
            }
            .onDisappear {
                stopPlayback()
                transcribeTask?.cancel()
                transcribeTask = nil
                translateTask?.cancel()
                translateTask = nil
            }
            .onReceive(NotificationCenter.default.publisher(for: .simDeckVoiceCallBecameActive)) { _ in
                let hadPlayer = isPlaying || audioPlayer != nil
                stopPlayback()
                if hadPlayer {
                    statusMessage = "检测到 VoWiFi 通话已激活，已自动停止录音播放。"
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { _ in
                if isPlaying {
                    audioPlayer?.pause()
                    isPlaying = false
                    progressTimer?.invalidate()
                }
            }
            .modifier(OptionalSystemTranslationModifier(isPresented: $showSystemTranslation, text: liveItem.transcript))
        }
    }

    private func togglePlayback() {
        if isPlaying {
            audioPlayer?.pause()
            isPlaying = false
            progressTimer?.invalidate()
            return
        }
        if BackgroundKeepAlive.shared.isVoiceCallActive {
            statusMessage = "当前正在 VoWiFi 通话中，请挂断后再播放录音。"
            return
        }
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try AVAudioSession.sharedInstance().setActive(true)
            if audioPlayer == nil {
                audioPlayer = try AVAudioPlayer(contentsOf: fileURL)
            }
            guard let player = audioPlayer, player.play() else {
                stopPlayback()
                statusMessage = "播放失败：音频会话暂时不可用"
                return
            }
            isPlaying = true
            progressTimer?.invalidate()
            progressTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { _ in
                if let p = audioPlayer {
                    playbackTime = p.currentTime
                    if !p.isPlaying {
                        isPlaying = false
                        progressTimer?.invalidate()
                    }
                }
            }
        } catch {
            stopPlayback()
            statusMessage = "播放失败：\(error.localizedDescription)"
        }
    }

    private func stopPlayback() {
        progressTimer?.invalidate()
        progressTimer = nil
        audioPlayer?.stop()
        audioPlayer = nil
        isPlaying = false
        playbackTime = 0
    }

    private func runTranscribe() {
        transcribeTask?.cancel()
        isTranscribing = true
        statusMessage = nil
        let targetID = liveItem.id
        let url = fileURL
        let locale = translator.sourceLocaleID
        transcribeTask = Task {
            defer {
                isTranscribing = false
                transcribeTask = nil
            }
            do {
                let text = try await translator.transcribeFile(url: url, localeID: locale)
                guard !Task.isCancelled else { return }
                recorder.updateText(id: targetID, transcript: text)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                statusMessage = "转写失败：\(error.localizedDescription)"
            }
        }
    }

    private func runAPITranslate() {
        translateTask?.cancel()
        isTranslating = true
        statusMessage = nil
        let targetID = liveItem.id
        let textToTranslate = liveItem.transcript
        let targetLang = translator.targetLanguage
        translateTask = Task {
            defer {
                isTranslating = false
                translateTask = nil
            }
            do {
                let out = try await translator.translateText(textToTranslate, targetLanguage: targetLang)
                guard !Task.isCancelled else { return }
                recorder.updateText(id: targetID, translation: out)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                statusMessage = "翻译失败：\(error.localizedDescription)"
            }
        }
    }

    private func formatTime(_ t: TimeInterval) -> String {
        let s = max(0, Int(t.rounded()))
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}
