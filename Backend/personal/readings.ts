import { z } from "zod";
import { castSchema, voice } from "../convex/director";
import type { Span } from "../convex/synthesis";

export const roleId = castSchema.shape.roles.element.shape.roleId;
export const form = z
  .string()
  .min(1)
  .max(64)
  .regex(/^[\p{L}\p{N}][\p{L}\p{M}\p{N} ’'·.‑-]*$/u)
  .refine((v) => v.trim() === v && v.split(" ").length <= 6);
export const phonetic = z
  .string()
  .min(1)
  .max(96)
  .regex(/^[\p{L}\p{M}\p{N} ’'·.ˈˌ‑-]+$/u)
  .refine((v) => v.trim() === v && /\p{L}/u.test(v) && v.split(" ").length <= 10);
export const meaning = z
  .string()
  .min(1)
  .max(100)
  .regex(/^[^\[\]<>\p{Cc}\p{Cf}]+$/u);
export const reading = z
  .strictObject({
    form,
    spoken: phonetic,
    alternative: phonetic.optional(),
    meaning: meaning.optional(),
    scope: z.enum(["series", "book", "once"]),
    at: z.int().positive().optional(),
    occurrence: z.int().positive().optional(),
    roleId: roleId.optional(),
    voiceId: voice.shape.voiceId.optional(),
    mode: z.enum(["suggest", "say", "keep", "check"]),
    basis: z.enum(["reader", "audition", "recast", "source", "inferred", "book"]),
    source: z
      .url({ protocol: /^https$/ })
      .max(1024)
      .optional(),
    reference: z.int().positive().optional(),
  })
  .refine(
    (r) =>
      (r.scope === "once") === !!r.at &&
      (!r.occurrence || !!r.at) &&
      (!r.voiceId || !!r.roleId) &&
      (r.basis !== "source" || !!r.source),
  );
export type Reading = z.infer<typeof reading>;
type Change = { start: number; end: number; spokenStart: number; spokenEnd: number };

export function readingKey(r: Reading) {
  return JSON.stringify([r.form, r.scope, r.at, r.occurrence, r.roleId, r.voiceId]);
}
export function overlay(base: Reading[], additions: Reading[]) {
  const merged = new Map(base.map((r) => [readingKey(r), r]));
  for (const entry of additions) merged.set(readingKey(entry), entry);
  return Array.from(merged.values());
}

// Katakana words and kanji compounds can be followed immediately by a
// particle. Keep the full compound intact, including prolonged vowel marks.
const scriptBreak = String.raw`(?:(?<=[\p{Script=Han}\p{Script=Katakana}ー])(?=\p{Script=Hiragana})|(?<=\p{Script=Hiragana})(?=[\p{Script=Han}\p{Script=Katakana}]))`;
const left = "(?:(?<![\\p{L}\\p{M}\\p{N}_])|" + scriptBreak + ")";
const right = "(?:(?![\\p{L}\\p{M}\\p{N}_])|" + scriptBreak + ")";
const starts = new RegExp(left + "[\\p{L}\\p{N}]", "gu");
const ends = new RegExp(right, "uy");
function boundary(text: string, i: number) {
  ends.lastIndex = i;
  return ends.test(text);
}

// Passage-wide references count across speakers. Voice-specific readings
// count only that speaker's mentions, even when several roles share a voice.
export function speakerMention(
  parts: { text: string; roleId: string }[],
  name: string,
  ordinal: number,
  speaker?: string,
) {
  const counts = new Map<string, number>();
  let global = 0;
  for (const { text, roleId } of parts) {
    for (const { index } of text.matchAll(starts)) {
      if (!text.startsWith(name, index) || !boundary(text, index + name.length)) continue;
      const occurrence = (counts.get(roleId) ?? 0) + 1;
      global++;
      if (speaker ? roleId === speaker && occurrence === ordinal : global === ordinal)
        return { roleId, occurrence, global };
      counts.set(roleId, occurrence);
    }
  }
}

// Iterate original Unicode word starts once. Never feed generated letters back
// into the matcher. Offsets in the returned map are UTF-16, like EPUB anchors.
export function compileReadings(rules: Reading[], inspect = false) {
  const lookup = new Map<string, Reading[]>();
  function rank(r: Reading) {
    return (
      // A recast's inactive name check outranks general book hints in the
      // guide. Confirmed readings still control actual speech.
      (r.mode === "say" || r.mode === "keep" ? 128 : r.mode === "check" && r.at ? 100 : 0) +
      (r.mode === "check" && r.voiceId && !r.at ? 32 : 0) +
      (r.scope === "once" ? 64 : r.scope === "book" ? 8 : 0) +
      (r.occurrence ? 16 : 0) +
      (r.roleId ? 2 : 0) +
      (r.voiceId ? 1 : 0)
    );
  }
  for (const rule of overlay([], rules)) {
    if (!inspect && (rule.mode === "suggest" || rule.mode === "check")) continue;
    const first = rule.form[0];
    if (!lookup.has(first)) lookup.set(first, []);
    lookup.get(first)!.push(rule);
  }
  for (const list of lookup.values()) list.sort((a, b) => rank(b) - rank(a) || b.form.length - a.form.length);

  return function apply<T extends Span & { roleId?: string }>(spans: readonly T[], offset: number) {
    const counts = new Map<Reading, number>();
    let last = -1;
    return spans.map((span) => {
      const at = offset + span.passageIndex + 1;
      if (at !== last) counts.clear();
      last = at;
      const changes: Change[] = [];
      const matches: { rule: Reading; start: number }[] = [];
      const { text } = span;
      let out = "",
        cursor = 0;
      for (const { index: start } of text.matchAll(starts)) {
        let winner: Reading | undefined;
        // Count all applicable occurrence rules, including the ones which
        // lost at this position. Their offsets refer to the original line.
        for (const r of lookup.get(text[start]) ?? []) {
          if (
            (r.at && at !== r.at) ||
            (r.roleId && span.roleId !== r.roleId) ||
            (r.voiceId && span.voiceId !== r.voiceId) ||
            !text.startsWith(r.form, start)
          )
            continue;
          const end = start + r.form.length;
          if (!boundary(text, end)) continue;
          if (r.occurrence) {
            const n = (counts.get(r) ?? 0) + 1;
            counts.set(r, n);
            if (n !== r.occurrence) continue;
          }
          winner ??= r;
        }
        if (start < cursor || !winner) continue;
        if (inspect) matches.push({ rule: winner, start });
        out += text.slice(cursor, start);
        const spokenStart = out.length,
          end = start + winner.form.length;
        out += winner.mode === "say" ? winner.spoken : winner.form;
        if (winner.mode === "say") changes.push({ start, end, spokenStart, spokenEnd: out.length });
        cursor = end;
      }
      return { ...span, text: out + text.slice(cursor), changes, matches };
    });
  };
}

export function wordPattern(name: string) {
  const token = name.replace(/[.*+?^$|[\]{}()\\]/g, "\\$&");
  return new RegExp(left + token + right, "gu");
}
