import Foundation
import XCTest

// Public byte patterns only. No credentials, signatures or TLS implementation.
final class PublicEncodingTests: XCTestCase {
    func testNetworkByteOrderAndUnpaddedBase64URL() throws {
        let id = try XCTUnwrap(UUID(uuidString: "00112233-4455-4677-8899-aabbccddeeff"))
        XCTAssertEqual(withUnsafeBytes(of: id.uuid) { Array($0) },
                       [0, 17, 34, 51, 68, 85, 70, 119, 136, 153, 170, 187, 204, 221, 238, 255])

        // Buffer.from(Array.from({length:151}, (_, i) => i)).toString("base64url")
        let expected = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8gISIjJCUmJygpKissLS4v" +
            "MDEyMzQ1Njc4OTo7PD0-P0BBQkNERUZHSElKS0xNTk9QUVJTVFVWV1hZWltcXV5f" +
            "YGFiY2RlZmdoaWprbG1ub3BxcnN0dXZ3eHl6e3x9fn-AgYKDhIWGh4iJiouMjY6PkJGSk5SVlg"
        let encoded = Data(UInt8(0)...150).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        XCTAssertEqual(encoded, expected)
        XCTAssertEqual("SecureCom approval v3\n\(encoded)".utf8.count, 224)
    }

    func testPaddedPublicFieldSizes() {
        for (size, length) in [(1_974, 2_632), (3_309, 4_412), (8_192, 10_924)] {
            let bytes = Data(repeating: 0xff, count: size)
            let encoded = bytes.base64EncodedString()
            XCTAssertEqual(encoded.utf8.count, length)
            XCTAssertEqual(Data(base64Encoded: encoded), bytes)
            XCTAssertNil(Data(base64Encoded: encoded + "\n"))
        }
    }
}
