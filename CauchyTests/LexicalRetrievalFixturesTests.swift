import XCTest
@testable import Cauchy

final class LexicalRetrievalFixturesTests: XCTestCase {
    func testSyntheticPassagesMatchTheHistoricalRanking() async {
        let failures = await LexicalRetrievalFixtures.failures()
        XCTAssertEqual(failures, [], failures.joined(separator: "\n"))
    }
}
