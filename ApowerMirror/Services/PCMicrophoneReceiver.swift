import AVFoundation
import Network
import UIKit

/// Experimental USB-only microphone injection. Not a system-wide virtual microphone.
/// Wire format: PC sends fixed 960-byte packets (480 mono Int16 LE samples, 24 kHz).
/// Phone returns newline-delimited JSON status. All mutable state lives on main queue.
@available(iOS 18.2, *)
final class PCMicrophoneReceiver {
    static let shared = PCMicrophoneReceiver()
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1)!
    private var listener: NWListener?
    private var client: NWConnection?
    private var timer: Timer?
    private var pending = Data()
    private var queued = 0
    private var generation = 0
    private var received: UInt64 = 0
    private var statusSending = false
    private var interrupted = false
    private var wasAvailable = false
    private var listenerReady = false
    private var setupError: String?
    private var retryAfter: TimeInterval = 0
    private var restoring = false
    private var played: UInt64 = 0
    private var lastProgress: TimeInterval = 0
    private var lastVoice: TimeInterval?
    private var routeRecovery: DispatchWorkItem?

    private func restoreAudio() {
        guard !restoring, !interrupted,
              AVAudioApplication.shared.microphoneInjectionPermission == .granted else { return }
        restoring = true
        defer { restoring = false }
        retryAfter = ProcessInfo.processInfo.systemUptime + 2
        clearPlayback()
        engine.stop()
        do {
            let session = AVAudioSession.sharedInstance()
            if session.category != .playback || !session.categoryOptions.contains(.mixWithOthers) {
                try session.setCategory(.playback, options: [.mixWithOthers])
            }
            try session.setActive(true)
            try session.setPreferredMicrophoneInjectionMode(.spokenAudio)
            setupError = nil
        } catch {
            setupError = "Retrying audio: \(error.localizedDescription)"
        }
    }
    private(set) var enabled = false
    private(set) var message = "Off"

    private init() {
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification,
                                               object: nil, queue: .main) { [weak self] notification in
            guard let self = self,
                  let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt else { return }
            self.interrupted = raw == AVAudioSession.InterruptionType.began.rawValue
            self.clearPlayback()
            self.engine.stop()
            if self.enabled {
                if !self.interrupted { self.restoreAudio() }
                self.sendStatus()
            }
        }
        NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            guard let self = self, self.enabled, !self.restoring else { return }
            // Voice chat can generate several route changes for one transition.
            // Leave healthy playback alone and allow the new route to settle.
            self.routeRecovery?.cancel()
            let recovery = DispatchWorkItem { [weak self] in
                guard let self = self, self.enabled, !self.interrupted else { return }
                if !self.engine.isRunning && self.queued > 0 {
                    self.clearPlayback()
                }
                self.sendStatus()
            }
            self.routeRecovery = recovery
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: recovery)
        }
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.microphoneInjectionCapabilitiesChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            guard let self = self, self.enabled else { return }
            self.sendStatus()
        }
    }

    var available: Bool {
        enabled && listenerReady && !restoring && setupError == nil && !interrupted &&
        AVAudioApplication.shared.microphoneInjectionPermission == .granted &&
        AVAudioSession.sharedInstance().isMicrophoneInjectionAvailable
    }

    @MainActor func enable() async {
        guard !enabled else { return }
        let permission = await AVAudioApplication.requestMicrophoneInjectionPermission()
        setupError = nil
        interrupted = false
        if permission == .granted { restoreAudio() }
        do {
            let server = try PCMicrophoneListener.make()
            server.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
            server.stateUpdateHandler = { [weak self, weak server] state in
                guard let self = self, let server = server, self.listener === server else { return }
                switch state {
                case .ready:
                    guard server.port?.rawValue == 25336 else {
                        self.stop()
                        self.message = "USB receiver opened an unexpected port. Disable and retry."
                        return
                    }
                    self.listenerReady = true
                    self.sendStatus()
                case .waiting(let error):
                    self.listenerReady = false
                    self.message = "USB listener waiting: \(error.localizedDescription)"
                case .failed(let error):
                    self.stop()
                    self.message = "USB listener failed: \(error.localizedDescription)"
                default: break
                }
            }
            listener = server
            enabled = true
            interrupted = false
            wasAvailable = false
            received = 0
            message = "Opening USB microphone port 25336..."
            server.start(queue: .main)
            timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.sendStatus() }
        } catch {
            stop()
            message = "Could not enable microphone test: \(error.localizedDescription)"
        }
    }

    func stop() {
        routeRecovery?.cancel()
        routeRecovery = nil
        enabled = false
        listenerReady = false
        setupError = nil
        timer?.invalidate(); timer = nil
        listener?.cancel(); listener = nil
        client?.cancel(); client = nil
        pending.removeAll()
        clearPlayback()
        engine.stop()
        interrupted = false
        wasAvailable = false
        statusSending = false
        try? AVAudioSession.sharedInstance().setPreferredMicrophoneInjectionMode(.none)
        message = "Off"
    }

    private func clearPlayback() {
        generation += 1
        player.stop()
        queued = 0
    }

    private func accept(_ connection: NWConnection) {
        guard enabled, client == nil else { connection.cancel(); return }
        client = connection
        received = 0
        played = 0
        lastVoice = nil
        statusSending = false
        pending.removeAll()
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self = self, let connection = connection, self.client === connection else { return }
            switch state {
            case .ready: self.sendStatus(); self.receive(connection)
            case .failed, .cancelled: self.disconnect(connection)
            default: break
            }
        }
        connection.start(queue: .main)
    }

    private func disconnect(_ connection: NWConnection) {
        guard client === connection else { return }
        client = nil
        connection.cancel()
        pending.removeAll()
        clearPlayback()
        message = "Windows disconnected"
    }

    private func sendStatus() {
        guard enabled, listenerReady, !restoring else { return }
        let session = AVAudioSession.sharedInstance()
        if !interrupted && ProcessInfo.processInfo.systemUptime >= retryAfter &&
            (setupError != nil || session.preferredMicrophoneInjectionMode != .spokenAudio) {
            restoreAudio()
        }
        let ready = available
        if ready != wasAvailable { clearPlayback(); wasAvailable = ready }
        let permission = AVAudioApplication.shared.microphoneInjectionPermission
        if permission != .granted {
            message = "Microphone injection permission unavailable. Check Add Audio in Calls in iPhone Settings."
        } else if let error = setupError {
            message = error
        } else if interrupted {
            message = "Audio session interrupted; Windows microphone is not being sent."
        } else if client == nil {
            message = "USB receiver ready on port 25336. Start InfinityCast-MicTest.exe."
        } else if !ready {
            message = "USB connected; no compatible voice chat exposed by iOS. Open Free Fire and enable voice chat."
        } else {
            let signal = lastVoice.map { ProcessInfo.processInfo.systemUptime - $0 < 2 } ?? false
            message = "PC mic: \(signal ? "signal" : "quiet") | submitted \(received), played \(played)"
        }
        guard let client = client, !statusSending else { return }
        let object: [String: Any] = ["protocol": 1, "available": ready, "message": message,
                                     "received": received, "sampleRate": 24000]
        guard var data = try? JSONSerialization.data(withJSONObject: object) else { return }
        data.append(10)
        statusSending = true
        client.send(content: data, completion: .contentProcessed { [weak self, weak client] error in
            guard let self = self, let client = client, self.client === client else { return }
            self.statusSending = false
            if error != nil { self.disconnect(client) }
        })
    }

    private func receive(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 3840) { [weak self, weak connection] data, _, complete, error in
            guard let self = self, let connection = connection, self.client === connection else { return }
            if let data = data {
                self.pending.append(data)
                while self.pending.count >= 960 {
                    let packet = Data(self.pending.prefix(960))
                    self.pending.removeFirst(960)
                    self.play(packet)
                }
            }
            if complete || error != nil { self.disconnect(connection) }
            else { self.receive(connection) }
        }
    }

    private func play(_ data: Data) {
        guard available else { clearPlayback(); return }
        do {
            if !engine.isRunning {
                try AVAudioSession.sharedInstance().setActive(true)
                try engine.start()
            }
            // Bound scheduled audio to 120 ms; discard backlog instead of accumulating latency.
            let now = ProcessInfo.processInfo.systemUptime
            if queued >= 6 {
                // Drop a burst without restarting a healthy, high-latency output.
                guard now - lastProgress > 0.75 else { return }
                clearPlayback()
                engine.stop()
                try engine.start()
            }
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480),
                  let samples = buffer.floatChannelData?[0] else { return }
            buffer.frameLength = 480
            data.withUnsafeBytes { raw in
                let bytes = raw.bindMemory(to: UInt8.self)
                for i in 0..<480 {
                    let value = UInt16(bytes[i * 2]) | (UInt16(bytes[i * 2 + 1]) << 8)
                    samples[i] = Float(Int16(bitPattern: value)) / 32768.0
                    if abs(samples[i]) > 0.005 { lastVoice = now }
                }
            }
            let epoch = generation
            if queued == 0 { lastProgress = now }
            queued += 1
            player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self = self, self.generation == epoch else { return }
                    self.played += 1
                    self.lastProgress = ProcessInfo.processInfo.systemUptime
                    self.queued = max(0, self.queued - 1)
                }
            }
            if !player.isPlaying { player.play() }
            received += 1
        } catch {
            clearPlayback()
            engine.stop()
            setupError = "Playback paused, retrying: \(error.localizedDescription)"
            retryAfter = ProcessInfo.processInfo.systemUptime + 1
            sendStatus()
        }
    }
}
