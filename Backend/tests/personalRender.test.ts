// @vitest-environment node
import { mkdtemp, readFile, readdir, rm, stat, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { tmpdir } from "node:os";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import type { DirectorRequest } from "../convex/director";
import { needsDirector, readTranscript, sha } from "../personal/book";
import { openLibrary, render } from "../personal/render";
import { measure } from "../personal/estimate";
import { exclusive } from "../personal/storage";
import { connectDirector } from "../personal/inference";

const voices = [{ voiceId: "n", language: "en", style: "Warm and low" }, { voiceId: "a", language: "en", style: "Upbeat" }];
const cast = { roles: [
  { roleId: "narrator", description: "Warm", aliases: [], voiceId: "n" },
  { roleId: "visitor", description: "Bright", aliases: ["Aya"], voiceId: "a" },
], pronunciations: [] };
const send = vi.fn(async (request: DirectorRequest) => {
  const { spans } = JSON.parse(request.input);
  const result = spans ? {
    roles: [], pronunciations: [], spans: spans.map((s: { id: string; text: string }) => ({
      id: s.id, roleId: "visitor", kind: s.text.includes("“") ? "dialogue" : "narration",
      delivery: "neutral", pause: "none", uncertain: false, dependsOnContext: false,
    })),
  } : cast;
  return { status: "completed", output: [{ type: "message", status: "completed", role: "assistant",
    content: [{ type: "output_text", text: JSON.stringify(result) }] }] };
});

function wave(order: { inputs: { text: string; voice_id: string }[] }) {
  const characters: string[] = [], starts: number[] = [], ends: number[] = [];
  const voice_segments = order.inputs.map(({ text, voice_id }, i) => {
    const start = characters.length;
    for (const ch of text) {
      starts.push(characters.length / 100 + i * 0.1);
      characters.push(ch);
      ends.push(characters.length / 100 + i * 0.1);
    }
    return { voice_id, dialogue_input_index: i, character_start_index: start, character_end_index: characters.length,
      start_time_seconds: starts[start], end_time_seconds: ends.at(-1)! };
  });
  const pcm = new Int16Array(Math.round(ends.at(-1)! * 24_000));
  for (const part of voice_segments) pcm.fill(600, Math.round(part.start_time_seconds * 24000), Math.round(part.end_time_seconds * 24000));
  return Response.json({ voice_segments, audio_base64: Buffer.from(pcm.buffer).toString("base64"),
    alignment: { characters, character_start_times_seconds: starts, character_end_times_seconds: ends } });
}
const synth = vi.fn<typeof fetch>(async (_url, init) => wave(JSON.parse(String(init?.body))));
let dir: string;
let output: string;
function book(texts = ["A paper boat moved.", "“Hello!”", "She waved."], chapters = [0]) {
  return readTranscript({ editionID: sha(JSON.stringify(texts)), work: sha("Demo edition"), language: "en", offset: 2,
    title: "Demo", model: "gpt-6.3-astra", texts, chapters, passages: texts.map(t => ({ hash: sha(t), count: [...t].length })) });
}
const options = { voices, send, elevenKey: "private-voice-key" };
beforeEach(async () => {
  dir = await mkdtemp(join(tmpdir(), "katari-test-"));
  output = join(dir, "Demo.katariaudio");
  vi.stubGlobal("fetch", synth);
});
afterEach(async () => {
  vi.unstubAllGlobals();
  vi.clearAllMocks();
  await rm(dir, { recursive: true, force: true });
});

async function manifest(file = output) {
  const bytes = await readFile(file);
  expect(bytes.subarray(0, 13).toString()).toBe("KatariAudio1\n");
  const size = bytes.readUInt32LE(13);
  const header = JSON.parse(bytes.subarray(17, 17 + size).toString());
  let index = 17 + size;
  for (const part of header.parts) {
    const end = index + 44 + part.frames * 2;
    expect(bytes.subarray(index, index + 4).toString()).toBe("RIFF");
    expect(sha(bytes.subarray(index, end))).toBe(part.sha256);
    index = end;
  }
  expect(index).toBe(bytes.length);
  expect(bytes.includes("private-voice-key")).toBe(false);
  expect(bytes.includes("paper boat")).toBe(false);
  return header;
}

it("writes a private, aligned cast recording and can export it again without either provider", async () => {
  const first = await openLibrary(dir, book());
  await render(first, output, options);
  expect(send).toHaveBeenCalledTimes(2);
  expect(synth).toHaveBeenCalledTimes(1);
  expect(JSON.parse(String(synth.mock.calls[0][1]?.body)).inputs.map((s: {voice_id: string}) => s.voice_id)).toEqual(["n","a","n"]);
  const header = await manifest();
  expect(header).toMatchObject({ editionID: book().editionID, offset: 2, model: "gpt-6.3-astra",
    passageHashes: book().passages.map(p => p.hash),
    cast: [{ id: "narrator", name: "Narrator", voice: "Warm and low" }, { id: "visitor", name: "Aya", voice: "Upbeat" }] });
  expect(header.parts[0].starts).toEqual([0, 6960, 11280]);
  expect((await stat(output)).mode & 0o077).toBe(0);
  const next = await openLibrary(dir, book());
  expect((await measure(next.production, next.voices)).directorCalls).toBe(0);
  await render(next, output + ".katariaudio");
  expect(await readFile(output + ".katariaudio")).toEqual(await readFile(output));
  expect(synth).toHaveBeenCalledTimes(1);
  expect(send).toHaveBeenCalledTimes(2);
});

it("charges only for the inserted line and preserves the actor and quiet edits in a revised EPUB", async () => {
  await render(await openLibrary(dir, book()), output, options);
  const updated = book(["A paper boat moved.", "“Hello!”", "“Late?”", "She waved."]);
  const library = await openLibrary(dir, updated);
  expect(library.production.reused).toBe(3);
  const result = await measure(library.production, library.voices);
  expect(result).toMatchObject({ spoken: 7, directorCalls: 1 });
  const second = output + ".katariaudio";
  await render(library, second, options);
  expect(send).toHaveBeenCalledTimes(3);
  expect(synth).toHaveBeenCalledTimes(2);
  expect(JSON.parse(String(synth.mock.calls[1][1]?.body)).inputs).toEqual([{ text: "“Late?”", voice_id: "a" }]);
  expect((await manifest(second)).parts.map((p: {first:number}) => p.first)).toEqual([0,2,3]);
});

it("synthesizes no ornamental separators, and preserves all anchors and chapter boundaries", async () => {
  const source = book(["One", "☆", "Two", "Three"], [0, 3]);
  await render(await openLibrary(dir, source), output, options);
  expect(synth).toHaveBeenCalledTimes(3);
  expect((await manifest()).parts[1]).toMatchObject({ first: 1, starts: [0], frames: 12000 });
});

it("halts after an uncertain outcome and requires reconciliation before any new provider call", async () => {
  synth.mockRejectedValueOnce(new Error("private body"));
  await expect(render(await openLibrary(dir, book()), output, options)).rejects.toThrow();
  const next = await openLibrary(dir, book());
  expect(next.pending).toBe("speech");
  await expect(render(next, output, options)).rejects.toThrow(/usage/);
  expect(synth).toHaveBeenCalledTimes(1);
  expect(send).toHaveBeenCalledTimes(2);
  expect(await readdir(dir)).not.toContain("Demo.katariaudio");
  await next.reconcile();
  const retry = await openLibrary(dir, book());
  expect(needsDirector(retry.production)).toBe(false);
  const retryQuote = await measure(retry.production, retry.voices);
  expect(retryQuote.directorCalls).toBe(0);
  expect(retryQuote.api.typical).toBe(0);
  await render(retry, output, { voices, elevenKey: options.elevenKey });
  expect(send).toHaveBeenCalledTimes(2);
  expect(synth).toHaveBeenCalledTimes(2);
});

it("resumes the right occurrence of identical chapters and uses the saved directions only for that position", async () => {
  const source = book(["“Yes.”", "“Yes.”"], [0, 1]);
  synth.mockImplementationOnce(async (_url, init) => wave(JSON.parse(String(init?.body))))
    .mockResolvedValueOnce(new Response(null, { status: 429 }));
  await expect(render(await openLibrary(dir, source), output, options)).rejects.toThrow();
  const second = await openLibrary(dir, source);
  expect(second.production.reused).toBe(1);
  expect(second.production.scenes[0].source).toBeDefined();
  expect(second.production.scenes[1].source).toBeUndefined();
  expect((await measure(second.production, second.voices)).directorCalls).toBe(0);
  const first = await openLibrary(dir, { ...book(["“Yes.”"]), editionID: source.editionID });
  expect(first.production.reused).toBe(1);
  await render(second, output, { voices, elevenKey: options.elevenKey });
  expect(send).toHaveBeenCalledTimes(3);
  expect(synth).toHaveBeenCalledTimes(3);
});

it("finds a reordered title or author by strong passage overlap and saves revised takes with the existing cast", async () => {
  const lines = ["A little boat set off at dusk.", "Lanterns swung in the dark.", "Water swept the stones.",
    "The ferryman called out.", "He heard the echo."];
  await render(await openLibrary(dir, book(lines)), output, options);
  const revision = { ...book([...lines.slice(0, 3), "A new line.", ...lines.slice(3)]), work: sha("alternate title") };
  const revised = await openLibrary(dir, revision);
  expect(revised.production.reused).toBe(lines.length);
  expect(revised.voices).toEqual(voices);
  expect(revised.production.cast).toEqual(cast);
  await render(revised, output + ".katariaudio", options);
  expect(JSON.parse(String(synth.mock.calls[1][1]?.body)).inputs).toEqual([{ text: "A new line.", voice_id: "n" }]);
  expect(send).toHaveBeenCalledTimes(3);
  expect((await openLibrary(dir, revision)).production.reused).toBe(lines.length + 1);
  const elsewhere = { ...revision, work: sha("unrelated"), language: "ja" };
  expect((await openLibrary(dir, elsewhere)).production.reused).toBe(0);
  const partial = { ...book(lines.slice(0, 2)), work: sha("boilerplate") };
  expect((await openLibrary(dir, partial)).production.reused).toBe(0);
  expect((await openLibrary(join(dir, "other"), revision)).production.reused).toBe(0);
});

it("rejects a contextual preview after the previous or following attribution outside its range changes", async () => {
  const initial = readTranscript({ ...book(["“Yes.”"]), edges: { previous: sha("Mira said"), next: sha("She left.") } });
  send.mockImplementationOnce(async () => ({ status: "completed", output: [{ type: "message", status: "completed",
    role: "assistant", content: [{ type: "output_text", text: JSON.stringify(cast) }] }] }))
    .mockImplementationOnce(async () => ({ status: "completed", output: [{ type: "message", status: "completed",
      role: "assistant", content: [{ type: "output_text", text: JSON.stringify({ roles: [], pronunciations: [], spans: [
        { id: "s0", roleId: "visitor", kind: "dialogue", delivery: "neutral", pause: "none", uncertain: false, dependsOnContext: true },
      ] }) }] }] }));
  await render(await openLibrary(dir, initial), output, options);
  expect((await openLibrary(dir, initial)).production.reused).toBe(1);
  // The same words are now available to the director, who can resolve a previously uncertain speaker.
  const chapter = { ...book(["Mira said", "“Yes.”", "She left."]), editionID: initial.editionID, offset: 1 };
  expect((await openLibrary(dir, chapter)).production.reused).toBe(0);
  for (const change of [{ previous: sha("The ferryman said") }, { next: sha("He left.") }]) {
    const revised = { ...initial, editionID: sha("revision"), edges: { ...initial.edges, ...change } };
    expect((await openLibrary(dir, revised)).production.reused).toBe(0);
  }
});

it("will not upload anything when there is no approval or the export exists", async () => {
  const library = await openLibrary(dir, book());
  await expect(render(library, output)).rejects.toThrow();
  await writeFile(output, "my original");
  await expect(render(library, output, options)).rejects.toThrow();
  expect(await readFile(output, "utf8")).toBe("my original");
  expect(send).not.toHaveBeenCalled();
  expect(synth).not.toHaveBeenCalled();
});

it("verifies the destination before sending any paid request", async () => {
  const library = await openLibrary(dir, book());
  await expect(render(library, join(dir, "absent", "Demo.katariaudio"), options)).rejects.toThrow(/output/);
  expect(send).not.toHaveBeenCalled();
  expect(synth).not.toHaveBeenCalled();
});

it.runIf(process.platform === "darwin")("holds one Mac lock across the whole operation and releases it on error", async () => {
  await expect(exclusive(dir, async () => {
    await expect(exclusive(dir, async () => true)).rejects.toThrow(/already working/);
    throw new Error("interrupted");
  })).rejects.toThrow("interrupted");
  expect(await exclusive(dir, async () => "done")).toBe("done");
});

it("can resume a clearly refused ChatGPT plan request without charging an API key or guessing about an interruption", async () => {
  const models = Response.json({ models: [{ slug: "gpt-6.3-astra", display_name: "Astra", visibility: "list" }] });
  const fetcher = vi.fn<typeof fetch>().mockResolvedValueOnce(models)
    .mockResolvedValueOnce(Response.json({ error: { code: "subscription_sharing_usage_limit_exceeded" } }, { status: 429 }));
  vi.stubGlobal("fetch", fetcher);
  const plan = { accessToken: async () => "plan" };
  const direct = await connectDirector({ plan }, "gpt-6.3-astra");
  await expect(render(await openLibrary(dir, book()), output, { ...options, send: direct })).rejects.toThrow(/paused/);
  expect((await openLibrary(dir, book())).pending).toBeUndefined();
  expect(fetcher).toHaveBeenCalledTimes(2);
  expect(send).not.toHaveBeenCalled();
});

it("unknown casting results cannot be retried by changing the selection", async () => {
  send.mockRejectedValueOnce(new Error("do not expose"));
  await expect(render(await openLibrary(dir, book()), output, options)).rejects.toThrow();
  const next = await openLibrary(dir, book(["One new line"]));
  expect(next.pending).toBe("casting");
  await expect(render(next, output, options)).rejects.toThrow();
  expect(send).toHaveBeenCalledTimes(1);
  expect(synth).not.toHaveBeenCalled();
});
