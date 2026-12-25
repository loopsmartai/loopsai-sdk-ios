import XCTest
@testable import LoopsAIAnalytics

final class IdentityBridgeTests: XCTestCase {
    private var defaults: UserDefaults!
    private var bridge: IdentityBridge!

    private let anonKey = "com.loopsai.chat.anonUserId"
    private func convKey(_ agentId: String) -> String { "com.loopsai.chat.conversationId_\(agentId)" }

    override func setUp() {
        super.setUp()
        defaults = freshDefaults()
        bridge = IdentityBridge(defaults: defaults)
    }

    func testNoIdentityWhenEmpty() {
        XCTAssertNil(bridge.currentIdentity(agentId: "agent-1"))
    }

    func testReadsPersistedChatKeys() {
        defaults.set("anon-1", forKey: anonKey)
        let id = bridge.currentIdentity(agentId: "agent-1")
        XCTAssertEqual(id?.anonUserId, "anon-1")
        XCTAssertNil(id?.conversationId)   // cold start: no live-session signal
    }

    func testConversationIdRequiresLiveSession() {
        defaults.set("anon-1", forKey: anonKey)
        defaults.set("conv-9", forKey: convKey("agent-1"))
        XCTAssertNil(bridge.currentIdentity(agentId: "agent-1")?.conversationId)

        bridge.markChatSessionActive(agentId: "agent-1", anonUserId: nil, conversationId: nil)
        // markChatSessionActive with a nil uid does not set an override, but
        // the live flag now lets the persisted conversation id through.
        XCTAssertEqual(bridge.currentIdentity(agentId: "agent-1")?.conversationId, "conv-9")
    }

    func testLiveSignalSetsOverride() {
        bridge.markChatSessionActive(agentId: "a", anonUserId: "live-user", conversationId: "live-conv")
        let id = bridge.currentIdentity(agentId: "a")
        XCTAssertEqual(id?.anonUserId, "live-user")
        XCTAssertEqual(id?.conversationId, "live-conv")
    }

    func testManualOverrideWins() {
        defaults.set("anon-persisted", forKey: anonKey)
        bridge.markChatSessionActive(agentId: "agent-1", anonUserId: "anon-live", conversationId: nil)
        bridge.setWidgetIdentity(anonUserId: "anon-manual", conversationId: "conv-manual")
        let id = bridge.currentIdentity(agentId: "agent-1")
        XCTAssertEqual(id?.anonUserId, "anon-manual")
        XCTAssertEqual(id?.conversationId, "conv-manual")
    }

    func testClearOverrideFallsBackToPersisted() {
        defaults.set("anon-persisted", forKey: anonKey)
        bridge.setWidgetIdentity(anonUserId: "anon-manual", conversationId: nil)
        bridge.clearOverride()
        XCTAssertEqual(bridge.currentIdentity(agentId: "agent-1")?.anonUserId, "anon-persisted")
    }

    func testUnsafeIdsRejected() {
        defaults.set("bad id!", forKey: anonKey)
        XCTAssertNil(bridge.currentIdentity(agentId: "agent-1"))
        bridge.setWidgetIdentity(anonUserId: "bad id!", conversationId: nil)
        XCTAssertNil(bridge.currentIdentity(agentId: "agent-1"))
    }
}
