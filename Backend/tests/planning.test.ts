import { expect, test } from "vitest";
import { plan, scripts, type Candidate, type Selection } from "../convex/planning";
import type { Id } from "../convex/_generated/dataModel";
const selection = (text: string): Selection => ({
  work: "1".repeat(64), language: "en", model: "gpt-6.3-astra",
  passages: [...text].map(hash => ({ hash, count: 10 })), chapters: [0],
});
function candidate(text: string, id = "a", narrator = "voice"): Candidate {
  return {
    id: id as Id<"books">, narrator,
    cast: { roles: [{ roleId: "narrator", aliases: [], description: "narrator", voiceId: narrator }], pronunciations: [] },
    parts: [{ id: id as Id<"parts">, hashes: [...text], cuts: [...text].map(() => true), contextual: [...text].map(() => false) }],
  };
}
test("one insertion only charges for the inserted spoken passage", () => {
  const result = plan(selection("abcXde"), [candidate("abcde")]);
  expect(result.credits).toBe(10);
  expect(result.reused).toBe(5);
  expect(result.scenes.map(s => [s.first, s.count, s.source?.from])).toEqual([[0,3,0],[3,1,undefined],[4,2,3]]);
});
test("unsafe edits extend to the next safe boundary and changed attributions invalidate dialogue", () => {
  const old = candidate("abcdefg");
  old.parts[0].cuts[2] = false;
  old.parts[0].contextual[4] = true;
  expect(plan(selection("aXcYefg"), [old]).credits).toBe(40);
  expect(plan(selection("abcdefg"), [old]).credits).toBe(0);
});
test("a preview and later chapter can both contribute if their cast is compatible", () => {
  expect(plan(selection("abcdef"), [candidate("abc"),candidate("def","b")]).credits).toBe(0);
  expect(plan(selection("abcdef"), [candidate("abc"),candidate("def","b","other")]).credits).toBe(30);
  expect(plan({...selection("abc"), narrator:"other"}, [candidate("abc")]).credits).toBe(30);
});
test("separate masters never get mixed and a private cast cannot leak across readers", () => {
  const a = candidate("abc"), b = candidate("def","b");
  a.parent = a.id; b.parent = b.id;
  const result = plan(selection("abcdef"), [a,b]);
  expect(result.credits).toBe(30);
  expect(result.parent).toBe(a.id);
});
test("split new scenes at chapters, 32 passages and natural text limits", () => {
  const request = selection("a".repeat(60));
  request.passages[5].count = 1500;
  request.chapters = [0,8];
  expect(plan(request, []).scenes.map(s => s.first)).toEqual([0,5,6,8,40]);
});

test("a newly introduced chapter stop never lands in the middle of a reused clip", () => {
  const request = { ...selection("abcd"), chapters: [0,2] };
  const old = candidate("abcd");
  expect(plan(request, [old]).scenes.map(s => [s.first, s.count])).toEqual([[0,2],[2,2]]);
  old.parts[0].cuts[2] = false;
  const revised = plan(request, [old]);
  expect(revised.reused).toBe(2);
  expect(revised.scenes.map(s => [s.first, s.count, !!s.source])).toEqual([
    [0,1,true],[1,1,false],[2,1,false],[3,1,true],
  ]);
});

test("long opening paragraphs cannot crowd the final chapters out of casting", () => {
  const texts = Array.from({ length: 200 }, (_, i) => "Passage " + i + " " + "船".repeat(1000));
  const book = { ...selection("a".repeat(texts.length)), texts, token: "t", request: "r",
    approved: true as const, maxCredits: 300000 };
  const samples = scripts(book, plan(book, []).scenes, true)[0].audition!.samples;
  expect(samples[0]).toMatch(/^Passage 0 /);
  expect(samples.some(t => /^Passage 10\d /.test(t))).toBe(true);
  expect(samples.at(-1)).toMatch(/^Passage 199 /);
  expect([...samples.join("")].length).toBeLessThanOrEqual(9600);
});
