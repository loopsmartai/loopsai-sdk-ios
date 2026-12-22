import XCTest
@testable import LoopsAIChatSDK

final class LoopsProductQuestionsTests: XCTestCase {
    private func queryItems(_ url: URL?) -> [String: String] {
        guard let url else { return [:] }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    }

    func testEndpointRequiresCodeOrUrl() {
        XCTAssertNil(LoopsProductQuestionsEndpoint.url(
            agentId: "agent_1", productCode: nil, productUrl: nil, locale: nil,
            environment: .production
        ))
        XCTAssertNil(LoopsProductQuestionsEndpoint.url(
            agentId: "agent_1", productCode: "  ", productUrl: "\t", locale: nil,
            environment: .production
        ))
    }

    func testEndpointBuildsCodeOnlyRequest() {
        let url = LoopsProductQuestionsEndpoint.url(
            agentId: "agent_1", productCode: "MG-101", productUrl: nil, locale: nil,
            environment: .production
        )
        XCTAssertEqual(url?.path, "/api/agents/agent_1/product-page-quick-questions")
        let query = queryItems(url)
        XCTAssertEqual(query["generate"], "false")
        XCTAssertEqual(query["code"], "MG-101")
        XCTAssertEqual(query["pid"], "MG-101")
        XCTAssertNil(query["url"])
        XCTAssertNil(query["lang"])
    }

    func testEndpointBuildsUrlAndLocaleRequest() {
        let url = LoopsProductQuestionsEndpoint.url(
            agentId: "agent_1",
            productCode: "MG-101",
            productUrl: "https://shop.example/ürün/mont?x=1",
            locale: "tr_TR",
            environment: .production
        )
        let query = queryItems(url)
        XCTAssertEqual(query["url"], "https://shop.example/ürün/mont?x=1")
        XCTAssertEqual(query["lang"], "tr")
    }

    func testEndpointEncodesAgentIdInPath() {
        let url = LoopsProductQuestionsEndpoint.url(
            agentId: "agent/with space", productCode: "x", productUrl: nil,
            locale: nil, environment: .production
        )
        XCTAssertEqual(
            url?.absoluteString,
            "https://chat.loopsai.com/api/agents/agent/with%20space/product-page-quick-questions?generate=false&code=x&pid=x"
        )
    }

    func testEndpointHonorsCustomEnvironment() {
        let url = LoopsProductQuestionsEndpoint.url(
            agentId: "agent_1", productCode: "x", productUrl: nil, locale: nil,
            environment: .custom(URL(string: "https://chat.acme.com")!)
        )
        XCTAssertEqual(url?.host, "chat.acme.com")
    }

    func testEndpointPreservesCustomEnvironmentPathPrefix() {
        let url = LoopsProductQuestionsEndpoint.url(
            agentId: "agent_1", productCode: "x", productUrl: nil, locale: nil,
            environment: .custom(URL(string: "https://chat.acme.com/prefix")!)
        )
        XCTAssertEqual(url?.path, "/prefix/api/agents/agent_1/product-page-quick-questions")
    }

    func testEndpointEncodesPlusInQueryValues() {
        let url = LoopsProductQuestionsEndpoint.url(
            agentId: "agent_1", productCode: "MG+101", productUrl: nil, locale: nil,
            environment: .production
        )
        XCTAssertEqual(queryItems(url)["code"], "MG+101")
        XCTAssertEqual(queryItems(url)["pid"], "MG+101")
        XCTAssertTrue(url!.absoluteString.contains("code=MG%2B101"))
        XCTAssertFalse(url!.absoluteString.contains("code=MG+101"))
    }

    func testEndpointNormalizesLocaleVariants() {
        for (raw, expected) in [("TR-tr", "tr"), ("en_US", "en"), ("de", "de"), ("   ", nil)] {
            let url = LoopsProductQuestionsEndpoint.url(
                agentId: "a", productCode: "x", productUrl: nil, locale: raw,
                environment: .production
            )
            XCTAssertEqual(queryItems(url)["lang"], expected, "locale \(raw)")
        }
    }

    private func jsonData(_ object: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: object)
    }

    func testParseNormalizesQuestions() {
        let result = LoopsProductQuestionsEndpoint.parse(
            data: jsonData([
                "quickQuestions": ["  Bedenim ne? ", "Bedenim ne?", "", 4, "Kumaşı nasıl?"],
                "product": ["code": "MG-101", "name": "Mont"],
            ]),
            statusCode: 200
        )
        XCTAssertEqual(result.questions, ["Bedenim ne?", "Kumaşı nasıl?"])
    }

    func testParseProductAddsAliases() {
        let result = LoopsProductQuestionsEndpoint.parse(
            data: jsonData([
                "quickQuestions": ["q"],
                "product": ["code": "MG-101", "image": "https://cdn/x.jpg", "brand": "Acme"],
            ]),
            statusCode: 200
        )
        XCTAssertEqual(result.product?["code"], "MG-101")
        XCTAssertEqual(result.product?["productCode"], "MG-101")
        XCTAssertEqual(result.product?["image"], "https://cdn/x.jpg")
        XCTAssertEqual(result.product?["imageUrl"], "https://cdn/x.jpg")
        XCTAssertEqual(result.product?["brand"], "Acme")
    }

    func testParseEmptyAndMissingProduct() {
        let empty = LoopsProductQuestionsEndpoint.parse(
            data: jsonData(["quickQuestions": [], "product": NSNull()]),
            statusCode: 200
        )
        XCTAssertEqual(empty, LoopsProductQuestionsResult(questions: [], product: nil))
    }

    func testParseFailsClosedOnErrors() {
        for status in [202, 400, 404, 500] {
            let result = LoopsProductQuestionsEndpoint.parse(
                data: jsonData(["quickQuestions": ["q"], "product": ["code": "c"]]),
                statusCode: status
            )
            XCTAssertEqual(result.questions, [], "status \(status)")
        }
        XCTAssertEqual(
            LoopsProductQuestionsEndpoint.parse(data: nil, statusCode: 200).questions, []
        )
        XCTAssertEqual(
            LoopsProductQuestionsEndpoint.parse(
                data: Data("not json".utf8), statusCode: 200
            ).questions,
            []
        )
    }

    func testBridgePayloadNormalizesProduct() {
        let intent = LoopsProductQuestion(
            question: "  Kumaşı nedir? ",
            product: [
                "productCode": "MG-101",
                "imageUrl": "https://cdn/m.jpg",
                "brand": "Acme",
            ],
            source: .preset
        )
        let payload = intent.bridgePayload(intentId: "intent-1")
        XCTAssertEqual(payload?["intentId"] as? String, "intent-1")
        XCTAssertEqual(payload?["question"] as? String, "Kumaşı nedir?")
        XCTAssertEqual(payload?["questionSource"] as? String, "preset")
        let product = payload?["product"] as? [String: String]
        XCTAssertEqual(product?["code"], "MG-101")
        XCTAssertEqual(product?["id"], "MG-101")
        XCTAssertEqual(product?["name"], "MG-101")
        XCTAssertEqual(product?["image"], "https://cdn/m.jpg")
        XCTAssertEqual(product?["brand"], "Acme")
    }

    func testBridgePayloadCustomSourceAndExplicitFields() {
        let intent = LoopsProductQuestion(
            question: "Soru",
            product: [
                "code": "C1", "id": "P1", "name": "Mont",
                "productUrl": "https://shop/x", "description": "d", "category": "c",
            ],
            source: .custom
        )
        let payload = intent.bridgePayload(intentId: "i")
        XCTAssertEqual(payload?["questionSource"] as? String, "custom")
        let product = payload?["product"] as? [String: String]
        XCTAssertEqual(product?["id"], "P1")
        XCTAssertEqual(product?["name"], "Mont")
        XCTAssertEqual(product?["productUrl"], "https://shop/x")
    }

    func testBridgePayloadRejectsInvalidIntents() {
        XCTAssertNil(LoopsProductQuestion(
            question: "   ", product: ["code": "C"]
        ).bridgePayload(intentId: "i"))
        XCTAssertNil(LoopsProductQuestion(
            question: "q", product: ["name": "no code"]
        ).bridgePayload(intentId: "i"))
        XCTAssertNil(LoopsProductQuestion(
            question: "q", product: ["code": "C"]
        ).bridgePayload(intentId: ""))
    }

    func testBridgePayloadClipsQuestionTo1000Chars() {
        let intent = LoopsProductQuestion(
            question: String(repeating: "a", count: 1200),
            product: ["code": "C"]
        )
        let payload = intent.bridgePayload(intentId: "i")
        XCTAssertEqual((payload?["question"] as? String)?.count, 1000)
    }

    func testChatURLIncludesOpenIntent() {
        let config = LoopsAIChatConfig(agentId: "agent_123")
        let url = config.chatURL(
            anonUserId: "u", conversationId: "c", fresh: true,
            openIntent: "product_question"
        )
        let query = queryItems(url)
        XCTAssertEqual(query["openIntent"], "product_question")
        XCTAssertEqual(query["fresh"], "true")
        XCTAssertNil(query["_lscid"])
    }

    func testChatURLOmitsOpenIntentByDefault() {
        let config = LoopsAIChatConfig(agentId: "agent_123")
        let url = config.chatURL(anonUserId: nil, conversationId: nil)
        XCTAssertFalse(queryItems(url).keys.contains("openIntent"))
    }

    func testConfigStoresProductQuestion() {
        let question = LoopsProductQuestion(
            question: "Beden?", product: ["code": "C"], source: .custom
        )
        let config = LoopsAIChatConfig(agentId: "a", productQuestion: question)
        XCTAssertEqual(config.productQuestion, question)
        XCTAssertNil(LoopsAIChatConfig(agentId: "a").productQuestion)
    }
}
