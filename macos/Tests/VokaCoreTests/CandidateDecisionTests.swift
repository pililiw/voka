import Foundation
import XCTest
@testable import VokaCore

final class CandidateDecisionTests: XCTestCase {
    private final class Fixed: CandidateDecisionProvider {
        let probabilities: [String: Double]
        init(_ probabilities: [String: Double]) { self.probabilities = probabilities }
        func score(_ request: CandidateDecisionRequest) -> CandidateDecisionResponse? {
            CandidateDecisionResponse(id: request.id, scores: probabilities)
        }
    }

    func testWireResponseMustBelongToThisSnapshotAndCoverTheMenu() throws {
        let snapshot = CandidateDecisionRequest(context: "walk ", typed: "thru", candidates: ["thru", "through", "through"])
        XCTAssertEqual(snapshot.candidates, ["thru", "through"])
        let valid = ["thru": 0.25, "through": 0.75]
        XCTAssertEqual(CandidateDecisionResponse(id: snapshot.id, scores: valid).probabilities(for: snapshot), valid)
        XCTAssertNil(CandidateDecisionResponse(id: "stale", scores: valid).probabilities(for: snapshot))
        for bad in [["thru": 1], ["thru": 0.5, "else": 0.5], ["thru": 1, "through": 0.5],
                    ["thru": -0.2, "through": 1.2], ["thru": .nan, "through": 1]] {
            XCTAssertNil(CandidateDecisionResponse(id: snapshot.id, scores: bad).probabilities(for: snapshot))
        }
    }

    func testKnownWordCanOnlyChangeTheTabSuggestion() throws {
        let options = try JSONDecoder().decode(DecisionOptions.self, from: Data(#"""
          {"typed":"with","spaceDefault":"with","tabDefault":"within","candidates":[
            {"word":"with","mayCorrect":false,"mayComplete":false},
            {"word":"within","mayCorrect":false,"mayComplete":true},
            {"word":"without","mayCorrect":false,"mayComplete":true},
            {"word":"width","mayCorrect":false,"mayComplete":false}]}
        """#.utf8))
        let model = CandidateDecisionAdapter(Fixed(["with": 0.01, "within": 0.01, "without": 0.98]))
        let answer = try XCTUnwrap(model.decide(before: "You can enter ", options: options))
        XCTAssertNil(answer.spaceChoice)
        XCTAssertEqual(answer.tabChoice, "without")
    }

    func testContextDependentCorrectionRequiresStrongSupport() throws {
        let options = try JSONDecoder().decode(DecisionOptions.self, from: Data(#"""
          {"typed":"brayk","spaceDefault":"brayk","candidates":[
            {"word":"brayk","mayCorrect":false,"mayComplete":false},
            {"word":"break","mayCorrect":false,"mayCorrectInContext":true,"mayComplete":false},
            {"word":"brake","mayCorrect":false,"mayCorrectInContext":true,"mayComplete":false}]}
        """#.utf8))
        let weak = CandidateDecisionAdapter(Fixed(["brayk": 0.01, "break": 0.8, "brake": 0.19]))
        XCTAssertNil(weak.decide(before: "We discussed the ", options: options)?.spaceChoice)
        let strong = CandidateDecisionAdapter(Fixed(["brayk": 0.01, "break": 0.02, "brake": 0.97]))
        XCTAssertEqual(strong.decide(before: "He applied the ", options: options)?.spaceChoice, "brake")
    }
}
