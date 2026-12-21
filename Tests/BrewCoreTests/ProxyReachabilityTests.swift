import XCTest
import BrewCore
import Darwin

final class ProxyReachabilityTests: XCTestCase {
    func testDisabledAndInvalidProxiesDoNotRequireNetworkAccess() async {
        let disabled = await BrewNetwork().proxyIssue()
        XCTAssertNil(disabled)
        for value in ["http://localhost:1086", "socks5h://127.0.0.1:0", "https://[::1]:65536"] {
            let issue = await BrewNetwork(proxy: value).proxyIssue()
            XCTAssertNotNil(issue)
        }
    }

    func testIPv4ReportsTheConfiguredPortUntilListening() async throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        try reserve(fd, address: &address)
        try await verify(fd, scheme: "socks5h", endpoint: "127.0.0.1:\(UInt16(bigEndian: address.sin_port))")
    }

    func testIPv6ReportsBracketedAddressAndConnectsWithoutSendingBytes() async throws {
        let fd = socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else { throw XCTSkip("IPv6 unavailable") }
        defer { close(fd) }
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_addr = in6addr_loopback
        try reserve(fd, address: &address)
        try await verify(fd, scheme: "https", endpoint: "[::1]:\(UInt16(bigEndian: address.sin6_port))")
    }

    // Keep ownership of a single ephemeral port across the failure and success cases.
    private func reserve<A>(_ fd: Int32, address: inout A) throws {
        var size = socklen_t(MemoryLayout<A>.size)
        let reserved = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, size) == 0 && getsockname(fd, $0, &size) == 0
            }
        }
        guard reserved else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    private func verify(_ fd: Int32, scheme: String, endpoint: String) async throws {
        let network = BrewNetwork(proxy: "\(scheme)://\(endpoint)")
        let issue = await network.proxyIssue()
        XCTAssertTrue(try XCTUnwrap(issue).contains(endpoint))
        XCTAssertEqual(Darwin.listen(fd, 1), 0)
        let connected = await network.proxyIssue()
        XCTAssertNil(connected)
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { return XCTFail("Expected nonblocking listener") }
        let peer = Darwin.accept(fd, nil, nil)
        guard peer >= 0 else { return XCTFail("The configured listener was never contacted") }
        defer { close(peer) }
        var event = pollfd(fd: peer, events: Int16(POLLIN), revents: 0)
        XCTAssertEqual(poll(&event, 1, 500), 1)
        var byte: UInt8 = 0
        XCTAssertEqual(Darwin.recv(peer, &byte, 1, MSG_DONTWAIT), 0)
    }
}
