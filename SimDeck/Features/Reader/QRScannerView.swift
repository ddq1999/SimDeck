import SwiftUI
import AVFoundation

struct QRScannerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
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
                            SimDeckHaptics.success()
                            onScanned(code)
                            dismiss()
                        },
                        onError: { message in
                            errorMessage = message
                        }
                    )
                    .ignoresSafeArea(edges: .bottom)

                    VStack(spacing: 18) {
                        QRViewfinderReticle()
                            .frame(width: 240, height: 240)
                        Text("将二维码对准取景框")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(.ultraThinMaterial, in: Capsule())
                            .environment(\.colorScheme, .dark)
                    }
                    .allowsHitTesting(false)
                }
            }
            .navigationTitle("扫描二维码")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active,
                   errorMessage != nil,
                   AVCaptureDevice.authorizationStatus(for: .video) == .authorized {
                    errorMessage = nil
                }
            }
        }
    }
}

private struct QRViewfinderReticle: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(Color.white.opacity(0.28), lineWidth: 1)
            QRCornerBracketsShape(cornerLength: 26, radius: 18)
                .stroke(Color.white.opacity(0.92), style: StrokeStyle(lineWidth: 3.5, lineCap: .round, lineJoin: .round))
                .shadow(color: Color.black.opacity(0.4), radius: 4, x: 0, y: 1)
        }
    }
}

private struct QRCornerBracketsShape: Shape {
    let cornerLength: CGFloat
    let radius: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let len = min(cornerLength, rect.width / 3, rect.height / 3)
        let r = min(radius, len)

        // Top-left
        path.move(to: CGPoint(x: rect.minX, y: rect.minY + len))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
        path.addQuadCurve(to: CGPoint(x: rect.minX + r, y: rect.minY), control: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.minX + len, y: rect.minY))

        // Top-right
        path.move(to: CGPoint(x: rect.maxX - len, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + r), control: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + len))

        // Bottom-right
        path.move(to: CGPoint(x: rect.maxX, y: rect.maxY - len))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
        path.addQuadCurve(to: CGPoint(x: rect.maxX - r, y: rect.maxY), control: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX - len, y: rect.maxY))

        // Bottom-left
        path.move(to: CGPoint(x: rect.minX + len, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
        path.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.maxY - r), control: CGPoint(x: rect.minX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - len))

        return path
    }
}

private final class ScannerState: @unchecked Sendable {
    let session = AVCaptureSession()
    let sessionQueue = DispatchQueue(label: "com.example.simdeck.qrscanner")
    private let lock = NSLock()
    private var _didEmit = false
    private var _isDismissing = false

    var didEmit: Bool {
        get {
            lock.lock(); defer { lock.unlock() }
            return _didEmit
        }
        set {
            lock.lock(); defer { lock.unlock() }
            _didEmit = newValue
        }
    }

    var isDismissing: Bool {
        get {
            lock.lock(); defer { lock.unlock() }
            return _isDismissing
        }
        set {
            lock.lock(); defer { lock.unlock() }
            _isDismissing = newValue
        }
    }

    func tryClaimEmit() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !_didEmit, !_isDismissing else { return false }
        _didEmit = true
        return true
    }

    func stopRunningAsync() {
        let captureSession = session
        sessionQueue.async {
            if captureSession.isRunning {
                captureSession.stopRunning()
            }
        }
    }
}

private final class MetadataDelegateProxy: NSObject, AVCaptureMetadataOutputObjectsDelegate, @unchecked Sendable {
    private let state: ScannerState
    private let onCode: @MainActor @Sendable (String) -> Void

    init(state: ScannerState, onCode: @escaping @MainActor @Sendable (String) -> Void) {
        self.state = state
        self.onCode = onCode
    }

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard let obj = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              let value = obj.stringValue,
              state.tryClaimEmit() else {
            return
        }
        state.stopRunningAsync()
        let callback = onCode
        Task { @MainActor in
            callback(value)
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

    static func dismantleUIViewController(_ uiViewController: ScannerViewController, coordinator: ()) {
        uiViewController.stopSession()
    }

    final class ScannerViewController: UIViewController {
        var onCodeScanned: ((String) -> Void)?
        var onError: ((String) -> Void)?

        private let state = ScannerState()
        private var previewLayer: AVCaptureVideoPreviewLayer?
        private var metadataProxy: MetadataDelegateProxy?

        deinit {
            state.stopRunningAsync()
        }

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .black
            checkPermissionAndConfigure()
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            state.isDismissing = false
            let scannerState = state
            scannerState.sessionQueue.async {
                guard !scannerState.isDismissing, !scannerState.didEmit else { return }
                if !scannerState.session.inputs.isEmpty && !scannerState.session.isRunning {
                    scannerState.session.startRunning()
                }
            }
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            previewLayer?.frame = view.bounds
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            stopSession()
        }

        func stopSession() {
            state.isDismissing = true
            state.stopRunningAsync()
        }

        private func emitError(_ message: String) {
            onError?(message)
        }

        private func checkPermissionAndConfigure() {
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized:
                configureSession()
            case .notDetermined:
                let scannerState = state
                AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                    Task { @MainActor in
                        guard let self, !scannerState.isDismissing else { return }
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
            guard previewLayer == nil else { return }
            let layer = AVCaptureVideoPreviewLayer(session: state.session)
            layer.videoGravity = .resizeAspectFill
            layer.frame = view.bounds
            view.layer.addSublayer(layer)
            previewLayer = layer

            let proxy = MetadataDelegateProxy(state: state) { [weak self] value in
                self?.onCodeScanned?(value)
            }
            metadataProxy = proxy

            let scannerState = state
            let reportError: @Sendable (String) -> Void = { [weak self] message in
                Task { @MainActor in
                    self?.onError?(message)
                }
            }
            scannerState.sessionQueue.async {
                guard !scannerState.isDismissing else { return }
                guard let device = AVCaptureDevice.default(for: .video) else {
                    reportError("当前设备未检测到可用摄像头。")
                    return
                }
                let captureSession = scannerState.session
                do {
                    captureSession.beginConfiguration()
                    let input = try AVCaptureDeviceInput(device: device)
                    guard captureSession.canAddInput(input) else {
                        captureSession.commitConfiguration()
                        reportError("无法添加摄像头输入。")
                        return
                    }
                    captureSession.addInput(input)

                    let output = AVCaptureMetadataOutput()
                    guard captureSession.canAddOutput(output) else {
                        captureSession.commitConfiguration()
                        reportError("无法添加二维码识别输出。")
                        return
                    }
                    captureSession.addOutput(output)
                    guard output.availableMetadataObjectTypes.contains(.qr) else {
                        captureSession.commitConfiguration()
                        reportError("当前设备不支持二维码扫描。")
                        return
                    }
                    output.setMetadataObjectsDelegate(proxy, queue: .main)
                    output.metadataObjectTypes = [.qr]
                    captureSession.commitConfiguration()

                    if !scannerState.isDismissing {
                        captureSession.startRunning()
                    }
                } catch {
                    captureSession.commitConfiguration()
                    reportError("相机启动失败：\(error.localizedDescription)")
                }
            }
        }
    }
}
