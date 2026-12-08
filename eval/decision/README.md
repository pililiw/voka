# Word decision evaluation

The replay runs the app's JavaScriptCore engine, Swift session, model adapters and caret context. Each row uses a fresh session for Tab and a second fresh session for Space. It records the visible menu immediately before each key and the actual text committed by that key.

From the repository root on a Mac:

```sh
npm ci && npm run fetch:models && npm run build:engine
QA="$(mktemp -d /tmp/voka-decision.XXXXXX)"
swiftc -O macos/Sources/VokaCore/*.swift eval/decision/replay.swift -o "$QA/replay"
"$QA/replay" < input.jsonl > "$QA/current.jsonl"
# previous.jsonl: the same replay run on the build you compare against
python3 eval/decision/compare.py key.json previous.jsonl "$QA/current.jsonl"
```

The replay uses the bundled 17M model (`--model compact-17m`, the only value). With `--resources` it loads `engine.js`, `dict.json` and the compiled model from an app bundle; without it, run `npm run fetch:models` and `npm run build:engine` first and run the replay from the repository root, and it compiles `data/lm.mlpackage` into a temporary file. If the model cannot load, the replay reports the failure on stderr and exits without predictions.

Each input line has an integer or string `id`, the text `before` the typed word (`context` also works), and the letters `typed`. Use English alphabetic words. The label file for `compare.py` is a JSON array with `id`, `want` and optionally a boolean `typo`. The replay preserves `id`, `space`, `tab` and `tabMs` and includes `typed` for the unchanged-word fallback. Labels never enter a model request. An empty or incomplete run fails comparison.

The default `--wait-ms 5000` lets the final scoring callback update the menu before the simulated key. Use `--wait-ms 0` to press the key immediately after typing, or a fixed positive value to approximate the opportunity for a suggestion to arrive. This wait is in the replay between keys. The app does not wait for a new prediction when committing. Within each action, `waitedMs` measures from the final letter to the main-thread scoring callback or the time the replay stopped waiting. It includes any earlier scoring already on the queue. `keyMs` measures the commit call and excludes that wait. Model startup is excluded. `scoring` records whether the final request finished, remained pending at the key, or was unnecessary. A finished request may leave the menu unchanged. Check `providerState` for an unavailable or paused model before comparing results. `commit`, `deleteBack` and `passThrough` retain effects beyond the single summary word.

Add `--raw` to record a completed final request's `rawScore` alongside each action. It contains the exact context and typed word sent to the scorer and the returned `decision`, including its word log probabilities or Tab choice when available. Pending requests never supply a raw score for the key being measured. Use this option with evaluation text you can retain in local files.

Rows in this format can come from any text you are licensed to use. Keep corpus text, labels and per-case output outside version control. The bundled model runs through Core ML.
