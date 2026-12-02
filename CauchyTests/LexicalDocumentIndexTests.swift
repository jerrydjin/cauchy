import XCTest
@testable import Cauchy

final class LexicalDocumentIndexTests: XCTestCase {
    func testDottedTheoremSectionAndEquationNumbersStayOneToken() {
        XCTAssertEqual(
            LexicalDocumentIndex.tokenize("Theorem 1.1"),
            ["theorem", "1.1"]
        )
        XCTAssertEqual(
            LexicalDocumentIndex.tokenize("THEOREM 1.1"),
            ["theorem", "1.1"]
        )
        XCTAssertEqual(
            LexicalDocumentIndex.tokenize("Equation (3.21) and Section 1.2.3."),
            ["equation", "3.21", "and", "section", "1.2.3"]
        )
        XCTAssertEqual(
            LexicalDocumentIndex.tokenize("the bound 0.5 is sharp"),
            ["the", "bound", "0.5", "is", "sharp"]
        )
    }

    func testDistinctDottedNumbersStayDistinctTokens() {
        let first = Set(LexicalDocumentIndex.tokenize("See Theorem 1.1 and then stop."))
        let second = Set(LexicalDocumentIndex.tokenize("See Theorem 1.2 and then stop."))
        XCTAssertTrue(first.contains("1.1"))
        XCTAssertTrue(second.contains("1.2"))
        XCTAssertFalse(first.contains("1.2"))
        XCTAssertFalse(second.contains("1.1"))
    }

    func testSingleCharacterTokensStayDropped() {
        XCTAssertEqual(
            LexicalDocumentIndex.tokenize("Theorem 1 lets a in X"),
            ["theorem", "lets", "in"]
        )
    }

    func testNumbersTouchingALetterStillSplitOnThePeriod() {
        XCTAssertEqual(
            LexicalDocumentIndex.tokenize("tag 2.7a versus v1.2"),
            ["tag", "7a", "versus", "v1"]
        )
    }

    func testOrdinaryWordsAreUnchanged() {
        XCTAssertEqual(
            LexicalDocumentIndex.tokenize("Well-known compactness."),
            ["well", "known", "compactness"]
        )
    }
}
