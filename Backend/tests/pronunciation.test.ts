import { expect, it } from "vitest";
import { compatibleCast } from "../convex/director";
import { draftGuide, planReadings } from "../pronunciation";
import type { Reading } from "../personal/readings";

const name = "velli", reading = "VEH-lee";
const hint = { name, reading };
const turn = (text: string, roleId = "aya", passageIndex = 0) =>
  ({ text, roleId, passageIndex, voiceId: "shared", delivery: "quiet", pause: "short" });

it("treats each role independently, even with the same voice, and reads whole forms only once", () => {
  const source = [
    turn("A velli, two velli. Velli? It’s vellium."),
    turn("Those velli are mine.", "fox"),
    turn("velli!", "aya", 1),
    turn("“VEH-lee.”", "aya", 1),
  ];
  const cast = { pronunciations: [hint, { name: reading, reading: "unless" }] };
  const plan = planReadings(source, cast);
  expect(plan.script()).toEqual(source);
  expect(plan.options.map(o => [o.name, o.roleId, o.turns])).toEqual([
    ["velli", "aya", [1, 3]], ["velli", "fox", [2]], ["VEH-lee", "aya", [4]],
  ]);
  const selected = plan.script([1, 3]);
  expect(selected.map(s => s.text)).toEqual([
    "A VEH-lee, two VEH-lee. Velli? It’s vellium.", source[1].text, "VEH-lee!", "“unless.”",
  ]);
  expect(selected.map(({ text, ...s }) => s)).toEqual(source.map(({ text, ...s }) => s));
  const reprise = planReadings(source, { ...cast, readings: plan.accept([1, 3]) });
  expect(reprise.options).toEqual([]);
  expect(reprise.script()).toEqual(selected);
});

it("never changes a prior accepted short name inside a new phrase", () => {
  const plan = planReadings([turn("Ori Vale, Ori.")], {
    pronunciations: [{ name: "Ori Vale", reading: "OH-ree Vahl" }, { name: "Ori", reading: "OH-ree" }],
    readings: [{ roleId: "aya", name: "Ori", spoken: "OR-ree" }],
  });
  expect(plan.options).toHaveLength(0);
  expect(plan.script()[0].text).toBe("OR-ree Vale, OR-ree.");
});

it("keeps occurrence checks, approved spellings and recast exceptions above draft hints", () => {
  const rule: Reading = { mode: "suggest", scope: "book", basis: "inferred", form: name, spoken: reading };
  const rules: Reading[] = [
    rule,
    { ...rule, mode: "check", basis: "recast", scope: "series", voiceId: "shared", roleId: "fox" },
    { ...rule, mode: "check", scope: "once", at: 22, occurrence: 2 },
    { ...rule, mode: "say", form: "Ori", spoken: "velli" },
    { ...rule, mode: "keep", form: "Vale", spoken: "Vahl" },
    { ...rule, form: "Vale", spoken: "Vahl", scope: "series" },
    { ...rule, form: "Teri", spoken: "TEH-ree", alternative: "TEE-ree" },
  ];
  const guide = draftGuide({ rules, dictionaries: [] });
  const printed = [turn("Ori: velli, velli, Vale, Teri.", "aya", 1), turn("velli.", "fox", 1)];
  const performed = [turn("velli: velli, velli, Vale, Teri.", "aya", 1), printed[1]];
  const draft = { guide, printed, offset: 20 };
  const p = planReadings(performed, { pronunciations: [] }, draft);
  expect(p.script()).toEqual(performed);
  expect(p.watchlist).toEqual([{ turn: 1, name, occurrence: 2 }, { turn: 1, name: "Teri" }, { turn: 2, name }]);
  expect(p.options).toEqual([{ roleId: "aya", name, spoken: reading, turns: [1] }]);
  expect(p.script([1]).map(s => s.text)).toEqual(["velli: VEH-lee, velli, Vale, Teri.", "velli."]);
  const next = planReadings(performed, { pronunciations: [], readings: p.accept([1]) }, draft);
  expect(next.script()).toEqual(p.script([1]));
  expect(() => planReadings(printed, { pronunciations: [] }, draft)).toThrow(/does not match/);
  const dictionary = draftGuide({ rules, dictionaries: [{ pronunciation_dictionary_id: "f", version_id: "1" }] });
  expect(planReadings(performed, { pronunciations: [hint] }, { ...draft, guide: dictionary }).options).toEqual([]);
});

it("rejects added words, numbers, markup, punctuation, URLs and control characters", () => {
  const script = [turn("velli 34 [softly] velli.")];
  const plan = planReadings(script, { pronunciations: [
    ...["more words", "34", "[whispering]", "vee.", "a:b", "a\u200dj", "https://bad", "---"].map(reading => ({ name, reading })),
    { name: "34", reading: "thirty-four" }, { name: "velli.", reading: "VEH-lee" },
  ] });
  expect(plan.options).toEqual([]);
  expect(plan.script()).toEqual(script);
  expect(() => planReadings(script, { pronunciations: [], readings: [{ name, spoken: "[shout]", roleId: "aya" }] })).toThrow();
});

it("respects Japanese particles, compounds and surrounding punctuation", () => {
  const plan = planReadings([turn("ミアはミアリと「ミア」。")], { pronunciations: [{ name: "ミア", reading: "みあ" }] });
  expect(plan.script([1])[0].text).toBe("みあはミアリと「みあ」。");
});

it("bounds the number of pronunciation choices in a single listener request", () => {
  const pronunciations = [..."abcdefghijklmnopqrstuvwxyz"].map(c => ({ name: "L" + c, reading: "EL-" + c }));
  const script = [turn(pronunciations.map(p => p.name).join(" "))];
  const plan = planReadings(script, { pronunciations });
  expect(plan.options).toHaveLength(24);
  expect(plan.script([24])[0].text.endsWith("EL-x Ly Lz")).toBe(true);
  const readings = plan.accept([24]);
  expect(readings).toHaveLength(26);
  const later = planReadings([turn("Lz Lx Ly")], { pronunciations, readings });
  expect(later.options).toEqual([]);
  expect(later.script()[0].text).toBe("Lz EL-x Ly");
});

it("doesn't stitch incompatible renditions of the same role and word into one cast", () => {
  const cast = { roles: [{ roleId: "aya", voiceId: "shared", aliases: [], description: "Calm" }], pronunciations: [hint] };
  const prior = { roleId: "aya", name, spoken: name };
  const accepted = { ...cast, readings: [prior] };
  const revised = { ...cast, readings: [{ ...prior, spoken: reading }] };
  expect(compatibleCast(accepted, revised)).toBeUndefined();
  expect(compatibleCast(cast, revised)).toBeUndefined();
  expect(compatibleCast(revised, cast)).toBeUndefined();
  expect(compatibleCast(revised, { ...cast, readings: [] })?.readings).toEqual(revised.readings);
  expect(compatibleCast(accepted, accepted)?.readings).toEqual([prior]);
});
