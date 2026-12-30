import Foundation
import AVFoundation

/// Keeps the app alive in the background while VoWiFi, Local Gateway, Telegram Bot, or Patrol is active
/// by looping an inaudible PCM buffer with AVAudioSession `.playback` + `.mixWithOthers`
/// (requires no extra provisioning entitlements).
final class BackgroundKeepAlive: @unchecked Sendable {
    static let shared = BackgroundKeepAlive()

    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var isRunning = false
    private var voiceCallActive = false
    private var recoveryGeneration: UInt64 = 0
    private let lock = NSLock()
    private let recoveryQueue = DispatchQueue(label: "com.example.simdeck.keepalive.recovery", qos: .utility)
    private var interruptionObserver: NSObjectProtocol?
    private var mediaResetObserver: NSObjectProtocol?
    private var routeChangeObserver: NSObjectProtocol?
    private var engineConfigObserver: NSObjectProtocol?
    private var debounceRebuildWork: DispatchWorkItem?
    private var retryWorkItems: [DispatchWorkItem] = []

    var isVoiceCallActive: Bool {
        lock.lock(); defer { lock.unlock() }
        return voiceCallActive
    }

    var isKeepAliveRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return isRunning && !voiceCallActive
    }

    /// Suppresses silent playback keepalive while a VoWiFi voice call owns `.playAndRecord` audio.
    func setVoiceCallActive(_ active: Bool) {
        lock.lock()
        voiceCallActive = active
        if active {
            recoveryGeneration &+= 1
            cancelPendingRecoveryLocked()
            teardownEngineLocked()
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
            guard let info = notification.userInfo,
                  let rawType = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: rawType) else {
                return
            }
            if type == .ended {
                self?.resumeIfNeeded()
            }
        }
        mediaResetObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] _ in
            self?.scheduleDebouncedRebuild(delay: 0.25)
        }
        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] notification in
            let rawReason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            let reason = rawReason.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
            self?.handleRouteChange(reason: reason)
        }
    }

    func start() {
        lock.lock(); defer { lock.unlock() }
        guard !voiceCallActive else { return }
        if isRunning, let engine, engine.isRunning, let player, player.isPlaying {
            return
        }
        recoveryGeneration &+= 1
        let gen = recoveryGeneration
        cancelPendingRecoveryLocked()
        isRunning = true
        if !startLocked() {
            scheduleRetriesLocked(generation: gen)
        }
    }

    @discardableResult
    private func startLocked() -> Bool {
        teardownEngineLocked()

        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            return false
        }

        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)

        // 1-second silent mono Float32 buffer at 8 kHz (ultra-low CPU/memory)
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8000) else {
            return false
        }
        buffer.frameLength = 8000
        if let channel = buffer.floatChannelData?[0] {
            for i in 0..<8000 { channel[i] = 0.0 }
        }

        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = 0.0

        let cfgObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self, weak engine] _ in
            guard let self, let engine else { return }
            self.handleEngineConfigurationChange(for: engine)
        }

        do {
            try engine.start()
            player.scheduleBuffer(buffer, at: nil, options: .loops)
            player.play()
            self.engine = engine
            self.player = player
            self.engineConfigObserver = cfgObserver
            self.isRunning = true
            return true
        } catch {
            NotificationCenter.default.removeObserver(cfgObserver)
            player.stop()
            engine.stop()
            self.engine = nil
            self.player = nil
            self.engineConfigObserver = nil
            return false
        }
    }

    private func teardownEngineLocked() {
        if let obs = engineConfigObserver {
            NotificationCenter.default.removeObserver(obs)
            engineConfigObserver = nil
        }
        player?.stop()
        engine?.stop()
        player = nil
        engine = nil
    }

    private func cancelPendingRecoveryLocked() {
        debounceRebuildWork?.cancel()
        debounceRebuildWork = nil
        for item in retryWorkItems {
            item.cancel()
        }
        retryWorkItems.removeAll()
    }

    private func scheduleRetriesLocked(generation: UInt64) {
        for item in retryWorkItems {
            item.cancel()
        }
        retryWorkItems.removeAll()

        let delays: [TimeInterval] = [1.0, 3.0]
        for delay in delays {
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.lock.lock(); defer { self.lock.unlock() }
                guard self.isRunning, !self.voiceCallActive, self.recoveryGeneration == generation else { return }
                if let engine = self.engine, engine.isRunning, let player = self.player, player.isPlaying {
                    self.cancelPendingRecoveryLocked()
                    return
                }
                if self.startLocked() {
                    self.cancelPendingRecoveryLocked()
                }
            }
            retryWorkItems.append(item)
            recoveryQueue.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    private func handleRouteChange(reason: AVAudioSession.RouteChangeReason?) {
        recoveryQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let active = self.isRunning && !self.voiceCallActive
            let healthy = (self.engine?.isRunning == true) && (self.player?.isPlaying == true)
            self.lock.unlock()
            guard active else { return }
            // Avoid rebuild loops when our own setCategory(.playback) triggers .categoryChange while healthy
            if reason == .categoryChange, healthy, AVAudioSession.sharedInstance().category == .playback {
                return
            }
            self.scheduleDebouncedRebuild(delay: 0.35)
        }
    }

    private func handleEngineConfigurationChange(for changedEngine: AVAudioEngine) {
        recoveryQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let matchesCurrent = self.isRunning && !self.voiceCallActive && (self.engine === changedEngine)
            self.lock.unlock()
            guard matchesCurrent else { return }
            self.scheduleDebouncedRebuild(delay: 0.35)
        }
    }

    private func scheduleDebouncedRebuild(delay: TimeInterval) {
        recoveryQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            guard self.isRunning, !self.voiceCallActive else {
                self.lock.unlock()
                return
            }
            self.debounceRebuildWork?.cancel()
            let gen = self.recoveryGeneration
            let work = DispatchWorkItem { [weak self] in
                self?.rebuildIfNeeded(expectedGeneration: gen)
            }
            self.debounceRebuildWork = work
            self.lock.unlock()
            self.recoveryQueue.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private func resumeIfNeeded() {
        recoveryQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock(); defer { self.lock.unlock() }
            guard self.isRunning, !self.voiceCallActive else { return }
            let gen = self.recoveryGeneration
            let session = AVAudioSession.sharedInstance()
            var needsRebuild = false
            do {
                try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
                try session.setActive(true)
                if let engine = self.engine, let player = self.player {
                    if !engine.isRunning {
                        try engine.start()
                    }
                    if !player.isPlaying {
                        player.play()
                    }
                    if !engine.isRunning || !player.isPlaying {
                        needsRebuild = true
                    }
                } else {
                    needsRebuild = true
                }
            } catch {
                needsRebuild = true
            }

            if needsRebuild {
                if self.startLocked() {
                    self.cancelPendingRecoveryLocked()
                } else {
                    self.scheduleRetriesLocked(generation: gen)
                }
            } else {
                self.cancelPendingRecoveryLocked()
            }
        }
    }

    private func rebuildIfNeeded(expectedGeneration: UInt64? = nil) {
        lock.lock(); defer { lock.unlock() }
        guard isRunning, !voiceCallActive else { return }
        if let expectedGeneration, recoveryGeneration != expectedGeneration { return }
        let gen = recoveryGeneration
        if startLocked() {
            cancelPendingRecoveryLocked()
        } else {
            scheduleRetriesLocked(generation: gen)
        }
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        let wasRunning = isRunning
        recoveryGeneration &+= 1
        cancelPendingRecoveryLocked()
        teardownEngineLocked()
        isRunning = false
        if wasRunning {
            try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        }
    }

    @MainActor
    static func syncWithSubsystems(voWiFiManager: VoWiFiManager?) {
        let voActive = voWiFiManager.map { $0.enableBackgroundKeepAlive && ($0.isRunning || $0.isReady || $0.isAutoReconnecting) } ?? false
        let tgActive = TelegramBotController.shared.isRemoteControlEnabled
        let patrolActive = ProfilePatrolScheduler.shared.isPatrolling
        let gwActive = LocalGatewayServer.shared.isToggleOn
        if voActive || tgActive || patrolActive || gwActive {
            BackgroundKeepAlive.shared.start()
        } else {
            BackgroundKeepAlive.shared.stop()
        }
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
