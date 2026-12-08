import Cocoa
import Carbon
import Combine
import InputMethodKit
import VokaCore

enum SharedRuntime {
    /// Terminals handle Tab and Enter themselves, so keys go straight through there.
    static let passthroughApps: Set<String> = [
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "dev.warp.Warp-Stable",
        "net.kovidgoyal.kitty",
        "com.github.wez.wezterm",
        "org.alacritty",
        "com.mitchellh.ghostty"
    ]

    private static func resourceURL(_ name: String, _ ext: String, devPath: String) -> URL {
        Bundle.main.url(forResource: name, withExtension: ext)
            ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(devPath)
    }

    static let js: JSEngine = {
        let engine = JSEngine()
        engine.load(
            scriptURL: resourceURL("engine", "js", devPath: "macos/Resources/engine.js"),
            dictURL: resourceURL("dict", "json", devPath: "data/dict.json")
        )
        engine.setOptions(json: Settings.shared.engineOptionsJSON)
        return engine
    }()

    static let decisionModel = SwitchableDecisionModel(nil, isEnabled: false)
    private static var nativeModel: LanguageModel?
    private static var isActive = false

    static func makeDriver() -> SessionDriver {
        if js.isReady, let driver = JSSessionDriver(engine: js, model: decisionModel) {
            return driver
        }
        return PassthroughSessionDriver()
    }

    /// The compiled model and its tokenizer, when the bundle has them.
    static var languageModelFiles: (model: URL, tokenizer: URL)? {
        guard let model = Bundle.main.url(forResource: "lm", withExtension: "mlmodelc"),
              let tokenizer = Bundle.main.url(forResource: "lm-tokenizer", withExtension: "json") else { return nil }
        return (model, tokenizer)
    }

    /// Bring the language model in line with the Local AI setting: loaded in the background when on
    /// (typing does not wait for it), released when off.
    private static func configure(isOn: Bool) {
        guard isOn != isActive else { return }
        decisionModel.select(nil, isEnabled: false)
        nativeModel?.unload()
        nativeModel = nil
        isActive = isOn
        guard isOn, let files = languageModelFiles else { return }
        let model = LanguageModel()
        nativeModel = model
        model.loadInBackground(modelURL: files.model, tokenizerURL: files.tokenizer)
        decisionModel.select(model, isEnabled: true)
    }

    /// Used by the diagnostic command before InputMethodKit starts. No input source or preferences
    /// are changed. The model loads the same way as when Local AI is turned on in Settings.
    static func modelDiagnostic() -> [String: Any] {
        let settings = Settings.shared
        configure(isOn: settings.localAI)
        defer { configure(isOn: false) }
        let name = "ettin-decoder-17m"
        guard settings.localAI else { return ["model": name, "state": "off"] }
        let limit = Date().addingTimeInterval(65)
        while Date() < limit {
            if let nativeModel {
                switch nativeModel.state {
                case .notLoaded, .loading: break
                case .ready:
                    for _ in 0..<30 {
                        _ = nativeModel.scores(before: "because of the bad ", words: ["wether", "weather", "whether"])
                    }
                    return ["model": name, "state": String(describing: nativeModel.state), "medianMs": nativeModel.latency?.median ?? 0,
                            "p95Ms": nativeModel.latency?.p95 ?? 0, "limitMs": LanguageModel.defaultLatencyLimitMs]
                case .tooSlow: return ["model": name, "state": "too slow"]
                case .failed: return ["model": name, "state": "unavailable"]
                }
            } else {
                return ["model": name, "state": "missing"]
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.025))
        }
        return ["model": name, "state": "timed out"]
    }

    static func forgetContext() {
        nativeModel?.forgetContext()
    }

    private static var settingsObservers: [AnyCancellable] = []

    static func follow(_ settings: Settings) {
        settingsObservers = [
            settings.$numberKeysPick.sink { js.setOptions(json: Settings.engineOptionsJSON(numberKeysPick: $0)) },
            settings.$localAI.sink { isOn in if js.isReady { configure(isOn: isOn) } }
        ]
    }

    static var modelState: LanguageModel.State { nativeModel?.state ?? .notLoaded }

    private static var languageModelStatus: String {
        guard let model = nativeModel else { return "" }
        let strings = Strings.current
        switch model.state {
        case .notLoaded: return ""
        case .loading: return " · " + strings.modelStatusLoading
        case .ready: return " · " + (model.latency.map { strings.modelStatusLatency($0.median) } ?? strings.modelStatusReady)
        case .tooSlow: return " · " + strings.modelStatusSlow(model.latency?.p95 ?? 0)
        case .failed(let reason): return " · " + strings.modelStatusUnavailable(firstLine(reason))
        }
    }

    static var engineStatus: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        if js.isReady { return "Voka \(version)\(languageModelStatus)" }
        return "Voka \(version) · \(Strings.current.passingThrough(firstLine(js.lastError)))"
    }

    /// The state of the engine and of the model in fixed words. It quotes no error, so it is safe to log.
    static var logStatus: String {
        let model: String
        switch nativeModel?.state {
        case nil, .notLoaded?: model = "not loaded"
        case .loading?: model = "loading"
        case .ready?: model = "ready"
        case .tooSlow?: model = "too slow"
        case .failed?: model = "failed"
        }
        return "engine \(js.isReady ? "ready" : "unavailable"), model \(model)"
    }

    static func firstLine(_ text: String) -> String {
        String((text.split(separator: "\n").first ?? "unknown error").prefix(80))
    }
}

@objc(VokaInputController)
public final class VokaInputController: IMKInputController {
    private var session: SessionDriver = SharedRuntime.makeDriver()
    private weak var lastClient: IMKTextInput?
    private var clientBundleId: String = ""
    /// Whether the client currently shows our marked (underlined) text.
    private var hasMarkedText = false
    private var correctionAnchor: Int?

    private static let noRange = NSRange(location: NSNotFound, length: NSNotFound)

    private var isPassthroughApp: Bool {
        !clientBundleId.isEmpty && SharedRuntime.passthroughApps.contains(clientBundleId)
    }

    override public func activateServer(_ sender: Any!) {
        super.activateServer(sender)
        if session.failureReason != nil { session = SharedRuntime.makeDriver() }
        session.onRescored = { [weak self] view in self?.showRescored(view) }
        lastClient = sender as? IMKTextInput
        clientBundleId = lastClient?.bundleIdentifier() ?? ""

        CandidateWindowController.shared.onSelectCandidate = { [weak self] idx in
            guard let self = self, let client = self.lastClient else { return }
            // Secure Event Input may have started since the candidates were shown: read nothing.
            guard !IsSecureEventInputEnabled() else { return self.flushComposition(to: client) }
            let context = self.readContext(client: client)
            let raw = self.session.preedit
            let view = self.session.pick(idx, context: context)
            _ = self.apply(view, to: client, context: context, rawBefore: raw)
        }

        CandidateWindowController.shared.onRestoreCorrection = { [weak self] in
            guard let self = self, let client = self.lastClient else { return }
            guard !IsSecureEventInputEnabled() else { return self.flushComposition(to: client) }
            let context = self.readContext(client: client)
            guard context.selection.location == self.correctionAnchor, !context.hasSelection else {
                hideCandidates()
                return
            }
            let view = self.session.restore(context: context)
            self.correctionAnchor = nil
            _ = self.apply(view, to: client, context: context, rawBefore: "")
        }
    }

    override public func deactivateServer(_ sender: Any!) {
        flushComposition(to: sender as? IMKTextInput)
        // The user left this text: what was read around the caret there is not kept.
        SharedRuntime.forgetContext()
        super.deactivateServer(sender)
    }

    override public func commitComposition(_ sender: Any!) {
        flushComposition(to: sender as? IMKTextInput)
    }

    override public func hidePalettes() {
        correctionAnchor = nil
        hideCandidates()
        super.hidePalettes()
    }

    /// End the composition keeping exactly what was typed (focus change, click elsewhere, shortcut, secure input).
    private func flushComposition(to client: IMKTextInput?) {
        let view = session.flush()
        if let client = client ?? lastClient {
            if let raw = view.commit, !raw.isEmpty {
                client.insertText(raw, replacementRange: Self.noRange)
            } else if hasMarkedText {
                client.setMarkedText("", selectionRange: NSRange(location: 0, length: 0), replacementRange: Self.noRange)
            }
        }
        hasMarkedText = false
        correctionAnchor = nil
        hideCandidates()
    }

    private func readContext(client: IMKTextInput) -> EditContext {
        EditContext(selection: client.selectedRange(), marked: client.markedRange()) {
            client.attributedSubstring(from: $0)?.string
        }
    }

    private func queryCaretScreenRect(client: IMKTextInput) -> NSRect? {
        var lineRect = NSRect.zero
        // IMKTextInput's index is relative to the inline composition, NOT the document.
        // Zero anchors the panel to the start of the marked word (or the selection without marked
        // text). Passing markedRange.location asks the client for an unrelated, often offscreen index.
        _ = client.attributes(forCharacterIndex: 0, lineHeightRectangle: &lineRect)
        guard lineRect != .zero, !lineRect.isNull, !lineRect.isInfinite,
              lineRect.origin.x.isFinite, lineRect.origin.y.isFinite,
              lineRect.width.isFinite, lineRect.height.isFinite,
              lineRect.height > 0 else { return nil }
        return lineRect
    }

    /// KeyboardEvent.key style names for the keys the engine treats specially.
    private static let namedKeys: [UInt16: String] = [
        51: "Backspace", 36: "Enter", 76: "Enter", 48: "Tab", 53: "Escape",
        123: "ArrowLeft", 124: "ArrowRight", 125: "ArrowDown", 126: "ArrowUp",
        117: "Delete", 115: "Home", 119: "End", 116: "PageUp", 121: "PageDown"
    ]

    private static func keyName(for event: NSEvent, option: Bool) -> String? {
        if let name = namedKeys[event.keyCode] { return name }
        // With Option held, `characters` is the composed symbol (⌥1 = ¡): the engine needs the plain key.
        let chars = (option ? event.charactersIgnoringModifiers : event.characters) ?? ""
        guard chars.count == 1, let scalar = chars.unicodeScalars.first else { return nil }
        // Function keys and other AppKit private-use codes are not text.
        if (0xF700...0xF8FF).contains(scalar.value) { return "Unidentified" }
        if scalar.value < 0x20 || scalar.value == 0x7F { return "Unidentified" }
        return chars
    }

    override public func handle(_ event: NSEvent!, client sender: Any!) -> Bool {
        guard let event = event, event.type == .keyDown,
              let client = sender as? IMKTextInput else {
            return false
        }
        lastClient = client

        // Never intercept Secure Event Input (password fields), terminal apps,
        // or Ctrl shortcuts: keep what was typed and step aside.
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let isSecureInput = IsSecureEventInputEnabled()
        if isSecureInput || isPassthroughApp || flags.contains(.control) {
            flushComposition(to: client)
            if isSecureInput { SharedRuntime.forgetContext() }
            return false
        }
        // Command shortcuts go to the app untouched. Committing here would make the app drop the
        // shortcut; macOS calls commitComposition when the shortcut ends the composition.
        if flags.contains(.command) { return false }

        let option = flags.contains(.option)
        guard let key = Self.keyName(for: event, option: option) else {
            flushComposition(to: client)
            return false
        }
        let input = KeyInput(
            key: key,
            shift: flags.contains(.shift),
            alt: option
        )

        let context = readContext(client: client)
        correctionAnchor = nil

        let raw = session.preedit
        let view = session.key(input, context: context)
        if view.handled {
            guard apply(view, to: client, context: context, rawBefore: raw) else { return false }
            if !view.passThrough { return true }
        } else {
            hideCandidates()
        }

        return false
    }

    private var candidateRect: NSRect?

    private func hideCandidates() {
        candidateRect = nil
        CandidateWindowController.shared.hide()
    }

    private func showRescored(_ view: HostView?) {
        guard hasMarkedText, let view, view.show, !view.candidates.isEmpty, let caretRect = candidateRect,
              !IsSecureEventInputEnabled() else { return }
        CandidateWindowController.shared.showCandidates(view: view, caretRect: caretRect)
    }

    @discardableResult
    private func apply(_ view: HostView, to client: IMKTextInput, context: EditContext, rawBefore: String) -> Bool {
        let empty = NSRange(location: 0, length: 0)
        var inserted = false
        var markedReplaceRange = Self.noRange
        if let commit = view.commit {
            var replaceRange = Self.noRange
            if view.deleteBack > 0 {
                guard client.selectedRange() == context.selection,
                      client.markedRange() == context.marked,
                      let verified = context.replacementRange(deleting: view.deleteBack, read: {
                          client.attributedSubstring(from: $0)?.string
                      }) else {
                    // Keep the original composition; the app will process the current key normally.
                    _ = session.flush()
                    if !rawBefore.isEmpty { client.insertText(rawBefore, replacementRange: Self.noRange) }
                    hasMarkedText = false
                    correctionAnchor = nil
                    hideCandidates()
                    return false
                }
                replaceRange = verified
                // Clear marked text first if present so selectedRange sits right after committed text
                if EditContext.valid(context.marked) && context.marked.length > 0 {
                    client.setMarkedText("", selectionRange: empty, replacementRange: Self.noRange)
                    hasMarkedText = false
                }
            }

            // When reverting committed text directly into marked preedit (e.g. `behavior.` + `c` -> `bhvr.c`),
            // pass `replaceRange` atomically to `setMarkedText` instead of calling `insertText("")`,
            // which Chromium/Electron/WebKit clients often ignore for empty strings.
            if commit.isEmpty && !view.preedit.isEmpty && replaceRange.location != NSNotFound {
                markedReplaceRange = replaceRange
            } else if !commit.isEmpty || replaceRange.location != NSNotFound {
                client.insertText(commit, replacementRange: replaceRange)
                inserted = true
            }
        }

        if !view.preedit.isEmpty {
            let attr = NSAttributedString(string: view.preedit, attributes: [
                .underlineStyle: NSUnderlineStyle.single.rawValue
            ])
            client.setMarkedText(
                attr,
                selectionRange: NSRange(location: attr.length, length: 0),
                replacementRange: markedReplaceRange
            )
            hasMarkedText = true
        } else {
            // insertText replaces the marked text; without an insert it has to be cleared explicitly.
            if hasMarkedText && !inserted {
                client.setMarkedText("", selectionRange: empty, replacementRange: Self.noRange)
            }
            hasMarkedText = false
        }

        let caretRect = (view.show || view.correction != nil) ? queryCaretScreenRect(client: client) : nil
        candidateRect = nil
        if view.show && !view.candidates.isEmpty, let caretRect {
            candidateRect = caretRect
            CandidateWindowController.shared.showCandidates(view: view, caretRect: caretRect)
        } else if let correction = view.correction, let caretRect = caretRect {
            let current = readContext(client: client)
            if current.canReplaceBefore && current.before.hasSuffix(correction.replacement) {
                correctionAnchor = current.selection.location
                CandidateWindowController.shared.showCorrection(correction, caretRect: caretRect)
            } else {
                hideCandidates()
            }
        } else {
            hideCandidates()
        }
        return true
    }

    override public func menu() -> NSMenu! {
        let menu = NSMenu(title: "Voka")
        let failure = session.failureReason.map { "Voka · \(Strings.current.passingThrough(SharedRuntime.firstLine($0)))" }
        let status = NSMenuItem(title: failure ?? SharedRuntime.engineStatus, action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        menu.addItem(.separator())
        // On or off only; the language is chosen in the settings window.
        let meanings = menu.addItem(withTitle: Strings.current.showMeanings, action: #selector(toggleMeanings(_:)), keyEquivalent: "")
        meanings.state = Settings.shared.showsMeanings ? .on : .off
        menu.addItem(withTitle: Strings.current.openSettings, action: #selector(showSettings(_:)), keyEquivalent: "")
        return menu
    }

    /// Input menu > Show Meanings
    @objc private func toggleMeanings(_ sender: Any?) {
        Settings.shared.toggleMeanings()
    }

    /// Input menu > Voka Settings…
    @objc private func showSettings(_ sender: Any?) {
        VokaWindowController.shared.show(reason: "input menu")
    }
}
