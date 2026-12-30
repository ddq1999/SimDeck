import Foundation
import SwiftUI
import PhotosUI
import CoreImage
import CoreImage.CIFilterBuiltins
import UIKit

struct LPAVaultItem: Identifiable, Codable, Equatable {
    let id: UUID
    var title: String
    var countryCode: String
    var carrier: String
    var lpaString: String
    var confirmationCode: String
    var notes: String
    var isUsed: Bool
    var createdAt: Date
    var usedAt: Date?

    init(
        id: UUID = UUID(),
        title: String,
        countryCode: String = "",
        carrier: String = "",
        lpaString: String,
        confirmationCode: String = "",
        notes: String = "",
        isUsed: Bool = false,
        createdAt: Date = Date(),
        usedAt: Date? = nil
    ) {
        self.id = id
        self.title = title
        self.countryCode = countryCode
        self.carrier = carrier
        self.lpaString = lpaString
        self.confirmationCode = confirmationCode
        self.notes = notes
        self.isUsed = isUsed
        self.createdAt = createdAt
        self.usedAt = usedAt
    }

    var parsed: LPAActivationCode? {
        LPAActivationCode.parse(lpaString)
    }

    var flagEmoji: String {
        let iso = countryCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if iso.count == 2 {
            return CountryLookup.flag(forISO: iso)
        }
        return "📶"
    }
}

/// Securely stores unused/backup eSIM LPA activation codes in the device Keychain.
@MainActor
final class LPAVaultStore: ObservableObject {
    static let shared = LPAVaultStore()

    @Published private(set) var items: [LPAVaultItem] = []
    @Published var lastError: String?

    private let keychain = KeychainStore(service: "com.example.simdeck.lpavault")
    private let account = "items.v1"

    var unusedCount: Int {
        items.filter { !$0.isUsed }.count
    }

    private let persist: (String) -> Bool

    init(persist: ((String) -> Bool)? = nil) {
        let keychain = self.keychain
        let account = self.account
        self.persist = persist ?? { keychain.set($0, for: account) }
        if persist == nil { load() }
    }

    @discardableResult
    func add(_ item: LPAVaultItem) -> Bool { save([item] + items) }

    func update(_ item: LPAVaultItem) {
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
        var candidate = items
        candidate[idx] = item
        save(candidate)
    }

    func toggleUsed(id: UUID) {
        guard var item = items.first(where: { $0.id == id }) else { return }
        item.isUsed.toggle()
        item.usedAt = item.isUsed ? Date() : nil
        update(item)
    }

    func delete(id: UUID) { save(items.filter { $0.id != id }) }

    func exportAll() -> [LPAVaultItem] { items }

    @discardableResult
    func mergeAll(_ incoming: [LPAVaultItem]) -> Bool {
        var existingIDs = Set(items.map(\.id))
        let additions = incoming.filter { existingIDs.insert($0.id).inserted }
        guard !additions.isEmpty else { return true }
        return save((items + additions).sorted { $0.createdAt > $1.createdAt })
    }

    private func load() {
        guard let raw = keychain.get(for: account),
              let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([LPAVaultItem].self, from: data) else {
            items = []
            return
        }
        items = decoded
    }

    @discardableResult
    private func save(_ candidate: [LPAVaultItem]) -> Bool {
        do {
            let data = try JSONEncoder().encode(candidate)
            guard persist(String(decoding: data, as: UTF8.self)) else {
                lastError = "保存到本机 Keychain 失败，请检查设备解锁状态或存储空间"
                return false
            }
            items = candidate
            lastError = nil
            return true
        } catch {
            lastError = "保存激活码库失败：\(error.localizedDescription)"
            return false
        }
    }
}

enum LPAQRGenerator {
    static func makeQRCode(from string: String, scale: CGFloat = 10) -> UIImage? {
        guard !string.isEmpty, let data = string.data(using: .utf8) else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let ctx = CIContext()
        guard let cgImage = ctx.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}

struct LPAVaultView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var vault = LPAVaultStore.shared
    @ObservedObject private var privacyManager = PrivacyManager.shared

    var onWriteToReader: ((LPAVaultItem) -> Void)? = nil

    enum FilterMode: String, CaseIterable, Identifiable {
        case unused = "未启用"
        case used = "已使用"
        case all = "全部"
        var id: String { rawValue }
    }

    @State private var filter: FilterMode = .unused
    @State private var showingAddSheet = false
    @State private var showingParserSheet = false
    @State private var selectedItem: LPAVaultItem?
    @State private var deletingItem: LPAVaultItem?
    @State private var copiedToast: String?

    private var filteredItems: [LPAVaultItem] {
        switch filter {
        case .unused: return vault.items.filter { !$0.isUsed }
        case .used: return vault.items.filter { $0.isUsed }
        case .all: return vault.items
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if let err = vault.lastError, !err.isEmpty {
                    Section {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            Text(err)
                                .font(.caption)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Button {
                                vault.lastError = nil
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                Section {
                    Button {
                        showingParserSheet = true
                    } label: {
                        HStack(spacing: 12) {
                            SimDeckIconBadge(systemImage: "qrcode.viewfinder", colors: [.indigo, .blue], size: 36)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("LPA 字符串解析器")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                Text("粘贴或扫码预览 SM-DP+、激活码、确认码与二维码")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 2)
                    }
                    .buttonStyle(.plain)
                }

                Section {
                    Picker("筛选", selection: $filter) {
                        ForEach(FilterMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                }

                Section("激活码列表 (\(filteredItems.count))") {
                    if filteredItems.isEmpty {
                        ContentUnavailableView(
                            filter == .unused ? "暂无未启用 eSIM" : "列表为空",
                            systemImage: "tray",
                            description: Text("点右上角「+」录入囤货 eSIM 激活码，数据加密保存在本机 Keychain。")
                        )
                        .listRowBackground(Color.clear)
                    } else {
                        ForEach(filteredItems) { item in
                            Button {
                                selectedItem = item
                            } label: {
                                HStack(spacing: 12) {
                                    Text(item.flagEmoji)
                                        .font(.title2)
                                        .frame(width: 38, height: 38)
                                        .background(Color(.tertiarySystemFill))
                                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack(spacing: 6) {
                                            Text(item.title)
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            if item.isUsed {
                                                SimDeckStatusPill(title: "已使用", color: .secondary)
                                            } else {
                                                SimDeckStatusPill(title: "待启用", color: .green)
                                            }
                                        }
                                        if let parsed = item.parsed {
                                            Text(parsed.smdpAddress)
                                                .font(.caption.monospaced())
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                        if !item.carrier.isEmpty {
                                            Text(item.carrier)
                                                .font(.caption2)
                                                .foregroundStyle(.tertiary)
                                        }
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
                                Button {
                                    vault.toggleUsed(id: item.id)
                                } label: {
                                    Label(item.isUsed ? "标为未用" : "标为已用", systemImage: item.isUsed ? "arrow.uturn.backward" : "checkmark")
                                }
                                .tint(item.isUsed ? .orange : .green)
                            }
                            .contextMenu {
                                Button {
                                    UIPasteboard.general.string = item.lpaString
                                    showToast("已复制 LPA 激活码")
                                } label: {
                                    Label("复制 LPA", systemImage: "doc.on.doc")
                                }
                                if let onWriteToReader {
                                    Button {
                                        dismiss()
                                        onWriteToReader(item)
                                    } label: {
                                        Label("写入当前读卡器", systemImage: "arrow.down.circle")
                                    }
                                }
                                Button {
                                    vault.toggleUsed(id: item.id)
                                } label: {
                                    Label(item.isUsed ? "标为未启用" : "标为已使用", systemImage: item.isUsed ? "arrow.uturn.backward" : "checkmark.circle")
                                }
                                Divider()
                                Button(role: .destructive) {
                                    deletingItem = item
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
            }
            .overlay(alignment: .top) {
                if let toast = copiedToast {
                    Text(toast)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Color.black.opacity(0.82))
                        .clipShape(Capsule())
                        .padding(.top, 8)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .navigationTitle("eSIM 激活码库")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingAddSheet = true
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .confirmationDialog(
                "删除此 eSIM 激活码？",
                isPresented: Binding(
                    get: { deletingItem != nil },
                    set: { if !$0 { deletingItem = nil } }
                ),
                titleVisibility: .visible,
                presenting: deletingItem
            ) { item in
                Button("删除「\(item.title)」", role: .destructive) {
                    vault.delete(id: item.id)
                    deletingItem = nil
                }
                Button("取消", role: .cancel) {
                    deletingItem = nil
                }
            } message: { _ in
                Text("删除后无法恢复，请确保已备份或不再需要此 LPA 激活码。")
            }
            .sheet(isPresented: $showingAddSheet) {
                AddLPAVaultItemSheet()
            }
            .sheet(isPresented: $showingParserSheet) {
                LPAParserSheet()
            }
            .sheet(item: $selectedItem) { item in
                LPAVaultDetailSheet(item: item, onWriteToReader: onWriteToReader.map { cb in
                    { written in
                        dismiss()
                        cb(written)
                    }
                })
            }
        }
    }

    private func showToast(_ text: String) {
        withAnimation { copiedToast = text }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            if copiedToast == text {
                withAnimation { copiedToast = nil }
            }
        }
    }
}

struct AddLPAVaultItemSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var vault = LPAVaultStore.shared

    var initialLPA: String = ""
    var initialConfirmationCode: String = ""

    @State private var title = ""
    @State private var carrier = ""
    @State private var countryCode = ""
    @State private var lpaString = ""
    @State private var confirmationCode = ""
    @State private var notes = ""
    @State private var showingScanner = false
    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var scanError: String?
    @State private var didInitialize = false

    private var parsed: LPAActivationCode? {
        LPAActivationCode.parse(lpaString)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("激活码 (LPA)") {
                    Button {
                        showingScanner = true
                    } label: {
                        Label("扫描二维码", systemImage: "qrcode.viewfinder")
                    }
                    PhotosPicker(selection: $selectedPhotoItem, matching: .images, photoLibrary: .shared()) {
                        Label("从相册识别二维码", systemImage: "photo.on.rectangle")
                    }
                    if let scanError {
                        Text(scanError)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    TextField("粘贴 LPA:1$SM-DP+$MatchingID", text: $lpaString, axis: .vertical)
                        .lineLimit(2...4)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.footnote.monospaced())
                    if let parsed {
                        LabeledContent("SM-DP+", value: parsed.smdpAddress).font(.caption)
                        LabeledContent("Matching ID", value: parsed.matchingID.isEmpty ? "—" : parsed.matchingID).font(.caption)
                        if parsed.confirmationCodeRequired {
                            Text("此激活码要求填写确认码").font(.caption2).foregroundStyle(.orange)
                        }
                    }
                    TextField("确认码（可选）", text: $confirmationCode)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section("卡片备注") {
                    TextField("名称（如：英国 Lebara 备用）", text: $title)
                    TextField("运营商（可选）", text: $carrier)
                    CountryInputRow(
                        countryCode: $countryCode,
                        phoneNumber: .constant(""),
                        suggestedISO: nil
                    )
                    TextField("备注（购买渠道、到期激活期限等）", text: $notes, axis: .vertical)
                        .lineLimit(2...4)
                }
            }
            .navigationTitle("存入激活码")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
                        let fallbackTitle = parsed?.smdpAddress ?? "未命名 eSIM"
                        guard vault.add(LPAVaultItem(
                            title: cleanTitle.isEmpty ? fallbackTitle : cleanTitle,
                            countryCode: countryCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
                            carrier: carrier.trimmingCharacters(in: .whitespacesAndNewlines),
                            lpaString: lpaString.trimmingCharacters(in: .whitespacesAndNewlines),
                            confirmationCode: confirmationCode.trimmingCharacters(in: .whitespacesAndNewlines),
                            notes: notes.trimmingCharacters(in: .whitespacesAndNewlines)
                        )) else { scanError = vault.lastError; return }
                        dismiss()
                    }
                    .disabled(parsed == nil)
                }
            }
            .onAppear {
                guard !didInitialize else { return }
                didInitialize = true
                if !initialLPA.isEmpty { lpaString = initialLPA }
                if !initialConfirmationCode.isEmpty { confirmationCode = initialConfirmationCode }
            }
            .sheet(isPresented: $showingScanner) {
                QRScannerSheet { code in
                    lpaString = code
                }
            }
            .onChange(of: selectedPhotoItem) { _, item in
                guard let item else { return }
                scanError = nil
                Task {
                    defer { selectedPhotoItem = nil }
                    guard let data = try? await item.loadTransferable(type: Data.self),
                          let uiImage = UIImage(data: data),
                          let ciImage = CIImage(image: uiImage) else {
                        scanError = "无法读取图片"
                        return
                    }
                    let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
                    let features = detector?.features(in: ciImage) ?? []
                    let messages = features.compactMap { ($0 as? CIQRCodeFeature)?.messageString }
                    if let payload = messages.first(where: { $0.uppercased().hasPrefix("LPA:") }) ?? messages.first {
                        lpaString = payload
                    } else {
                        scanError = "未识别到二维码内容"
                    }
                }
            }
        }
    }
}

struct LPAVaultDetailSheet: View {
    let item: LPAVaultItem
    var onWriteToReader: ((LPAVaultItem) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var vault = LPAVaultStore.shared
    @ObservedObject private var privacyManager = PrivacyManager.shared
    @State private var showQR = false
    @State private var copied = false
    @State private var copyResetTask: Task<Void, Never>?
    @State private var showDeleteConfirm = false

    private var liveItem: LPAVaultItem {
        vault.items.first(where: { $0.id == item.id }) ?? item
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("概要") {
                    LabeledContent("名称", value: "\(liveItem.flagEmoji) \(liveItem.title)")
                    if !liveItem.carrier.isEmpty {
                        LabeledContent("运营商", value: liveItem.carrier)
                    }
                    LabeledContent("状态") {
                        SimDeckStatusPill(title: liveItem.isUsed ? "已使用" : "待启用", color: liveItem.isUsed ? .secondary : .green)
                    }
                    if let usedAt = liveItem.usedAt {
                        LabeledContent("标记使用时间", value: usedAt.formatted(date: .abbreviated, time: .shortened))
                    }
                }

                if let parsed = liveItem.parsed {
                    Section("LPA 解析信息") {
                        LabeledContent("SM-DP+", value: parsed.smdpAddress)
                            .font(.footnote.monospaced())
                        LabeledContent("Matching ID", value: privacyManager.isPrivacyMaskEnabled
                                       ? privacyManager.maskIdentifier(parsed.matchingID, keepPrefix: 3, keepSuffix: 3)
                                       : (parsed.matchingID.isEmpty ? "—" : parsed.matchingID))
                            .font(.footnote.monospaced())
                        if let oid = parsed.oid {
                            LabeledContent("OID", value: oid)
                                .font(.footnote.monospaced())
                        }
                        LabeledContent("需要确认码", value: parsed.confirmationCodeRequired ? "是" : "否")
                        if !liveItem.confirmationCode.isEmpty {
                            LabeledContent("已存确认码", value: privacyManager.isPrivacyMaskEnabled ? "••••••" : liveItem.confirmationCode)
                                .font(.footnote.monospaced())
                        }
                    }
                }

                if !liveItem.notes.isEmpty {
                    Section("备注") {
                        Text(liveItem.notes)
                            .font(.subheadline)
                    }
                }

                if showQR && !privacyManager.isPrivacyMaskEnabled, let qr = LPAQRGenerator.makeQRCode(from: liveItem.lpaString) {
                    Section("二维码预览") {
                        HStack {
                            Spacer()
                            Image(uiImage: qr)
                                .interpolation(.none)
                                .resizable()
                                .scaledToFit()
                                .frame(width: 200, height: 200)
                                .padding(10)
                                .background(Color.white)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            Spacer()
                        }
                    }
                }

                Section("操作") {
                    if let onWriteToReader {
                        Button {
                            dismiss()
                            onWriteToReader(liveItem)
                        } label: {
                            Label("写入当前读卡器", systemImage: "arrow.down.circle.fill")
                        }
                    }

                    Button {
                        UIPasteboard.general.string = liveItem.lpaString
                        SimDeckHaptics.light()
                        withAnimation(reduceMotion ? nil : SimDeckMotion.spring) {
                            copied = true
                        }
                        copyResetTask?.cancel()
                        copyResetTask = Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 1_800_000_000)
                            guard !Task.isCancelled else { return }
                            withAnimation(reduceMotion ? nil : SimDeckMotion.springSoft) {
                                copied = false
                            }
                        }
                    } label: {
                        Label(copied ? "已复制" : "复制完整 LPA 字符串", systemImage: copied ? "checkmark" : "doc.on.doc")
                            .foregroundStyle(copied ? Color.green : Color.accentColor)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Button {
                            withAnimation(reduceMotion ? nil : SimDeckMotion.springSoft) { showQR.toggle() }
                        } label: {
                            Label(showQR ? "隐藏二维码" : "生成二维码（供其他手机扫码）", systemImage: "qrcode")
                        }
                        .disabled(privacyManager.isPrivacyMaskEnabled)
                        if privacyManager.isPrivacyMaskEnabled {
                            Text("打码模式已开启，已隐藏二维码生成")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Button {
                        vault.toggleUsed(id: liveItem.id)
                    } label: {
                        Label(liveItem.isUsed ? "重新标为未启用" : "标记为已使用", systemImage: liveItem.isUsed ? "arrow.uturn.backward" : "checkmark.shield")
                    }

                    Button(role: .destructive) {
                        showDeleteConfirm = true
                    } label: {
                        Label("删除激活码", systemImage: "trash")
                    }
                }
            }
            .confirmationDialog(
                "确定删除「\(liveItem.title)」吗？",
                isPresented: $showDeleteConfirm,
                titleVisibility: .visible
            ) {
                Button("删除激活码", role: .destructive) {
                    vault.delete(id: liveItem.id)
                    dismiss()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("删除后无法恢复，请确保已备份或不再需要此激活码。")
            }
            .navigationTitle("激活码详情")
            .navigationBarTitleDisplayMode(.inline)
            .onChange(of: privacyManager.isPrivacyMaskEnabled) { _, enabled in
                if enabled {
                    showQR = false
                }
            }
            .onDisappear {
                copyResetTask?.cancel()
                copyResetTask = nil
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

struct LPAParserSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var rawInput = ""
    @State private var showingScanner = false
    @State private var showingSaveSheet = false
    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var scanError: String?

    private var parsed: LPAActivationCode? {
        LPAActivationCode.parse(rawInput)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("输入或扫码") {
                    HStack(spacing: 12) {
                        Button {
                            showingScanner = true
                        } label: {
                            Label("扫码", systemImage: "qrcode.viewfinder")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)

                        PhotosPicker(selection: $selectedPhotoItem, matching: .images, photoLibrary: .shared()) {
                            Label("相册", systemImage: "photo.on.rectangle")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)

                        Button {
                            if let str = UIPasteboard.general.string {
                                rawInput = str
                            }
                        } label: {
                            Label("粘贴", systemImage: "doc.on.clipboard")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }
                    if let scanError {
                        Text(scanError).font(.caption).foregroundStyle(.orange)
                    }
                    TextField("LPA:1$SM-DP+$MatchingID$OID$Confirm", text: $rawInput, axis: .vertical)
                        .lineLimit(2...5)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.footnote.monospaced())
                }

                if let parsed {
                    Section("解析结果") {
                        LabeledContent("协议版本", value: "SGP.22 LPA:1")
                        LabeledContent("SM-DP+ 服务器", value: parsed.smdpAddress)
                            .textSelection(.enabled)
                        LabeledContent("Matching ID", value: parsed.matchingID.isEmpty ? "（空）" : parsed.matchingID)
                            .textSelection(.enabled)
                        if let oid = parsed.oid {
                            LabeledContent("SM-DP+ OID", value: oid)
                                .textSelection(.enabled)
                        }
                        LabeledContent("确认码要求", value: parsed.confirmationCodeRequired ? "需要确认码 (1)" : "不需要")

                        Button {
                            showingSaveSheet = true
                        } label: {
                            Label("保存到未启用激活码库", systemImage: "tray.and.arrow.down.fill")
                                .fontWeight(.semibold)
                        }
                    }

                    if let qr = LPAQRGenerator.makeQRCode(from: rawInput.trimmingCharacters(in: .whitespacesAndNewlines)) {
                        Section("生成的二维码") {
                            HStack {
                                Spacer()
                                Image(uiImage: qr)
                                    .interpolation(.none)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(width: 190, height: 190)
                                    .padding(10)
                                    .background(Color.white)
                                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                Spacer()
                            }
                        }
                    }
                } else if !rawInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Section {
                        Label("格式不合法，标准格式为 LPA:1$SM-DP+地址$MatchingID", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .font(.caption)
                    }
                }
            }
            .navigationTitle("LPA 解析器")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .sheet(isPresented: $showingScanner) {
                QRScannerSheet { code in
                    rawInput = code
                }
            }
            .sheet(isPresented: $showingSaveSheet) {
                AddLPAVaultItemSheet(initialLPA: rawInput)
            }
            .onChange(of: selectedPhotoItem) { _, item in
                guard let item else { return }
                scanError = nil
                Task {
                    defer { selectedPhotoItem = nil }
                    guard let data = try? await item.loadTransferable(type: Data.self),
                          let uiImage = UIImage(data: data),
                          let ciImage = CIImage(image: uiImage) else {
                        scanError = "无法读取图片"
                        return
                    }
                    let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
                    let features = detector?.features(in: ciImage) ?? []
                    let messages = features.compactMap { ($0 as? CIQRCodeFeature)?.messageString }
                    if let payload = messages.first(where: { $0.uppercased().hasPrefix("LPA:") }) ?? messages.first {
                        rawInput = payload
                    } else {
                        scanError = "未识别到二维码内容"
                    }
                }
            }
        }
    }
}
