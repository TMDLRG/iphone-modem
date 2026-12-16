// Unit tests for UdpFrame.swift. Built and run in CI on macOS:
//   swiftc -O ios/Modem/UdpFrame.swift ios/Tests/FrameTests/main.swift -o frametests && ./frametests
import Foundation

var failures = 0
func check(_ name: String, _ condition: Bool) {
    print((condition ? "PASS " : "FAIL ") + name)
    if !condition { failures += 1 }
}

let v4 = UdpFrame.Destination(address: .ipv4([1, 1, 1, 1]), port: 53)
let v6 = UdpFrame.Destination(address: .ipv6(Array(repeating: 0, count: 15) + [1]), port: 443)
let name = UdpFrame.Destination(address: .name("example.com"), port: 3478)

for (label, destination) in [("IPv4", v4), ("IPv6", v6), ("name", name)] {
    let datagram = UdpFrame.Datagram(destination: destination, payload: Array("hello".utf8))
    var buffer = UdpFrame.encode(datagram)!
    let result = UdpFrame.extract(from: &buffer)
    check("\(label) round trip", result.frames == [datagram] && !result.malformed && buffer.isEmpty)
}

// Exact bytes for IPv4, as the bridge writes them.
let exact = UdpFrame.encode(UdpFrame.Datagram(destination: v4, payload: [0xAA]))!
check("IPv4 wire format", exact == [0, 8, 1, 1, 1, 1, 1, 0, 53, 0xAA])

// Several frames, split at every possible byte boundary.
let frames = [
    UdpFrame.Datagram(destination: v4, payload: Array(0..<200).map { UInt8($0 & 0xFF) }),
    UdpFrame.Datagram(destination: name, payload: []),
    UdpFrame.Datagram(destination: v6, payload: [1, 2, 3]),
]
let stream = frames.flatMap { UdpFrame.encode($0)! }
var allSplitsOK = true
for cut in 0...stream.count {
    var buffer = Array(stream[0..<cut])
    var got = UdpFrame.extract(from: &buffer).frames
    buffer += stream[cut...]
    got += UdpFrame.extract(from: &buffer).frames
    if got != frames || !buffer.isEmpty { allSplitsOK = false }
}
check("stream split at every byte boundary", allSplitsOK)

// Partial frame stays buffered.
var partial = Array(stream.prefix(5))
let partialResult = UdpFrame.extract(from: &partial)
check("partial frame waits for more bytes", partialResult.frames.isEmpty && !partialResult.malformed && partial.count == 5)

// Malformed input is reported, not crashed on.
var zeroLength: [UInt8] = [0, 0]
check("zero-length frame is malformed", UdpFrame.extract(from: &zeroLength).malformed)
var badType: [UInt8] = [0, 4, 9, 0, 0, 0]
check("unknown address type is malformed", UdpFrame.extract(from: &badType).malformed)
var shortAddress: [UInt8] = [0, 3, 1, 1, 1]
check("truncated address is malformed", UdpFrame.extract(from: &shortAddress).malformed)
var emptyName: [UInt8] = [0, 4, 3, 0, 0, 53]
check("empty name is malformed", UdpFrame.extract(from: &emptyName).malformed)

// Size limit.
let big = UdpFrame.Datagram(destination: v4, payload: Array(repeating: 7, count: 65535 - 7))
check("largest frame encodes", UdpFrame.encode(big)?.count == 65537)
let tooBig = UdpFrame.Datagram(destination: v4, payload: Array(repeating: 7, count: 65535 - 6))
check("oversized frame is refused", UdpFrame.encode(tooBig) == nil)

print(failures == 0 ? "All frame tests passed" : "\(failures) frame test(s) FAILED")
exit(failures == 0 ? 0 : 1)
