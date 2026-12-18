import { describe, expect, it } from "vitest";
import { matchPassages, reusableRanges } from "../convex/matching";

// Enumerate actual alignments independently of the production algorithm.
function exhaustive(source: string[], target: string[]) {
  const path = new Array<number | null>(target.length).fill(null);
  let fixed = path.slice();
  let best = 0;
  function visit(i: number, j: number, size: number) {
    if (size > best) {
      best = size;
      fixed = path.slice();
    } else if (size === best) {
      for (let k = 0; k < target.length; k++) {
        if (fixed[k] !== path[k]) fixed[k] = null;
      }
    }
    for (let a = i; a < source.length; a++) {
      for (let b = j; b < target.length; b++) {
        if (source[a] !== target[b]) continue;
        path[b] = a;
        visit(a + 1, b + 1, size + 1);
        path[b] = null;
      }
    }
  }
  visit(0, 0, 0);
  return fixed;
}

describe("matchPassages", () => {
  it("agrees with every longest alignment on all 3,969 binary pairs up to length five", () => {
    const sequences = Array.from({ length: 63 }, (_, i) => (i + 1).toString(2).slice(1).split(""));
    for (const source of sequences) {
      for (const target of sequences) {
        expect(matchPassages(source, target), `${source} → ${target}`).toEqual(exhaustive(source, target));
      }
    }
  });

  it("uses order to distinguish repeated turns and preserves punctuation and readings", () => {
    const source = ["Wait.", "A", "Wait.", "B", "Wait.", "あさ"];
    const target = ["Wait?", "A", "Wait.", "B", "Wait.", "あした"];
    expect(matchPassages(source, target)).toEqual([null, 1, 2, 3, 4, null]);
  });

  it("holds both sides of a tied move, even if each passage is unique", () => {
    expect(matchPassages(["start", "A", "B", "end"], ["start", "B", "A", "end"]))
      .toEqual([0, null, null, 3]);
  });

  it("never assigns an arbitrary occurrence after inserting or removing a repeat", () => {
    const before = ["start", "Wait.", "Wait.", "end"];
    const after = ["start", "Wait.", "end"];
    expect(matchPassages(before, after)).toEqual([0, null, 3]);
    expect(matchPassages(after, before)).toEqual([0, null, null, 2]);
    expect(matchPassages(before, before.slice())).toEqual([0, 1, 2, 3]);
  });

  it("handles long repeated streams and distinguishes insertions from substitutions", () => {
    const source = Array<string>(199_999).fill("repeat");
    source[80_000] = "old";
    const target = source.slice();
    target.splice(40_000, 0, "new");
    const inserted = matchPassages(source, target);
    expect(inserted.every((s, i) => s === (i < 40_000 ? i : i === 40_000 ? null : i - 1))).toBe(true);
    source.splice(40_000, 0, "other");
    const replaced = matchPassages(source, target);
    expect(replaced.every((s, i) => s === (i === 40_000 ? null : i))).toBe(true);
  });

  it.each([7, 200_000])("keeps distant edits local across 200,000 passages with a period of %i", (period) => {
    const source = Array.from({ length: 200_000 }, (_, i) => String(i % period));
    source[175_000] = "removed";
    const target = source.slice();
    target.splice(175_000, 1);
    target.splice(7, 0, "intro");
    const mapping = matchPassages(source, target);
    expect(mapping.every((s, j) => s === (j === 7 ? null : j > 7 && j <= 175_000 ? j - 1 : j))).toBe(true);
  });

  it("retains only provable anchors when a dense reorder exceeds the pair budget", () => {
    const a = Array<string>(5_000).fill("A");
    const b = Array<string>(5_000).fill("B");
    const source = ["start", ...a, "middle", ...b, "end"];
    const target = ["start", ...b, "middle", ...a, "end"];
    const mapping = matchPassages(source, target);
    expect(mapping[0]).toBe(0);
    expect(mapping.at(-1)).toBe(source.length - 1);
    expect(mapping.slice(1, -1).every((i) => i === null)).toBe(true);
  });
});

describe("reusableRanges", () => {
  it("retains complete takes while trimming both sides of an unsafe replacement", () => {
    const mapping = [0, 1, 2, null, 4, 5, 6];
    const cuts = [true, false, true, false, false, true, false, true];
    expect(reusableRanges(mapping, cuts)).toEqual([0, 1, null, null, null, 5, 6]);
    expect(mapping).toEqual([0, 1, 2, null, 4, 5, 6]);
  });

  it("requires contiguous source and target passages between cuts", () => {
    const cuts = [true, false, false, true];
    expect(reusableRanges([0, 1, 2], cuts)).toEqual([0, 1, 2]);
    expect(reusableRanges([0, null, 1, 2], cuts)).toEqual([null, null, null, null]);
    expect(reusableRanges([0, 2], cuts)).toEqual([null, null]);
  });
});
