import Foundation

public struct KeyInput {
    public let key: String
    public let shift: Bool
    public let alt: Bool
    public init(key: String, shift: Bool = false, alt: Bool = false) {
        self.key = key
        self.shift = shift
        self.alt = alt
    }
}

public protocol SessionDriver: AnyObject {
    var preedit: String { get }
    var failureReason: String? { get }
    /// True while scores for the word being typed are being computed.
    var isScoring: Bool { get }
    /// Called on the main thread when the scoring started by a key has finished: with the new view when
    /// the scores changed the candidates, with nil when there were none.
    var onRescored: ((HostView?) -> Void)? { get set }
    func key(_ input: KeyInput, context: EditContext) -> HostView
    func pick(_ index: Int, context: EditContext) -> HostView
    func restore(context: EditContext) -> HostView
    func flush() -> HostView
}

/// Used when the engine could not be loaded: every key goes to the application untouched.
public final class PassthroughSessionDriver: SessionDriver {
    public init() {}
    public var preedit: String { "" }
    public var failureReason: String? { "engine not loaded" }
    public var onRescored: ((HostView?) -> Void)?
    public var isScoring: Bool { false }
    public func key(_ input: KeyInput, context: EditContext) -> HostView { .unhandled }
    public func pick(_ index: Int, context: EditContext) -> HostView { .unhandled }
    public func restore(context: EditContext) -> HostView { .unhandled }
    public func flush() -> HostView { .unhandled }
}

/// Keys use the currently presented order. Model results may update that order between key events
/// on the main thread, where the shell presents the new view in the same callback.
public final class JSSessionDriver: SessionDriver {
    private final class Scoring {
        let revision: UInt64
        private let lock = NSLock()
        private var snapshot: (before: String, options: DecisionOptions)?

        init(revision: UInt64, before: String, options: DecisionOptions) {
            self.revision = revision
            self.snapshot = (before, options)
        }

        func takeSnapshot() -> (before: String, options: DecisionOptions)? {
            lock.lock()
            defer { snapshot = nil; lock.unlock() }
            return snapshot
        }

        func cancel() { _ = takeSnapshot() }

    }

    private static let scoringQueue = DispatchQueue(label: "sh.pili.voka.scoring", qos: .userInteractive)

    private let engine: JSEngine
    private let model: WordDecisionModel?
    private let sid: Int
    public private(set) var preedit = ""
    public private(set) var failureReason: String?
    public var onRescored: ((HostView?) -> Void)?
    private var failed = false
    private var scoring: Scoring?
    public var isScoring: Bool { scoring != nil }

    public convenience init?(engine: JSEngine, scorer: CandidateScorer? = LanguageModel.shared) {
        self.init(engine: engine, model: scorer)
    }

    public init?(engine: JSEngine, model: WordDecisionModel?) {
        let sid = engine.newSession()
        guard sid != 0 else { return nil }
        self.engine = engine
        self.model = model
        self.sid = sid
    }

    deinit {
        scoring?.cancel()
        engine.endSession(sid)
    }

    private func track(_ view: HostView?, passCurrentKey: Bool = false) -> HostView {
        guard let view = view else {
            let raw = preedit
            preedit = ""
            failed = true
            failureReason = engine.lastError.isEmpty ? "the engine returned no result" : engine.lastError
            engine.reset(sid)
            return HostView(handled: !raw.isEmpty, passThrough: passCurrentKey,
                            commit: raw.isEmpty ? nil : raw)
        }
        preedit = view.preedit
        return view
    }

    /// Forget the request in flight; its result no longer describes the session.
    private func dropScoring() {
        scoring?.cancel()
        scoring = nil
    }

    private func requestScores(before: String, options: DecisionOptions) {
        guard let model, model.isEnabled else { return }
        let request = Scoring(revision: model.revision, before: before, options: options)
        scoring = request
        Self.scoringQueue.async { [weak self] in
            guard let snapshot = request.takeSnapshot() else { return }
            let answer = model.revision == request.revision
                ? model.decide(before: snapshot.before, options: snapshot.options) : nil
            DispatchQueue.main.async {
                guard let self, self.scoring === request else { return }
                self.scoring = nil
                guard !self.failed, model.isEnabled, model.revision == request.revision,
                      let callback = self.onRescored, let answer,
                      let view = self.engine.decide(self.sid, answer: answer) else {
                    self.onRescored?(nil)
                    return
                }
                callback(self.track(view))
            }
        }
    }

    public func key(_ input: KeyInput, context: EditContext) -> HostView {
        guard !failed else { return .unhandled }
        // An answer waiting for the main queue has not been displayed. Applying it here would
        // make Space, Tab or a numbered pick commit a word the writer has not seen.
        dropScoring()
        let view = track(engine.key(sid, key: input.key, shift: input.shift, alt: input.alt,
                                    before: context.before, contextJSON: context.hostJSON()), passCurrentKey: true)
        if !failed, let options = view.decision, context.canReplaceBefore {
            requestScores(before: context.before, options: options)
        }
        return view
    }
    public func pick(_ index: Int, context: EditContext) -> HostView {
        guard !failed else { return .unhandled }
        dropScoring()
        return track(engine.pick(sid, index: index, before: context.before))
    }
    public func restore(context: EditContext) -> HostView {
        guard !failed, context.canReplaceBefore else { return .unhandled }
        dropScoring()
        return track(engine.restore(sid, before: context.before))
    }
    public func flush() -> HostView {
        guard !failed else { return .unhandled }
        dropScoring()
        return track(engine.flush(sid))
    }
}
