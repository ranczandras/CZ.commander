import XCTest
@testable import CZCommanderCore

final class FunctionKeySwitchTests: XCTestCase {
    private var mode = 0
    private var writes = 0
    private var userSetting = false
    private lazy var keys = FunctionKeySwitch(read: { self.mode }, write: { self.mode = $0; self.writes += 1 },
                                              userWantsStandardKeys: { self.userSetting })

    func testOnlyWhileTheAppIsActive() {
        keys.update(appIsActive: true)
        XCTAssertEqual(mode, 1)
        keys.update(appIsActive: true)
        XCTAssertEqual(writes, 1, "nothing to do the second time")
        keys.update(appIsActive: false)
        XCTAssertEqual(mode, 0)
        keys.update(appIsActive: true)
        XCTAssertEqual(mode, 1)
    }

    func testLeftoverOfACrashIsPutRight() {
        mode = 1  // the last run ended without putting it back
        keys.update(appIsActive: false)
        XCTAssertEqual(mode, 0)
    }

    func testKeepsStandardKeysOfAUserWhoWantsThemEverywhere() {
        userSetting = true
        mode = 1
        keys.update(appIsActive: true)
        keys.update(appIsActive: false)
        XCTAssertEqual(mode, 1)
        XCTAssertEqual(writes, 0)
    }
}
