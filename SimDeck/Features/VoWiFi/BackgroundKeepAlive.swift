import Foundation
import AVFoundation

/// Keeps the app alive in the background while VoWiFi is active by looping an inaudible PCM buffer
/// with AVAudioSession `.playback` + `.mixWithOthers` (requires no extra provisioning entitlements).
final class BackgroundKeepAlive: @unchecked Sendable {
    static let shared = BackgroundKeepAlive()

    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var isRunning = false
    private var voiceCallActive = false
    private let lock = NSLock()
    private var interruptionObserver: NSObjectProtocol?
    private var mediaResetObserver: NSObjectProtocol?

    var isVoiceCallActive: Bool {
        lock.lock(); defer { lock.unlock() }
        return voiceCallActive
    }

    /// Suppresses silent playback keepalive while a VoWiFi voice call owns `.playAndRecord` audio.
    func setVoiceCallActive(_ active: Bool) {
        lock.lock()
        voiceCallActive = active
        if active && isRunning {
            player?.stop()
            engine?.stop()
            player = nil
            engine = nil
            isRunning = false
        }
        lock.unlock()
    }

    private init() {
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] notification in
            guard let self,
                  let info = notification.userInfo,
                  let rawType = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: rawType) else {
                return
            }
            if type == .ended {
                self.resumeIfNeeded()
            }
        }
        mediaResetObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] _ in
            self?.rebuildIfNeeded()
        }
    }

    func start() {
        lock.lock(); defer { lock.unlock() }
        guard !isRunning, !voiceCallActive else { return }
        startLocked()
    }

    private func startLocked() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            self.isRunning = false
            return
        }

        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)

        // 1-second silent mono Float32 buffer at 8 kHz (ultra-low CPU/memory)
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8000) else {
            self.isRunning = false
            return
        }
        buffer.frameLength = 8000
        if let channel = buffer.floatChannelData?[0] {
            for i in 0..<8000 { channel[i] = 0.0 }
        }

        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = 0.0

        do {
            try engine.start()
            player.scheduleBuffer(buffer, at: nil, options: .loops)
            player.play()
            self.engine = engine
            self.player = player
            self.isRunning = true
        } catch {
            self.engine = nil
            self.player = nil
            self.isRunning = false
        }
    }

    private func resumeIfNeeded() {
        lock.lock(); defer { lock.unlock() }
        guard isRunning, !voiceCallActive else { return }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? session.setActive(true)
        if let engine, !engine.isRunning {
            do {
                try engine.start()
                if let player, !player.isPlaying {
                    player.play()
                }
            } catch {
                player?.stop()
                self.engine = nil
                self.player = nil
                self.isRunning = false
                startLocked()
            }
        }
    }

    private func rebuildIfNeeded() {
        lock.lock(); defer { lock.unlock() }
        guard isRunning, !voiceCallActive else { return }
        player?.stop()
        engine?.stop()
        player = nil
        engine = nil
        isRunning = false
        startLocked()
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        guard isRunning else { return }
        player?.stop()
        engine?.stop()
        player = nil
        engine = nil
        isRunning = false
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    @MainActor
    static func stopIfAllSubsystemsIdle(voWiFiManager: VoWiFiManager?) {
        let voActive = voWiFiManager.map { $0.enableBackgroundKeepAlive && ($0.isRunning || $0.isReady || $0.isAutoReconnecting) } ?? false
        let tgActive = TelegramBotController.shared.isRemoteControlEnabled
        let patrolActive = ProfilePatrolScheduler.shared.isPatrolling
        let gwActive = LocalGatewayServer.shared.isToggleOn
        if !voActive && !tgActive && !patrolActive && !gwActive {
            BackgroundKeepAlive.shared.stop()
        }
    }
}
