import XCTest
@testable import LoopsAIAnalytics

final class SessionManagerTests: XCTestCase {
    private var defaults: UserDefaults!
    private var store: IdentityStore!
    private var clock: MutableClock!
    private var sm: SessionManager!

    override func setUp() {
        super.setUp()
        defaults = freshDefaults()
        store = IdentityStore(defaults: defaults)
        clock = MutableClock(1_700_000_000)
        sm = SessionManager(store: store, idleTimeout: 1800)
        sm.now = { [clock] in clock.t }
    }

    func testRestoreMintsVisitorAndSession() {
        sm.restore()
        XCTAssertTrue(Sanitizer.isUuid(sm.currentSessionId))
        XCTAssertTrue(Sanitizer.isUuid(store.visitorId()))
        XCTAssertTrue(sm.isNew)
    }

    func testRestoreKeepsLiveSessionAcrossRestart() {
        sm.restore()
        sm.markNotNew()
        let sid = sm.currentSessionId
        let vid = store.visitorId()

        let sm2 = SessionManager(store: store, idleTimeout: 1800)
        sm2.now = { [clock] in clock.t }
        sm2.restore()
        XCTAssertEqual(sm2.currentSessionId, sid)
        XCTAssertEqual(store.visitorId(), vid)
        XCTAssertFalse(sm2.isNew)
    }

    func testIdleRotationNewSession() {
        sm.restore()
        let sid = sm.currentSessionId
        clock.advance(1801)
        XCTAssertTrue(sm.touch())
        XCTAssertNotEqual(sm.currentSessionId, sid)
        XCTAssertTrue(Sanitizer.isUuid(sm.currentSessionId))
        XCTAssertTrue(sm.isNew)
    }

    func testTouchWithinIdleKeepsSession() {
        sm.restore()
        let sid = sm.currentSessionId
        clock.advance(1799)
        XCTAssertFalse(sm.touch())
        XCTAssertEqual(sm.currentSessionId, sid)
    }

    func testSessionLastActivityPersists() {
        sm.restore()
        clock.advance(60)
        sm.touch()
        XCTAssertEqual(store.session()?.lastActivityAt, clock.t)
    }

    func testVisitorChangeRotatesSession() {
        sm.restore()
        let sid = sm.currentSessionId
        // A different visitor id lands mid-session (self-heal path) — the
        // session must rotate to keep visitor↔session 1:1.
        defaults.set(UUID().uuidString.lowercased(), forKey: "com.loopsai.analytics.visitorId")
        XCTAssertTrue(sm.touch())
        XCTAssertNotEqual(sm.currentSessionId, sid)
    }

    func testResetClearsInMemoryState() {
        sm.restore()
        sm.reset()
        XCTAssertEqual(sm.currentSessionId, "")
        XCTAssertTrue(sm.isNew)
    }
}
