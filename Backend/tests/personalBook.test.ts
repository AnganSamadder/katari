// @vitest-environment node
import { expect, it, vi, afterEach } from "vitest";
import { measure } from "../personal/estimate";
import { readTranscript, sha, prepareBook } from "../personal/book";

afterEach(() => vi.unstubAllGlobals());

function transcript(texts: string[]) {
  return { language: "en", work: sha("work"), editionID: sha("edition"), title: "Demo", model: "gpt-6.3-astra",
    offset: 4, chapters: [0], texts, passages: texts.map(t => ({ hash: sha(t), count: [...t].length })) };
}

it.each(["knight", "nite", "night", "Kuh-nite"])(
  "bounds a line with a shorter guessed reading when another speaker uses %s", async other => {
    const line = "“A knight and a knight.”";
    const voices = ["narrator", "guest", "keeper"].map(voiceId => ({ voiceId, language: "en", style: "Quiet" }));
    const roles = voices.map(({ voiceId }) => ({ roleId: voiceId, voiceId, aliases: [], description: "Quiet" }));
    const cast = { roles, pronunciations: [{ name: "knight", reading: "nite" }] };
    const base = prepareBook(readTranscript(transcript([line])), [], cast);
    const saved = [
      { roleId: "guest", name: "knight", spoken: "nite" },
      { roleId: "keeper", name: "knight", spoken: other },
    ];
    const result = await measure({ ...base, readingProfile: { saved } }, voices);
    expect(result.spoken).toBe(line.replaceAll("knight", "nite").length);
    const longest = Math.max(line.length, line.replaceAll("knight", other).length);
    expect(result.maxTagged).toBe(longest + "[disappointed]  [short pause]".length);
  },
);

it("matches private speech text exactly and rejects an invalid selection before billing", () => {
  const good = transcript(["“𠮷”", "Look!"]);
  expect(readTranscript(good).texts).toEqual(good.texts);
  for (const change of [{ offset: -1 }, { texts: ["“𠮷”", "Wait!"] }, { chapters: [1, 0] },
    { passages: good.passages.slice(1) }, { model: "other" }, { editionID: "" }, { texts: [] }])
    expect(() => readTranscript({ ...good, ...change })).toThrow();
});

it("uses the production planner offline and excludes ornamental silence from the spoken price", async () => {
  const fetch = vi.fn();
  vi.stubGlobal("fetch", fetch);
  const texts = ["“Wait!”", "He stayed.", "☆", "“𠮷?”"];
  const production = prepareBook(readTranscript(transcript(texts)));
  const result = await measure(production);
  expect(fetch).not.toHaveBeenCalled();
  expect(result).toMatchObject({ start: 5, end: 8, sections: 1, spoken: 21, parts: 3, scenes: 2,
    directorCalls: 3, reused: 0, rests: 1 });
  expect(result.inputTokens).toBeGreaterThan(0);
  expect(result.maxTagged).toBeGreaterThanOrEqual(result.tagged);
  expect(result.api.high).toBeGreaterThan(result.api.typical);
  expect(result.api.typical).toBeGreaterThan(result.api.low);
  expect(result.voice.typical).toBeCloseTo(result.tagged * 0.00008, 8);
  expect(JSON.stringify(result)).not.toContain("Wait");
});

it("chooses the model explicitly and prices a one-scene preview separately from the whole book", async () => {
  const base = transcript(["“Wait!”", "He stayed."]);
  const forecast = async (change: object) => measure(prepareBook(readTranscript({ ...base, ...change })));
  const one = await forecast({});
  const sol = await forecast({ model: "gpt-6.2-sol" });
  const two = await forecast({ chapters: [0, 1] });
  expect(one.directorCalls).toBe(2);
  expect(two.directorCalls).toBe(3);
  expect(sol.api.typical).toBeCloseTo(one.api.typical / 4);
  expect(sol.voice).toEqual(one.voice);
  expect(one.maxTagged).toBe(17 + 2 * "[disappointed]  [short pause]".length);
  expect(one.voice.withMaxCues).toBeCloseTo(one.maxTagged * 0.00008, 8);
});
