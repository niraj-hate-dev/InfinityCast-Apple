import Network

/// Shared by the receiver and the macOS listener regression check.
enum PCMicrophoneListener {
    static let port: NWEndpoint.Port = 25336

    static func make() throws -> NWListener {
        let parameters = NWParameters.tcp
        // Restrict the interface, not requiredLocalEndpoint. Supplying a local
        // endpoint together with NWListener's port caused EINVAL on the iPhone.
        // Keep this loopback-only: do not fall back to exposing microphone input
        // on Wi-Fi if listener creation fails.
        parameters.requiredInterfaceType = .loopback
        return try NWListener(using: parameters, on: port)
    }
}
