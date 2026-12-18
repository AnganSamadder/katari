import type { Transcript } from "./book";
import type { Reading } from "./readings";

const words = (s: string) => s.match(/[\p{L}][\p{M}\p{L}]*(?:[-’'][\p{L}\p{M}]+)*/gu) ?? [];

// Hints only. A shared stem never implies an identical pronunciation, and a
// one-letter neighbor can be an entirely different person.
export function vocabulary(book: Transcript) {
  const entries = new Map<string, { uses: number; first: number }>();
  for (const [i, line] of book.texts.entries()) {
    for (const token of words(line)) {
      if (token.length > 64) continue;
      const info = entries.get(token) ?? { uses: 0, first: book.offset + i + 1 };
      info.uses++;
      entries.set(token, info);
    }
  }
  const families = new Map<string, Set<string>>();
  if (book.language === "en")
    for (const token of entries.keys()) {
      const stem = token.replace(/(?:[’']s|s)$/u, "");
      if (stem === token || stem.length < 3 || !entries.has(stem)) continue;
      const family = families.get(stem) ?? new Set([stem]);
      family.add(token);
      families.set(stem, family);
      families.set(token, family);
    }
  return {
    context(lines: string[], rules: Reading[]) {
      const input = lines.join("\n");
      const groups = new Set<Set<string>>();
      for (const token of new Set(words(input))) {
        const family = families.get(token);
        if (family) groups.add(family);
      }
      return {
        related: [...groups].slice(0, 32).map((f) => [...f]),
        priorReadings: rules
          .filter((r) => !r.at && input.includes(r.form))
          .slice(0, 96)
          .map(({ form, spoken, mode, roleId, meaning }) => ({ form, spoken, mode, roleId, meaning })),
      };
    },
    similar(names: string[]) {
      const known = new Set(names);
      const common = [...known].filter((name) => name.length >= 5 && (entries.get(name)?.uses ?? 0) >= 3);
      const candidates = [];
      for (const [form, { uses, first }] of entries) {
        if (uses !== 1 || known.has(form) || form.length < 5 || !/^\p{Lu}/u.test(form)) continue;
        const similar = common.find((name) => {
          if (form[0] !== name[0] || form.length !== name.length) return false;
          let differences = 0;
          for (let n = 0; n < form.length; n++) if (form[n] !== name[n] && ++differences > 1) return false;
          return differences === 1;
        });
        if (similar) candidates.push({ form, similar, at: first });
        if (candidates.length >= 48) break;
      }
      return candidates;
    },
  };
}
