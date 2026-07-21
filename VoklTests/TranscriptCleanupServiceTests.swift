import XCTest
@testable import Vokl

final class TranscriptCleanupServiceTests: XCTestCase {
    private let service = TranscriptCleanupService()

    func testRemovesCommonFillersAndRepairsSpacing() {
        let result = service.clean(
            "Um, this is uh ready to ship.",
            languageCode: "en"
        )

        XCTAssertEqual(result, "This is ready to ship.")
    }

    func testPreservesNeededCommaWhenRemovingParentheticalFiller() {
        let result = service.clean(
            "After dinner, um, we left.",
            languageCode: "en-US"
        )

        XCTAssertEqual(result, "After dinner, we left.")
    }

    func testRemovesTrailingFillerAndOrphanedPunctuation() {
        let result = service.clean(
            "I think, erm.",
            languageCode: "en-GB"
        )

        XCTAssertEqual(result, "I think.")
    }

    func testReturnsEmptyStringWhenTranscriptContainsOnlyFillers() {
        let result = service.clean(
            "Um, uh, erm.",
            languageCode: "en"
        )

        XCTAssertEqual(result, "")
    }

    func testDoesNotRemoveFillersInsideWordsLinksOrAffirmations() {
        let transcript = "Email um@example.com, open https://example.com/um, and say uh-huh."

        XCTAssertEqual(
            service.clean(transcript, languageCode: "en"),
            transcript
        )
    }

    func testPreservesUppercaseAbbreviations() {
        let transcript = "Visit the ER before noon."

        XCTAssertEqual(
            service.clean(transcript, languageCode: "en"),
            transcript
        )
    }

    func testDoesNotChangeUnsupportedOrAutoDetectedLanguages() {
        let transcript = "Um dia, um teste."

        XCTAssertEqual(service.clean(transcript, languageCode: "pt"), transcript)
        XCTAssertEqual(service.clean(transcript, languageCode: "auto"), transcript)
    }

    func testCleanupIsIdempotent() {
        let once = service.clean("Um, this is uh ready.", languageCode: "en")
        let twice = service.clean(once, languageCode: "en")

        XCTAssertEqual(twice, once)
    }
}
