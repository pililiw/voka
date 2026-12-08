import Foundation

/// A snapshot of the word and the choices available for the two commit keys.
public struct DecisionOptions: Decodable, Equatable {
    public struct Candidate: Decodable, Equatable {
        public let word: String
        public let score: Double?
        public let mayCorrect: Bool
        public let mayCorrectInContext: Bool?
        public let maySuggest: Bool?
        public let mayComplete: Bool
    }
    public let typed: String
    public let spaceDefault: String
    public let tabDefault: String?
    public let scoreWords: [String]?
    public let candidates: [Candidate]
}

/// Returning nil keeps the engine defaults. Choices identify words from the supplied snapshot.
public protocol WordDecisionModel: AnyObject {
    var isEnabled: Bool { get }
    /// Changes whenever pending results should be discarded, including after switching models.
    var revision: UInt64 { get }
    func decide(before: String, options: DecisionOptions) -> WordDecision?
}

public extension WordDecisionModel {
    var isEnabled: Bool { true }
    var revision: UInt64 { 0 }
}

public struct WordDecision: Encodable {
    public let typed: String
    public let spaceChoice: String?
    public let tabChoice: String?
    public let contextConfidence: Double?
    // Private to the bundled model adapter: each model owns the interpretation of its scores.
    let wordLogProbs: [String: Double]?

    public init(typed: String, spaceChoice: String? = nil, tabChoice: String? = nil, contextConfidence: Double? = nil) {
        self.init(typed: typed, tabChoice: tabChoice, wordLogProbs: nil, spaceChoice: spaceChoice, contextConfidence: contextConfidence)
    }
    init(typed: String, tabChoice: String?, wordLogProbs: [String: Double]?, spaceChoice: String? = nil, contextConfidence: Double? = nil) {
        self.typed = typed
        self.tabChoice = tabChoice
        self.spaceChoice = spaceChoice
        self.contextConfidence = contextConfidence
        self.wordLogProbs = wordLogProbs
    }
}
