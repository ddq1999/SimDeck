import Foundation
import SwiftUI
import AVFoundation
import Speech
#if canImport(Translation)
import Translation
#endif

struct CallSourceLocaleOption: Identifiable {
    let id: String
    let label: String
}

/// Thread-safe audio sink allowing non-MainActor RTP receive threads to feed `SFSpeechAudioBufferRecognitionRequest`
/// with zero actor-isolation errors.
final class CallTranslatorAudioTap: @unchecked Sendable {
    static let shared = CallTranslatorAudioTap()

    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?

    private init() {}

    func set(_ req: SFSpeechAudioBufferRecognitionRequest?) {
        lock.lock()
        request = req
        lock.unlock()
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        request?.append(buffer)
    }

    func finish() {
        lock.lock()
        defer { lock.unlock() }
        let req = request
        request = nil
        req?.endAudio()
    }
}

/// Manages live remote-party speech recognition (`SFSpeechRecognizer`) and translation
/// (Apple native offline Translation on iOS 18+, plus optional OpenAI-compatible API on iOS 17+).
@MainActor
final class CallTranslator: ObservableObject {
    static let shared = CallTranslator()

    static let supportedSourceLocales: [CallSourceLocaleOption] = [
        .init(id: "en-US", label: "英语（美国）"),
        .init(id: "en-GB", label: "英语（英国）"),
        .init(id: "de-DE", label: "德语"),
        .init(id: "fr-FR", label: "法语"),
        .init(id: "es-ES", label: "西班牙语"),
        .init(id: "ja-JP", label: "日语"),
        .init(id: "ko-KR", label: "韩语"),
        .init(id: "zh-CN", label: "中文（普通话）")
    ]

    static let supportedTargetLanguages = ["简体中文", "繁体中文", "English", "日本語", "Deutsch"]

    @Published var sourceLocaleID: String {
        didSet { UserDefaults.standard.set(sourceLocaleID, forKey: Keys.sourceLocale) }
    }
    @Published var targetLanguage: String {
        didSet { UserDefaults.standard.set(targetLanguage, forKey: Keys.targetLang) }
    }
    @Published var apiEndpoint: String {
        didSet { saveSecret(apiEndpoint, account: Keys.apiEndpoint) }
    }
    @Published var apiKey: String {
        didSet { saveSecret(apiKey, account: Keys.apiKey) }
    }
    @Published var apiModel: String {
        didSet { UserDefaults.standard.set(apiModel, forKey: Keys.apiModel) }
    }

    @Published private(set) var isLiveActive = false
    @Published private(set) var liveTranscript = ""
    @Published private(set) var liveTranslation = ""
    @Published private(set) var statusText = ""

    private let keychain = KeychainStore(service: "com.example.simdeck.translator")
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var liveSessionID = UUID()
    private var lastTranslatedSnapshot = ""
    private var translateDebounceTask: Task<Void, Never>?
    private var liveAuthRequested = false

    private enum Keys {
        static let sourceLocale = "simdeck.translator.source_locale"
        static let targetLang = "simdeck.translator.target_lang"
        static let apiModel = "simdeck.translator.api_model"
        static let apiEndpoint = "api.endpoint"
        static let apiKey = "api.key"
    }

    var hasAPIConfig: Bool {
        !apiEndpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private init() {
        sourceLocaleID = UserDefaults.standard.string(forKey: Keys.sourceLocale) ?? "en-GB"
        targetLanguage = UserDefaults.standard.string(forKey: Keys.targetLang) ?? "简体中文"
        apiModel = UserDefaults.standard.string(forKey: Keys.apiModel) ?? "gpt-4o-mini"
        apiEndpoint = keychain.get(for: Keys.apiEndpoint) ?? "https://api.openai.com/v1/chat/completions"
        apiKey = keychain.get(for: Keys.apiKey) ?? ""
    }

    private final class ResumeOnceBox: @unchecked Sendable {
        private let lock = NSLock()
        private var resumed = false
        func tryConsume() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !resumed else { return false }
            resumed = true
            return true
        }
    }

    // MARK: - Live Remote Caption & Translation

    func startLive() {
        guard !isLiveActive, !liveAuthRequested else { return }
        liveAuthRequested = true
        liveTranscript = ""
        liveTranslation = ""
        lastTranslatedSnapshot = ""
        statusText = "正在申请语音识别权限…"

        SFSpeechRecognizer.requestAuthorization { [weak self] authStatus in
            Task { @MainActor in
                guard let self, self.liveAuthRequested else { return }
                guard authStatus == .authorized else {
                    self.liveAuthRequested = false
                    self.statusText = "未授予语音识别权限，请在系统设置中开启"
                    return
                }
                self.beginLiveSession()
            }
        }
    }

    private func beginLiveSession() {
        guard liveAuthRequested else { return }
        let locale = Locale(identifier: sourceLocaleID)
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else {
            liveAuthRequested = false
            statusText = "当前语言语音识别暂不可用"
            return
        }

        recognitionTask?.cancel()
        recognitionTask = nil

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = false
        }

        recognitionRequest = request
        CallTranslatorAudioTap.shared.set(request)

        let sessionID = UUID()
        liveSessionID = sessionID
        isLiveActive = true
        liveAuthRequested = false
        statusText = hasAPIConfig ? "实时转写 + 自动翻译中" : "实时转写中（可点系统翻译）"

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor in
                guard let self, self.isLiveActive, self.liveSessionID == sessionID else { return }
                if let result {
                    let text = result.bestTranscription.formattedString
                    self.liveTranscript = text
                    if self.hasAPIConfig && !text.isEmpty && text != self.lastTranslatedSnapshot {
                        self.scheduleLiveTranslate(text: text, sessionID: sessionID)
                    }
                }
                if let error {
                    self.statusText = "识别已停止：\(error.localizedDescription)"
                    CallTranslatorAudioTap.shared.finish()
                    self.recognitionRequest = nil
                    self.recognitionTask = nil
                    self.isLiveActive = false
                    self.liveAuthRequested = false
                }
            }
        }
    }

    func stopLive() {
        liveAuthRequested = false
        liveSessionID = UUID()
        translateDebounceTask?.cancel()
        translateDebounceTask = nil
        CallTranslatorAudioTap.shared.finish()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        isLiveActive = false
        liveTranscript = ""
        liveTranslation = ""
        lastTranslatedSnapshot = ""
        statusText = ""
    }

    private func scheduleLiveTranslate(text: String, sessionID: UUID) {
        translateDebounceTask?.cancel()
        let target = targetLanguage
        // Keep only the latest ~400 chars for fast, low-cost real-time translation
        let snippet = text.count > 400 ? String(text.suffix(400)) : text
        translateDebounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled, let self, self.isLiveActive, self.liveSessionID == sessionID else { return }
            do {
                let translated = try await self.translateText(snippet, targetLanguage: target)
                guard !Task.isCancelled, self.isLiveActive, self.liveSessionID == sessionID else { return }
                self.lastTranslatedSnapshot = text
                self.liveTranslation = translated
            } catch {
                guard !Task.isCancelled, self.isLiveActive, self.liveSessionID == sessionID else { return }
                self.statusText = "翻译接口异常：\(error.localizedDescription)"
            }
        }
    }

    private final class SpeechTaskHolder: @unchecked Sendable {
        private let lock = NSLock()
        private var task: SFSpeechRecognitionTask?
        private var bestText: String = ""
        private var continuation: CheckedContinuation<String, Error>?
        private var timeoutWork: DispatchWorkItem?
        private var finished = false

        func attach(continuation: CheckedContinuation<String, Error>, timeoutWork: DispatchWorkItem) {
            lock.lock()
            if finished {
                lock.unlock()
                timeoutWork.cancel()
                continuation.resume(throwing: CancellationError())
                return
            }
            self.continuation = continuation
            self.timeoutWork = timeoutWork
            lock.unlock()
        }

        func setTask(_ t: SFSpeechRecognitionTask?) {
            lock.lock()
            if finished {
                lock.unlock()
                t?.cancel()
                return
            }
            self.task = t
            lock.unlock()
        }

        func updateBestText(_ s: String) {
            lock.lock()
            bestText = s
            lock.unlock()
        }

        func finish(result: Result<String, Error>, cancelTask: Bool = false) {
            lock.lock()
            guard !finished else {
                lock.unlock()
                return
            }
            finished = true
            let cont = continuation
            let t = task
            let tw = timeoutWork
            continuation = nil
            task = nil
            timeoutWork = nil
            lock.unlock()

            tw?.cancel()
            if cancelTask { t?.cancel() }
            cont?.resume(with: result)
        }

        func finishWithBestOrError(_ error: Error, cancelTask: Bool) {
            lock.lock()
            let partial = bestText.trimmingCharacters(in: .whitespacesAndNewlines)
            lock.unlock()
            if !partial.isEmpty {
                finish(result: .success(partial), cancelTask: cancelTask)
            } else {
                finish(result: .failure(error), cancelTask: cancelTask)
            }
        }
    }

    // MARK: - File Transcription

    func transcribeFile(url: URL, localeID: String) async throws -> String {
        let auth = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
        guard auth == .authorized else {
            throw NSError(domain: "SimDeckTranslator", code: 1, userInfo: [NSLocalizedDescriptionKey: "未授予语音识别权限"])
        }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeID)), recognizer.isAvailable else {
            throw NSError(domain: "SimDeckTranslator", code: 2, userInfo: [NSLocalizedDescriptionKey: "当前语言的语音识别服务不可用"])
        }
        let request = SFSpeechURLRecognitionRequest(url: url)
        request.shouldReportPartialResults = true

        let holder = SpeechTaskHolder()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let timeoutWork = DispatchWorkItem {
                    holder.finishWithBestOrError(
                        NSError(
                            domain: "SimDeckTranslator",
                            code: 5,
                            userInfo: [NSLocalizedDescriptionKey: "语音识别超时或未检测到人声内容"]
                        ),
                        cancelTask: true
                    )
                }
                holder.attach(continuation: continuation, timeoutWork: timeoutWork)
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 60, execute: timeoutWork)

                let task = recognizer.recognitionTask(with: request) { result, error in
                    if let result {
                        let text = result.bestTranscription.formattedString
                        holder.updateBestText(text)
                        if result.isFinal {
                            holder.finish(result: .success(text), cancelTask: false)
                            return
                        }
                    }
                    if let error {
                        holder.finishWithBestOrError(error, cancelTask: false)
                    }
                }
                holder.setTask(task)
            }
        } onCancel: {
            holder.finish(result: .failure(CancellationError()), cancelTask: true)
        }
    }

    // MARK: - OpenAI-Compatible Translation API

    func translateText(_ text: String, targetLanguage: String) async throws -> String {
        let endpoint = apiEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = apiModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "gpt-4o-mini" : apiModel.trimmingCharacters(in: .whitespacesAndNewlines)

        guard let url = URL(string: endpoint), !key.isEmpty else {
            throw NSError(domain: "SimDeckTranslator", code: 3, userInfo: [NSLocalizedDescriptionKey: "请先填写翻译 API 地址与 Key"])
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let payload: [String: Any] = [
            "model": model,
            "temperature": 0.1,
            "messages": [
                ["role": "system", "content": "You are a concise real-time phone call translator. Translate the user's text directly into \(targetLanguage). Output ONLY the translation without explanations."],
                ["role": "user", "content": text]
            ]
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw NSError(domain: "SimDeckTranslator", code: code, userInfo: [NSLocalizedDescriptionKey: "HTTP \(code)"])
        }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = root["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw NSError(domain: "SimDeckTranslator", code: 4, userInfo: [NSLocalizedDescriptionKey: "翻译响应格式无效"])
        }
        return content.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func saveSecret(_ value: String, account: String) {
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if v.isEmpty {
            keychain.delete(for: account)
        } else {
            keychain.set(v, for: account)
        }
    }
}

/// Uses Apple's native offline Translation sheet on iOS 18+, safe no-op on iOS 17.
struct OptionalSystemTranslationModifier: ViewModifier {
    @Binding var isPresented: Bool
    let text: String

    func body(content: Content) -> some View {
        #if canImport(Translation)
        if #available(iOS 18.0, *) {
            content.translationPresentation(isPresented: $isPresented, text: text)
        } else {
            content
        }
        #else
        content
        #endif
    }
}

struct CallTranslatorSettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var translator = CallTranslator.shared

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("对方语言（语音识别）", selection: $translator.sourceLocaleID) {
                        ForEach(CallTranslator.supportedSourceLocales, id: \.id) { opt in
                            Text(opt.label).tag(opt.id)
                        }
                    }
                    Picker("翻译目标语言", selection: $translator.targetLanguage) {
                        ForEach(CallTranslator.supportedTargetLanguages, id: \.self) { lang in
                            Text(lang).tag(lang)
                        }
                    }
                } header: {
                    Text("语言偏好")
                } footer: {
                    Text("iOS 18+ 在通话字幕与录音详情中均可直接呼出系统离线翻译（无需 API Key）；填写下方兼容 OpenAI 接口后，可在通话中实现自动实时逐句翻译。")
                }

                Section("实时翻译 API（可选，兼容 OpenAI 格式）") {
                    TextField("Endpoint", text: $translator.apiEndpoint)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    SecureField("API Key", text: $translator.apiKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Model（如 gpt-4o-mini）", text: $translator.apiModel)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
            }
            .navigationTitle("通话转写与翻译")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
