import Foundation

/// A stateless, versioned choice request. The candidate strings are opaque identifiers.
/// A provider never needs an input session, a key event, or a copy of the document.
public struct CandidateDecisionRequest: Codable {
    public let version: Int
    public let id: String
    public let context: String
    public let typed: String
    public let candidates: [String]
    /// Optional dictionary scores on Voka's internal rank scale. Providers may ignore them.
    public let priorScores: [String: Double]?

    public init(context: String, typed: String, candidates: [String], priorScores: [String: Double]? = nil) {
        version = 1
        id = UUID().uuidString
        self.context = context
        self.typed = typed
        var seen = Set<String>()
        self.candidates = ([typed] + candidates).filter { seen.insert($0).inserted }
        self.priorScores = priorScores?.filter { seen.contains($0.key) && $0.value.isFinite }
    }
}

public struct CandidateDecisionResponse: Codable {
    public let version: Int
    public let id: String
    public let scores: [String: Double]?
    public let error: String?

    public init(id: String, scores: [String: Double]) {
        self.version = 1
        self.id = id
        self.scores = scores
        self.error = nil
    }

    func probabilities(for request: CandidateDecisionRequest) -> [String: Double]? {
        guard version == request.version, id == request.id, error == nil, let scores,
              scores.count == request.candidates.count,
              request.candidates.allSatisfy({ word in
                  guard let p = scores[word] else { return false }
                  return p.isFinite && (0...1).contains(p)
              }), abs(scores.values.reduce(0, +) - 1) < 0.001 else { return nil }
        return scores
    }
}

/// Implementations may wrap any model that scores the candidates. A nil reply abstains.
public protocol CandidateDecisionProvider: AnyObject {
    func score(_ request: CandidateDecisionRequest) -> CandidateDecisionResponse?
}

/// The application owns the commit policy. Keep a stronger prior for automatic replacement than
/// for a suggestion which the writer chooses explicitly. On ties retain the dictionary order.
public final class CandidateDecisionAdapter: WordDecisionModel {
    private let provider: CandidateDecisionProvider

    public init(_ provider: CandidateDecisionProvider) { self.provider = provider }

    public func decide(before: String, options: DecisionOptions) -> WordDecision? {
        let eligible = options.candidates.filter {
            $0.mayComplete || $0.maySuggest == true || $0.mayCorrect || $0.mayCorrectInContext == true
        }
        guard !eligible.isEmpty else { return nil }
        // The menu also contains words reserved for manual picks. Giving those a probability
        // takes mass away from every outcome the model is actually allowed to recommend.
        var words = eligible.map(\.word)
        words.append(options.spaceDefault)
        if let tabDefault = options.tabDefault { words.append(tabDefault) }
        var priors: [String: Double] = [:]
        for candidate in options.candidates { priors[candidate.word] = candidate.score }
        let request = CandidateDecisionRequest(context: before, typed: options.typed,
                                               candidates: words, priorScores: priors)
        guard let scores = provider.score(request)?.probabilities(for: request) else { return nil }

        func preferred(among eligible: [DecisionOptions.Candidate], fallback: String?, prior: Double) -> String? {
            guard !eligible.isEmpty else { return nil }
            var best = fallback
            var high = fallback.flatMap { scores[$0] }.map { $0 + prior } ?? 0
            for candidate in eligible {
                guard let p = scores[candidate.word], p > high else { continue }
                best = candidate.word
                high = p
            }
            return best
        }
        let correctable = options.candidates.filter {
            $0.mayCorrect || ($0.mayCorrectInContext == true && (scores[$0.word] ?? 0) >= 0.85)
        }
        let space = preferred(among: correctable, fallback: options.spaceDefault, prior: 0.5)
        let tab = preferred(among: options.candidates.filter { $0.mayComplete || $0.maySuggest == true }, fallback: options.tabDefault, prior: 0.05)
        return WordDecision(typed: options.typed, spaceChoice: space == options.spaceDefault ? nil : space,
                            tabChoice: tab == options.tabDefault ? nil : tab, contextConfidence: space.flatMap { scores[$0] })
    }
}
