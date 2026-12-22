import Foundation

public enum LoopsProductQuestionSource: String, Sendable {
    case preset
    case custom
}

public struct LoopsProductQuestion: Sendable, Equatable {
    public let question: String
    public let product: [String: String]
    public let source: LoopsProductQuestionSource

    public init(
        question: String,
        product: [String: String],
        source: LoopsProductQuestionSource = .preset
    ) {
        self.question = question
        self.product = product
        self.source = source
    }
}

public struct LoopsProductQuestionsResult: Sendable, Equatable {
    public let questions: [String]
    public let product: [String: String]?
}

extension LoopsProductQuestion {
    func bridgePayload(intentId: String) -> [String: Any]? {
        let clippedQuestion = Self.clean(question, maxLength: 1000)
        guard !clippedQuestion.isEmpty, !intentId.isEmpty,
              let normalizedProduct = Self.normalizeProduct(product) else { return nil }
        return [
            "intentId": intentId,
            "question": clippedQuestion,
            "product": normalizedProduct,
            "questionSource": source.rawValue,
        ]
    }

    private static func clean(_ value: String, maxLength: Int) -> String {
        String(value.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxLength))
    }

    private static func normalizeProduct(_ raw: [String: String]) -> [String: String]? {
        let code = clean(raw["code"] ?? "", maxLength: 256)
        let resolvedCode = code.isEmpty ? clean(raw["productCode"] ?? "", maxLength: 256) : code
        guard !resolvedCode.isEmpty else { return nil }

        var product: [String: String] = [
            "id": clean(raw["id"] ?? "", maxLength: 256).isEmpty
                ? resolvedCode : clean(raw["id"] ?? "", maxLength: 256),
            "code": resolvedCode,
            "name": clean(raw["name"] ?? "", maxLength: 500).isEmpty
                ? resolvedCode : clean(raw["name"] ?? "", maxLength: 500),
        ]
        let image = clean(raw["image"] ?? "", maxLength: 2048)
        let resolvedImage = image.isEmpty ? clean(raw["imageUrl"] ?? "", maxLength: 2048) : image
        if !resolvedImage.isEmpty { product["image"] = resolvedImage }
        for (key, maxLength) in [("category", 500), ("brand", 500), ("productUrl", 2048), ("description", 5000)] {
            let value = clean(raw[key] ?? "", maxLength: maxLength)
            if !value.isEmpty { product[key] = value }
        }
        return product
    }
}

enum LoopsProductQuestionsEndpoint {
    static let requestTimeout: TimeInterval = 15

    static func url(
        agentId: String,
        productCode: String?,
        productUrl: String?,
        locale: String?,
        environment: LoopsEnvironment
    ) -> URL? {
        let code = productCode?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawURL = productUrl?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !code.isEmpty || !rawURL.isEmpty else { return nil }

        var components = URLComponents(
            url: environment.baseURL,
            resolvingAgainstBaseURL: false
        )
        var prefix = environment.baseURL.path
        if prefix.hasSuffix("/") { prefix = String(prefix.dropLast()) }
        components?.path = "\(prefix)/api/agents/\(agentId)/product-page-quick-questions"

        var items = [URLQueryItem(name: "generate", value: "false")]
        if !rawURL.isEmpty { items.append(URLQueryItem(name: "url", value: rawURL)) }
        if !code.isEmpty {
            items.append(URLQueryItem(name: "code", value: code))
            items.append(URLQueryItem(name: "pid", value: code))
        }
        if let lang = normalizedLanguage(locale) {
            items.append(URLQueryItem(name: "lang", value: lang))
        }
        components?.queryItems = items
        if let encoded = components?.percentEncodedQuery {
            components?.percentEncodedQuery = encoded
                .replacingOccurrences(of: "+", with: "%2B")
        }
        return components?.url
    }

    static func parse(data: Data?, statusCode: Int) -> LoopsProductQuestionsResult {
        guard statusCode == 200, let data,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return LoopsProductQuestionsResult(questions: [], product: nil) }
        return LoopsProductQuestionsResult(
            questions: normalizeQuestions(json["quickQuestions"]),
            product: normalizeProduct(json["product"])
        )
    }

    private static func normalizeQuestions(_ value: Any?) -> [String] {
        guard let raw = value as? [Any] else { return [] }
        var seen = Set<String>()
        var out: [String] = []
        for item in raw {
            guard let text = item as? String else { continue }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || !seen.insert(trimmed).inserted { continue }
            out.append(trimmed)
        }
        return out
    }

    private static func normalizeProduct(_ value: Any?) -> [String: String]? {
        guard let raw = value as? [String: Any],
              let rawCode = raw["code"] as? String else { return nil }
        let code = rawCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { return nil }

        var product: [String: String] = ["code": code, "productCode": code]
        for key in ["id", "name", "image", "category", "brand", "productUrl", "description"] {
            guard let value = (raw[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty else { continue }
            product[key] = value
        }
        if let image = product["image"] { product["imageUrl"] = image }
        return product
    }

    private static func normalizedLanguage(_ locale: String?) -> String? {
        guard let raw = locale?.trimmingCharacters(in: .whitespaces), !raw.isEmpty
        else { return nil }
        let base = raw.split(whereSeparator: { $0 == "-" || $0 == "_" }).first
        guard let base else { return nil }
        return String(base).lowercased()
    }
}
