import SwiftUI
import PhotosUI
import CoreImage
import UIKit

struct DownloadESIMSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var usbReader: USBSmartCardReaderManager
    @ObservedObject private var vault = LPAVaultStore.shared
    @ObservedObject private var patrolScheduler = ProfilePatrolScheduler.shared

    var initialLPA: String = ""
    var initialConfirmationCode: String = ""

    @State private var lpaInput = ""
    @State private var confirmationCode = ""
    @State private var showingScanner = false
    @State private var showingSaveToVault = false
    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var photoScanMessage: String?
    @State private var scanID = UUID()
    @State private var didInitialize = false

    private var parsedLPA: LPAActivationCode? {
        LPAActivationCode.parse(lpaInput)
    }

    private var requiresConfirmationCode: Bool {
        parsedLPA?.confirmationCodeRequired == true
    }

    private var trimmedConfirmationCode: String {
        confirmationCode.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isMissingRequiredConfirmationCode: Bool {
        requiresConfirmationCode && trimmedConfirmationCode.isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("激活码 (LPA)") {
                    Button {
                        showingScanner = true
                    } label: {
                        Label("扫描 eSIM 二维码", systemImage: "qrcode.viewfinder")
                    }
                    .disabled(usbReader.isDownloading)

                    PhotosPicker(selection: $selectedPhotoItem, matching: .images, photoLibrary: .shared()) {
                        Label("从相册选择二维码图片", systemImage: "photo.on.rectangle")
                    }
                    .disabled(usbReader.isDownloading)

                    let unusedVault = vault.items.filter { !$0.isUsed }
                    if !unusedVault.isEmpty {
                        Menu {
                            ForEach(unusedVault) { item in
                                Button {
                                    lpaInput = item.lpaString
                                    confirmationCode = item.confirmationCode
                                } label: {
                                    Text("\(item.flagEmoji) \(item.title)")
                                }
                            }
                        } label: {
                            Label("从激活码库选取（\(unusedVault.count)）", systemImage: "tray.full")
                        }
                        .disabled(usbReader.isDownloading)
                    }

                    if let photoScanMessage {
                        Text(photoScanMessage)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }

                    TextField("或粘贴 LPA:1$SM-DP+$MatchingID", text: $lpaInput, axis: .vertical)
                        .lineLimit(2...4)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.footnote.monospaced())
                        .disabled(usbReader.isDownloading)

                    if let lpa = parsedLPA {
                        LabeledContent("SM-DP+", value: lpa.smdpAddress)
                            .font(.caption)
                        LabeledContent("Matching ID", value: lpa.matchingID.isEmpty ? "—" : lpa.matchingID)
                            .font(.caption)
                        if lpa.confirmationCodeRequired {
                            Text("此激活码标记需要填写确认码")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }
                        Button {
                            showingSaveToVault = true
                        } label: {
                            Label("先存入未启用激活码库", systemImage: "tray.and.arrow.down")
                                .font(.caption.weight(.semibold))
                        }
                        .disabled(usbReader.isDownloading)
                    } else if !lpaInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text("格式应为 LPA:1$SM-DP+地址$激活码")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }

                Section(requiresConfirmationCode ? "确认码（必填）" : "确认码（可选）") {
                    TextField(requiresConfirmationCode ? "运营商要求输入确认码" : "仅当运营商要求时填写", text: $confirmationCode)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .disabled(usbReader.isDownloading)
                    if isMissingRequiredConfirmationCode {
                        Text("此激活码要求填写确认码后才可下载写入")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }

                Section {
                    Button {
                        scanID = UUID()
                        guard let lpa = parsedLPA, let target = usbReader.downloadTarget,
                              !isMissingRequiredConfirmationCode, !usbReader.downloadSuccess else { return }
                        Task {
                            await usbReader.downloadProfile(
                                lpa: lpa,
                                confirmationCode: trimmedConfirmationCode.isEmpty ? nil : trimmedConfirmationCode,
                                target: target
                            )
                        }
                    } label: {
                        HStack {
                            Spacer()
                            if usbReader.isDownloading {
                                ProgressView()
                                    .padding(.trailing, 6)
                                Text("正在下载并写入 eSIM…")
                            } else if usbReader.hasActiveCardOperation || patrolScheduler.isPatrolling {
                                ProgressView()
                                    .padding(.trailing, 6)
                                Text(patrolScheduler.isPatrolling ? "多卡巡检进行中，请先停止…" : "读卡器正忙，请稍候…")
                            } else if usbReader.downloadSuccess {
                                Image(systemName: "checkmark.circle.fill")
                                Text("写入完成（修改激活码后可再次写入）")
                                    .fontWeight(.semibold)
                            } else {
                                Text("开始下载并写入当前卡")
                                    .fontWeight(.semibold)
                            }
                            Spacer()
                        }
                    }
                    .disabled(
                        parsedLPA == nil ||
                        isMissingRequiredConfirmationCode ||
                        usbReader.hasActiveCardOperation ||
                        patrolScheduler.isPatrolling ||
                        usbReader.downloadTarget == nil ||
                        usbReader.downloadSuccess
                    )

                    if let target = usbReader.downloadTarget {
                        LabeledContent("写入目标", value: "\(target.slot) · EID …\(target.eid.suffix(8))")
                    } else {
                        Text("请先选择卡槽并读取 eUICC 的 EID。")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }

                if usbReader.isDownloading {
                    Section("写入进度") {
                        ProgressView(value: Double(usbReader.downloadStage), total: 8)
                        Text(usbReader.downloadStageLabel).font(.caption)
                    }
                }
                if usbReader.downloadSuccess && !usbReader.isDownloading {
                    Section {
                        Label("已成功写入 eSIM", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        if let error = usbReader.downloadRefreshError {
                            Text("列表未刷新：\(error)").foregroundStyle(.orange)
                            Button("重新读取卡片") { Task { await usbReader.retryDownloadRefresh() } }
                                .disabled(usbReader.hasActiveCardOperation)
                        } else if !usbReader.isDownloading {
                            Text("已刷新 Profile 列表").foregroundStyle(.secondary)
                        }
                        Button {
                            dismiss()
                        } label: {
                            HStack {
                                Spacer()
                                Text("写入完成 · 关闭")
                                    .fontWeight(.semibold)
                                Spacer()
                            }
                        }
                    }
                }

                if let err = usbReader.downloadError {
                    Section("错误信息") {
                        Text(err)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }

                if !usbReader.downloadLogs.isEmpty {
                    Section {
                        ForEach(Array(usbReader.downloadLogs.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    } header: {
                        HStack {
                            Text("下载进度日志（\(usbReader.downloadLogs.count)）")
                            Spacer()
                            SimDeckCopyButton(
                                textToCopy: usbReader.downloadLogs.joined(separator: "\n"),
                                label: "复制日志",
                                copiedLabel: "已复制"
                            )
                            .textCase(nil)
                        }
                    }
                }
            }
            .navigationTitle("下载 eSIM")
            .interactiveDismissDisabled(usbReader.isDownloading)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(usbReader.downloadSuccess ? "完成" : "关闭") {
                        dismiss()
                    }
                    .disabled(usbReader.isDownloading)
                }
            }
            .onAppear {
                guard !didInitialize else { return }
                didInitialize = true
                if !usbReader.isDownloading {
                    usbReader.resetDownloadState()
                }
                if !initialLPA.isEmpty && lpaInput.isEmpty {
                    lpaInput = initialLPA
                }
                if !initialConfirmationCode.isEmpty && confirmationCode.isEmpty {
                    confirmationCode = initialConfirmationCode
                }
            }
            .onDisappear { scanID = UUID() }
            .onChange(of: lpaInput) { _, _ in
                scanID = UUID()
                if !usbReader.isDownloading && (usbReader.downloadSuccess || usbReader.downloadError != nil) {
                    usbReader.resetDownloadState()
                }
            }
            .sheet(isPresented: $showingSaveToVault) {
                AddLPAVaultItemSheet(initialLPA: lpaInput, initialConfirmationCode: confirmationCode)
            }
            .onChange(of: selectedPhotoItem) { _, newItem in
                guard let newItem else { return }
                photoScanMessage = nil
                let id = UUID()
                scanID = id
                Task {
                    await decodeQRCode(from: newItem, id: id)
                }
            }
            .sheet(isPresented: $showingScanner) {
                QRScannerSheet { code in
                    photoScanMessage = nil
                    lpaInput = code
                }
            }
        }
    }

    @MainActor private func decodeQRCode(from item: PhotosPickerItem, id: UUID) async {
        defer { if id == scanID { selectedPhotoItem = nil } }
        do {
            guard let data = try await item.loadTransferable(type: Data.self),
                  let uiImage = UIImage(data: data),
                  let ciImage = CIImage(image: uiImage) else {
                await MainActor.run {
                    guard id == scanID else { return }
                    photoScanMessage = "无法读取所选图片，请换一张重试。"
                }
                return
            }

            let detector = CIDetector(
                ofType: CIDetectorTypeQRCode,
                context: nil,
                options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]
            )
            let features = detector?.features(in: ciImage) ?? []
            let qrMessages = features.compactMap { ($0 as? CIQRCodeFeature)?.messageString }

            await MainActor.run {
                guard id == scanID, !usbReader.isDownloading else { return }
                if let lpa = qrMessages.first(where: { $0.uppercased().hasPrefix("LPA:1$") }) {
                    lpaInput = lpa
                    photoScanMessage = nil
                } else if let first = qrMessages.first {
                    lpaInput = first
                    photoScanMessage = "识别到二维码，但似乎不是标准 LPA:1$ 格式，请检查。"
                } else {
                    photoScanMessage = "未在图片中识别到二维码，请确认图片清晰且包含完整二维码。"
                }
            }
        } catch {
            await MainActor.run {
                guard id == scanID else { return }
                photoScanMessage = "读取相册图片失败：\(error.localizedDescription)"
            }
        }
    }
}
