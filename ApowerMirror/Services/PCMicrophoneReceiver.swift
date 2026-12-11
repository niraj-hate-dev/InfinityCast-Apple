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
            if self.enabled { self.sendStatus() }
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
        enabled && listenerReady && setupError == nil && !interrupted &&
        AVAudioApplication.shared.microphoneInjectionPermission == .granted &&
        AVAudioSession.sharedInstance().isMicrophoneInjectionAvailable
    }

    @MainActor func enable() async {
        guard !enabled else { return }
        let permission = await AVAudioApplication.requestMicrophoneInjectionPermission()
        setupError = nil
        // Keep transport diagnostics available even when iOS cannot enable injection.
        // Permission/audio failures must not masquerade as a missing USB receiver.
        if permission == .granted {
            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, options: [.mixWithOthers])
                try session.setPreferredMicrophoneInjectionMode(.spokenAudio)
                try session.setActive(true)
            } catch {
                setupError = "Audio setup failed: \(error.localizedDescription). Disable and enable the test to retry."
            }
        }
        do {
            let parameters = NWParameters.tcp
            // usbmuxd connects on the phone's loopback interface; never expose mic input on Wi-Fi.
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: 25336)
            let server = try NWListener(using: parameters, on: 25336)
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
        guard enabled, listenerReady else { return }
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
            message = "iOS injection available; submitted \(received) audio packets. Confirm a teammate can hear the PC mic."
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
            if queued >= 6 { clearPlayback() }
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480),
                  let samples = buffer.floatChannelData?[0] else { return }
            buffer.frameLength = 480
            data.withUnsafeBytes { raw in
                let bytes = raw.bindMemory(to: UInt8.self)
                for i in 0..<480 {
                    let value = UInt16(bytes[i * 2]) | (UInt16(bytes[i * 2 + 1]) << 8)
                    samples[i] = Float(Int16(bitPattern: value)) / 32768.0
                }
            }
            let epoch = generation
            queued += 1
            player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self = self, self.generation == epoch else { return }
                    self.queued = max(0, self.queued - 1)
                }
            }
            if !player.isPlaying { player.play() }
            received += 1
        } catch {
            clearPlayback()
            message = "Audio playback failed: \(error.localizedDescription)"
            NSLog("[PCMicrophoneReceiver] %@", message)
            if let client = client { disconnect(client) }
        }
    }
}
