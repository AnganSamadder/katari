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
test("an overlapping preview never hides the complete take, even with no interior cuts", () => {
  const original = candidate("abc", "book");
  original.parts[0].cuts = [true, false, false];
  const result = plan(selection("abcd"), [candidate("a", "preview"), candidate("d", "end"), original]);
  expect(result.credits).toBe(0);
  expect(result.scenes.map(s => [s.source?.id, s.count])).toEqual([["book", 3], ["end", 1]]);
});

test("the chosen edit preserves a longer intact take over a shorter overlapping replacement", () => {
  const a = candidate("abc", "earlier"), b = candidate("cd", "later");
  a.parts[0].cuts = [true, false, false];
  b.parts[0].cuts = [true, false];
  const result = plan(selection("abcd"), [b, a]);
  expect(result.credits).toBe(10);
  expect(result.scenes[0]).toMatchObject({ count: 3, source: { id: "earlier" } });
});
test("separate masters never get mixed and a private cast cannot leak across readers", () => {
  const a = candidate("abc"), b = candidate("def","b");
  a.parent = a.id; b.parent = b.id;
  const result = plan(selection("abcdef"), [a,b]);
  expect(result.credits).toBe(30);
  expect(result.parent).toBe(a.id);
});
test("switching masters preserves compatible privately paid passages", () => {
  const mixed = candidate("a", "older"), newer = candidate("ab", "newer");
  mixed.parent = mixed.id;
  mixed.parts.push({ ...candidate("c", "paid").parts[0], licensed: false });
  newer.parent = newer.id;
  const result = plan(selection("abc"), [mixed, newer]);
  expect(result.parent).toBe(newer.id);
  expect(result.credits).toBe(0);
  expect(result.scenes.map(s => s.source?.id)).toEqual(["newer", "paid"]);
});

test("equal overlapping takes stay available for a later compatible match in any order", () => {
  const left = candidate("ab", "left"), right = candidate("bc", "right"), end = candidate("c", "catalog");
  left.parts[0].cuts = right.parts[0].cuts = [true, false];
  end.parent = end.id;
  for (const history of [[right, left, end], [left, right, end], [end, right, left]]) {
    const result = plan(selection("abc"), history);
    expect(result.credits).toBe(0);
    expect(result.scenes.map(s => s.source?.id)).toEqual(["left", "catalog"]);
  }
});

test("a matching early chapter retains the character and reading introduced later", () => {
  const later = candidate("d", "later");
  later.cast.roles.push({ roleId: "mira", voiceId: "m", description: "Traveler", aliases: ["ミラ"] });
  later.cast.pronunciations.push({ name: "Mira", reading: "MEER-ah" });
  const result = plan(selection("abZ"), [later, candidate("ab", "earlier")]);
  expect(result.credits).toBe(10);
  expect(result.cast).toEqual(later.cast);
});

test("only the reader's mixed production can carry a cast into a disjoint chapter", () => {
  const mixed = candidate("a", "master");
  mixed.parent = mixed.id;
  expect(plan(selection("xyz"), [mixed]).cast).toBeUndefined();
  mixed.parts.push({ ...candidate("b", "addition").parts[0], licensed: false });
  const next = plan(selection("xyz"), [mixed]);
  expect(next.cast).toEqual(mixed.cast);
  expect(next.parent).toBeUndefined();
  expect(next.credits).toBe(30);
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

test("a licensed passage cannot displace a compatible personal cast on a partial match", () => {
  const mixed = candidate("a", "mixed"), master = candidate("x", "catalog");
  mixed.parent = master.parent = master.id;
  mixed.parts.push({ ...candidate("b", "addition").parts[0], licensed: false });
  mixed.cast.roles.push({ roleId: "mira", voiceId: "m", description: "Traveler", aliases: ["ミラ"] });
  mixed.cast.pronunciations.push({ name: "Mira", reading: "MEER-ah" });
  for (const history of [[mixed, master], [master, mixed]]) {
    const result = plan(selection("xY"), history);
    expect(result.parent).toBe(master.id);
    expect(result.credits).toBe(10);
    expect(result.cast).toEqual(mixed.cast);
  }
});
