import { afterEach, expect, it, vi } from "vitest";
import { auditionScene, type ScenePerformance } from "../listening";
import { compatibleCast } from "../convex/director";
import { planReadings } from "../pronunciation";
import { examples } from "../continuity";
import { wav } from "../convex/synthesis";

const turns = [
  { text: "“Will the bell ring?”", roleId: "aya", voiceId: "actor-a", delivery: "thoughtful", passageIndex: 0 },
  { text: "“When I say so.”", roleId: "fox", voiceId: "actor-b", delivery: "playful", passageIndex: 1 },
];
const scene: ScenePerformance = {
  language: "en",
  spans: turns,
  texts: turns.map((t) => t.text),
  previous: "It was midnight.",
  next: "Silence.",
  cast: {
    roles: [
      { roleId: "aya", voiceId: "actor-a", description: "A weary captain.", aliases: ["Aya"] },
      { roleId: "fox", voiceId: "actor-b", description: "Quick and mischievous.", aliases: ["The fox"] },
      { roleId: "absent", voiceId: "unused", description: "Do not transmit.", aliases: [] },
    ],
    pronunciations: [],
  },
};
const readingScene = (() => {
  const spans = turns.map((t, i) => ({ ...t, text: i ? "“Wait for daybreak.”" : "“Velli or Nara?”" }));
  const pronunciations = [{ name: "Velli", reading: "VEH-lee" }, { name: "Nara", reading: "NAH-rah" }];
  const readings = planReadings(spans, { pronunciations });
  return { ...scene, spans, texts: spans.map(s => s.text), readings };
})();
function take(amplitude = 2500) {
  const pcm = new Int16Array(48000);
  pcm.fill(amplitude, 900, 22000);
  pcm.fill(-amplitude, 26000, 46100);
  return {
    pcm: new Uint8Array(pcm.buffer),
    frames: pcm.length,
    timings: [
      { passage: 0, startFrame: 0, endFrame: 24000, cutBefore: 0 },
      { passage: 1, startFrame: 24000, endFrame: 48000, cutBefore: 24000 },
    ],
    segments: turns.map(({ voiceId }, i) => ({
      voice_id: voiceId,
      dialogue_input_index: i,
      start_time_seconds: i,
      end_time_seconds: i + 1,
      character_start_index: i,
      character_end_index: i + 1,
    })),
    characterCost: 13,
    requestId: "first",
  };
}
const good = {
  wording: "pass",
  pronunciation: "pass",
  clarity: "pass",
  timing: "pass",
  identity: "pass",
  performance: "pass",
};
const off = { ...good, performance: "miscast" };
const fix = { turn: 2, change: "springier" };

function listen(prefer = "A", ratings: object[] = [good], corrections: object[] = [], matches?: number[][]) {
  return Response.json({
    status: "completed",
    output: [
      {
        type: "message",
        role: "assistant",
        status: "completed",
        content: [{ type: "output_text", text: JSON.stringify({ prefer, ratings, corrections, matches }) }],
      },
    ],
  });
}
function panel(first: (i: number) => Response, second?: (i: number) => Response) {
  const bodies: any[] = [];
  vi.stubGlobal("fetch", async (url: string, init: RequestInit) => {
    if (url !== "https://api.openai.com/v1/responses") throw Error("Unexpected call");
    const i = bodies.push(JSON.parse(String(init.body))) - 1;
    if (i < 3) return first(i);
    return second!(i - 3);
  });
  return bodies;
}
const options = () => ({
  apiKey: "fixture",
  openRoles: ["aya", "fox"],
  beforePanel: vi.fn(async () => {}),
  retake: vi.fn(async (_: unknown) => {
    const other = take(3600);
    other.pcm.fill(0, 2000, 3300);
    return { ...other, requestId: "second" };
  }),
});
afterEach(() => {
  vi.unstubAllGlobals();
});

it("listens to the actual words, performances and handoff with three distinct prompts", async () => {
  const requests = panel(() => listen());
  const approval = options(),
    original = take();
  const result = await auditionScene(scene, original, approval);
  expect(result.audio.pcm).toBe(original.pcm);
  expect(approval.retake).not.toHaveBeenCalled();
  expect(approval.beforePanel).toHaveBeenCalledTimes(1);
  expect(new Set(requests.map((r) => r.instructions)).size).toBe(3);
  for (const r of requests) {
    expect(r.model).toBe("gpt-6.3-astra");
    expect(r.store).toBe(false);
    const [context, sound] = r.input[0].content;
    expect(context.text).toContain("Quick and mischievous");
    expect(context.text).not.toMatch(/actor-a|actor-b|unused|Do not transmit/);
    expect(sound.type).toBe("input_audio");
    expect(sound.audio_url).toMatch(/^data:audio\/wav;base64,UklG/);
  }
  expect(original.pcm[2000]).toBe(2500 & 255);
});

it("confirms a reversible speaker adjustment blind and keeps the original performance of its neighbor", async () => {
  const requests = panel(
    () => listen("neither", [off], [fix]),
    (i) => (i === 1 ? listen("A", [good, off]) : listen("B", [off, good])),
  );
  const approval = options(),
    original = take();
  const result = await auditionScene(scene, original, approval);
  expect(requests).toHaveLength(6);
  expect(approval.retake).not.toHaveBeenCalled();
  expect(result.audio.frames).toBeLessThan(original.frames);
  expect(result.audio.pcm.subarray(0, 48000)).toEqual(original.pcm.subarray(0, 48000));
  expect(result.audio.timings[1].startFrame).toEqual(24000);
  expect(result.changes).toEqual([{ roleId: "fox", preset: "springier" }]);
  const arm = (i: number, j: number) => requests[i].input[0].content[j].audio_url;
  expect(arm(3, 1)).toEqual(arm(4, 2));
  expect(arm(4, 1)).toEqual(arm(5, 2));
  expect(arm(3, 1)).not.toEqual(arm(4, 1));
});

it("corrects a delivery only on the named turn, retaining the voice, words, pronunciation and boundaries", async () => {
  const problem = { ...good, performance: "flat" };
  panel(
    () => listen("neither", [problem], [{ turn: 2, change: "amused" }]),
    (i) => (i === 1 ? listen("A", [good, problem]) : listen("B", [problem, good])),
  );
  const approval = options();
  const result = await auditionScene(scene, take(), approval);
  expect(approval.retake).toHaveBeenCalledExactlyOnceWith([turns[0], { ...turns[1], delivery: "amused" }]);
  expect(turns[1].delivery).toBe("playful");
  expect(result.audio.requestId).toBe("second");
  expect(result.audio.characterCost).toBe(26);
});

it.each(["identity", "wording", "timing", "pronunciation", "clarity"])(
  "doesn't pass a single dissent about %s",
  async (field) => {
    const requests = panel((i) => (i < 2 ? listen() : listen("neither", [{ ...good, [field]: "fail" }])));
    const approval = options();
    await expect(auditionScene(scene, take(), approval)).rejects.toThrow("quality");
    expect(approval.retake).not.toHaveBeenCalled();
    expect(requests).toHaveLength(3);
  },
);

it("cannot recalibrate an established character or promote a disputed retake", async () => {
  panel(() => listen("neither", [off], [fix]));
  const approval = { ...options(), openRoles: [] };
  await expect(auditionScene(scene, take(), approval)).rejects.toThrow("quality");
  expect(approval.retake).not.toHaveBeenCalled();
});

it("stops on an uncertain second hearing, invalid response or denied permission", async () => {
  const approval = options();
  const requests = panel(
    () => listen("neither", [{ ...good, wording: "fail" }]),
    () => listen("tie", [good, good]),
  );
  await expect(auditionScene(scene, take(), approval)).rejects.toThrow("quality");
  expect(requests).toHaveLength(6);
  expect(approval.retake).toHaveBeenCalledTimes(1);
  panel(() => listen("B"));
  await expect(auditionScene(scene, take(), approval)).rejects.toThrow();
  const locked = panel(() => listen());
  approval.beforePanel.mockRejectedValueOnce(new Error("Stopped"));
  await expect(auditionScene(scene, take(), approval)).rejects.toThrow("Stopped");
  expect(locked).toHaveLength(0);
});

it("rejects silent or oversized inputs before the panel is billed", async () => {
  const requests = panel(() => listen());
  await expect(auditionScene(scene, take(0), options())).rejects.toThrow();
  await expect(auditionScene(scene, { ...take(), pcm: new Uint8Array(10000002) }, options())).rejects.toThrow();
  expect(requests).toHaveLength(0);
  expect(wav(take().pcm).length).toBe(96044);
});

it.each(["wording", "timing", "clarity", "pronunciation", "identity", "performance"])(
  "holds an uncertain %s result even when the other two listeners pass it",
  async (field) => {
    const heard = panel((i) => (i ? listen() : listen("neither", [{ ...good, [field]: "uncertain" }])));
    const approval = options();
    await expect(auditionScene(scene, take(), approval)).rejects.toThrow("quality");
    expect(approval.retake).not.toHaveBeenCalled();
    expect(heard).toHaveLength(3);
  },
);

it("never spends on unrelated failures, a locked voice or conflicting fixes", async () => {
  const approval = options();
  panel((i) => listen("neither", [{ ...good, [i ? "performance" : "wording"]: i ? "flat" : "fail" }]));
  await expect(auditionScene(scene, take(), approval)).rejects.toThrow("quality");
  panel(() => listen("neither", [off], [fix]));
  await expect(
    auditionScene(
      { ...scene, cast: { ...scene.cast, fits: [{ roleId: "fox", preset: "original" }] } },
      take(),
      approval,
    ),
  ).rejects.toThrow("quality");
  panel(() => listen("neither", [off], [{ turn: 1, change: "playful" }, fix]));
  await expect(auditionScene(scene, take(), approval)).rejects.toThrow("quality");
  expect(approval.retake).not.toHaveBeenCalled();
});

it("holds an unchanged second recording even if a panel would prefer it", async () => {
  const heard = panel(
    () => listen("neither", [{ ...good, timing: "fail" }]),
    (i) => (i === 1 ? listen("A", [good, off]) : listen("B", [off, good])),
  );
  const approval = options();
  approval.retake.mockResolvedValueOnce(take());
  await expect(auditionScene(scene, take(), approval)).rejects.toThrow("quality");
  expect(heard).toHaveLength(3);
});

it("asks for blind identity matches, hides the answer and holds a swapped pair", async () => {
  const compared = {
    ...scene,
    examples: [
      { roleId: "fox", pcm: take().pcm.slice(48000) },
      { roleId: "aya", pcm: take().pcm.slice(0, 48000) },
    ],
  };
  const requests = panel((i) => listen("A", [good], [], i === 2 ? [[1, 2]] : [[2, 1]]));
  await expect(auditionScene(compared, take(), options())).resolves.toMatchObject({ retaken: false });
  const [a, b, c] = requests.map((r) => r.input[0].content);
  expect(a).toHaveLength(4);
  expect(JSON.parse(a[0].text)).toMatchObject({ count: 1, exampleCount: 2 });
  expect(a[0].text).not.toMatch(/continuitySpeakers|data:audio|voiceId|actor-b/);
  expect(a[2]).toEqual(b[2]);
  expect(a[2]).toEqual(c[3]);
  expect(a[2]).not.toEqual(c[2]);
  panel(() => listen("A", [good], [], [[2, 1]]));
  await expect(auditionScene(compared, take(), options())).rejects.toThrow("quality");
  panel(() => listen());
  await expect(auditionScene(compared, take(), options())).rejects.toThrow();
});

it("keeps examples short, single-speaker, cut-safe and limited to this cast", () => {
  const part = {
    speakers: [["a", "b"], ["b"], ["x"], ["y"], ["a"], ["c"], ["absent"]],
    cuts: [0, 24000, null, 72000, 216000, 240000, 264000],
    frames: 288000,
  };
  expect(examples(part, ["a", "b", "x", "y", "c"])).toEqual([
    { roleId: "a", start: 216000, end: 240000 },
    { roleId: "c", start: 240000, end: 264000 },
  ]);
});

it("prevents conflicting voice profiles from matching the same printed role", () => {
  const fitted = { ...scene.cast, fits: [{ roleId: "fox", preset: "clearer" as const }] };
  expect(compatibleCast(fitted, scene.cast)).toBeUndefined();
  expect(compatibleCast(fitted, { ...scene.cast, fits: [{ roleId: "fox", preset: "lighter" }] })).toBeUndefined();
  expect(compatibleCast(fitted, fitted)?.fits).toEqual(fitted.fits);
  expect(compatibleCast(scene.cast, scene.cast)).toEqual(scene.cast);
});

it("doesn't let a gain change alone qualify as a new performance", async () => {
  const requests = panel(
    () => listen("neither", [{ ...good, wording: "fail" }]),
    (i) => (i === 1 ? listen("A", [good, off]) : listen("B", [off, good])),
  );
  const approval = options();
  approval.retake.mockResolvedValueOnce(take(4900));
  await expect(auditionScene(scene, take(), approval)).rejects.toThrow("quality");
  expect(requests).toHaveLength(3);
});

const miss = { ...good, pronunciation: "fail" };
const chooseReading = { turn: 1, change: "reading", choice: 1 };

it("reuses a natural first pronunciation without paying for another take", async () => {
  const calls = panel(() => listen());
  const approval = options();
  const result = await auditionScene(readingScene, take(), approval);
  expect(approval.retake).not.toHaveBeenCalled();
  expect(result.readings?.map(r => r.spoken)).toEqual(["Velli", "Nara"]);
  expect(result.starts).toEqual([0, 24000]);
  expect(calls).toHaveLength(3);
});

it("requires two matching votes and the full second hearing before saving a respelling", async () => {
  const calls = panel(
    i => i === 1 ? listen() : listen("neither", [miss], [chooseReading]),
    i => i === 1 ? listen("A", [good, miss]) : listen("B", [miss, good]),
  );
  const approval = options();
  const result = await auditionScene(readingScene, take(), approval);
  expect(approval.retake).toHaveBeenCalledExactlyOnceWith(
    [{ ...readingScene.spans[0], text: "“VEH-lee or Nara?”" }, readingScene.spans[1]], [1],
  );
  expect(result.readings?.map(r => r.spoken)).toEqual(["VEH-lee", "Nara"]);
  expect(calls).toHaveLength(6);
  for (const call of calls) {
    const data = JSON.parse(call.input[0].content[0].text);
    expect(data.turns[0].spoken).toEqual("“Velli or Nara?”");
    expect(data.readingOptions[0]).toEqual({ name: "Velli", spoken: "VEH-lee", turns: [1], choice: 1 });
    expect(JSON.stringify(data)).not.toMatch(/actor-a|actor-b|"aya"|"fox"/);
  }
});

it.each(["wrong turn", "invented index", "one vote", "different word", "wording", "wrong diagnosis"])(
  "won't change the reading for a %s",
  async fault => {
    const calls = panel(i => {
      const rated = fault === "wording" ? { ...miss, wording: "fail" }
        : fault === "wrong diagnosis" ? { ...good, performance: "flat" } : miss;
      const c = { ...chooseReading };
      if (fault === "invented index") c.choice = 3;
      if (fault === "wrong turn") c.turn = 2;
      if (fault === "different word" && i === 1) c.choice = 2;
      const abstain = (fault === "one vote" && i > 0) || (fault === "different word" && i === 2);
      return listen("neither", [rated], abstain ? [] : [c]);
    });
    const approval = options();
    await expect(auditionScene(readingScene, take(), approval)).rejects.toThrow();
    expect(approval.retake).not.toHaveBeenCalled();
    expect(calls).toHaveLength(3);
  },
);

it("holds a correction when one listener still hears a dropped word on the winner", async () => {
  panel(
    () => listen("neither", [miss], [chooseReading]),
    i => i === 1 ? listen("A", [{ ...good, wording: "fail" }, miss]) : listen("B", [miss, good]),
  );
  const approval = options();
  await expect(auditionScene(readingScene, take(), approval)).rejects.toThrow("quality");
  expect(approval.retake).toHaveBeenCalledOnce();
});

it("can fix two terms in one line in one retake, with separate votes for each", async () => {
  const other = { ...chooseReading, choice: 2 };
  panel(
    i => listen("neither", [miss], i === 0 ? [chooseReading] : i === 1 ? [other] : [chooseReading, other]),
    i => i === 1 ? listen("A", [good, miss]) : listen("B", [miss, good]),
  );
  const approval = options();
  const result = await auditionScene(readingScene, take(), approval);
  expect(approval.retake).toHaveBeenCalledExactlyOnceWith(
    [{ ...readingScene.spans[0], text: "“VEH-lee or NAH-rah?”" }, readingScene.spans[1]], [1, 2],
  );
  expect(result.readings?.map(r => r.spoken)).toEqual(["VEH-lee", "NAH-rah"]);
});

it.each([chooseReading, { turn: 1, change: "warm" }])("rejects duplicate or mixed corrections on one turn", async c => {
  panel(() => listen("neither", [miss], [chooseReading, c]));
  const approval = options();
  await expect(auditionScene(readingScene, take(), approval)).rejects.toThrow();
  expect(approval.retake).not.toHaveBeenCalled();
});

it.each(["missing", "duplicate", "absent audio"])("rejects a %s saved comparison choice before listening", async fault => {
  const calls = panel(() => listen());
  await expect(auditionScene(readingScene, take(), { ...options(),
    comparison: fault === "absent audio" ? undefined : take(3100),
    comparisonChoices: fault === "missing" ? [3] : fault === "duplicate" ? [1, 1] : [1],
  })).rejects.toThrow("quality");
  expect(calls).toHaveLength(0);
});

it.each(["silent", "reversed", "missing", "invalid cut", "empty"])(
  "stops a %s passage seek before sending otherwise audible audio for review",
  async fault => {
    const requests = panel(() => listen());
    const sample = take();
    if (fault === "silent") sample.pcm.fill(0, 48000);
    if (fault === "reversed") sample.timings[1].startFrame = 0;
    if (fault === "missing") sample.timings.pop();
    if (fault === "invalid cut") sample.timings[1].cutBefore = 48000;
    if (fault === "empty") sample.timings[1].endFrame = sample.timings[1].startFrame;
    await expect(auditionScene(scene, sample, options())).rejects.toThrow("quality");
    expect(requests).toHaveLength(0);
  },
);
