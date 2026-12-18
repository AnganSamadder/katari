import { afterEach, expect, it, vi } from "vitest";
import { characterCount, dialogueRequest, renderScene, SynthesisError, wav } from "../convex/synthesis";

afterEach(() => {
  vi.unstubAllGlobals();
  vi.useRealTimers();
});

const spans = [
  { passageIndex: 7, text: "「待𠮷」", voiceId: "m" },
  { passageIndex: 7, text: "と言った。", voiceId: "n" },
  { passageIndex: 8, text: "「待𠮷」", voiceId: "f" },
];
const sampleRate = 24_000;

function recording() {
  // The astral character counts as one alignment entry. Turns touch at
  // 100 ms, then there is 100 ms of silence before the repeated dialogue.
  const characters = [..."「待𠮷」と言った。「待𠮷」"];
  const samples = new Int16Array(9600);
  samples.fill(-3500, 0, 4800);
  samples.fill(2500, 7200);
  const times = [0, 600, 1200, 1800, 2400, 2880, 3360, 3840, 4320, 7200, 7800, 8400, 9000];
  const alignment = {
    characters,
    character_start_times_seconds: times.map(t => t / sampleRate),
    character_end_times_seconds: times.map((_, i) => (i === 8 ? 4800 : times[i + 1] ?? 9600) / sampleRate),
  };
  return {
    audio_base64: btoa(String.fromCharCode(...new Uint8Array(samples.buffer))),
    alignment,
    normalized_alignment: structuredClone(alignment),
    voice_segments: [
      { dialogue_input_index: 0, voice_id: "m", character_start_index: 0, character_end_index: 4,
        start_time_seconds: 0, end_time_seconds: 0.1 },
      { dialogue_input_index: 1, voice_id: "n", character_start_index: 4, character_end_index: 9,
        start_time_seconds: 0.1, end_time_seconds: 0.2 },
      { dialogue_input_index: 2, voice_id: "f", character_start_index: 9, character_end_index: 13,
        start_time_seconds: 0.3, end_time_seconds: 0.4 },
    ],
  };
}

function stub(response: Response) {
  const fetch = vi.fn<typeof globalThis.fetch>().mockResolvedValue(response);
  vi.stubGlobal("fetch", fetch);
  return fetch;
}

it("posts exact v4 turns once and maps mixed voices to passage frames and a quiet splice", async () => {
  const fetch = stub(Response.json(recording(), { headers: { "request-id": "take", "character-cost": "13" } }));
  const result = await renderScene("key", spans, "ja-JP", "昨日", "明日");
  expect(fetch).toHaveBeenCalledTimes(1);
  const [url, options] = fetch.mock.calls[0];
  expect(url).toBe("https://api.elevenlabs.io/v1/text-to-dialogue/with-timestamps?output_format=pcm_24000");
  expect(options).toMatchObject({ method: "POST", redirect: "error", headers: { "xi-api-key": "key" } });
  expect(JSON.parse(String(options?.body))).toEqual({
    model_id: "eleven_v4", language_code: "ja", apply_text_normalization: "off",
    inputs: spans.map(s => ({ text: s.text, voice_id: s.voiceId })),
    previous_text: "昨日", future_text: "明日",
  });
  expect(result.requestId).toBe("take");
  expect(result.characterCost).toBe(13);
  expect(result.frames).toBe(9600);
  expect(result.timings).toEqual([
    { passage: 7, startFrame: 0, endFrame: 4800, cutBefore: 0 },
    { passage: 8, startFrame: 7200, endFrame: 9600, cutBefore: 6000 },
  ]);
  const cut = result.timings[1].cutBefore!;
  const tail = result.pcm.subarray(cut * 2);
  const clip = wav(tail);
  const view = new DataView(clip.buffer);
  expect(new TextDecoder().decode(clip.slice(0, 4))).toBe("RIFF");
  expect(new TextDecoder().decode(clip.slice(8, 16))).toBe("WAVEfmt ");
  expect(view.getUint32(4, true)).toBe(clip.length - 8);
  expect(view.getUint16(22, true)).toBe(1);
  expect(view.getUint32(24, true)).toBe(sampleRate);
  expect(view.getUint16(34, true)).toBe(16);
  expect(view.getUint32(40, true)).toBe(7200);
  expect(clip.subarray(44)).toEqual(tail);
  expect(view.getInt16(44 + (7200 - cut) * 2, true)).toBe(2500);
  expect(() => wav(tail.subarray(1))).toThrow();
});

it("separates trusted directions from literal brackets and bounds adjacent context by code point", () => {
  const input = { passageIndex: 0, voiceId: "n", text: "[cough]𠮷", delivery: "calm", pause: "short" };
  const before = "𠮷".repeat(100);
  const after = "［A］" + "𠮷".repeat(97);
  const request = dialogueRequest([input], "en", "x" + before, "[A]" + "𠮷".repeat(98));
  expect(request.previous_text).toBe(before);
  expect(request.future_text).toBe(after);
  expect(request.inputs).toEqual([{ voice_id: "n", text: "[calm] ［cough］𠮷 [short pause]" }]);
  expect(characterCount(request)).toBe(29);
  expect(input.text).toBe("[cough]𠮷");
  const text = "𠮷".repeat(2000);
  expect(dialogueRequest([{ ...input, text }], "ja").inputs[0].text).toBe(text);
});

it("rejects invalid inputs before dispatch", async () => {
  const fetch = stub(Response.json({}));
  const input = spans[0];
  for (const invalid of [
    [], [{ ...input, text: "力".repeat(2001) }], [{ ...input, text: "\ud800" }],
    [{ ...input, delivery: "sad] [music" }], [{ ...input, pause: "forever" }],
    [spans[2], input], Array.from({ length: 11 }, (_, i) => ({ ...input, voiceId: String(i) })),
  ]) {
    await expect(renderScene("key", invalid, "ja")).rejects.toMatchObject({ rejected: true });
  }
  expect(fetch).not.toHaveBeenCalled();
});

it("accepts consecutive segments for one turn without adding passage anchors", async () => {
  const data = recording();
  const first = data.voice_segments[0];
  data.voice_segments.splice(0, 1,
    { ...first, character_end_index: 2, end_time_seconds: 0.05 },
    { ...first, character_start_index: 2, start_time_seconds: 0.05 });
  const bytes = new TextEncoder().encode(JSON.stringify(data));
  const split = bytes.indexOf(0xf0) + 1; // network chunk ends inside 𠮷
  stub(new Response(new ReadableStream({ start(controller) {
    controller.enqueue(bytes.slice(0, split));
    controller.enqueue(bytes.slice(split));
    controller.close();
  } })));
  const { timings } = await renderScene("key", spans, "ja");
  expect(timings).toHaveLength(2);
  expect(timings[1].cutBefore).toBe(6000);
});

it("blocks editing at an audible breath or overlapping voices", async () => {
  const breath = recording();
  const binary = atob(breath.audio_base64);
  breath.audio_base64 = btoa(binary.slice(0, 12000) + "\x00\x77" + binary.slice(12002));
  const overlap = recording();
  overlap.voice_segments[1].end_time_seconds = 0.31;
  for (const data of [breath, overlap]) {
    stub(Response.json(data));
    const { timings } = await renderScene("key", spans, "ja");
    expect(timings[1].cutBefore).toBeNull();
  }
});

it("locates a quiet cut when the provider assigns the pause to an adjacent turn", async () => {
  const data = recording();
  data.voice_segments[1].end_time_seconds = 0.3;
  stub(Response.json(data));
  const { timings } = await renderScene("key", spans, "ja");
  expect(timings[1].cutBefore).toBe(6600);
  expect(timings[0].endFrame).toBe(6600);
  expect(timings[1].startFrame).toBe(7200);
});

it("allows only explicit tag removal and excludes the tag when checking for audible speech", async () => {
  const input = [{ passageIndex: 0, voiceId: "n", text: "calm", delivery: "calm" }];
  const characters = [..."[calm] calm"];
  const starts = characters.map((_, i) => i / 100);
  const ends = starts.map((_, i) => (i + 1) / 100);
  const data = {
    audio_base64: btoa("\x10\x10".repeat(2640)),
    alignment: { characters, character_start_times_seconds: starts, character_end_times_seconds: ends },
    normalized_alignment: {
      characters: characters.slice(7),
      character_start_times_seconds: starts.slice(7),
      character_end_times_seconds: ends.slice(7),
    },
    voice_segments: [{ voice_id: "n", dialogue_input_index: 0, character_start_index: 0,
      character_end_index: 11, start_time_seconds: 0, end_time_seconds: 0.11 }],
  };
  stub(Response.json(data));
  await expect(renderScene("key", input, "en")).resolves.toMatchObject({ frames: 2640 });
  data.audio_base64 = btoa("\x10\x10".repeat(1680) + "\0".repeat(1920));
  stub(Response.json(data));
  await expect(renderScene("key", input, "en")).rejects.toMatchObject({ rejected: false });
});

it("quarantines unverified text, voice, timing and PCM without repeating a paid request", async () => {
  const good = recording();
  const { alignment, voice_segments: [first, second, third] } = good;
  for (const changed of [
    { alignment: null },
    { alignment: { ...alignment, characters: [..."「待𠮷」と言った。「違𠮷」"] } },
    { normalized_alignment: { ...alignment, characters: [..."「待𠮷」と言った。「違𠮷」"] } },
    { normalized_alignment: { ...alignment, character_start_times_seconds: alignment.character_start_times_seconds.with(1, 0.024) } },
    { alignment: { ...alignment, character_start_times_seconds: [0] } },
    { alignment: { ...alignment, character_end_times_seconds: alignment.character_end_times_seconds.with(2, 0.01) } },
    { voice_segments: [first, second] },
    { voice_segments: [first, second, { ...third, character_start_index: 10 }] },
    { voice_segments: [first, second, { ...third, dialogue_input_index: 0 }] },
    { voice_segments: [first, second, { ...third, voice_id: "m" }] },
    { voice_segments: [first, second, { ...third, start_time_seconds: 0.39 }] },
    { voice_segments: [first, second, { ...third, end_time_seconds: 0.42 }] },
    { audio_base64: "!" }, { audio_base64: "AA==" }, { audio_base64: good.audio_base64.slice(0, -4) },
    { audio_base64: good.audio_base64 + good.audio_base64 },
    { audio_base64: btoa("RIFF" + atob(good.audio_base64).slice(4)) },
    { audio_base64: btoa("\0".repeat(19200)) },
  ]) {
    const fetch = stub(Response.json({ ...good, ...changed }, { headers: { "request-id": "take" } }));
    await expect(renderScene("key", spans, "ja")).rejects.toMatchObject({ rejected: false, requestId: "take" });
    expect(fetch).toHaveBeenCalledTimes(1);
  }
});

it("distinguishes rejected requests from uncertain outcomes and redacts provider diagnostics", async () => {
  for (const status of [401, 422, 429, 408, 500, 502]) {
    const fetch = stub(new Response("private text", { status }));
    await expect(renderScene("key", spans, "ja")).rejects.toEqual(new SynthesisError([401, 422, 429].includes(status)));
    expect(fetch).toHaveBeenCalledTimes(1);
  }
  const fetch = vi.fn().mockRejectedValue(new Error("private text"));
  vi.stubGlobal("fetch", fetch);
  await expect(renderScene("key", spans, "ja")).rejects.toEqual(new SynthesisError(false));
  expect(fetch).toHaveBeenCalledTimes(1);
});

it("stops reading a large response even without a content-length header", async () => {
  const cancel = vi.fn();
  const chunk = new Uint8Array(1024 * 1024);
  const stream = new ReadableStream({ pull(controller) { controller.enqueue(chunk); }, cancel });
  stub(new Response(stream));
  await expect(renderScene("key", spans, "ja")).rejects.toMatchObject({ rejected: false });
  expect(cancel).toHaveBeenCalledTimes(1);
});

it("treats a timed out dispatch as potentially billable and never retries it", async () => {
  vi.useFakeTimers();
  const fetch = vi.fn<typeof globalThis.fetch>((_, options) => new Promise((_, reject) => {
    options!.signal!.addEventListener("abort", () => reject(new Error("aborted")));
  }));
  vi.stubGlobal("fetch", fetch);
  const result = expect(renderScene("key", spans, "ja")).rejects.toMatchObject({ rejected: false });
  await vi.advanceTimersByTimeAsync(180_000);
  await result;
  expect(fetch).toHaveBeenCalledTimes(1);
  expect(vi.getTimerCount()).toBe(0);
});

it("keeps expressive delivery outside literal words and the dictionary version fixed", async () => {
  const span = { passageIndex: 0, text: "[mad] I said wait.", delivery: "skeptical", voiceId: "n" };
  expect(dialogueRequest([span], "en").inputs[0].text).toBe("[skeptical] ［mad］ I said wait.");
  expect(() => dialogueRequest([{ ...span, delivery: "clear] [add effects" }], "en")).toThrow();
  const never = stub(Response.json(recording()));
  await expect(
    renderScene("key", spans, "ja", "", "", Array(4).fill({ pronunciation_dictionary_id: "safe", version_id: "v1" })),
  ).rejects.toThrow();
  expect(never).not.toHaveBeenCalled();
});

it("finishes precisely one omitted silent v4 punctuation frame and rejects missing speech or a noisy ending", async () => {
  const sample = (ending: string, noisy = false) => {
    const samples = new Int16Array(4800);
    samples.fill(4500, 0, noisy ? 4800 : 3600);
    const alignment = {
      characters: ["A", ending],
      character_start_times_seconds: [0, 0.15],
      character_end_times_seconds: [0.15, 0.28],
    };
    const payload = {
      audio_base64: btoa(String.fromCharCode(...new Uint8Array(samples.buffer))),
      alignment,
      normalized_alignment: alignment,
      voice_segments: [
        {
          voice_id: "a",
          dialogue_input_index: 0,
          character_start_index: 0,
          character_end_index: 2,
          start_time_seconds: 0,
          end_time_seconds: 0.28,
        },
      ],
    };
    stub(Response.json(payload));
    return renderScene("key", [{ passageIndex: 0, text: "A" + ending, voiceId: "a" }], "en");
  };
  await expect(sample(".")).resolves.toMatchObject({ frames: 6720 });
  await expect(sample("h")).rejects.toThrow();
  await expect(sample(".", true)).rejects.toThrow();
});

it("pads an incomplete final pause only after the last word and a verified quiet tail", async () => {
  const line = { passageIndex: 0, text: "Go.", voiceId: "a", pause: "long" };
  const characters = [...dialogueRequest([line], "en").inputs[0].text];
  const take = (pauseAt: number, soundUntil = 2400, end = 0.48, bracketAt = 0.36, gap = 0, openAt?: number) => {
    const pcm = new Int16Array(9600);
    pcm.fill(2500, 0, soundUntil);
    const pause = characters.slice(3).map((_, i) => pauseAt + (bracketAt - pauseAt) * i / (characters.length - 4));
    if (openAt !== undefined) {
      for (let i = 1; i < pause.length; i++)
        pause[i] = openAt + (bracketAt - openAt) * (i - 1) / (pause.length - 2);
    }
    const times = [0, 0.05, 0.09, ...pause, end];
    const alignment = {
      characters, character_start_times_seconds: times.slice(0, -1), character_end_times_seconds: times.slice(1),
    };
    alignment.character_start_times_seconds[3] += gap;
    stub(Response.json({
      audio_base64: btoa(String.fromCharCode(...new Uint8Array(pcm.buffer))),
      alignment, normalized_alignment: alignment,
      voice_segments: [{ voice_id: "a", dialogue_input_index: 0, character_start_index: 0,
        character_end_index: characters.length, start_time_seconds: 0, end_time_seconds: end }],
    }));
    return renderScene("key", [line], "en");
  };
  const result = await take(0.194);
  expect(result.frames).toBe(11520);
  expect(result.pcm.subarray(0, 4800)).toEqual(new Uint8Array(new Int16Array(2400).fill(2500).buffer));
  expect(result.pcm.subarray(9600 * 2).every(byte => byte === 0)).toBe(true);
  await expect(take(0.107, 3300)).resolves.toMatchObject({ frames: 11520 });
  await expect(take(0.4, 2400, 0.48, 0.45)).resolves.toMatchObject({ frames: 11520 });
  // Exactly aligned is safe only with a contiguous, already quiet ending.
  await expect(take(0.194, 2400, 0.48, 0.4)).resolves.toMatchObject({ frames: 11520 });
  // Some takes finish the separating space, then start the entire tag at EOF.
  const completed = await take(0.19, 3100, 0.48, 0.47, 0, 0.4);
  expect(completed.frames).toBe(11520);
  expect(completed.pcm.subarray(19200).every(byte => byte === 0)).toBe(true);
  await expect(take(0.19, 8401, 0.48, 0.47, 0, 0.4)).rejects.toMatchObject({ rejected: false });
  await expect(take(0.19, 3100, 0.48, 0.47, 0, 9601 / 24000)).rejects.toMatchObject({ rejected: false });
  await expect(take(0.194, 8401, 0.48, 0.4)).rejects.toMatchObject({ rejected: false });
  await expect(take(0.194, 2400, 0.48, 9601 / 24000)).rejects.toMatchObject({ rejected: false });
  await expect(take(0.401, 2400, 0.48, 0.45)).rejects.toMatchObject({ rejected: false });
  await expect(take(0.194, 8500)).rejects.toMatchObject({ rejected: false });
  await expect(take(0.194, 7300, 0.48, 0.30)).rejects.toMatchObject({ rejected: false });
  await expect(take(0.194, 2400, 0.48, 0.41)).rejects.toMatchObject({ rejected: false });
  await expect(take(0.194, 2400, 0.48, 0.36, 0.005)).rejects.toMatchObject({ rejected: false });
  await expect(take(0.194, 2400, 0.56)).rejects.toMatchObject({ rejected: false });
});

it("directs changes of mind with bounded cues while leaving the printed tag literal", () => {
  const text = "“[proud] まだ?”";
  for (const delivery of ["confident", "proud", "puzzled", "curious", "startled", "reassuring", "suspicious"]) {
    const row = { passageIndex: 0, voiceId: "a", text, delivery };
    const order = dialogueRequest([row], "ja", "", "", true);
    expect(order.inputs).toEqual([{ voice_id: "a", text: "[" + delivery + "] “［proud］ まだ?”" }]);
    expect(characterCount(order)).toBe([...text].length + delivery.length + 3);
    expect(() => dialogueRequest([{ ...row, text: "a".repeat(1996) }], "ja", "", "", true)).toThrow(SynthesisError);
    expect(() => dialogueRequest([{ ...row, delivery: delivery + "] [laughs" }], "ja")).toThrow(SynthesisError);
  }
});
