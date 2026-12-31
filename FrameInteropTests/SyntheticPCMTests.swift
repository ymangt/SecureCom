import CryptoKit
import Foundation
import XCTest

// Only the public, deterministic one-second signals from scripts/synthetic-audio.mjs.
final class SyntheticPCMTests: XCTestCase {
    private func pcm(firstCycle: Int) -> Data {
        var bytes = Data(capacity: 96_000)
        for block in 0..<50 {
            let cycles = firstCycle + (block * 17) % 50
            for i in 0..<960 {
                let angle = 2 * Double.pi * Double(cycles) * Double(i) / 960
                let value = Int16(floor(10_000 * sin(angle) + 0.5))
                bytes.append(UInt8(truncatingIfNeeded: value))
                bytes.append(UInt8(truncatingIfNeeded: value >> 8))
            }
        }
        return bytes
    }

    func testBothDirectionsMatchNodeByteForByte() {
        for (cycles, expected) in [
            (8, "e8e27b9ab4099319fb7cd6c77aec151e570c5eaaea9f1d3e4b7685df483bd288"),
            (58, "77709d2edf7ce9a7f5b7e669c2156d3d43c0b6d2b8b87d59bc4890b5db8b3fb4")
        ] {
            let bytes = pcm(firstCycle: cycles)
            XCTAssertEqual(bytes.count, 96_000)
            XCTAssertEqual(SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(), expected)
        }
    }
}
