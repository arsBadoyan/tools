import Foundation
import NaturalLanguage
import OSLog
import Security
import Translation

enum TranslationProvider: String, CaseIterable, Identifiable {
    case apple, google, deepl

    var id: String { rawValue }

    var title: String {
        switch self {
        case .apple: return "Apple, на этом Mac"
        case .google: return "Google"
        case .deepl: return "DeepL"
        }
    }

    /// The Apple session that works outside SwiftUI views appeared in macOS 26.
    var isAvailable: Bool {
        guard self == .apple else { return true }
        if #available(macOS 26.0, *) { return true }
        return false
    }

    static var defaultProvider: TranslationProvider { TranslationProvider.apple.isAvailable ? .apple : .google }
}

struct TranslationResult: Equatable {
    var text: String
    /// Language codes such as "en" and "ru"; the source is nil when nobody could tell.
    var source: String?
    var target: String
}

enum TranslationFailure: LocalizedError, Equatable {
    case nothingSelected
    case accessibilityDenied
    case unknownLanguage
    case unsupportedPair(String, String)
    case languagePackMissing(String, String)
    case missingKey
    case badKey
    case quotaExceeded
    case service(String)

    var errorDescription: String? {
        switch self {
        case .nothingSelected:
            return "Не удалось получить выделенный текст. Выделите текст ещё раз или скопируйте его и вставьте на странице «Перевод»."
        case .accessibilityDenied:
            return "Чтобы читать выделенный текст, Tools нужен доступ: Системные настройки → Конфиденциальность и безопасность → Универсальный доступ."
        case .unknownLanguage:
            return "Не удалось определить язык текста."
        case let .unsupportedPair(source, target):
            return "Переводчик Apple не умеет переводить \(LanguageNames.name(source)) → \(LanguageNames.name(target)). Выберите Google в настройках."
        case let .languagePackMissing(source, target):
            return "Нужно скачать языки \(LanguageNames.name(source)) и \(LanguageNames.name(target)): Системные настройки → Основные → Язык и регион → Языки перевода."
        case .missingKey:
            return "Для DeepL нужен ключ API: Настройки Tools → Перевод."
        case .badKey:
            return "DeepL не принял ключ API. Проверьте его в настройках Tools."
        case .quotaExceeded:
            return "Бесплатный лимит DeepL на этот месяц закончился."
        case let .service(message):
            return message
        }
    }

    var needsLanguageSettings: Bool {
        if case .languagePackMissing = self { return true }
        return false
    }
}

let translateLog = Logger(subsystem: "app.local.Tools", category: "translate")

enum LanguageNames {
    static func name(_ code: String?) -> String {
        guard let code else { return "?" }
        return Locale(identifier: "ru").localizedString(forLanguageCode: code) ?? code
    }

    /// "EN → RU"
    static func pair(_ result: TranslationResult) -> String {
        "\((result.source ?? "auto").prefix(2).uppercased()) → \(result.target.prefix(2).uppercased())"
    }
}

/// Russian text is translated to English, everything else to Russian.
enum TranslationDirection {
    /// Short fragments fool the recognizer (a Slack phrase came out as Kazakh), so English and Russian
    /// are favoured, and an unsure guess outside them is replaced by the alphabet: Cyrillic means Russian.
    static func detectLanguage(_ text: String) -> String? {
        let recognizer = NLLanguageRecognizer()
        recognizer.languageHints = [.english: 0.45, .russian: 0.45]
        recognizer.processString(text)
        guard let (language, probability) = recognizer.languageHypotheses(withMaximum: 1).first else {
            return alphabetGuess(text)
        }
        if language == .english || language == .russian || probability >= 0.8 { return language.rawValue }
        return alphabetGuess(text) ?? language.rawValue
    }

    static func alphabetGuess(_ text: String) -> String? {
        var cyrillic = 0, latin = 0
        for scalar in text.unicodeScalars where scalar.properties.isAlphabetic {
            switch scalar.value {
            case 0x0400...0x04FF: cyrillic += 1
            case 0x0041...0x005A, 0x0061...0x007A, 0x00C0...0x024F: latin += 1
            default: break
            }
        }
        if cyrillic == 0, latin == 0 { return nil }
        return cyrillic > latin ? "ru" : "en"
    }

    static func target(forSource source: String?) -> String {
        source == "ru" ? "en" : "ru"
    }
}

/// Picks the direction, calls the provider and returns the result. Stateless apart from settings.
@MainActor
enum TranslationService {
    static func translate(_ text: String, provider: TranslationProvider, deepLKey: String?) async throws -> TranslationResult {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw TranslationFailure.nothingSelected }
        let source = TranslationDirection.detectLanguage(trimmed)
        let target = TranslationDirection.target(forSource: source)
        translateLog.info("translate \(trimmed.count) chars, provider \(provider.rawValue, privacy: .public), available \(provider.isAvailable), \(source ?? "nil", privacy: .public) -> \(target, privacy: .public)")
        switch provider.isAvailable ? provider : .google {
        case .apple:
            guard #available(macOS 26.0, *) else { throw TranslationFailure.unknownLanguage }
            return try await AppleTranslator.translate(trimmed, source: source, target: target)
        case .google:
            var result = try await GoogleTranslator.translate(trimmed, target: target)
            // Short text can fool the local detector; Google's own detection then says "already Russian".
            if result.source == "ru", target == "ru" {
                result = try await GoogleTranslator.translate(trimmed, target: "en")
            }
            return result
        case .deepl:
            guard let key = deepLKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else {
                throw TranslationFailure.missingKey
            }
            var result = try await DeepLTranslator.translate(trimmed, target: target, key: key)
            if result.source == "ru", target == "ru" {
                result = try await DeepLTranslator.translate(trimmed, target: "en", key: key)
            }
            return result
        }
    }

    /// Google Translate in the browser: Russian text goes ru → en, anything else auto → ru.
    /// The site takes up to 5000 characters and cuts the rest.
    static func webURL(for text: String) -> URL? {
        let russian = TranslationDirection.detectLanguage(text) == "ru"
        var components = URLComponents(string: "https://translate.google.com/")
        components?.queryItems = [.init(name: "sl", value: russian ? "ru" : "auto"),
                                  .init(name: "tl", value: russian ? "en" : "ru"),
                                  .init(name: "text", value: String(text.prefix(5000))),
                                  .init(name: "op", value: "translate")]
        return components?.url
    }
}

@available(macOS 26.0, *)
enum AppleTranslator {
    static func translate(_ text: String, source: String?, target: String) async throws -> TranslationResult {
        guard let source else { throw TranslationFailure.unknownLanguage }
        let from = Locale.Language(identifier: source)
        let to = Locale.Language(identifier: target)
        guard let session = try await session(from: from, to: to, source: source, target: target) else {
            throw TranslationFailure.unsupportedPair(source, target)
        }
        do {
            let response = try await session.translate(text)
            translateLog.info("apple answered \(response.targetText.count) chars, same as input: \(response.targetText == text)")
            return TranslationResult(text: response.targetText, source: source, target: target)
        } catch {
            throw TranslationFailure.service("Переводчик Apple: \(error.localizedDescription)")
        }
    }

    /// An app that also supports older macOS gets the classic engine by default, which needs
    /// downloaded language packs. Ask for the Apple Intelligence model first, then fall back to the packs.
    private static func session(from: Locale.Language, to: Locale.Language,
                                source: String, target: String) async throws -> TranslationSession? {
        var downloadable = false
        if #available(macOS 26.4, *) {
            for strategy in [TranslationSession.Strategy.highFidelity, .lowLatency] {
                let status = await LanguageAvailability(preferredStrategy: strategy).status(from: from, to: to)
                translateLog.info("apple \(strategy == .highFidelity ? "highFidelity" : "lowLatency", privacy: .public): \(String(describing: status), privacy: .public)")
                if status == .installed {
                    return TranslationSession(installedSource: from, target: to, preferredStrategy: strategy)
                }
                downloadable = downloadable || status == .supported
            }
        } else {
            let status = await LanguageAvailability().status(from: from, to: to)
            if status == .installed { return TranslationSession(installedSource: from, target: to) }
            downloadable = status == .supported
        }
        if downloadable { throw TranslationFailure.languagePackMissing(source, target) }
        return nil
    }
}

/// The keyless endpoint that Google's own widgets use. Unofficial: it may start limiting requests.
enum GoogleTranslator {
    static func request(_ text: String, target: String) -> URLRequest {
        var components = URLComponents(string: "https://translate.googleapis.com/translate_a/single")!
        components.queryItems = [.init(name: "client", value: "gtx"), .init(name: "sl", value: "auto"),
                                 .init(name: "tl", value: target), .init(name: "dt", value: "t")]
        var request = URLRequest(url: components.url!, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded;charset=UTF-8", forHTTPHeaderField: "Content-Type")
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        request.httpBody = Data(("q=" + (text.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")).utf8)
        return request
    }

    /// The answer is `[[["перевод", "source", …], …], null, "en", …]`, one entry per sentence.
    static func parse(_ data: Data, target: String) throws -> TranslationResult {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [Any],
              let sentences = root.first as? [Any] else {
            throw TranslationFailure.service("Google вернул неожиданный ответ.")
        }
        let text = sentences.compactMap { ($0 as? [Any])?.first as? String }.joined()
        guard !text.isEmpty else { throw TranslationFailure.service("Google вернул пустой перевод.") }
        let source = root.count > 2 ? root[2] as? String : nil
        return TranslationResult(text: text, source: source, target: target)
    }

    static func translate(_ text: String, target: String) async throws -> TranslationResult {
        let (data, response) = try await data(for: request(text, target: target), service: "Google")
        if response.statusCode == 429 {
            throw TranslationFailure.service("Google временно ограничил запросы. Попробуйте позже или выберите другой переводчик.")
        }
        guard response.statusCode == 200 else {
            throw TranslationFailure.service("Google ответил ошибкой \(response.statusCode).")
        }
        return try parse(data, target: target)
    }
}

enum DeepLTranslator {
    /// Free plan keys end with ":fx" and live on their own host.
    static func request(_ text: String, target: String, key: String) -> URLRequest {
        let host = key.hasSuffix(":fx") ? "api-free.deepl.com" : "api.deepl.com"
        var request = URLRequest(url: URL(string: "https://\(host)/v2/translate")!, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("DeepL-Auth-Key \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let targetCode = target == "en" ? "EN-US" : target.uppercased()
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["text": [text], "target_lang": targetCode])
        return request
    }

    private struct Response: Decodable {
        struct Item: Decodable {
            let detected_source_language: String?
            let text: String
        }
        let translations: [Item]
    }

    static func parse(_ data: Data, target: String) throws -> TranslationResult {
        guard let item = (try? JSONDecoder().decode(Response.self, from: data))?.translations.first else {
            throw TranslationFailure.service("DeepL вернул неожиданный ответ.")
        }
        return TranslationResult(text: item.text, source: item.detected_source_language?.lowercased(), target: target)
    }

    static func translate(_ text: String, target: String, key: String) async throws -> TranslationResult {
        let (data, response) = try await data(for: request(text, target: target, key: key), service: "DeepL")
        switch response.statusCode {
        case 200: return try parse(data, target: target)
        case 401, 403: throw TranslationFailure.badKey
        case 456: throw TranslationFailure.quotaExceeded
        case 429: throw TranslationFailure.service("DeepL временно ограничил запросы. Попробуйте позже.")
        default: throw TranslationFailure.service("DeepL ответил ошибкой \(response.statusCode).")
        }
    }
}

private func data(for request: URLRequest, service: String) async throws -> (Data, HTTPURLResponse) {
    do {
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    } catch let error as TranslationFailure {
        throw error
    } catch {
        throw TranslationFailure.service("\(service) недоступен: \(error.localizedDescription)")
    }
}

/// The DeepL key lives in the login keychain, not in preferences.
enum DeepLKeyStore {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "app.local.Tools.deepl",
        kSecAttrAccount as String: "api-key"
    ]

    static func load() -> String? {
        var item: CFTypeRef?
        var search = query
        search[kSecReturnData as String] = true
        guard SecItemCopyMatching(search as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func save(_ key: String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        SecItemDelete(query as CFDictionary)
        guard !trimmed.isEmpty else { return }
        var item = query
        item[kSecValueData as String] = Data(trimmed.utf8)
        SecItemAdd(item as CFDictionary, nil)
    }
}
