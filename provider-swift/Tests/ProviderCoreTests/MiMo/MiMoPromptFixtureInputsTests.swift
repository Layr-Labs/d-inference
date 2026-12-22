import XCTest

/// Missing MiMo prompt fixtures skip only a local run that set neither input.
final class MiMoPromptFixtureInputsTests: XCTestCase {
    private let directory = MiMoPromptFixtureInputs.directoryKey
    private let vectors = MiMoPromptFixtureInputs.vectorsKey

    func testALocalRunWithoutEitherInputSkips() {
        XCTAssertThrowsError(try MiMoPromptFixtureInputs.paths(environment: [:])) { error in
            XCTAssertTrue(error is XCTSkip, "\(error)")
        }
    }

    func testContinuousIntegrationWithoutInputsFails() {
        for marker in ["CI", "GITHUB_ACTIONS"] {
            XCTAssertThrowsError(try MiMoPromptFixtureInputs.paths(environment: [marker: "true"])) { error in
                XCTAssertFalse(error is XCTSkip, marker)
                XCTAssertEqual((error as? MiMoPromptFixtureInputs.MissingInput)?.key, directory, marker)
            }
        }
    }

    func testOneInputWithoutTheOtherFails() {
        XCTAssertThrowsError(try MiMoPromptFixtureInputs.paths(environment: [directory: "/fixtures/prompt"])) {
            XCTAssertEqual(($0 as? MiMoPromptFixtureInputs.MissingInput)?.key, self.vectors)
        }
        XCTAssertThrowsError(try MiMoPromptFixtureInputs.paths(environment: [vectors: "/fixtures/vectors.json"])) {
            XCTAssertEqual(($0 as? MiMoPromptFixtureInputs.MissingInput)?.key, self.directory)
        }
    }

    func testBothInputsResolveToTheirPaths() throws {
        let paths = try MiMoPromptFixtureInputs.paths(
            environment: [directory: "/fixtures/prompt", vectors: "/fixtures/vectors.json", "CI": "true"])
        XCTAssertEqual(paths.directory.path, "/fixtures/prompt")
        XCTAssertEqual(paths.vectors.path, "/fixtures/vectors.json")
    }
}
