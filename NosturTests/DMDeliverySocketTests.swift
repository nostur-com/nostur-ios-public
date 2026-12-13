import Combine
import Foundation
import Network
import NostrEssentials
import XCTest
@testable import Nostur

@MainActor
final class DMDeliverySocketTests: XCTestCase {
    func testDMSubmissionDoesNotWaitForPool() async {
        let pool = Nostur.ConnectionPool()
        pool.queue = DispatchQueue(label: "test.dm.held")
        let relay = RelayData.new(url: "wss://dm.example.invalid", write: true)
        let client = RecordingDMConnection(relay, queue: pool.queue)
        pool.connections = [relay.id: client]
        client.sent.assertForOverFulfill = true
        let release = DispatchSemaphore(value: 0)
        await withCheckedContinuation { (started: CheckedContinuation<Void, Never>) in
            pool.queue.async {
                started.resume()
                _ = release.wait(timeout: .now() + 5)
            }
        }
        let message = NosturClientMessage(clientMessage: ClientMessage(type: .EVENT),
                                          relayType: .WRITE, nEvent: NEvent(id: "dm", kind: .giftWrap), isDM: true)
        let start = ProcessInfo.processInfo.systemUptime
        pool.sendDirectMessage(message, to: [])
        pool.sendDirectMessage(message, to: [relay.id])
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        release.signal()
        XCTAssertLessThan(elapsed, 0.1)
        let drained = expectation(description: "Both submissions processed")
        pool.queue.async { drained.fulfill() }
        await fulfillment(of: [client.sent, drained], timeout: 3, enforceOrder: true)
    }

    func testDropThenSilenceThenRateLimitThenAcceptance() async throws {
        let options = NWProtocolWebSocket.Options()
        options.autoReplyPing = true
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
        let listener = try NWListener(using: parameters)
        let ready = expectation(description: "Loopback relay ready")
        let accepted = expectation(description: "Only final acceptance reaches the DM result")
        let id = UUID().uuidString
        let event = NEvent(id: id, kind: .giftWrap)
        let message = NosturClientMessage(clientMessage: ClientMessage(type: .EVENT),
                                          relayType: .WRITE, nEvent: event, isDM: true)
        let queue = DispatchQueue(label: "test.dm.loopback")
        let relay = ScriptedDMRelay(id: id)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        listener.newConnectionHandler = { relay.start($0, on: queue) }
        listener.start(queue: queue)
        defer {
            listener.cancel()
            queue.async { relay.stop() }
        }
        await fulfillment(of: [ready], timeout: 5)
        let port = try XCTUnwrap(listener.port)
        let data = RelayData.new(url: "ws://127.0.0.1:\(port.rawValue)", write: true)
        let pool = Nostur.ConnectionPool()
        pool.queue = Nostur.ConnectionPool.shared.queue
        let client = Nostur.RelayConnection(data, queue: pool.queue)
        pool.connections = [data.id: client]
        let result = MessageParser.shared.commandResultSub.filter { $0.id == id }.sink {
            XCTAssertTrue($0.success, $0.message)
            accepted.fulfill()
        }
        defer {
            client.disconnect()
            result.cancel()
        }
        pool.sendDirectMessage(message, to: [data.id])
        pool.sendDirectMessage(message, to: [data.id])
        await fulfillment(of: [accepted], timeout: 35)
        let counts = await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: (relay.connections.count, relay.sends)) }
        }
        XCTAssertEqual(counts.0, 2)
        XCTAssertEqual(counts.1, 4)
    }
}

// All mutable state belongs to the listener queue.
private final class ScriptedDMRelay: @unchecked Sendable {
    let id: String
    private var firstFrame: Data?
    var connections: [NWConnection] = []
    var sends = 0

    init(id: String) {
        self.id = id
    }

    func start(_ connection: NWConnection, on queue: DispatchQueue) {
        connections.append(connection)
        connection.start(queue: queue)
        receive(connection)
    }

    func stop() {
        connections.forEach { $0.cancel() }
    }

    private func receive(_ connection: NWConnection) {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self, error == nil, let data else { return }
            if let firstFrame {
                XCTAssertEqual(data, firstFrame)
            } else {
                // JSON key order may differ across encodes. Compare every retry
                // against the actual first transmission.
                let event = (try? JSONSerialization.jsonObject(with: data) as? [Any])?.last as? [String: Any]
                XCTAssertEqual(event?["id"] as? String, id)
                XCTAssertEqual(event?["kind"] as? Int, 1059)
                firstFrame = data
            }
            sends += 1
            if sends == 1 {
                connection.forceCancel()
                return
            }
            receive(connection)
            if sends == 2 { return } // Open socket with no acknowledgement.
            let reply = sends == 3
                ? "[\"OK\",\"\(id)\",false,\"rate-limited: slow down\"]"
                : "[\"OK\",\"\(id)\",true,\"\"]"
            let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
            let context = NWConnection.ContentContext(identifier: "OK", metadata: [metadata])
            connection.send(content: Data(reply.utf8), contentContext: context, isComplete: true,
                            completion: .contentProcessed { XCTAssertNil($0) })
        }
    }
}

private final class RecordingDMConnection: Nostur.RelayConnection {
    let sent = XCTestExpectation(description: "Only the targeted DM was sent")
    override func connect(andSend: String? = nil, forceConnectionAttempt: Bool = false, reason: String = #function) {}
    override func sendMessage(_ text: String, dmID: String?) {
        XCTAssertEqual(dmID, "dm")
        sent.fulfill()
    }
}
