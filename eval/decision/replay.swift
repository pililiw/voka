import CoreML
import Darwin
import Foundation

// JSONL in: {"id":0,"before":"because of the bad ","typed":"wea"}
private enum CaseID: Codable, CustomStringConvertible {
    case numeric(Int)
    case named(String)

    init(from decoder: Decoder) throws {
        let field = try decoder.singleValueContainer()
        if let numeric = try? field.decode(Int.self) { self = .numeric(numeric) }
        else { self = .named(try field.decode(String.self)) }
    }

    func encode(to encoder: Encoder) throws {
        var field = encoder.singleValueContainer()
        switch self {
        case .numeric(let id): try field.encode(id)
        case .named(let id): try field.encode(id)
        }
    }

    var description: String {
        switch self {
        case .numeric(let id): return String(id)
        case .named(let id): return id
        }
    }
}

private struct Row: Decodable {
    private enum Keys: String, CodingKey { case id, before, context, typed }

    let id: CaseID
    let before: String
    let typed: String

    init(from decoder: Decoder) throws {
        let row = try decoder.container(keyedBy: Keys.self)
        id = try row.decode(CaseID.self, forKey: .id)
        before = try row.decodeIfPresent(String.self, forKey: .before) ?? row.decode(String.self, forKey: .context)
        typed = try row.decode(String.self, forKey: .typed)
    }
}

private struct Menu: Encodable {
    let words: [String]
    let highlighted: String?
    let tabSuggestion: String?

    init(_ view: HostView) {
        words = view.show ? view.candidates.map(\.word) : []
        highlighted = words.indices.contains(view.selected) ? words[view.selected] : nil
        tabSuggestion = words.indices.contains(view.tabIndex) ? words[view.tabIndex] : nil
    }
}

private struct Action: Encodable {
    let word: String
    let commit: String
    let deleteBack: Int
    let passThrough: Bool
    let menu: Menu
    let decisionCandidates: [String]
    let scoring: String
    let waitedMs: Double
    let keyMs: Double
    let providerState: String
    let rawScore: RecordedScore?
}

private struct RecordedScore: Encodable {
    let context: String
    let typed: String
    let decision: WordDecision?
}

/// Each independent key replay owns its own recorder, so a late reply from a prior replay
/// cannot be attributed to the current word.
private final class RecordingModel: WordDecisionModel {
    private let model: WordDecisionModel
    private let lock = NSLock()
    private var latest: (options: DecisionOptions, score: RecordedScore)?

    init(model: WordDecisionModel) { self.model = model }

    var isEnabled: Bool { model.isEnabled }
    var revision: UInt64 { model.revision }

    func decide(before: String, options: DecisionOptions) -> WordDecision? {
        let decision = model.decide(before: before, options: options)
        let score = RecordedScore(context: before, typed: options.typed, decision: decision)
        lock.lock()
        latest = (options, score)
        lock.unlock()
        return decision
    }

    func score(before: String, options: DecisionOptions?) -> RecordedScore? {
        lock.lock()
        defer { lock.unlock() }
        guard let latest, let options, latest.options == options, latest.score.context == before else { return nil }
        return latest.score
    }
}

private struct Output: Encodable {
    let id: CaseID
    let before: String
    let typed: String
    let model: String
    let space: String
    let tab: String
    let tabMs: Double
    let spaceAction: Action
    let tabAction: Action
}

private struct ReplayError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

private struct Configuration {
    var model = "compact-17m"
    var resources: URL?
    var waitMs: Double = 5_000
    var includeRaw = false

    init(_ arguments: [String]) throws {
        var index = 0
        while index < arguments.count {
            let flag = arguments[index]
            index += 1
            if flag == "--raw" {
                includeRaw = true
                continue
            }
            guard index < arguments.count else { throw ReplayError("Missing value for \(flag)") }
            let value = arguments[index]
            index += 1
            switch flag {
            case "--model":
                guard value == "compact-17m" else { throw ReplayError("Unknown model \(value)") }
                model = value
            case "--resources":
                resources = URL(fileURLWithPath: value, isDirectory: true)
            case "--wait-ms":
                guard let limit = Double(value), limit.isFinite, limit >= 0 else {
                    throw ReplayError("--wait-ms must be a finite, nonnegative number")
                }
                waitMs = limit
            default:
                throw ReplayError("Unknown option \(flag)")
            }
        }
    }
}

@main
private enum Replay {
    static func main() {
        do {
            try run(Configuration(Array(CommandLine.arguments.dropFirst())))
        } catch {
            let message = (error as? ReplayError)?.message ?? String(describing: error)
            FileHandle.standardError.write(Data("decision-replay: \(message)\n".utf8))
            exit(1)
        }
    }

    private static func run(_ config: Configuration) throws {
        // Core ML can emit native diagnostics to stdout. Reserve the original pipe for JSONL.
        let jsonFD = dup(STDOUT_FILENO)
        guard jsonFD >= 0 else { throw ReplayError("Could not reserve stdout for JSONL") }
        let jsonOutput = FileHandle(fileDescriptor: jsonFD, closeOnDealloc: true)
        _ = fcntl(jsonFD, F_SETFD, FD_CLOEXEC)
        guard dup2(STDERR_FILENO, STDOUT_FILENO) >= 0 else { throw ReplayError("Could not redirect diagnostics") }
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let engine = JSEngine()
        guard engine.load(
            scriptURL: config.resources?.appendingPathComponent("engine.js")
                ?? root.appendingPathComponent("macos/Resources/engine.js"),
            dictURL: config.resources?.appendingPathComponent("dict.json")
                ?? root.appendingPathComponent("data/dict.json")
        ) else {
            throw ReplayError("Engine unavailable: \(engine.lastError)")
        }

        var temporaryModels: [URL] = []
        defer { for url in temporaryModels { try? FileManager.default.removeItem(at: url) } }
        func modelURL(_ name: String) throws -> URL {
            if let resources = config.resources { return resources.appendingPathComponent("\(name).mlmodelc") }
            let compiled = try MLModel.compileModel(at: root.appendingPathComponent("data/\(name).mlpackage"))
            temporaryModels.append(compiled)
            return compiled
        }

        let native = LanguageModel()
        let tokenizer = (config.resources ?? root.appendingPathComponent("data"))
            .appendingPathComponent("lm-tokenizer.json")
        native.load(modelURL: try modelURL("lm"), tokenizerURL: tokenizer)
        guard native.isReady else { throw ReplayError("Model unavailable: \(native.state)") }
        let model: WordDecisionModel = native
        let state = { native.isReady ? "ready" : String(describing: native.state) }

        while let line = readLine() {
            let row = try JSONDecoder().decode(Row.self, from: Data(line.utf8))
            let text = row.before as NSString
            let context = EditContext(selection: NSRange(location: text.length, length: 0),
                                      marked: NSRange(location: NSNotFound, length: 0)) { range in
                NSMaxRange(range) <= text.length ? text.substring(with: range) : nil
            }
            // Independent sessions. Keep the order stable so Space cannot warm Tab's context.
            let tab = try commit("Tab", row: row, context: context, engine: engine, model: model,
                                 config: config, state: state)
            let space = try commit(" ", row: row, context: context, engine: engine, model: model,
                                   config: config, state: state)
            let output = Output(id: row.id, before: row.before, typed: row.typed, model: config.model,
                                space: space.word, tab: tab.word, tabMs: tab.keyMs, spaceAction: space, tabAction: tab)
            var line = try JSONEncoder().encode(output)
            line.append(10)
            try jsonOutput.write(contentsOf: line)
        }
    }

    private static func commit(_ key: String, row: Row, context: EditContext, engine: JSEngine,
                               model: WordDecisionModel,
                               config: Configuration, state: () -> String) throws -> Action {
        let recording = config.includeRaw ? RecordingModel(model: model) : nil
        guard let session = JSSessionDriver(engine: engine, model: recording ?? model) else {
            throw ReplayError("Could not start session")
        }
        var presented = HostView(handled: false)
        var finishedAt: UInt64?
        session.onRescored = { view in
            if let view, view.show { presented = view }
            finishedAt = DispatchTime.now().uptimeNanoseconds
        }
        for letter in row.typed {
            presented = session.key(KeyInput(key: String(letter)), context: context)
        }
        let options = presented.decision
        let candidates = options?.candidates.map(\.word) ?? []
        let started = DispatchTime.now().uptimeNanoseconds
        let requested = session.isScoring
        let waitMs = config.waitMs
        while session.isScoring, elapsed(from: started) < waitMs {
            let slice = min(0.005, max(0, waitMs - elapsed(from: started)) / 1_000)
            RunLoop.current.run(until: Date().addingTimeInterval(slice))
        }
        let waited = requested && waitMs > 0 ? elapsed(from: started, to: finishedAt) : 0
        let scoring = requested ? (session.isScoring ? "pending-at-key" : "finished") : "not-requested"
        let raw = finishedAt == nil ? nil : recording?.score(before: context.before, options: options)
        let providerState = state()
        let keyStart = DispatchTime.now().uptimeNanoseconds
        let result = session.key(KeyInput(key: key), context: context)
        let keyMs = elapsed(from: keyStart)
        guard session.failureReason == nil, let inserted = result.commit,
              let word = inserted.split(whereSeparator: \.isWhitespace).last else {
            throw ReplayError("Missing commit for case \(row.id) on \(key.debugDescription)")
        }
        return Action(word: String(word), commit: inserted, deleteBack: result.deleteBack, passThrough: result.passThrough,
                      menu: Menu(presented), decisionCandidates: candidates, scoring: scoring, waitedMs: waited,
                      keyMs: keyMs, providerState: providerState, rawScore: raw)
    }

    private static func elapsed(from start: UInt64, to end: UInt64? = nil) -> Double {
        Double((end ?? DispatchTime.now().uptimeNanoseconds) - start) / 1_000_000
    }
}
