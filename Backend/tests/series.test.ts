// @vitest-environment node
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import { prepareBook, readTranscript, sha } from "../personal/book";
import { compileReadings, reading, wordPattern, type Reading } from "../personal/readings";
import { openSeries, seedScore, seriesKey } from "../personal/series";
import { splitPassages, type Voice, type DirectorRequest } from "../convex/director";
import { measure } from "../personal/estimate";
import { project } from "../personal/performance";
import type { Candidate } from "../convex/planning";
import { directVolume, investigate, reviewPoints } from "../personal/direction";
import { run } from "../personal/cli";
import { save } from "../personal/storage";
import * as imported from "../personal/book";
import { vocabulary } from "../personal/vocabulary";
import { choose } from "../personal/review";
import { infinityDraft, inherit, revise } from "../personal/edit";
import { session } from "../personal/progress";
import { checkVoices } from "../personal/voices";
import { playbackStarts } from "../personal/mix";

function volume(texts = ["Aya held a nindle.", "“Two nindles,” she said."], volume = 1) {
  const title = "Paper Ferry, Vol. " + volume;
  return readTranscript({
    title,
    author: "I. Mizu",
    language: "en",
    work: sha(title),
    editionID: sha(title + texts.join()),
    offset: 0,
    chapters: [0],
    model: "gpt-6.3-astra",
    texts,
    passages: texts.map((text) => ({ hash: sha(text), count: [...text].length })),
  });
}

let root: string;
beforeEach(async () => {
  root = await mkdtemp(join(tmpdir(), "katari-series-"));
  vi.stubGlobal(
    "fetch",
    vi.fn(() => {
      throw Error("Unexpected network");
    }),
  );
});
afterEach(async () => {
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
  await rm(root, { recursive: true, force: true });
});

it("recognizes a sequel without shared text and isolates authors, languages, missing authors and productions", () => {
  const one = volume(),
    two = volume(["A different winter."], 2);
  expect(seriesKey(one)).toBe(seriesKey(two));
  expect(seriesKey({ ...two, title: "Winter", series: "Paper Ferry" })).toBe(seriesKey(one));
  expect(seriesKey({ ...two, author: "Someone Else" })).not.toBe(seriesKey(one));
  expect(seriesKey({ ...two, language: "ja" })).not.toBe(seriesKey(one));
  expect(seriesKey({ ...one, author: "" })).not.toBe(seriesKey({ ...two, author: "" }));
  expect(seriesKey(one, "Evening cast")).toBe(seriesKey({ ...two, title: "Winter" }, "Evening cast"));
  expect(seriesKey(one, "Evening cast")).not.toBe(seriesKey(one));
  expect(seriesKey({ ...one, title: "1984" })).not.toBe(seriesKey({ ...two, title: "1985" }));
});

it("keeps exact EPUB text, reading order, word boundaries and per-voice exceptions, including a single correction", () => {
  const rules: Reading[] = [
    { form: "Aya", spoken: "AH-yah", scope: "series", mode: "say", basis: "reader" },
    { form: "Aya", spoken: "Ahh-ya", scope: "series", mode: "say", basis: "audition", roleId: "aya", voiceId: "b" },
    { form: "Aya Roe", spoken: "ah-yah roh", scope: "book", mode: "say", basis: "reader" },
    { form: "Aya", spoken: "Aye-ah", scope: "once", at: 3, occurrence: 2, mode: "say", basis: "reader" },
    { form: "Rose", spoken: "Rohz", scope: "book", mode: "suggest", basis: "inferred" },
    { form: "zu", spoken: "zoo", scope: "book", mode: "say", basis: "reader" },
  ];
  const say = compileReadings(rules);
  const line = Object.freeze({
    passageIndex: 0,
    roleId: "aya",
    voiceId: "b",
    text: "Aya Roe’s Aya, Ayala, 2Aya, Aya\u0301. Rose rose zulu zu.",
  });
  const original = line.text;
  const spoken = say([line], 0)[0];
  expect(spoken.text).toBe("ah-yah roh’s Ahh-ya, Ayala, 2Aya, Aya\u0301. Rose rose zulu zoo.");
  expect(line.text).toBe(original);
  expect(say([{ ...line, voiceId: "new", text: "Aya" }], 0)[0].text).toBe("AH-yah");
  expect(
    say(
      [
        { ...line, text: "Aya" },
        { ...line, text: "Aya" },
      ],
      2,
    ).map((s) => s.text),
  ).toEqual(["Ahh-ya", "Aye-ah"]);
  expect(say([{ ...line, text: "Aya Aya" }], 1)[0].text).toBe("Ahh-ya Ahh-ya");
  expect(say([{ ...line, text: "Aya", voiceId: "b", roleId: "narrator" }], 1)[0].text).toBe("AH-yah");
  expect(spoken.changes[0]).toMatchObject({ start: 0, end: 7, spokenStart: 0, spokenEnd: 10 });
  for (const value of ["[cry]", "<break>", "A\nya", "💤", ""])
    expect(reading.safeParse({ ...rules[0], spoken: value }).success).toBe(false);
  expect(reading.safeParse({ ...rules[0], scope: "once" }).success).toBe(false);
  expect(reading.safeParse({ ...rules[0], voiceId: "b" }).success).toBe(false);
});

const voices: Voice[] = [
  { voiceId: "n", style: "Reflective alto", language: "en" },
  { voiceId: "a", style: "Bright", language: "en" },
  { voiceId: "x", style: "Low", language: "en" },
];
const members = [
  { roleId: "narrator", voiceId: "n", description: "Dry humor", aliases: [] },
  { roleId: "aya", voiceId: "a", description: "Student", aliases: ["Aya", "the girl"] },
  { roleId: "driver", voiceId: "x", description: "Local", aliases: ["Driver"] },
];

function seed(book = volume()) {
  return {
    version: 1,
    offset: 0,
    language: book.language,
    work: book.work,
    editionID: book.editionID,
    engine: "eleven_v4",
    model: book.model,
    voices,
    cast: { roles: members, pronunciations: [{ name: "nindle", reading: "NIN-dull" }] },
    passages: book.texts.map((text, i) => ({
      hash: book.passages[i].hash,
      cues: splitPassages([text]).map((s) => ({
        roleId: s.text.startsWith("“") ? "aya" : "narrator",
        delivery: "neutral",
        pause: "none",
        dependsOnContext: true,
      })),
    })),
    regulars: [{ roleId: "aya", names: ["Aya"] }],
    rules: [{ form: "nindle", spoken: "NIN-dull", mode: "say", scope: "series", basis: "reader" }],
  };
}

it("locks the narrator and confirmed names only after approval, with immutable drafts and profile isolation", async () => {
  const one = volume(),
    two = volume(["Aya carried a nindle and the girl stayed home."], 2);
  const a = await openSeries(root, one);
  const stale = await openSeries(root, one);
  const score = seedScore(one, seed(one));
  await a.save(score);
  await expect(stale.save(score)).rejects.toThrow(/changed/);
  expect((await openSeries(root, two)).prior.roles).toHaveLength(0);
  const secondDraft = await openSeries(root, two);
  await secondDraft.save(seedScore(two, seed(two)));
  const fresh = await openSeries(root, one);
  await fresh.approve();
  expect((await openSeries(root, one)).approved).toBe(true);
  const b = await openSeries(root, two);
  expect(b.prior.roles.map((r) => [r.roleId, r.voiceId, r.aliases])).toEqual([
    ["narrator", "n", []],
    ["aya", "a", ["Aya"]],
  ]);
  expect(b.prior.rules[0].spoken).toBe("NIN-dull");
  await expect(b.approve()).rejects.toThrow(/series changed/i);
  expect((await openSeries(join(root, "another"), two)).prior.roles).toHaveLength(0);
  expect((await openSeries(root, { ...two, language: "ja" })).prior.roles).toHaveLength(0);
  expect((await openSeries(root, volume(["The girl appeared."], 3))).prior.roles.map((r) => r.roleId)).toEqual([
    "narrator",
  ]);
  expect(fetch).not.toHaveBeenCalled();
});

it("rejects a mismatched or untrusted saved direction before it can become a series template", () => {
  const book = volume();
  for (const mutate of [
    (s: ReturnType<typeof seed>) => (s.passages[0].hash = sha("different")),
    (s: ReturnType<typeof seed>) => s.passages[0].cues.pop(),
    (s: ReturnType<typeof seed>) => (s.passages[0].cues[0].roleId = "missing"),
    (s: ReturnType<typeof seed>) => (s.regulars[0].names = ["Nobody"]),
    (s: ReturnType<typeof seed>) => (s.rules[0].spoken = "[loud] ah"),
    (s: ReturnType<typeof seed>) => (s.cast.roles[1].voiceId = "unknown"),
  ]) {
    const s = structuredClone(seed(book));
    mutate(s);
    expect(() => seedScore(book, s)).toThrow();
  }
});

it("quotes only spoken characters, keeps the EPUB intact and invalidates a changed delivery at a safe cut", async () => {
  const book = volume(),
    score = seedScore(book, seed(book));
  const initial = project(book, score);
  const take = {
    id: "saved",
    narrator: "n",
    cast: score.cast,
    exactOffset: 0,
    parts: [
      {
        id: "clip",
        hashes: book.passages.map((p) => p.hash),
        performance: initial.performance,
        cuts: [true, true],
        contextual: [false, false],
      },
    ],
  } as unknown as Candidate;
  const original = book.texts.slice();
  expect(prepareBook(book, [take], undefined, undefined, initial).reused).toBe(2);
  const edit = structuredClone(score);
  edit.rules[0].spoken = "Nin-dell";
  const next = project(book, edit);
  const changed = prepareBook(book, [take], undefined, undefined, next);
  expect(changed.reused).toBe(1);
  expect(changed.scenes[0].cached?.[0].text).toBe("Aya held a Nin-dell.");
  expect(changed.scenes[1].source?.from).toBe(1);
  expect(book.texts).toEqual(original);
  expect(await measure(changed, voices)).toMatchObject({
    directorCalls: 0,
    spoken: "Aya held a Nin-dell.".length,
    reused: 1,
  });
  take.parts[0].cuts[1] = false;
  expect(prepareBook(book, [take], undefined, undefined, next).reused).toBe(0);
  expect(prepareBook(book, [take]).reused).toBe(0);
  const irrelevant = structuredClone(score);
  irrelevant.rules.push({ form: "future", spoken: "FYOO-chur", mode: "say", scope: "series", basis: "reader" });
  expect(project(book, irrelevant).performance).toEqual(initial.performance);
  const superseded = structuredClone(score);
  superseded.cast.roles[1].voiceId = "x";
  expect(project(book, superseded).performance[1]).not.toBe(initial.performance[1]);
});

function result(body: object, sources: string[] = []) {
  return {
    status: "completed",
    output: [
      ...(sources.length
        ? [{ type: "web_search_call", action: { sources: sources.map((url) => ({ type: "url", url })) } }]
        : []),
      {
        type: "message",
        status: "completed",
        role: "assistant",
        content: [{ type: "output_text", text: JSON.stringify(body) }],
      },
    ],
  };
}

it("directs the whole book once, finds lowercase and inflected terms, and cites only actual search results", async () => {
  const book = volume(["One nindle.", "Two nindles!", "The magic uses zu."]);
  const a = await openSeries(root, book);
  const send = vi.fn(async (request: DirectorRequest) => {
    const { spans } = JSON.parse(request.input);
    if (!spans) return result({ roles: [members[0]], pronunciations: [] });
    expect(request.instructions).toMatch(/pitch order/);
    expect(request.instructions).toMatch(/name in one phrase/);
    expect(request.instructions).toMatch(/commercial|announcer/);
    expect(spans.map((s: any) => s.text)).toEqual(book.texts);
    return result({
      roles: [],
      regulars: [],
      portrayals: [],
      spans: spans.map(({ id }: { id: number }) => ({
        id,
        roleId: "narrator",
        delivery: "neutral",
        pause: "none",
        kind: "narration",
        uncertain: id === 1,
        dependsOnContext: false,
      })),
      terms: ["nindle", "nindles", "zu"].map((term, i) => ({
        form: term,
        spoken: ["NIN-dull", "NIN-dullz", "zoo"][i],
        alternative: null,
        reference: i + 1,
        kind: "inferred",
        meaning: null,
        occurrence: null,
      })),
    });
  });
  const score = await directVolume(a, book, voices, send);
  expect(score.rules.map((r) => r.form)).toEqual(["nindle", "nindles", "zu"]);
  expect(score.passages).toHaveLength(3);
  expect(score.passages[1].cues[0]).toMatchObject({ roleId: "narrator", uncertain: true, dependsOnContext: true });
  expect((await openSeries(root, book)).approved).toBe(false);
  expect(send).toHaveBeenCalledTimes(2);
  expect(
    reviewPoints(book, score)
      .map((p) => p.form)
      .sort(),
  ).toEqual(["nindle", "nindles", "zu"]);
  const reference = "https://example.org/official";
  const research = vi.fn(async (request: DirectorRequest) => {
    expect(request.input).not.toContain("The magic uses");
    expect(request.tools).toEqual([{ type: "web_search" }]);
    return result({ spoken: "zoo-eh", source: reference }, [reference]);
  });
  const researched = await investigate(book, score.rules[2], research);
  expect(researched).toMatchObject({ spoken: "zoo-eh", basis: "source", source: reference, mode: "suggest" });
  const invented = await investigate(book, score.rules[2], async () =>
    result({ spoken: "zoo-eh", source: reference }, ["https://example.org/not-cited"]),
  );
  expect(invented).toEqual(score.rules[2]);
  expect(fetch).not.toHaveBeenCalled();
});

it("imports a private seed through the Mac commands, measures a correction, and locks the series offline", async () => {
  const b = volume();
  const file = join(root, "direction.json");
  const edits = join(root, "updates.json");
  const read = vi.spyOn(imported, "importBook").mockResolvedValue(b);
  const log = vi.spyOn(console, "log").mockImplementation(() => {});
  const invoke = (action: string, ...opts: string[]) =>
    run([action, "example.epub", ...opts], root, async (label) => label.match(/^Type (.+?) to /)?.[1] ?? "");
  await save(file, JSON.stringify(seed(b)));
  await invoke("prepare", "--seed", file);
  expect(read).toHaveBeenCalledWith("example.epub", expect.objectContaining({ scope: "book", from: 0 }));
  const report = async () => {
    await invoke("guide", "--json");
    return JSON.parse(log.mock.calls.at(-1)![0]);
  };
  expect(await report()).toMatchObject({ approved: false, passages: 2, nameCount: 1, revision: 0 });
  await invoke("estimate", "--scope", "book", "--json");
  expect(JSON.parse(log.mock.calls.at(-1)![0])).toMatchObject({ directorCalls: 0, approved: false });
  await save(
    edits,
    JSON.stringify({
      rules: [{ form: "nindles", spoken: "NIN-dulls", mode: "say", scope: "once", at: 2, basis: "reader" }],
    }),
  );
  await invoke("revise", "--edits", edits);
  expect(log.mock.calls.flat().join(" ")).toMatch(/1 passage/);
  expect((await report()).words).toContainEqual(
    expect.objectContaining({ form: "nindles", roleId: "aya", count: 1 }),
  );
  await invoke("approve");
  expect(await report()).toMatchObject({ approved: true, revision: 1 });
  read.mockResolvedValue(volume(["Aya sailed west."], 2));
  expect(await report()).toMatchObject({ prepared: false, returning: ["narrator", "aya"] });
  expect(fetch).not.toHaveBeenCalled();
});

it("fits spoken cue expansion into timed dialogue without silently dropping delivery", () => {
  const b = volume(Array(12).fill("The ferry will leave."));
  const score = seedScore(b, seed(b));
  score.rules = [
    { form: "ferry", spoken: "very long utterance with syllables", scope: "book", mode: "say", basis: "reader" },
  ];
  for (const [n, p] of score.passages.entries()) {
    score.voices.push({ voiceId: "t" + n, language: "en", style: "Warm" });
    score.cast.roles.push({ voiceId: "t" + n, roleId: "s" + n, description: "Ferry worker", aliases: [] });
    Object.assign(p.cues[0], { roleId: "s" + n, delivery: "skeptical" });
  }
  const directed = prepareBook(b, [], undefined, undefined, project(b, score));
  expect(directed.scenes.flatMap((s) => s.cached?.map((x) => x.delivery))).toEqual(Array(12).fill("skeptical"));
  expect(directed.scenes.every((s) => s.cached!.length <= 10)).toBe(true);
});

it("links rare inflections and surfaces near-name errors without correcting a word or forcing all speakers to agree", () => {
  const b = volume([
    "Ivano met Ivano. Ivano’s bag. Ivano found it.",
    "He bought one nindle. Two nindles.",
    "Ivana said hello.",
  ]);
  const index = vocabulary(b);
  expect(index.context([b.texts[1]], []).related).toContainEqual(["nindle", "nindles"]);
  expect(index.similar(["Ivano"])).toContainEqual({ form: "Ivana", similar: "Ivano", at: 3 });
  const score = seedScore(b, {
    ...seed(b),
    rules: [
      { form: "Ivano", spoken: "EE-vah-no", scope: "book", mode: "suggest", basis: "inferred" },
      {
        form: "Ivano",
        spoken: "ih-VAH-no",
        scope: "series",
        mode: "say",
        roleId: "narrator",
        voiceId: "n",
        basis: "reader",
      },
    ],
  });
  expect(reviewPoints(b, score).filter((p) => p.form === "Ivano")).toHaveLength(1);
  expect(reviewPoints(b, score).find((p) => p.form === "Ivano")!.rule.mode).toBe("say");
  expect(project(b, score).rows[2][0].text).toBe(b.texts[2]);
  expect(() =>
    revise(b, score, {
      rules: [{ form: "Ivano", spoken: "Ih-vah-no", at: 3, scope: "once", mode: "say", basis: "reader" }],
    }),
  ).toThrow();
});

it("requires actual audible wording, performance and identity even when two reviewers favor a different take", () => {
  const clear = {
    wording: "pass",
    pronunciation: "pass",
    identity: "pass",
    performance: "pass",
    timing: "pass",
    clarity: "pass",
  } as const;
  const vote = { prefer: "B" as const, ratings: [clear, clear] };
  expect(choose([vote, vote, vote], 2)).toBe(1);
  for (const issue of [
    { wording: "fail" as const },
    { performance: "miscast" as const },
    { clarity: "fail" as const },
  ]) {
    expect(choose([vote, vote, { prefer: "A", ratings: [clear, { ...clear, ...issue }] }], 2)).toBe(-1);
  }
});

it("recovers an interrupted direction without paying for completed sections again", async () => {
  const b = volume(Array.from({ length: 130 }, (_, i) => "Word " + i + "."));
  const series = await openSeries(root, b);
  const run = session(series.directory, b.editionID);
  const received: number[] = [];
  let timeout = true;
  const provider = vi.fn(async (r: DirectorRequest) => {
    const { spans } = JSON.parse(r.input);
    if (!spans) return result({ roles: [members[0]], pronunciations: [] });
    received.push(spans[0].passage);
    expect(r.instructions).toContain("listener");
    if (spans[0].passage > 1 && timeout) throw Error("interrupted");
    return result({
      roles: [],
      portrayals: [],
      regulars: [],
      terms: [],
      spans: spans.map((s: { id: number }) => ({
        id: s.id,
        roleId: "narrator",
        kind: "narration",
        delivery: "neutral",
        pause: "none",
        dependsOnContext: false,
        uncertain: false,
      })),
    });
  });
  await expect(directVolume(series, b, voices, provider)).rejects.toThrow(/interrupted/);
  expect(await run.hold()).toBe("direction");
  await expect(directVolume(series, b, voices, provider)).rejects.toThrow(/reconcile/);
  expect(received).toEqual([1, 129]);
  await run.clear();
  timeout = false;
  const done = await directVolume(series, b, voices, provider);
  expect(done.passages.every((p) => p.cues.length === 1)).toBe(true);
  expect(received).toEqual([1, 129, 129]);
  expect(await run.hold()).toBeUndefined();
});

it("keeps older playback fixed until an explicit refresh, then uses new voices without old voice-specific workarounds", async () => {
  const one = volume(),
    two = volume(["Aya answered at sunset."], 2);
  const a = await openSeries(root, one);
  const original = seedScore(one, seed(one));
  original.rules.push({
    form: "Aya",
    roleId: "aya",
    voiceId: "a",
    mode: "say",
    scope: "series",
    basis: "reader",
    spoken: "AH-ya",
  });
  original.tuning.push({ roleId: "aya", gain: 1, pace: 1.05, pitch: 1.02 });
  await a.save(original);
  await a.approve();
  const b = await openSeries(root, two);
  const revised = revise(two, inherit(b, seedScore(two, seed(two))), {
    recast: [{ roleId: "aya", voice: voices[2] }],
  });
  await b.save(revised.next);
  await b.approve();
  const older = await openSeries(root, one);
  expect(older.stale).toBe(true);
  expect(older.approved).toBe(true);
  expect(older.score!.cast.roles[1].voiceId).toBe("a");
  await older.save(inherit(older, older.score!), true);
  expect(older.approved).toBe(false);
  expect(older.score!.cast.roles[1].voiceId).toBe("x");
  expect(older.score!.rules.some((r) => r.voiceId === "a")).toBe(false);
  expect(older.score!.tuning).toHaveLength(0);
});

it("offers only verified Infinity IDs to a new series, even with a large workspace", async () => {
  const ready = ["6WwXjDDEMyNmFG95zycZ", "OZ0L6eISlOejga3XjDFt"];
  const unknown = Array.from({ length: 34 }, (_, i) => "new" + i);
  vi.stubGlobal(
    "fetch",
    vi.fn(async (url) => {
      if (String(url).includes("subscription"))
        return Response.json({ tier: "starter", character_limit: 10, character_count: 0 });
      const next = String(url).includes("next_page_token=");
      return Response.json({
        has_more: !next,
        next_page_token: next ? null : "more",
        voices: (next ? ready : unknown).map((voice_id) => ({
          voice_id,
          category: next ? "professional" : "premade",
          labels: { language: "en", description: "Steady" },
        })),
      });
    }),
  );
  const fresh = await checkVoices("example", "en", undefined, undefined, { series: true });
  expect(fresh.voices.map((v) => v.voiceId)).toEqual(ready);
});

it("starts a late tap in measured quiet without changing audio or inventing an edit point", () => {
  const pcm = new Int16Array(24_000).fill(1200);
  pcm.fill(60, 4800, 7200);
  pcm.fill(-80, 15_000, 18_500);
  const before = pcm.slice();
  const test = (at: number, cutBefore: number | null = null) =>
    playbackStarts(new Uint8Array(pcm.buffer), [
      { startFrame: 120, cutBefore: 0 },
      { startFrame: at, cutBefore },
    ]);
  const start = test(11800)[1];
  expect(start).toBeGreaterThanOrEqual(7200 - 1152);
  expect(start).toBeLessThanOrEqual(7200 - 480);
  expect(test(11800, 6810)).toEqual([0, 11800]);
  expect(test(14700)).toEqual([0, 14700]);
  expect(test(16000)).toEqual([0, 16000]);
  expect(test(3000)).toEqual([0, 3000]);
  expect(pcm).toEqual(before);
});

it("uses kana boundaries for exact fantasy terms without splitting longer compounds", () => {
  const r: Reading = { form: "星舟", spoken: "ほしぶね", scope: "series", basis: "reader", mode: "say" };
  const text = "この星舟では、星舟港と流星舟を見た。星舟！";
  expect([...text.matchAll(wordPattern(r.form))]).toHaveLength(2);
  expect(compileReadings([r])([{ text, passageIndex: 0, voiceId: "v" }], 0)[0].text).toBe(
    "このほしぶねでは、星舟港と流星舟を見た。ほしぶね！",
  );
});

it("prices a fixed reading separately from its performance tags", async () => {
  const b = volume(["“Aya!”"]);
  const score = seedScore(b, seed(b));
  score.passages[0].cues[0].delivery = "indignant";
  const p = prepareBook(b, [], undefined, undefined, project(b, score));
  expect(await measure(p, voices)).toMatchObject({ spoken: 6, tagged: 18, maxTagged: 18, directorCalls: 0 });
});

it("won't cast an expiring voice even if it's the sole option before the cutoff", async () => {
  const old = "JBFqnCBsd6RMkjVDRZzb";
  vi.stubGlobal(
    "fetch",
    vi.fn(async () =>
      Response.json({
        has_more: false,
        voices: [{ voice_id: old, category: "premade", labels: { language: "en", description: "Steady" } }],
      }),
    ),
  );
  vi.useFakeTimers();
  try {
    vi.setSystemTime(new Date("2026-12-01T12:00:00Z"));
    const roster = () => checkVoices("test", "en", undefined, undefined, { skipQuota: true, series: true });
    await expect(roster()).rejects.toThrow(/Infinity/);
    vi.setSystemTime(new Date("2027-01-01T12:00:00Z"));
    await expect(roster()).rejects.toThrow(/No suitable/);
  } finally {
    vi.useRealTimers();
  }
});

it("keeps a pronunciation hint available for other speakers after correcting one voice", () => {
  const b = volume(["One nindle.", "“Another nindle.”"]);
  const raw = seed(b);
  const s = seedScore(b, {
    ...raw,
    cast: { ...raw.cast, pronunciations: [{ name: "nindle", reading: "NIN-dull" }] },
    rules: [
      {
        form: "nindle",
        spoken: "Nin-dell",
        scope: "series",
        mode: "say",
        basis: "audition",
        roleId: "narrator",
        voiceId: "n",
      },
    ],
  });
  const points = reviewPoints(b, s);
  expect(points.map((p) => [p.roleId, p.rule.mode])).toEqual([
    ["narrator", "say"],
    ["aya", "suggest"],
  ]);
  expect(() => seedScore(b, { ...s, rules: [{ ...s.rules[0], reference: 300 }] })).toThrow();
  expect(project(b, s).rows[1][0].text).toBe(b.texts[1]);
});

it("counts each occurrence on the original line even after a different reading won earlier in the line", () => {
  const base: Reading = { form: "wind", spoken: "winnd", mode: "say", scope: "once", at: 1, basis: "reader" };
  const text = "wind and wind";
  const out = compileReadings([
    { ...base, occurrence: 1 },
    { ...base, occurrence: 2, spoken: "wynd" },
  ])([{ passageIndex: 0, voiceId: "a", text }], 0);
  expect(out[0].text).toBe("winnd and wynd");
});

it("keeps homographs distinct and records only the exact referenced mention for review", async () => {
  const b = volume(["The wind made the sail wind around the mast."]);
  const guide = await openSeries(root, b);
  const send = async (req: DirectorRequest) => {
    if (!JSON.parse(req.input).spans) return result({ roles: [members[0]], pronunciations: [] });
    const candidate = { form: "wind", kind: "check", alternative: null, reference: 1 };
    return result({
      roles: [],
      regulars: [],
      portrayals: [],
      spans: [
        {
          id: 0,
          roleId: "narrator",
          delivery: "neutral",
          kind: "narration",
          pause: "none",
          uncertain: false,
          dependsOnContext: false,
        },
      ],
      terms: [
        { ...candidate, meaning: "moving air", spoken: "winnd", occurrence: 1 },
        { ...candidate, meaning: "twist around", spoken: "wynd", occurrence: 2 },
        { ...candidate, meaning: "invalid", spoken: "all", occurrence: 5 },
      ],
    });
  };
  const s = await directVolume(guide, b, voices, send);
  const points = reviewPoints(b, s);
  expect(points.map((p) => [p.rule.meaning, p.rule.occurrence, p.count])).toEqual([
    ["moving air", 1, 1],
    ["twist around", 2, 1],
  ]);
  expect(project(b, s).rows[0][0].text).toBe(b.texts[0]);
  vi.spyOn(imported, "importBook").mockResolvedValue(b);
  const log = vi.spyOn(console, "log").mockImplementation(() => {});
  const personal = await openSeries(join(root, "account-personal"), b);
  await personal.save(s);
  const args = [
    "audition",
    "demo.epub",
    "--term",
    "wind",
    "--role",
    "narrator",
    "--passage",
    "1",
    "--characters",
    "180",
    "--json",
  ];
  await expect(run(args, root)).rejects.toThrow(/multiple meanings/);
  await run([...args, "--occurrence", "2"], root);
  const dry = JSON.parse(log.mock.calls.at(-1)![0]);
  expect(dry.requests).toBe(2);
  expect(dry.characters).toBe(b.texts[0].length * 2);
  expect(fetch).not.toHaveBeenCalled();
  const change = revise(b, s, { rules: [{ ...s.rules[1], mode: "say", basis: "reader" }] });
  expect(project(b, change.next).rows[0][0].text).toBe("The wind made the sail wynd around the mast.");
});

it("counts the second mention even when the first is inside a longer accepted phrase", () => {
  const row = { passageIndex: 0, voiceId: "x", text: "north wind, wind, wind" };
  const speak = compileReadings([
    { form: "north wind", spoken: "NORTH wynd", scope: "series", basis: "reader", mode: "say" },
    { form: "wind", spoken: "WINND", scope: "once", at: 1, occurrence: 2, basis: "reader", mode: "say" },
  ]);
  expect(speak([row], 0)[0].text).toBe("NORTH wynd, WINND, wind");
});

it("refuses work that cannot be saved on a stale draft before any paid step", async () => {
  const profile = join(root, "account-personal");
  const one = volume(),
    two = volume(["Aya waved."], 2);
  const a = await openSeries(profile, one);
  await a.save(seedScore(one, { ...seed(one), rules: [] }));
  const b = await openSeries(profile, two);
  await b.save(seedScore(two, seed(two)));
  await b.approve();
  vi.spyOn(imported, "importBook").mockResolvedValue(one);
  vi.spyOn(console, "log").mockImplementation(() => {});
  const prompt = vi.fn(async () => "");
  for (const args of [
    ["research", "test.epub", "--limit", "1"],
    ["audition", "test.epub", "--characters", "200"],
  ])
    await expect(run(args, root, prompt)).rejects.toThrow(/refresh/i);
  expect(prompt).not.toHaveBeenCalled();
  expect(fetch).not.toHaveBeenCalled();
  expect(await session(a.directory, one.editionID).hold()).toBeUndefined();
  await run(["guide", "test.epub"], root, prompt);
});

it("accepts the same case-insensitive voice locales as the director", () => {
  const b = volume(),
    source = seed(b);
  expect(seedScore(b, { ...source, voices: voices.map((v) => ({ ...v, language: "EN-US" })) }).voices).toHaveLength(
    3,
  );
});

it("keeps a new named production out of the standalone recording cache before preparation", async () => {
  const b = volume();
  vi.spyOn(imported, "importBook").mockResolvedValue(b);
  vi.spyOn(console, "log").mockImplementation(() => {});
  const prompt = vi.fn(async () => "");
  const named = ["--series", "Weekend reading"];
  await run(["guide", "book.epub", ...named], root, prompt);
  await run(["estimate", "book.epub", ...named, "--json"], root, prompt);
  expect(JSON.parse(vi.mocked(console.log).mock.calls.at(-1)![0])).toMatchObject({ reused: 0 });
  for (const args of [
    ["archive-saved", "book.epub"],
    ["render", "book.epub", "--output", "demo.katariaudio"],
    ["check", "book.epub"],
  ])
    await expect(run([...args, ...named], root, prompt)).rejects.toThrow(/prepare/i);
  expect(prompt).not.toHaveBeenCalled();
  expect(fetch).not.toHaveBeenCalled();
});

it("preserves new series pronunciations on import and refresh and shows conflicts before replacing them", async () => {
  const profile = join(root, "account-personal");
  const one = volume(["Aya held a nindle in the wind."]);
  const two = volume(["Aya found another nindle."], 2);
  const draft = await openSeries(profile, one);
  const lead = {
    form: "wind",
    spoken: "wynd",
    scope: "series",
    basis: "audition",
    mode: "say",
    roleId: "narrator",
    voiceId: "n",
  };
  const raw = seed(one);
  const input = seedScore(one, { ...raw, rules: [...raw.rules, lead] });
  await draft.save(input);
  const other = await openSeries(profile, two);
  const changed = { ...seed(two).rules[0], spoken: "NEEN-dle" };
  await other.save(seedScore(two, { ...seed(two), rules: [changed] }));
  await other.approve();
  const current = await openSeries(profile, one);
  expect(current.stale).toBe(true);
  expect(inherit(current, input).rules).toEqual(expect.arrayContaining([lead, changed]));
  vi.spyOn(imported, "importBook").mockResolvedValue(one);
  const log = vi.spyOn(console, "log").mockImplementation(() => {});
  await run(["refresh", "demo.epub"], root, async () => "");
  expect(log.mock.calls.flat().join(" ")).toMatch(/nindle.*NIN-dull.*NEEN-dle/);
  expect((await openSeries(profile, one)).stale).toBe(true);
  await run(["refresh", "demo.epub"], root, async (s) => s.match(/^Type (.+?) to /)?.[1] ?? "");
  const refreshed = await openSeries(profile, one);
  expect(refreshed.stale).toBe(false);
  expect(refreshed.score?.rules).toEqual(expect.arrayContaining([lead, changed]));
  expect(fetch).not.toHaveBeenCalled();
});

it("cannot roll back a later series pronunciation from a draft or import that never says the word", async () => {
  const profile = join(root, "account-personal");
  const one = volume(["The sailor returned."]);
  const two = volume(["Aya bought a nindle."], 2);
  const three = volume(["Aya shared a nindle."], 3);
  const stale = await openSeries(profile, one);
  const input = seedScore(one, seed(one));
  await stale.save(input);
  const active = await openSeries(profile, two);
  const changed = { ...seed(two).rules[0], spoken: "NEEN-dle" };
  const raw = structuredClone(seed(two));
  raw.cast.roles.find((x) => x.roleId === "aya")!.voiceId = "x";
  const current = seedScore(two, { ...raw, rules: [changed, { ...changed, roleId: "aya", voiceId: "x" }] });
  await active.save(current);
  await active.approve();
  const pending = await openSeries(profile, one);
  expect(pending.prior.rules).toHaveLength(0);
  expect(pending.prior.roles.map((r) => r.roleId)).toEqual(["narrator"]);
  expect(inherit(pending, input).rules).toContainEqual(changed);
  vi.spyOn(imported, "importBook").mockResolvedValue(one);
  const log = vi.spyOn(console, "log").mockImplementation(() => {});
  await run(["refresh", "book.epub"], root, async (s) => s.match(/^Type (.+?) to /)?.[1] ?? "");
  expect(log.mock.calls.flat().join(" ")).toMatch(/nindle.*NIN-dull.*NEEN-dle/);
  const reviewed = await openSeries(profile, one);
  await reviewed.approve();
  const sequel = await openSeries(profile, three);
  expect(sequel.prior.rules).toEqual(expect.arrayContaining([changed, { ...changed, roleId: "aya", voiceId: "x" }]));
  expect(sequel.prior.roles.find((r) => r.roleId === "aya")!.voiceId).toBe("x");
  const fourth = volume(["Another winter."], 4);
  const file = join(root, "older-guide.json");
  await save(file, JSON.stringify(seed(fourth)));
  vi.mocked(imported.importBook).mockResolvedValue(fourth);
  log.mockClear();
  const args = ["prepare", "book.epub", "--seed", file];
  await run(args, root, async () => "");
  expect(log.mock.calls.flat().join(" ")).toMatch(/nindle.*NIN-dull.*NEEN-dle/);
  expect((await openSeries(profile, fourth)).score).toBeUndefined();
  await run(args, root, async (s) => s.match(/^Type (.+?) to /)?.[1] ?? "");
  const fresh = await openSeries(profile, fourth);
  expect(fresh.score?.rules).toContainEqual(changed);
  expect(fresh.approved).toBe(false);
  expect(fetch).not.toHaveBeenCalled();
});

it("keeps a temporary speaker from changing a different permanent character who happens to have the same ID", async () => {
  const one = volume();
  const two = volume(["A visitor sat down."], 2);
  const three = volume(["Aya held a nindle."], 3);
  const a = await openSeries(root, one);
  const rule = { ...seed(one).rules[0], roleId: "aya", voiceId: "a" };
  await a.save(seedScore(one, { ...seed(one), rules: [rule] }));
  await a.approve();
  const temp = await openSeries(root, two);
  const other = { ...rule, spoken: "wrong" };
  const score = seedScore(two, { ...seed(two), regulars: [], rules: [other] });
  score.cast.roles[1].aliases = ["Visitor"];
  await temp.save(inherit(temp, score));
  await temp.approve();
  const future = await openSeries(root, three);
  expect(future.prior.rules.find((r) => r.roleId === "aya")).toEqual(rule);
});

it("keeps new tuning and unambiguous additional names during an unrelated series refresh", async () => {
  const one = volume(),
    two = volume(["Aya laughed."], 2);
  const draft = await openSeries(root, one);
  const score = seedScore(one, seed(one));
  score.tuning.push({ roleId: "aya", pitch: 0.98, gain: 1, pace: 0.95 });
  score.cast.roles[1].aliases.push("Aya Roe");
  score.regulars[0].names.push("Aya Roe");
  await draft.save(score);
  const active = await openSeries(root, two);
  await active.save(seedScore(two, seed(two)));
  await active.approve();
  const older = await openSeries(root, one);
  const updated = inherit(older, score);
  expect(updated.tuning).toEqual(score.tuning);
  expect(updated.regulars).toEqual(score.regulars);
  await older.save(updated, true);
  await older.approve();
  const future = await openSeries(root, volume(["Aya Roe laughed."], 3));
  expect(future.prior.tuning).toEqual(score.tuning);
  expect(future.prior.roles[1].aliases).toEqual(["Aya", "Aya Roe"]);
});

it("can refresh and localize an unrelated namesake ID without copying the recurring actor", async () => {
  const profile = join(root, "account-personal");
  const one = volume(["Mae held a nindle."], 1);
  const two = volume(["Aya returned."], 2);
  const a = await openSeries(profile, one);
  const fromMae = seedScore(one, seed(one));
  fromMae.cast.roles[1].aliases = ["Mae"];
  fromMae.cast.roles[1].voiceId = "x";
  fromMae.regulars[0].names = ["Mae"];
  fromMae.rules = [{ ...fromMae.rules[0], roleId: "aya", spoken: "MAES-WORD" }];
  await a.save(fromMae);
  const b = await openSeries(profile, two);
  const fromAya = seedScore(two, seed(two));
  fromAya.rules = [{ ...fromAya.rules[0], roleId: "aya", spoken: "AYAS-WORD" }];
  await b.save(fromAya);
  await b.approve();
  vi.spyOn(imported, "importBook").mockResolvedValue(one);
  const log = vi.spyOn(console, "log").mockImplementation(() => {});
  const agree = async (s: string) => s.match(/^Type (.+?) to /)?.[1] ?? "";
  await run(["refresh", "demo.epub"], root, agree);
  const refreshed = await openSeries(profile, one);
  expect(refreshed.stale).toBe(false);
  expect(refreshed.score?.cast.roles[1]).toEqual(fromMae.cast.roles[1]);
  expect(refreshed.score?.rules).toEqual(fromMae.rules);
  expect(log.mock.calls.flat().join(" ")).toMatch(/identity conflict.*aya/i);
  await expect(refreshed.approve()).rejects.toThrow(/conflicting character/i);
  const file = join(root, "edits.json");
  await save(file, JSON.stringify({ regulars: [] }));
  await run(["revise", "demo.epub", "--edits", file], root, agree);
  await run(["approve", "demo.epub"], root, agree);
  expect((await openSeries(profile, one)).approved).toBe(true);
  const future = await openSeries(profile, volume(["Aya and a nindle."], 3));
  expect(future.prior.rules).toEqual(fromAya.rules);
  expect(future.prior.roles[1].voiceId).toBe("a");
  expect(fetch).not.toHaveBeenCalled();
});

it.each(["refresh", "import", "local"])(
  "reconciles readings before linking a previously separate role after %s",
  async (origin) => {
    const profile = join(root, "account-personal");
    const one = volume(["The sailor returned."], 1);
    const two = volume(["Aya returned."], 2);
    const old = seedScore(one, seed(one));
    old.cast.roles[1].aliases = ["Mae"];
    old.regulars = origin === "local" ? [] : [{ roleId: "aya", names: ["Mae"] }];
    old.rules = [
      { ...old.rules[0], roleId: "aya", spoken: "OLD" },
      { ...old.rules[0], form: "tassel", spoken: "DRAFT" },
    ];
    if (origin === "refresh") await (await openSeries(profile, one)).save(old);
    const series = await openSeries(profile, two);
    const newer = seedScore(two, seed(two));
    newer.rules = [{ ...newer.rules[0], roleId: "aya", spoken: "NEW" }];
    await series.save(newer);
    await series.approve();
    const file = join(root, "private.json");
    vi.spyOn(imported, "importBook").mockResolvedValue(one);
    const log = vi.spyOn(console, "log").mockImplementation(() => {});
    const agree = async (s: string) => s.match(/^Type (.+?) to /)?.[1] ?? "";
    await save(file, JSON.stringify(old));
    await run(
      origin === "refresh" ? ["refresh", "demo.epub"] : ["prepare", "demo.epub", "--seed", file],
      root,
      agree,
    );
    const draft = await openSeries(profile, one);
    if (origin !== "local") await expect(draft.approve()).rejects.toThrow(/conflicting character/i);
    const link = { regulars: [{ roleId: "aya", names: ["Aya", "Mae"] }] };
    await save(file, JSON.stringify(link));
    const args = ["revise", "demo.epub", "--edits", file];
    log.mockClear();
    await run(args, root, async () => "");
    expect(log.mock.calls.flat().join(" ")).toMatch(/nindle.*OLD.*NEW/);
    expect((await openSeries(profile, one)).hash).toBe(draft.hash);
    await run(args, root, agree);
    const current = await openSeries(profile, one);
    expect(current.score?.rules).toEqual(expect.arrayContaining([newer.rules[0], old.rules[1]]));
    await current.approve();
    const future = await openSeries(profile, volume(["Mae held a nindle."], 3));
    expect(future.prior.rules).toEqual(newer.rules);
    expect(fetch).not.toHaveBeenCalled();
  },
);

it("lets an explicit recast and pronunciation win when linking a character, leaving unrelated draft changes alone", async () => {
  const one = volume(["The sailor returned."]);
  const two = volume(["Aya returned."], 2);
  const older = seedScore(one, seed(one));
  older.cast.roles[1].aliases = ["Mae"];
  older.regulars = [];
  older.cast.roles[0].voiceId = "x";
  const b = await openSeries(root, two);
  const prior = seedScore(two, seed(two));
  prior.rules = [{ ...prior.rules[0], roleId: "aya", spoken: "NEW" }];
  await b.save(prior);
  await b.approve();
  const series = await openSeries(root, one);
  const explicit = { ...prior.rules[0], spoken: "EDIT" };
  const link = {
    regulars: [{ roleId: "aya", names: ["Aya", "Mae"] }],
    rules: [explicit],
    recast: [{ roleId: "aya", voice: voices[0] }],
  };
  const { next } = revise(one, older, link, series);
  expect(next.rules).toEqual(expect.arrayContaining([explicit]));
  expect(next.cast.roles[1].voiceId).toBe("n");
  expect(next.cast.roles[0].voiceId).toBe("x");
});

it("retains a local actor's tuning, audition and readings when an alias and the same voice are chosen together", async () => {
  const one = volume(["“Mae says nindle.”"]);
  const two = volume(["Aya returned."], 2);
  const draft = seedScore(one, seed(one));
  const older = draft.cast.roles[1];
  older.aliases = ["Mae"];
  older.voiceId = "x";
  draft.regulars = [{ roleId: "aya", names: ["Mae"] }];
  draft.tuning = [{ roleId: "aya", gain: 0, pitch: 0.91, pace: 1 }];
  draft.samples = [{ roleId: "aya", voiceId: "x", digest: sha("saved"), editionID: one.editionID }];
  draft.rules = [{ ...draft.rules[0], roleId: "aya", voiceId: "x", spoken: "LOCAL" }];
  const approved = seedScore(two, seed(two));
  approved.samples = [{ roleId: "aya", voiceId: "a", digest: sha("different"), editionID: two.editionID }];
  approved.tuning = [{ roleId: "aya", gain: 1, pitch: 1.11, pace: 0.98 }];
  approved.rules = [{ ...approved.rules[0], roleId: "aya", voiceId: "a", spoken: "OTHER" }];
  const profile = join(root, "account-personal");
  const b = await openSeries(profile, two);
  await b.save(approved);
  await b.approve();
  await (await openSeries(profile, one)).save(draft);
  vi.spyOn(imported, "importBook").mockResolvedValue(one);
  const log = vi.spyOn(console, "log").mockImplementation(() => {});
  const changes = {
    regulars: [{ roleId: "aya", names: ["Aya", "Mae"] }],
    recast: [{ roleId: "aya", voice: voices[2] }],
  };
  expect(() => revise(one, draft, { ...changes, recast: [...changes.recast, ...changes.recast] })).toThrow(
    /one voice per role/,
  );
  const file = join(root, "edits.json");
  await save(file, JSON.stringify(changes));
  await run(["revise", "demo.epub", "--edits", file], root, async (s) => s.match(/^Type (.+?) to /)?.[1] ?? "");
  const later = await openSeries(profile, one);
  expect(later.score?.cast.roles[1].voiceId).toBe("x");
  expect(later.score?.samples).toEqual(draft.samples);
  expect(later.score?.tuning).toEqual(draft.tuning);
  expect(later.score?.rules.filter((r) => r.scope === "series")).toEqual(draft.rules);
  expect(log.mock.calls.flat().join(" ")).toMatch(/0 passage/);
  await later.approve();
  const sequel = await openSeries(profile, volume(["Aya held a nindle."], 3));
  expect(sequel.prior.tuning).toEqual(draft.tuning);
  expect(sequel.prior.samples).toEqual(draft.samples);
  expect(sequel.prior.rules).toEqual(draft.rules);
});

it("recasts a whole edition offline into a separate draft and retests the old speaker's spelling", async () => {
  const b = volume(["Aya brought a nindle.", "“I’m Aya!”"]);
  const dir = join(root, "account-personal");
  const from = await openSeries(dir, b);
  const source = seedScore(b, seed(b));
  const old = ["JBFqnCBsd6RMkjVDRZzb", "EXAVITQu4vr4xnSDxMaL", "FrS6cKLB1wg4WYgPa9GW"];
  source.cast.roles.forEach((r, i) => {
    r.voiceId = source.voices[i].voiceId = old[i];
  });
  source.passages[1].cues[0].delivery = "awed";
  source.rules.push({
    form: "Aya",
    spoken: "Ah-ya",
    mode: "say",
    scope: "series",
    basis: "audition",
    voiceId: old[1],
    roleId: "aya",
  });
  source.portrayals.push({
    roleId: "aya",
    register: "Bright",
    pace: "Lively",
    phrasing: "Delay the answer",
    pressure: "Slow down",
  });
  for (const i of [1, 2]) {
    const roleId = source.cast.roles[i].roleId;
    source.tuning.push({ roleId, pitch: 1.1, pace: 1, gain: 0 });
    source.samples.push({ roleId, editionID: b.editionID, voiceId: old[i], digest: sha("approved") });
  }
  await from.save(source);
  await from.approve();
  vi.spyOn(imported, "importBook").mockResolvedValue(b);
  const log = vi.spyOn(console, "log").mockImplementation(() => {});
  const prompt = vi.fn(async () => "");
  const args = ["recast", "book.epub", "--series", "Later"];
  await run(args, root, prompt);
  const fork = await openSeries(dir, b, "Later");
  expect(fork.approved).toBe(false);
  const score = fork.score!;
  expect(score.cast.roles.map((r) => r.voiceId)).toEqual(["6WwXjDDEMyNmFG95zycZ", "OZ0L6eISlOejga3XjDFt", old[2]]);
  expect(score.voices.map((v) => v.voiceId)).toEqual(score.cast.roles.map((r) => r.voiceId));
  expect(score.passages).toEqual(source.passages);
  expect(score.regulars).toEqual(source.regulars);
  expect(score.portrayals).toEqual(source.portrayals);
  expect(score.cast.roles[1].description).toBe("Bright");
  expect(score.rules).toContainEqual(source.rules[0]);
  expect(score.rules).toContainEqual({
    ...source.rules[1],
    mode: "check",
    basis: "recast",
    voiceId: score.voices[1].voiceId,
  });
  expect(score.samples).toEqual([source.samples[1]]);
  expect(score.tuning).toEqual([source.tuning[1]]);
  expect(project(b, score).rows[1][0].text).toContain("Aya");
  await run(
    ["audition", "book.epub", "--series", "Later", "--characters", "180", "--role", "aya", "--term", "Aya", "--json"],
    root,
    prompt,
  );
  const plan = JSON.parse(log.mock.calls.at(-1)![0]);
  expect(plan).toMatchObject({ requests: 2, required: [score.voices[1].voiceId] });
  expect(prompt).not.toHaveBeenCalled();
  expect(fetch).not.toHaveBeenCalled();
  await expect(run(args, root, prompt)).rejects.toThrow(/new production/);
  const approve = ["approve", "book.epub", "--series", "Later"];
  await run(approve, root, prompt);
  expect(prompt).toHaveBeenCalledWith(expect.stringContaining("HEARD 2 APPROVE"));
  expect((await openSeries(dir, b, "Later")).approved).toBe(false);
  await run(approve, root, async (label) => label.match(/^Type (.+?) to /)?.[1] ?? "");
  expect((await openSeries(dir, b, "Later")).approved).toBe(true);
  const sequel = await openSeries(dir, volume(["Aya returned."], 2), "Later");
  expect(sequel.prior.roles.map((r) => r.voiceId)).toEqual(score.voices.slice(0, 2).map((v) => v.voiceId));
  expect(sequel.prior.rules.some((r) => r.basis === "recast")).toBe(false);
  const unchanged = await openSeries(dir, b);
  expect(unchanged.approved).toBe(true);
  expect(unchanged.hash).toBe(from.hash);
  expect(unchanged.score).toEqual(source);
});

it("requires a distinct destination and an exact replacement for every role", async () => {
  const b = volume();
  const dir = join(root, "account-personal");
  await (await openSeries(dir, b, "First")).save(seedScore(b, seed(b)));
  vi.spyOn(imported, "importBook").mockResolvedValue(b);
  const recast = (...args: string[]) =>
    run(["recast", "book.epub", "--from-series", "First", ...args], root, async () => "");
  await expect(recast()).rejects.toThrow();
  await expect(recast("--series", "first")).rejects.toThrow(/new production/);
  await expect(recast("--series", "Next")).rejects.toThrow(/no verified/i);
  expect((await openSeries(dir, b, "Next")).score).toBeUndefined();
  expect(fetch).not.toHaveBeenCalled();
});

it("stops a retiring returning speaker before spending a sequel's direction allowance", async () => {
  const b = volume();
  const original = await openSeries(root, b);
  const score = seedScore(b, seed(b));
  score.voices[0].voiceId = score.cast.roles[0].voiceId = "JBFqnCBsd6RMkjVDRZzb";
  await original.save(score);
  await original.approve();
  const next = volume(["Another winter."], 2);
  const send = vi.fn(async () => {
    throw Error("Unexpected provider");
  });
  await expect(directVolume(await openSeries(root, next), next, voices, send)).rejects.toThrow(/recast/);
  expect(send).not.toHaveBeenCalled();
});

it("surfaces the old voice's full name before generic hints without using it in a new take", () => {
  const b = volume(["Aya runs.", "“I’m Aya Ryn!”"]);
  const original = seedScore(b, seed(b));
  original.rules.push(
    { form: "Aya", spoken: "Ah-ya", mode: "suggest", scope: "book", basis: "inferred" },
    { form: "Ryn", spoken: "Rin", mode: "suggest", scope: "book", basis: "inferred" },
    {
      form: "Aya Ryn",
      spoken: "Eye-ah Reen",
      mode: "say",
      scope: "series",
      basis: "audition",
      roleId: "aya",
      voiceId: "a",
    },
  );
  expect(project(b, original).rows[1][0].text).toContain("Eye-ah Reen");
  const { next } = revise(b, original, { recast: [{ roleId: "aya", voice: voices[2] }] });
  expect(project(b, next).rows[1][0].text).toBe(b.texts[1]);
  expect(reviewPoints(b, next).map((p) => [p.at, p.rule.form, p.rule.spoken, p.rule.mode])).toEqual([
    [1, "Aya", "Ah-ya", "suggest"],
    [2, "Aya Ryn", "Eye-ah Reen", "check"],
  ]);
  const confirmed = revise(b, next, {
    rules: [
      {
        form: "Aya Ryn",
        spoken: "Aya Ryn",
        mode: "keep",
        basis: "audition",
        voiceId: "x",
        roleId: "aya",
        scope: "book",
      },
    ],
  });
  expect(reviewPoints(b, confirmed.next, 2)[0].rule.mode).toBe("keep");
});

it("prices a connected exchange and a handpicked acting contrast without reassigning the reader's words", async () => {
  const b = volume(["“Go now.”", "It seemed easy.", "“Really?”", "“Not yet!”"]);
  b.chapters.push(3);
  const score = seedScore(b, seed(b));
  score.passages[0].cues[0].delivery = "firmly";
  score.passages[0].cues[0].pause = "none";
  score.passages[2].cues[0].delivery = "incredulous";
  await (await openSeries(join(root, "account-personal"), b)).save(score);
  vi.spyOn(imported, "importBook").mockResolvedValue(b);
  const log = vi.spyOn(console, "log").mockImplementation(() => {});
  const prompt = vi.fn(async () => "");
  const ask = async (...args: string[]) => {
    await run(["audition", "book.epub", "--characters", "240", "--json", ...args], root, prompt);
    return JSON.parse(log.mock.calls.at(-1)![0]);
  };
  const start = ["--passage", "1"];
  const exchange = await ask(...start, "--through", "3");
  expect(exchange).toMatchObject({
    requests: 1,
    scenes: [{ passage: 1, count: 3, roles: ["aya", "narrator"], variants: [{ voices: ["a", "n", "a"] }] }],
  });
  expect(exchange.characters).toBe(("[firmly] " + b.texts[0] + b.texts[1] + "[incredulous] " + b.texts[2]).length);
  const pair = await ask(...start, "--contrast", "4", "--role", "aya");
  expect(pair).toMatchObject({ requests: 2, required: ["a"], scenes: [{ passage: 1 }, { passage: 4 }] });
  expect(JSON.stringify([exchange, pair])).not.toContain("Go now");
  const acting = await ask(...start, "--contrast", "4", "--role", "aya", "--delivery", "confident");
  expect(acting.requests).toBe(4);
  expect(acting.scenes.map((row: { variants: unknown[] }) => row.variants.length)).toEqual([2, 2]);
  await expect(ask(...start, "--contrast", "4", "--role", "aya", "--delivery", "firmly")).rejects.toThrow(
    /different delivery/,
  );
  await expect(ask(...start, "--through", "4")).rejects.toThrow(/chapter/);
  await expect(ask(...start, "--through", "5")).rejects.toThrow(/range/);
  await expect(ask(...start, "--contrast", "2", "--role", "aya")).rejects.toThrow(/turn/);
  for (const args of [
    [...start, "--contrast", "1", "--role", "aya"],
    ["--through", "3"],
    [...start, "--contrast", "3"],
    [...start, "--through", "3", "--role", "aya"],
    [...start, "--through", "3", "--term", "nindle"],
    [...start, "--through", "1"],
    [...start, "--role", "aya", "--contrast", "3", "--term", "nindle"],
  ])
    await expect(ask(...args)).rejects.toThrow();
  expect(fetch).not.toHaveBeenCalled();
  expect(prompt).not.toHaveBeenCalled();
});

it("stops before a provider request when a scene crosses a silent divider or outgrows a v4 request", async () => {
  const prompt = vi.fn(async () => "");
  const stage = async (texts: string[]) => {
    const b = volume(texts);
    const source = seed(b);
    for (const [i, text] of texts.entries()) if (text === "☆") source.passages[i].cues = [];
    await (await openSeries(join(root, "account-personal"), b)).save(seedScore(b, source));
    vi.spyOn(imported, "importBook").mockResolvedValue(b);
    return run(["audition", "book.epub", "--passage", "1", "--through", "3", "--characters", "5000"], root, prompt);
  };
  await expect(stage(["The first day.", "☆", "The next."])).rejects.toThrow(/silent break/);
  await expect(stage(["a".repeat(780), "b".repeat(780), "c".repeat(780)])).rejects.toThrow(/shorter/);
  expect(fetch).not.toHaveBeenCalled();
  expect(prompt).not.toHaveBeenCalled();
});

it("never combines distinct speakers by silently recasting into another role's existing voice", () => {
  const book = volume();
  const score = seedScore(book, seed(book));
  const ids = ["JBFqnCBsd6RMkjVDRZzb", "6WwXjDDEMyNmFG95zycZ", "FrS6cKLB1wg4WYgPa9GW"];
  score.cast.roles.forEach((r, i) => {
    r.voiceId = score.voices[i].voiceId = ids[i];
  });
  expect(() => infinityDraft(book, score)).toThrow(/distinct/);
  score.cast.roles[1].voiceId = ids[0];
  score.voices.splice(1, 1);
  const recast = infinityDraft(book, score);
  expect(recast.cast.roles.map((r) => r.voiceId)).toEqual([ids[1], ids[1], ids[2]]);
});

it("stops before direction if the new roster no longer includes the returning narrator", async () => {
  const b = volume();
  const current = await openSeries(root, b);
  const first = seedScore(b, seed(b));
  await current.save(first);
  await current.approve();
  const next = volume(["Aya waits."], 2);
  const send = vi.fn();
  const missing = voices.filter((v) => v.voiceId !== first.cast.roles[0].voiceId);
  await expect(directVolume(await openSeries(root, next), next, missing, send)).rejects.toThrow(/missing.*narrator/);
  expect(send).not.toHaveBeenCalled();
});

it("promotes the alternative after a natural reading without offering the same test twice", () => {
  const b = volume(["Aya runs.", "“I’m Aya!”"]);
  const original = seedScore(b, seed(b));
  original.rules.push({
    form: "Aya",
    spoken: "Aya",
    alternative: "Ah-ya",
    mode: "keep",
    scope: "series",
    basis: "audition",
    roleId: "aya",
    voiceId: "a",
  });
  const { next } = revise(b, original, { recast: [{ roleId: "aya", voice: voices[2] }] });
  const rule = reviewPoints(b, next, 2)[0].rule;
  expect(rule).toMatchObject({ spoken: "Ah-ya", mode: "check", basis: "recast" });
  expect(rule.alternative).toBeUndefined();
  expect(project(b, next).rows[1][0].text).toBe(b.texts[1]);
});

it("forks the original approved performance after a sequel without refreshing or revoking it", async () => {
  const b = volume(),
    other = volume(["Return to the ferry."], 2);
  const dir = join(root, "account-personal");
  const previous = await openSeries(dir, b);
  const source = seedScore(b, seed(b));
  const cast = ["JBFqnCBsd6RMkjVDRZzb", "EXAVITQu4vr4xnSDxMaL", "FrS6cKLB1wg4WYgPa9GW"];
  source.cast.roles.forEach((r, i) => {
    r.voiceId = source.voices[i].voiceId = cast[i];
  });
  await previous.save(source);
  await previous.approve();
  const sequel = await openSeries(dir, other);
  await sequel.save(seedScore(other, seed(other)));
  await sequel.approve();
  expect((await openSeries(dir, b)).stale).toBe(true);
  vi.spyOn(imported, "importBook").mockResolvedValue(b);
  vi.spyOn(console, "log").mockImplementation(() => {});
  await run(["recast", "book.epub", "--series", "New production"], root, async () => "");
  const keep = await openSeries(dir, b);
  expect(keep.hash).toBe(previous.hash);
  expect(keep.approved).toBe(true);
  expect(keep.score).toEqual(source);
  expect((await openSeries(dir, other)).approved).toBe(true);
  const next = await openSeries(dir, b, "New production");
  expect(next.approved).toBe(false);
  expect(next.score!.cast.roles.map((r) => r.voiceId)).toEqual([
    "6WwXjDDEMyNmFG95zycZ",
    "OZ0L6eISlOejga3XjDFt",
    cast[2],
  ]);
  expect(fetch).not.toHaveBeenCalled();
});
