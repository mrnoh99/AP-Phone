import XCTest
@testable import RemoteKit

final class AppRoleTests: XCTestCase {
    private func defaults() -> UserDefaults {
        let d = UserDefaults(suiteName: "AppRoleTests")!
        d.removePersistentDomain(forName: "AppRoleTests")
        return d
    }

    func testRoleFlags() {
        XCTAssertTrue(AppRole.standalone.runsEngine); XCTAssertFalse(AppRole.standalone.advertises)
        XCTAssertTrue(AppRole.host.runsEngine); XCTAssertTrue(AppRole.host.advertises)
        XCTAssertFalse(AppRole.remote.runsEngine); XCTAssertFalse(AppRole.remote.usesLoopback)
    }

    func testSaveAndLoad() {
        let d = defaults()
        XCTAssertNil(AppRole.stored(d))
        AppRole.save(.host, to: d)
        XCTAssertEqual(AppRole.stored(d), .host)
    }

    func testPINValidationAndStability() {
        XCTAssertTrue(AppRole.isValidPIN("0042"))
        XCTAssertFalse(AppRole.isValidPIN("42")); XCTAssertFalse(AppRole.isValidPIN("12a4"))
        let d = defaults()
        let a = AppRole.hostPIN(d)
        XCTAssertTrue(AppRole.isValidPIN(a))
        XCTAssertEqual(AppRole.hostPIN(d), a)   // 한 번 만들면 그대로
    }

    func testApplyFlags() {
        let d = defaults()
        AppRole.applyFlags(.host, to: d)
        XCTAssertTrue(d.bool(forKey: LocalLoopback.modeKey)); XCTAssertTrue(d.bool(forKey: AppRole.advertiseKey))
        XCTAssertEqual(d.string(forKey: "pairingCode"), AppRole.hostPIN(d))
        d.set("7777", forKey: AppRole.remoteCodeKey)
        AppRole.applyFlags(.remote, to: d)
        XCTAssertFalse(d.bool(forKey: LocalLoopback.modeKey)); XCTAssertFalse(d.bool(forKey: AppRole.advertiseKey))
        XCTAssertEqual(d.string(forKey: "pairingCode"), "7777")
        AppRole.applyFlags(.standalone, to: d)
        XCTAssertTrue(d.bool(forKey: LocalLoopback.modeKey)); XCTAssertFalse(d.bool(forKey: AppRole.advertiseKey))
    }
}
