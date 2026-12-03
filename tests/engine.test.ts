import fs from 'node:fs';
import path from 'node:path';
import { beforeAll, describe, expect, it } from 'vitest';
import { LexiconIndex, RawDictPayload } from '../src/engine/lexicon';
import { VokaEngine } from '../src/engine/ranker';
import { ImeSessionController } from '../src/engine/session';

let engine: VokaEngine;

beforeAll(() => {
  const dictPath = path.join(process.cwd(), 'data/dict.json');
  const payload = JSON.parse(fs.readFileSync(dictPath, 'utf8')) as RawDictPayload;
  const lexicon = new LexiconIndex(payload);
  engine = new VokaEngine(lexicon);
});

function simulateTyping(
  session: ImeSessionController,
  sequence: string[],
  initialDoc = ''
): string {
  let doc = initialDoc;
  for (const key of sequence) {
    const res = session.handleKeyDown({ key }, doc, false);
    if (res.handled && (res.deleteBackChars || res.commitText !== undefined)) {
      if (res.deleteBackChars) {
        doc = doc.slice(0, doc.length - res.deleteBackChars);
      }
      if (res.commitText) {
        doc += res.commitText;
      }
    } else if (!res.handled && key.length === 1) {
      doc += key;
    }
  }
  return doc;
}

describe('engine', () => {
  it('offers noun plurals for correctly spelled words and repairs malformed plurals', () => {
    const session = new ImeSessionController(engine);
    const forms = [
      ['There are two ', 'person', 'people'],
      ['They have three ', 'child', 'children'],
      ['Caught several ', 'mouse', 'mice'],
      ['Brushed both ', 'tooth', 'teeth'],
      ['Meet these ', 'criterion', 'criteria'],
      ['Observed two ', 'phenomenon', 'phenomena'],
      ['Bought two ', 'knife', 'knives'],
      ['I have two ', 'book', 'books'],
    ];
    for (const [before, typed, suggested] of forms) {
      expect(simulateTyping(session, [...typed, ' '], before)).toBe(before + typed + ' ');
      expect(simulateTyping(session, [...typed, 'Tab'], before)).toBe(before + suggested + ' ');
    }
    expect(simulateTyping(session, [...'sandwichs '], 'Packed two ')).toBe('Packed two sandwiches ');
    expect(simulateTyping(session, [...'prsn '], 'There are many ')).toBe('There are many people ');

    // A singular noun can modify the next noun. Committed text stays as typed.
    expect(simulateTyping(session, [...'zmbie '], 'Killed many ')).toBe('Killed many zombie ');
    expect(simulateTyping(session, [...'zmbie in '], 'Killed many ')).toBe('Killed many zombie in ');
    expect(simulateTyping(session, [...'zmbie movies '], 'Watched many ')).toBe('Watched many zombie movies ');
    expect(simulateTyping(session, [...'book shelves '], 'I have two ')).toBe('I have two book shelves ');

    // Plural nouns are not pluralised again.
    expect(simulateTyping(session, [...'people '], 'There are many ')).toBe(
      'There are many people '
    );
    expect(engine.query('person', 'There are two ').candidates.map((c) => c.rawWord)).not.toContain(
      'persons'
    );

    // Zero-plural and mass nouns never get an -s.
    expect(simulateTyping(session, [...'sheep '], 'Saw many ')).toBe('Saw many sheep ');
    expect(simulateTyping(session, [...'aircraft '], 'Built three ')).toBe('Built three aircraft ');
    expect(simulateTyping(session, [...'information '], 'Found many ')).toBe(
      'Found many information '
    );
    expect(simulateTyping(session, [...'equipment '], 'Bought several ')).toBe(
      'Bought several equipment '
    );
    expect(simulateTyping(session, [...'furniture '], 'Moved many ')).toBe('Moved many furniture ');

    // An adjective before the noun is not a noun.
    expect(simulateTyping(session, [...'good '], 'There are many ')).toBe('There are many good ');
    expect(simulateTyping(session, [...'open '], 'Left two ')).toBe('Left two open ');
  });

  it('offers context-appropriate verb forms as explicit choices', () => {
    const session = new ImeSessionController(engine);
    const forms = [
      ['Yesterday she ', 'sing', 'sang'],
      ['She has ', 'sing', 'sung'],
      ['Yesterday I ', 'write', 'wrote'],
      ['I have ', 'write', 'written'],
      ['Yesterday we ', 'choose', 'chose'],
      ['We have ', 'choose', 'chosen'],
      ['He has ', 'forbid', 'forbidden'],
      ['The lake has ', 'freeze', 'frozen'],
      ['Yesterday it ', 'freeze', 'froze'],
      ['Yesterday she ', 'lead', 'led'],
      ['Yesterday it ', 'occur', 'occurred'],
      ['Yesterday he ', 'refer', 'referred'],
      ['She has ', 'achieve', 'achieved'],
      ['Yesterday they ', 'panic', 'panicked'],
      ['She sang a song and ', 'leave', 'left'],
      ['He ', 'go', 'goes'],
    ];
    for (const [before, typed, suggested] of forms) {
      expect(simulateTyping(session, [...typed, ' '], before)).toBe(before + typed + ' ');
      expect(simulateTyping(session, [...typed, 'Tab'], before)).toBe(before + suggested + ' ');
    }
  });

  it('finds the intended word from a spelling by sound', () => {
    expect(engine.query('zmbie').candidates[0].word).toBe('zombie');
    expect(engine.query('komfort').candidates[0].word).toBe('comfort');
    expect(engine.query('hangri').candidates[0].word).toBe('hungry');

    const cases: [string, string][] = [
      ['katastrofi', 'catastrophe'],
      ['igzajereit', 'exaggerate'],
      ['skeduel', 'schedule'],
    ];
    for (const [q, expected] of cases) {
      expect(engine.query(q).candidates[0].word, `query "${q}"`).toBe(expected);
    }
  });

  it('never replaces a real word, and lets the context order the suggestions behind it', () => {
    // `resit` is a real word (to sit an exam again), and real words are never replaced on Space.
    // After a noun-phrase opener it stays first and context only orders the suggestions behind it
    // (`receipt` must be among them); after a modal the verb reading `resist` is certain enough to lead.
    const keep = engine.query('resit', 'Please keep the ');
    expect(keep.candidates[0].word).toBe('resit');
    expect(keep.candidates.slice(1, 4).map((c) => c.word)).toContain('receipt');
    expect(engine.query('resit', 'She cannot ').candidates[0].word).toBe('resist');
  });

  it('leaves correct sentences as typed', () => {
    const session = new ImeSessionController(engine);
    expect(simulateTyping(session, [...'I like to visit japan in april '])).toBe(
      'I like to visit Japan in April '
    );
    expect(simulateTyping(session, [...'Yesterday I saw you go '])).toBe(
      'Yesterday I saw you go '
    );
    expect(simulateTyping(session, [...'Did he really go '])).toBe('Did he really go ');
  });
});
