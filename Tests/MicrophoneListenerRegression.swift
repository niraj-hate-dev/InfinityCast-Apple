import Foundation
import Network
import Darwin

@main
enum MicrophoneListenerRegression {
    static func fail(_ message: String) -> Never {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }

    static func main() throws {
        // Exercise the production factory, including fixed port and loopback
        // restriction. Construction alone catches the reported EINVAL regression.
        let server = try PCMicrophoneListener.make()
        let queue = DispatchQueue(label: "mic-listener-test")
        let ready = DispatchSemaphore(value: 0)
        let received = DispatchSemaphore(value: 0)
        var accepted: NWConnection?
        let payload = Data("microphone-listener-probe".utf8)
        server.stateUpdateHandler = { state in
            switch state {
            case .ready:
                guard server.port == PCMicrophoneListener.port else { fail("Wrong listening port") }
                ready.signal()
            case .failed(let error): fail("Listener failed: \(error)")
            default: break
            }
        }
        server.newConnectionHandler = { connection in
            accepted = connection
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: payload.count, maximumLength: payload.count) { data, _, _, error in
                guard error == nil, data == payload else { fail("Loopback payload did not arrive: \(String(describing: error))") }
                received.signal()
            }
        }
        server.start(queue: queue)
        guard ready.wait(timeout: .now() + 10) == .success else { fail("Listener never became ready") }
        let client = NWConnection(host: "127.0.0.1", port: PCMicrophoneListener.port, using: .tcp)
        client.stateUpdateHandler = { state in
            switch state {
            case .ready:
                client.send(content: payload, completion: .contentProcessed { error in
                    if let error = error { fail("Send failed: \(error)") }
                })
            case .failed(let error): fail("Client failed: \(error)")
            default: break
            }
        }
        client.start(queue: queue)
        guard received.wait(timeout: .now() + 10) == .success else { fail("Loopback connection timed out") }
        queue.sync {
            accepted?.cancel()
            client.cancel()
            server.cancel()
        }
        print("PASS: microphone listener bound port 25336 and received loopback data")
    }
}
