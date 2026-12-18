import { maxReadingDecisions, type Cast, type ReadingChoice } from "./convex/director";
import type { Span } from "./convex/synthesis";
import { compileReadings, form, phonetic, wordPattern, type Reading } from "./personal/readings";
import type { Score } from "./personal/series";

export type Turn = Span & { roleId: string };
type Option = ReadingChoice & { turns: number[] };
type Range = { start: number; end: number; spoken: string; choice: number };
const identity = (role: string, word: string) => JSON.stringify([role, word]);

// These are pronunciation candidates, never free-form rewrites. Restrict each
// word separately. Only allow a short sequence of spoken syllables.
function pronounceable(name: string, spoken: string) {
  if (!form.safeParse(name).success || !phonetic.safeParse(spoken).success || spoken === name) return false;
  const words = name.split(" "), sounds = spoken.split(" ");
  return words.length === sounds.length && words.length <= 4 && words.every((word, i) => {
    const sound = sounds[i];
    return /^\p{L}[\p{L}\p{M}’'·‑-]*$/u.test(word) && /^[ˈˌ]?\p{L}[\p{L}\p{M}’'·ˈˌ‑-]*$/u.test(sound) &&
      sound.length <= 3 * word.length + 3;
  });
}

// Index a private guide once. Scope, occurrence and character matching use
// the very same source offsets as the editor and never the respelled text.
export function draftGuide({ rules, dictionaries }: Pick<Score, "rules" | "dictionaries">) {
  const eligible = (r: Reading) => !dictionaries.length && r.mode === "suggest" && r.scope === "book" &&
    !r.roleId && !r.alternative && pronounceable(r.form, r.spoken);
  return {
    fixed: compileReadings(rules.filter(r => r.mode === "keep" || r.mode === "say"), true),
    watch: compileReadings(rules.filter(r => r.mode === "check" || (r.mode === "suggest" && !eligible(r))), true),
    hints: compileReadings(rules.filter(eligible), true),
  };
}
type Draft = { guide: ReturnType<typeof draftGuide>; printed: Turn[]; offset: number };

export function planReadings(turns: readonly Turn[], cast: Pick<Cast, "pronunciations" | "readings">, draft?: Draft) {
  const printed = draft?.printed ?? turns;
  const offset = draft?.offset ?? 0;
  const fixed = draft?.guide.fixed(printed, offset);
  const watch = draft?.guide.watch(printed, offset);
  const hints = draft ? draft.guide.hints(printed, offset) : compileReadings(
    cast.pronunciations.filter(p => pronounceable(p.name, p.reading)).map(({ name, reading }) =>
      ({ form: name, spoken: reading, mode: "suggest", scope: "book", basis: "inferred" })), true,
  )(printed, offset);
  const heard = new Map<string, ReadingChoice>();
  const locked = compileReadings((cast.readings ?? []).map(item => {
    const { name, spoken, roleId } = item;
    const key = identity(roleId, name);
    if (!form.safeParse(name).success || (name !== spoken && !pronounceable(name, spoken)) || heard.has(key))
      throw new Error("Invalid saved pronunciation");
    heard.set(key, item);
    return { form: name, spoken, roleId, mode: "keep", scope: "book", basis: "audition" };
  }), true)(printed, offset);
  const options: Option[] = [];
  const watchlist: { turn: number; name: string; occurrence?: number }[] = [];
  const occurrences = turns.map(({ roleId, text, voiceId }, i) => {
    // An older unreviewed recording can lack attribution for a shared
    // voice. Keep its original words and never save an empty speaker ID.
    if (!roleId && !draft) return [];
    if (fixed && (fixed[i]?.text !== text || fixed[i].roleId !== roleId || fixed[i].voiceId !== voiceId))
      throw new Error("The prepared reading does not match this turn");
    const ranges: Range[] = [];
    const overlaps = (start: number, end: number) => ranges.some(r => start < r.end && end > r.start);
    // Explicit readings and ambiguous occurrences take priority over
    // automated choices, including when a short name sits inside a longer one.
    for (const { rule, start } of fixed?.[i].matches ?? []) {
      const spoken = rule.mode === "say" ? rule.spoken : rule.form;
      ranges.push({ start, end: start + rule.form.length, spoken, choice: 0 });
    }
    for (const { rule, start } of watch?.[i].matches ?? []) {
      const end = start + rule.form.length;
      if (overlaps(start, end)) continue;
      ranges.push({ start, end, spoken: rule.form, choice: 0 });
      if (watchlist.length < 24) {
        const matches = [...printed[i].text.matchAll(wordPattern(rule.form))];
        const occurrence = matches.findIndex(m => m.index === start) + 1;
        watchlist.push({ turn: i + 1, name: rule.form, ...(matches.length > 1 && occurrence && { occurrence }) });
      }
    }
    for (const { rule, start } of locked[i].matches) {
      const end = start + rule.form.length;
      if (!overlaps(start, end)) ranges.push({ start, end, spoken: rule.spoken, choice: 0 });
    }
    for (const { rule, start } of hints[i].matches) {
      const name = rule.form, end = start + name.length;
      if (overlaps(start, end) || heard.has(identity(roleId, name))) continue;
      let index = options.findIndex(o => o.name === name && o.roleId === roleId);
      if (index < 0) {
        if (heard.size + options.length >= maxReadingDecisions) continue;
        if (options.length === 24) {
          // The panel still hears the printed term. If this take passes,
          // don't offer a different reading next time the speaker uses it.
          heard.set(identity(roleId, name), { roleId, name, spoken: name });
          continue;
        }
        index = options.push({ name, spoken: rule.spoken, roleId, turns: [] }) - 1;
      }
      if (!options[index].turns.includes(i + 1)) options[index].turns.push(i + 1);
      ranges.push({ start, end, spoken: rule.spoken, choice: index + 1 });
    }
    return ranges.sort((a, b) => a.start - b.start);
  });
  const script = (choices: readonly number[] = []) => turns.map((turn, i) => {
    let prefix = "", cursor = 0;
    for (const r of occurrences[i]) {
      if (r.choice && !choices.includes(r.choice)) continue;
      prefix += printed[i].text.slice(cursor, r.start) + r.spoken;
      cursor = r.end;
    }
    return cursor ? { ...turn, text: prefix + printed[i].text.slice(cursor) } : turn;
  });
  function accept(choices: readonly number[]) {
    const decisions = new Map(heard);
    for (const [i, { roleId, name, spoken }] of options.entries()) {
      decisions.set(identity(roleId, name), { roleId, name, spoken: choices.includes(i + 1) ? spoken : name });
    }
    return [...decisions.values()];
  }
  return { options, watchlist, script, accept };
}

export type ReadingPlan = ReturnType<typeof planReadings>;
