import SwiftUI
import AVFoundation

struct QRScannerSheet: View {
    @Environment(\.dismiss) private var dismiss
    let onScanned: (String) -> Void

    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            ZStack {
                if let errorMessage {
                    ContentUnavailableView {
                        Label("无法开启相机", systemImage: "camera.slash")
                    } description: {
                        Text(errorMessage)
                    } actions: {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            Button("前往系统设置开启权限") {
                                UIApplication.shared.open(url)
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                } else {
                    QRScannerRepresentable(
                        onCodeScanned: { code in
                            onScanned(code)
                            dismiss()
                        },
                        onError: { message in
                            errorMessage = message
                        }
                    )
                    .ignoresSafeArea(edges: .bottom)
                }
            }
            .navigationTitle("扫描二维码")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}

private struct QRScannerRepresentable: UIViewControllerRepresentable {
    let onCodeScanned: (String) -> Void
    let onError: (String) -> Void

    func makeUIViewController(context: Context) -> ScannerViewController {
        let vc = ScannerViewController()
        vc.onCodeScanned = onCodeScanned
        vc.onError = onError
        return vc
    }

    func updateUIViewController(_ uiViewController: ScannerViewController, context: Context) {}

    final class ScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
        var onCodeScanned: ((String) -> Void)?
        var onError: ((String) -> Void)?

        private let session = AVCaptureSession()
        private let sessionQueue = DispatchQueue(label: "com.example.simdeck.qrscanner")
        private let stateLock = NSLock()
        private var previewLayer: AVCaptureVideoPreviewLayer?
        private var didEmit = false
        private var _isDismissing = false

        private var isDismissing: Bool {
            get {
                stateLock.lock(); defer { stateLock.unlock() }
                return _isDismissing
            }
            set {
                stateLock.lock(); defer { stateLock.unlock() }
                _isDismissing = newValue
            }
        }

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .black
            checkPermissionAndConfigure()
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            previewLayer?.frame = view.bounds
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            isDismissing = true
            let captureSession = session
            sessionQueue.async {
                if captureSession.isRunning {
                    captureSession.stopRunning()
                }
            }
        }

        private func emitError(_ message: String) {
            DispatchQueue.main.async { [weak self] in
                self?.onError?(message)
            }
        }

        private func checkPermissionAndConfigure() {
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized:
                configureSession()
            case .notDetermined:
                AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                    DispatchQueue.main.async {
                        guard let self, !self.isDismissing else { return }
                        if granted {
                            self.configureSession()
                        } else {
                            self.emitError("未授予相机权限，请在系统设置中允许 SimDeck 访问相机。")
                        }
                    }
                }
            case .denied, .restricted:
                emitError("相机权限已被关闭或受限，请前往系统设置开启后再扫码。")
            @unknown default:
                emitError("无法确认相机权限状态。")
            }
        }

        private func configureSession() {
            let layer = AVCaptureVideoPreviewLayer(session: session)
            layer.videoGravity = .resizeAspectFill
            layer.frame = view.bounds
            view.layer.addSublayer(layer)
            previewLayer = layer

            let captureSession = session
            sessionQueue.async { [weak self] in
                guard let self else { return }
                guard let device = AVCaptureDevice.default(for: .video) else {
                    self.emitError("当前设备未检测到可用摄像头。")
                    return
                }
                do {
                    captureSession.beginConfiguration()
                    let input = try AVCaptureDeviceInput(device: device)
                    guard captureSession.canAddInput(input) else {
                        captureSession.commitConfiguration()
                        self.emitError("无法添加摄像头输入。")
                        return
                    }
                    captureSession.addInput(input)

                    let output = AVCaptureMetadataOutput()
                    guard captureSession.canAddOutput(output) else {
                        captureSession.commitConfiguration()
                        self.emitError("无法添加二维码识别输出。")
                        return
                    }
                    captureSession.addOutput(output)
                    guard output.availableMetadataObjectTypes.contains(.qr) else {
                        captureSession.commitConfiguration()
                        self.emitError("当前设备不支持二维码扫描。")
                        return
                    }
                    output.setMetadataObjectsDelegate(self, queue: .main)
                    output.metadataObjectTypes = [.qr]
                    captureSession.commitConfiguration()

                    if !self.isDismissing {
                        captureSession.startRunning()
                    }
                } catch {
                    captureSession.commitConfiguration()
                    self.emitError("相机启动失败：\(error.localizedDescription)")
                }
            }
        }

        func metadataOutput(
            _ output: AVCaptureMetadataOutput,
            didOutput metadataObjects: [AVMetadataObject],
            from connection: AVCaptureConnection
        ) {
            guard !didEmit,
                  let obj = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
                  let value = obj.stringValue else {
                return
            }
            didEmit = true
            let captureSession = session
            sessionQueue.async {
                if captureSession.isRunning {
                    captureSession.stopRunning()
                }
            }
            onCodeScanned?(value)
        }
    }
}
