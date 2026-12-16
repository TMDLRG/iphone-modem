// End-to-end test of the app's proxy server and UDP relay, run in CI on the macOS
// runner (no iPhone needed). It starts the real ProxyServer on loopback, speaks to
// it the way the PC bridge does, and checks UDP to a local echo server.
// The runner has no cellular radio, so only this test relaxes the interface pinning.
import Foundation
import Network

var failures = 0
func check(_ name: String, _ condition: Bool) {
    print((condition ? "PASS " : "FAIL ") + name)
    if !condition { failures += 1 }
}

let queue = DispatchQueue(label: "test")
UdpRelaySession.allowAnyInterfaceForTesting = true

// UDP echo server on loopback.
let echo = try! NWListener(using: .udp, on: .any)
let echoReady = DispatchSemaphore(value: 0)
echo.stateUpdateHandler = { if case .ready = $0 { echoReady.signal() } }
echo.newConnectionHandler = { connection in
    connection.start(queue: queue)
    func loop() {
        connection.receiveMessage { data, _, _, error in
            if let data = data {
                connection.send(content: Data("ECHO:".utf8) + data, completion: .contentProcessed { _ in })
            }
            if error == nil { loop() }
        }
    }
    loop()
}
echo.start(queue: queue)
_ = echoReady.wait(timeout: .now() + 10)
let echoPort = echo.port!.rawValue

// The app's proxy server.
let server = ProxyServer()
let serverReady = DispatchSemaphore(value: 0)
var serverPort: UInt16 = 0
server.onState = { state in
    if case .ready(let port, _) = state { serverPort = port; serverReady.signal() }
}
server.onLog = { print("  [app] \($0)") }
server.start()
check("proxy server starts", serverReady.wait(timeout: .now() + 10) == .success)

/// A blocking little client for the test.
final class Client {
    let connection: NWConnection
    var buffer: [UInt8] = []
    init(port: UInt16) {
        connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let ready = DispatchSemaphore(value: 0)
        connection.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        connection.start(queue: queue)
        _ = ready.wait(timeout: .now() + 10)
    }
    func send(_ bytes: [UInt8]) {
        let done = DispatchSemaphore(value: 0)
        connection.send(content: Data(bytes), completion: .contentProcessed { _ in done.signal() })
        _ = done.wait(timeout: .now() + 10)
    }
    func read(_ count: Int, timeout: Double = 10) -> [UInt8]? {
        let deadline = DispatchTime.now() + timeout
        while buffer.count < count {
            let got = DispatchSemaphore(value: 0)
            var ended = false
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, complete, error in
                if let data = data { self.buffer += data }
                if complete || error != nil { ended = true }
                got.signal()
            }
            if got.wait(timeout: deadline) == .timedOut || (ended && buffer.count < count) { return nil }
        }
        let out = Array(buffer.prefix(count))
        buffer.removeFirst(count)
        return out
    }
    func readFrame() -> UdpFrame.Datagram? {
        guard let head = read(2) else { return nil }
        let length = Int(head[0]) << 8 | Int(head[1])
        guard let body = read(length) else { return nil }
        return UdpFrame.decodeBody(body[...])
    }
    func close() { connection.cancel() }
}

func openUdpStream() -> (Client, [UInt8]?) {
    let c = Client(port: serverPort)
    c.send([5, 1, 0])
    _ = c.read(2)
    c.send([5, UdpRelaySession.command, 0, 1, 0, 0, 0, 0, 0, 0])
    return (c, c.read(10))
}

// 1. UDP stream accepted and echoed, IPv4 destination.
let (c1, reply1) = openUdpStream()
check("0x83 accepted", reply1 == [5, 0, 0, 1, 0, 0, 0, 0, 0, 0])
let dest4 = UdpFrame.Destination(address: .ipv4([127, 0, 0, 1]), port: echoPort)
c1.send(UdpFrame.encode(UdpFrame.Datagram(destination: dest4, payload: Array("hi".utf8)))!)
let r1 = c1.readFrame()
check("IPv4 echo comes back labelled with the destination", r1?.destination == dest4 && r1?.payload == Array("ECHO:hi".utf8))

// 2. Name destination, several datagrams, large payload.
let destName = UdpFrame.Destination(address: .name("localhost"), port: echoPort)
c1.send(UdpFrame.encode(UdpFrame.Datagram(destination: destName, payload: Array("by-name".utf8)))!)
let r2 = c1.readFrame()
check("name destination echoes with the same label", r2?.destination == destName && r2?.payload == Array("ECHO:by-name".utf8))
let big = (0..<8000).map { UInt8($0 & 0xFF) }
c1.send(UdpFrame.encode(UdpFrame.Datagram(destination: dest4, payload: big))!)
check("8000-byte datagram round trip", c1.readFrame()?.payload == Array("ECHO:".utf8) + big)
var okBurst = true
for i in 0..<20 {
    c1.send(UdpFrame.encode(UdpFrame.Datagram(destination: dest4, payload: Array("n\(i)".utf8)))!)
}
var seen = Set<String>()
for _ in 0..<20 {
    guard let f = c1.readFrame() else { okBurst = false; break }
    seen.insert(String(decoding: f.payload, as: UTF8.self))
}
check("20 datagrams in a burst", okBurst && seen.count == 20)
check("stats count one UDP session", server.stats.snapshot().udpSessions == 1)
c1.close()
Thread.sleep(forTimeInterval: 1)
check("stats back to zero after close", server.stats.snapshot().udpSessions == 0)

// 3. Malformed frame closes only that stream.
let (c2, _) = openUdpStream()
c2.send([0, 3, 9, 9, 9])
check("malformed frame closes the stream", c2.read(1, timeout: 5) == nil)
c2.close()

// 4. Standard UDP ASSOCIATE is still refused by the app (the bridge handles it).
let c3 = Client(port: serverPort)
c3.send([5, 1, 0]); _ = c3.read(2)
c3.send([5, 3, 0, 1, 0, 0, 0, 0, 0, 0])
check("plain UDP ASSOCIATE still answered 07", c3.read(10)?[1] == 7)
c3.close()

// 5. "Allow UDP" off: answers like an app without UDP.
UdpRelaySession.isEnabled = false
let (c4, reply4) = openUdpStream()
check("Allow UDP off answers 07", reply4?[1] == 7)
c4.close()
UdpRelaySession.isEnabled = true

server.stop()
print(failures == 0 ? "All relay tests passed" : "\(failures) relay test(s) FAILED")
exit(failures == 0 ? 0 : 1)
