import XCTest
@testable import Tools

final class UpdaterTests: XCTestCase {
    func testVersionsCompareNumerically() {
        XCTAssertTrue(AppVersion("v1.10.0")! > AppVersion("1.9.9")!)
        XCTAssertTrue(AppVersion("1.4")! == AppVersion("v1.4.0")!)
        XCTAssertFalse(AppVersion("1.3.0")! > AppVersion("1.3.0")!)
        XCTAssertEqual(AppVersion("v1.4.0")?.description, "1.4.0")
    }

    func testMalformedVersionsAreRejected() {
        for text in ["", "v", "1..2", "1.2-beta", "1.2/../x", "-1.0"] { XCTAssertNil(AppVersion(text), text) }
    }

    func testForeignSignatureIsRejected() {
        // Validly signed, but by Apple and under another identifier.
        let foreign = URL(fileURLWithPath: "/System/Applications/Calculator.app")
        XCTAssertThrowsError(try Updater.verifySignature(of: foreign, team: "8663N2YMM4"))
    }
}
