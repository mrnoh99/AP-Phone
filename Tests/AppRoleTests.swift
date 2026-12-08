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

final class AppRoleSwitchTests: XCTestCase {
    func testLiveSwitchOnlyBetweenEngineRoles() {
        XCTAssertTrue(AppRole.canSwitchLive(from: .standalone, to: .host))
        XCTAssertTrue(AppRole.canSwitchLive(from: .host, to: .standalone))
        XCTAssertFalse(AppRole.canSwitchLive(from: .standalone, to: .remote))
        XCTAssertFalse(AppRole.canSwitchLive(from: .remote, to: .host))
    }

    func testApplyAdvertiseTouchesOnlyAdvertise() {
        let d = UserDefaults(suiteName: "AppRoleSwitchTests")!
        d.removePersistentDomain(forName: "AppRoleSwitchTests")
        d.set(5555, forKey: LocalLoopback.filePortKey)
        AppRole.applyAdvertise(.host, to: d)
        XCTAssertTrue(d.bool(forKey: AppRole.advertiseKey))
        XCTAssertEqual(d.integer(forKey: LocalLoopback.filePortKey), 5555)   // 포트는 그대로
        AppRole.applyAdvertise(.standalone, to: d)
        XCTAssertFalse(d.bool(forKey: AppRole.advertiseKey))
    }
}
