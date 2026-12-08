import XCTest
@testable import Tools

final class TranslateTests: XCTestCase {
    func testGoogleAnswerJoinsSentencesAndReadsDetectedLanguage() throws {
        let json = #"[[["Привет, мир. ","Hello world. ",null,null,10],["Это второе предложение.","This is a second sentence.",null,null,3]],null,"en",null,null,null,1,[]]"#
        let result = try GoogleTranslator.parse(Data(json.utf8), target: "ru")
        XCTAssertEqual(result, TranslationResult(text: "Привет, мир. Это второе предложение.", source: "en", target: "ru"))
    }

    func testGoogleGarbageIsAReadableError() {
        XCTAssertThrowsError(try GoogleTranslator.parse(Data("<html>".utf8), target: "ru"))
    }

    func testGoogleRequestEncodesTextForAForm() throws {
        let request = GoogleTranslator.request("a&b=c д", target: "ru")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(String(data: try XCTUnwrap(request.httpBody), encoding: .utf8), "q=a%26b%3Dc%20%D0%B4")
        XCTAssertTrue(try XCTUnwrap(request.url?.absoluteString).contains("tl=ru"))
    }

    func testDeepLPicksTheFreeHostAndParsesTheAnswer() throws {
        XCTAssertEqual(DeepLTranslator.request("x", target: "ru", key: "abc:fx").url?.host, "api-free.deepl.com")
        XCTAssertEqual(DeepLTranslator.request("x", target: "ru", key: "abc").url?.host, "api.deepl.com")
        let body = try XCTUnwrap(DeepLTranslator.request("x", target: "en", key: "k").httpBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(json["target_lang"] as? String, "EN-US")
        let answer = #"{"translations":[{"detected_source_language":"EN","text":"Привет"}]}"#
        XCTAssertEqual(try DeepLTranslator.parse(Data(answer.utf8), target: "ru"),
                       TranslationResult(text: "Привет", source: "en", target: "ru"))
    }

    func testRussianGoesToEnglishAndEverythingElseToRussian() {
        let russian = TranslationDirection.detectLanguage("Привет, как у тебя дела сегодня?")
        let english = TranslationDirection.detectLanguage("The quick brown fox jumps over the lazy dog")
        XCTAssertEqual(russian, "ru")
        XCTAssertEqual(english, "en")
        XCTAssertEqual(TranslationDirection.target(forSource: russian), "en")
        XCTAssertEqual(TranslationDirection.target(forSource: english), "ru")
        XCTAssertEqual(TranslationDirection.target(forSource: nil), "ru")
    }

    @MainActor func testGoogleLinkTranslatesRussianToEnglishAndTheRestToRussian() throws {
        func query(_ text: String) throws -> [String: String] {
            let url = try XCTUnwrap(TranslationService.webURL(for: text))
            let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
            return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
        }
        let english = try query("First line\n- item one\n- item two")
        XCTAssertEqual(english["sl"], "auto")
        XCTAssertEqual(english["tl"], "ru")
        XCTAssertEqual(english["text"], "First line\n- item one\n- item two")
        let russian = try query("Привет, посмотри дашборд")
        XCTAssertEqual(russian["sl"], "ru")
        XCTAssertEqual(russian["tl"], "en")
        XCTAssertEqual(try query(String(repeating: "a", count: 6000))["text"]?.count, 5000)
    }

    @MainActor func testAccessibilitySeparatorsBecomeLineBreaks() {
        XCTAssertEqual(SelectionReader.normalized("hi\u{FFFC} there\u{2029}line\u{2028}next\r\nend"),
                       "hi there\n\nline\nnext\nend")
    }

    func testShortFragmentsStayEnglishOrRussian() {
        for text in ["see the thread above", "LGTM, ship it", "Numbers look off", "ок, гляну завтра", "спс, понял"] {
            let language = TranslationDirection.detectLanguage(text)
            XCTAssertTrue(language == "en" || language == "ru", "\(text) → \(language ?? "nil")")
        }
        XCTAssertEqual(TranslationDirection.alphabetGuess("ок, гляну"), "ru")
        XCTAssertEqual(TranslationDirection.alphabetGuess("ok, ship"), "en")
        XCTAssertNil(TranslationDirection.alphabetGuess("123 :)"))
    }
}
