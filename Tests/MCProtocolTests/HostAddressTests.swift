import Foundation
import Testing
@testable import MCProtocol

@Suite struct HostAddressTests {
    @Test(arguments: ["studio", "user@host.local", "a", "mac-studio_2.lan", "u.s-e_r@h"])
    func acceptsValidAddresses(_ raw: String) throws {
        let address = try #require(HostAddress(raw))
        #expect(address.value == raw)
    }

    @Test(arguments: [
        "-oProxyCommand=x", "a b", "a;b", "", "@host", "user@", "user@-h",
        "a@b@c", ".host", "_host", "hóst", "a\nb", "a$(x)", "user@ host",
    ])
    func rejectsInvalidAddresses(_ raw: String) {
        #expect(HostAddress(raw) == nil)
    }

    @Test func codableRoundTripsAsString() throws {
        let address = try #require(HostAddress("user@host.local"))
        let data = try JSONEncoder().encode(address)
        #expect(String(data: data, encoding: .utf8) == "\"user@host.local\"")
        #expect(try JSONDecoder().decode(HostAddress.self, from: data) == address)
    }

    @Test func decodingRejectsInvalidAddress() {
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(HostAddress.self, from: Data(#""-oProxyCommand=x""#.utf8))
        }
    }

    // F5 regression: at most 255 characters.
    @Test func capsLengthAt255() {
        #expect(HostAddress(String(repeating: "a", count: 255)) != nil)
        #expect(HostAddress(String(repeating: "a", count: 256)) == nil)
        #expect(HostAddress("u@" + String(repeating: "h", count: 253)) != nil)
        #expect(HostAddress("u@" + String(repeating: "h", count: 254)) == nil)
    }
}
