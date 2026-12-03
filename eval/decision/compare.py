"""Compare native replays, joining by case ID. Labels stay outside the app."""
import argparse
import json
from pathlib import Path


def by_id(rows):
    result = {}
    for row in rows:
        if row["id"] in result:
            raise ValueError(f"Duplicate case ID {row['id']}")
        result[row["id"]] = row
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("key", type=Path, help="JSON array of id, want and optionally typo")
    parser.add_argument("previous", type=Path, help="baseline JSONL with id, typed, tab and space")
    parser.add_argument("current", type=Path, help="release JSONL from replay.swift")
    args = parser.parse_args()
    key = by_id(json.loads(args.key.read_text()))
    previous, current = [by_id(json.loads(line) for line in path.read_text().splitlines())
                         for path in (args.previous, args.current)]
    if key.keys() != previous.keys() or key.keys() != current.keys() or not key:
        raise ValueError("Need one prediction per labeled case from both versions")

    for name, ids in [("all", list(key)), ("misspelled", [i for i in key if key[i].get("typo")]),
                      ("correct input", [i for i in key if key[i].get("typo") is False])]:
        if not ids or (name != "all" and len(ids) == len(key)):
            continue
        for action in ("tab", "space"):
            prior_hits = new_hits = gains = losses = changes = 0
            for i in ids:
                prior = (previous[i].get(action) or previous[i]["typed"]).casefold()
                word = current[i][action].casefold()
                target = key[i]["want"].casefold()
                prior_hits += prior == target
                new_hits += word == target
                gains += prior != target and word == target
                losses += prior == target and word != target
                changes += prior != word
            print(f"{name} {action}: {prior_hits}/{len(ids)} -> {new_hits}/{len(ids)}, "
                  f"gained {gains}, lost {losses}, changed output {changes}")


if __name__ == "__main__":
    main()
