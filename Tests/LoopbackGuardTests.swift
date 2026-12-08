import Network
import XCTest
@testable import AP_Phone

final class LoopbackGuardTests: XCTestCase {
    func testLoopbackEndpoints() {
        XCTAssertTrue(LoopbackGuard.isLoopback(.hostPort(host: "127.0.0.1", port: 80)))
        XCTAssertTrue(LoopbackGuard.isLoopback(.hostPort(host: "::1", port: 80)))
        XCTAssertFalse(LoopbackGuard.isLoopback(.hostPort(host: "192.168.0.7", port: 80)))
        XCTAssertFalse(LoopbackGuard.isLoopback(.service(name: "x", type: "_t._tcp", domain: "local", interface: nil)))
    }
}
