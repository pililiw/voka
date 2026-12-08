import type { VokaEngine } from './ranker';
import { applyLm } from './rerank';
import { MAX_CANDIDATES, type EngineQueryResult } from './types';

export interface DecisionOptions {
  typed: string;
  spaceDefault: string;
  tabDefault?: string;
  /** Words scored by the existing fitted correction rule, including the typed word. */
  scoreWords?: string[];
  candidates: {
    word: string;
    score?: number;
    mayCorrect: boolean;
    mayComplete: boolean;
    mayCorrectInContext?: boolean;
    maySuggest?: boolean;
  }[];
}

export interface WordDecision {
  typed: string;
  spaceChoice?: string;
  tabChoice?: string;
  contextConfidence?: number;
  /** Only a scorer calibrated to the bundled correction rule should use this field. */
  wordLogProbs?: Record<string, number>;
}

export function decisionOptions(result: EngineQueryResult, scoreWords: string[] | null): DecisionOptions | null {
  const { rawQuery: typed, candidates: menu, pool = [], completions = [] } = result;
  const { contextualSpaceWords = [], contextualTabWords = [] } = result;
  if (!menu.length || (!scoreWords && !completions.length && !contextualTabWords.length && pool.length <= 1)) return null;
  const prefix = typed.toLowerCase();
  const choices = new Map<string, (typeof menu)[number]>();
  for (const c of [...menu, ...pool, ...completions]) {
    if (!choices.has(c.word)) choices.set(c.word, c);
    if (choices.size >= 24) break;
  }
  return {
    typed, spaceDefault: menu[0].word, tabDefault: menu[result.bestLongerCompletionIndex]?.word,
    scoreWords: scoreWords ?? undefined,
    candidates: [...choices.values()].map((c) => ({
      word: c.word, score: c.score,
      mayCorrect: !result.preserveTyped && !!scoreWords &&
        (c.word === typed || (!c.isCompletion && c.channel !== 'literal' && c.channel !== 'split')),
      mayCorrectInContext: contextualSpaceWords.includes(c.rawWord) || undefined,
      maySuggest: contextualTabWords.includes(c.rawWord) || (c.word !== typed && c.channel !== 'literal') || undefined,
      mayComplete: completions.length > 0 && c.word.length > typed.length && c.rawWord.startsWith(prefix),
    })),
  };
}

export function applyDecision(engine: VokaEngine, base: EngineQueryResult, request: DecisionOptions,
                              answer: WordDecision): EngineQueryResult {
  let result = base;
  if (answer.typed !== base.rawQuery) return result;
  const confidence = answer.contextConfidence;
  const choice = request.candidates.find((c) => c.word === answer.spaceChoice &&
    ((!base.preserveTyped && c.mayCorrect) ||
      (c.mayCorrectInContext && typeof confidence === 'number' && confidence >= 0.85 && confidence <= 1)));
  const findCandidate = (word?: string) =>
    word
      ? base.candidates.find((c) => c.word === word) ??
        base.pool?.find((c) => c.word === word) ??
        base.completions?.find((c) => c.word === word)
      : undefined;
  const picked = findCandidate(choice?.word);
  if (picked) {
    const literal = base.candidates.find((c) => c.word === base.rawQuery);
    const remaining = base.candidates.filter((c) => c !== picked && c !== literal);
    const candidates = [picked, ...(literal && picked !== literal ? [literal] : []), ...remaining].slice(0, MAX_CANDIDATES);
    result = { ...base, candidates, bestLongerCompletionIndex: candidates.findIndex((c) => c.word !== base.rawQuery) };
  } else if (answer.wordLogProbs && request.scoreWords?.every((w) =>
    Object.prototype.hasOwnProperty.call(answer.wordLogProbs, w) && Number.isFinite(answer.wordLogProbs![w]))) {
    result = applyLm(engine, base, base.rawQuery, answer.wordLogProbs);
  }
  if (!request.candidates.some((c) => (c.mayComplete || c.maySuggest) && c.word === answer.tabChoice)) return result;
  const extra = result.candidates.find((c) => c.word === answer.tabChoice) ?? findCandidate(answer.tabChoice);
  if (!extra) return result;
  if (result.candidates[0] === extra) return { ...result, bestLongerCompletionIndex: 0 };

  const candidates = result.candidates.filter((c) => c.word !== extra.word);
  // Show the Tab recommendation beside the typed token. If Space already corrects the token,
  // leave its second slot available for the original spelling.
  const index = candidates[0].word !== base.rawQuery && candidates[1]?.word === base.rawQuery ? 2 : 1;
  candidates.splice(index, 0, extra);
  return { ...result, candidates: candidates.slice(0, MAX_CANDIDATES), bestLongerCompletionIndex: index };
}
