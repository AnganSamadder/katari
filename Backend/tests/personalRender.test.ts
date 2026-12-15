// @vitest-environment node
import { chmod, mkdir, mkdtemp, readFile, readdir, rm, stat, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { tmpdir } from "node:os";
import { convexTest } from "convex-test";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import schema from "../convex/schema";
import type { DirectorRequest } from "../convex/director";
import { needsDirector, readTranscript, sha } from "../personal/book";
import { openLibrary, render } from "../personal/render";
import { measure } from "../personal/estimate";
import { exclusive } from "../personal/storage";
import * as inference from "../personal/inference";
import * as roster from "../personal/voices";
import * as books from "../personal/book";
import { run } from "../personal/cli";
import { openSeries, seedScore } from "../personal/series";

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
const origin = "https://example.test";
function decode(init?: RequestInit) {
  const data = Buffer.from(init!.body as Uint8Array);
  const end = 4 + data.readUInt32LE();
  return { header: JSON.parse(data.subarray(4, end).toString()), audio: data.subarray(end) };
}
const upload = vi.fn<typeof fetch>(async (_, init) => {
  const { creation, index, sha256 } = decode(init).header;
  return Response.json({ archived: true, creation, index, sha256 });
});
function withArchive(provider: typeof fetch): typeof fetch {
  return async (url, init) => {
    if (!String(url).startsWith(origin + "/")) return provider(url, init);
    if (String(url) === origin + "/v1/audiobooks/archiveStatus") return Response.json({
      owner: sha(new Headers(init?.headers).get("X-Katari-Key")!), enabled: true,
    });
    return upload(url, init);
  };
}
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
  vi.stubEnv("KATARI_AUDIOBOOK_URL", origin);
  vi.stubGlobal("fetch", withArchive(synth));
});
afterEach(async () => {
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  vi.unstubAllEnvs();
  vi.clearAllMocks();
  await rm(dir, { recursive: true, force: true });
});

it("resumes a committed Mac upload through Convex HTTP after losing the first receipt", async () => {
  const backend = convexTest(schema, import.meta.glob("../convex/**/*.{ts,js}"));
  vi.stubEnv("KATARI_ARCHIVE_DAILY_BYTES", "10000000");
  let loseReceipt = true;
  vi.stubGlobal("fetch", async (url: string, init: RequestInit) => {
    if (!String(url).startsWith(origin + "/")) return synth(url, init);
    const path = new URL(url).pathname;
    const response = await backend.fetch(path, init);
    if (loseReceipt && path.endsWith("/archive") && response.ok) {
      loseReceipt = false;
      throw new Error("lost receipt");
    }
    return response;
  });
  const log = vi.spyOn(console, "log").mockImplementation(() => {});
  vi.spyOn(books, "importBook").mockResolvedValue(book(["One.", "☆", "End of the tale."]));
  vi.spyOn(inference, "connectDirector").mockResolvedValue(send);
  vi.spyOn(roster, "checkRoster").mockResolvedValue({ voices, remaining: 500, balance: "500", tier: "free" });
  vi.stubEnv("ELEVENLABS_API_KEY", "private-voice-key");
  await run(["render", "test.epub", "--output", output], dir, async () => "RECORD AND BACK UP CHATGPT gpt-6.3-astra 3-5");
  const rows = () => backend.run(ctx => ctx.db.query("recordings").collect());
  expect(await rows()).toMatchObject([{ source: "mac", saved: 1, count: 3 }]);
  vi.stubEnv("KATARI_ARCHIVE_DAILY_BYTES", "0");
  await expect(run(["archive-retry"], dir)).rejects.toThrow(/Backups pending/);
  const root = join(dir, "account-personal", "recordings");
  const directory = join(root, (await readdir(root))[0]);
  const index = JSON.parse(await readFile(join(directory, "index.json"), "utf8"));
  expect(index.takes[0].backup.pending).toHaveLength(2);
  vi.stubEnv("KATARI_ARCHIVE_DAILY_BYTES", "10000000");
  await run(["archive-retry"], dir);
  const saved = await rows();
  expect(saved).toMatchObject([{ saved: 3, count: 3 }]);
  const parts = await backend.run(ctx => ctx.db.query("recordingParts").collect());
  expect(parts.map(p => p.first)).toEqual([2, 3, 4]);
  expect(parts.map(p => p.sha256)).toEqual((await manifest()).parts.map((p: { sha256: string }) => p.sha256));
  expect(synth).toHaveBeenCalledTimes(2);
  vi.stubEnv("KATARI_ARCHIVE_DAILY_BYTES", "0");
  log.mockClear();
  await run(["archive-list", "--profile", "other"], dir);
  expect(log.mock.calls.flat().join("\n")).toContain("No private backups");
  expect(log.mock.calls.flat().join("\n")).not.toContain(saved[0].creation);
  await run(["archive-list"], dir);
  expect(log.mock.calls.flat().join("\n")).toContain(saved[0].creation);
  const file = join(directory, parts[0].sha256 + ".wav");
  const original = await readFile(file);
  await rm(file);
  const restore = ["archive-restore", saved[0].creation];
  await expect(run([...restore, "--profile", "other"], dir)).rejects.toThrow(/index/);
  await expect(stat(file)).rejects.toMatchObject({ code: "ENOENT" });
  await run(restore, dir);
  expect(await readFile(file)).toEqual(original);
  expect((await stat(file)).mode & 0o777).toBe(0o600);
  await writeFile(file, "unrelated");
  const gap = join(directory, parts[1].sha256 + ".wav");
  const last = join(directory, parts[2].sha256 + ".wav");
  const expected = await readFile(last);
  await rm(gap);
  await rm(last);
  await backend.run(async ctx => {
    await ctx.storage.delete(parts[1].file);
    await ctx.db.delete(parts[1]._id);
  });
  await expect(run(restore, dir)).rejects.toThrow(/damaged.*missing/i);
  expect(await readFile(file, "utf8")).toBe("unrelated");
  await expect(stat(gap)).rejects.toMatchObject({ code: "ENOENT" });
  expect(await readFile(last)).toEqual(expected);
  expect(synth).toHaveBeenCalledTimes(2);
});

it("discloses the archive before CLI approval and retries an interrupted backup without new provider access", async () => {
  const source = book(["First.", "Last."], [0, 1]);
  const log = vi.spyOn(console, "log").mockImplementation(() => {});
  const imported = vi.spyOn(books, "importBook").mockResolvedValue(source);
  vi.spyOn(inference, "connectDirector").mockResolvedValue(send);
  vi.spyOn(roster, "checkRoster").mockResolvedValue({ voices, remaining: 500, balance: "500", tier: "free" });
  vi.stubEnv("ELEVENLABS_API_KEY", "private-voice-key");
  const args = ["render", "private.epub", "--output", output];
  const client = vi.fn(withArchive(synth));
  vi.stubGlobal("fetch", client);
  await run(["estimate", "private.epub"], dir);
  await run(args, dir, async () => {
    const disclosure = log.mock.calls.flat().join("\n");
    expect(disclosure).toContain(origin);
    expect(disclosure).toMatch(/operator.*access/i);
    expect(disclosure).toMatch(/reused/i);
    return "";
  });
  expect(client).not.toHaveBeenCalled();
  expect(send).not.toHaveBeenCalled();
  upload.mockRejectedValueOnce(new Error("lost acknowledgment"));
  await run(args, dir, async () => "RECORD AND BACK UP CHATGPT gpt-6.3-astra 3-4");
  expect(log.mock.calls.flat().join("\n")).toContain("archive-retry");
  expect((await manifest()).parts).toHaveLength(2);
  expect(upload).toHaveBeenCalledTimes(1);
  const original = upload.mock.calls[0][1]!;
  const { creation, sha256 } = decode(original).header;
  client.mockClear();
  await run([...args.slice(0, -1), output + ".katariaudio"], dir);
  expect(client).not.toHaveBeenCalled();
  imported.mockClear();
  const retry = () => run(["archive-retry"], dir);
  upload.mockResolvedValueOnce(Response.json({ archived: true, creation, sha256, index: 1 }));
  await expect(retry()).rejects.toThrow(/pending/i);
  await retry();
  await retry();
  expect(upload).toHaveBeenCalledTimes(4);
  expect(upload.mock.calls[2][1]?.body).toEqual(original.body);
  expect(upload.mock.calls[2][1]?.headers).toEqual(original.headers);
  expect(decode(upload.mock.calls[3][1]).header).toMatchObject({ creation, index: 1, first: 3 });
  expect(imported).not.toHaveBeenCalled();
  expect(synth).toHaveBeenCalledTimes(2);
  expect(send).toHaveBeenCalledTimes(3);
});

it("a bad index and a missing clip do not prevent other saved clips from reaching the archive", async () => {
  vi.spyOn(console, "log").mockImplementation(() => {});
  const profile = join(dir, "account-personal");
  const first = await openLibrary(profile, { ...book(["Short.", "A different duration."], [0, 1]), work: "1".repeat(64) });
  upload.mockRejectedValueOnce(new Error("offline"));
  await render(first, output, options);
  const second = await openLibrary(profile, { ...book(["Elsewhere."]), work: "2".repeat(64) });
  upload.mockRejectedValueOnce(new Error("offline"));
  await render(second, output + ".katariaudio", options);
  const [one, two] = [first, second].map(lib => lib.state.takes[0]);
  const missing = join(first.directory, one.clips[0].sha256 + ".wav");
  const bytes = await readFile(missing);
  await rm(missing);
  const damaged = join(profile, "recordings", "en-" + "0".repeat(64));
  await mkdir(damaged);
  await writeFile(join(damaged, "index.json"), "{");
  upload.mockClear();
  synth.mockClear();
  send.mockClear();
  const retry = () => run(["archive-retry"], dir);
  await expect(retry()).rejects.toThrow(/index/);
  const recovered = upload.mock.calls.map(([, init]) => decode(init).header);
  expect(recovered).toEqual(expect.arrayContaining([
    expect.objectContaining({ creation: one.backup!.creation, index: 1, sha256: one.clips[1].sha256 }),
    expect.objectContaining({ creation: two.backup!.creation, index: 0 }),
  ]));
  expect(recovered).toHaveLength(2);
  await run(["archive-restore", two.backup!.creation], dir);
  await rm(damaged, { recursive: true });
  await writeFile(missing, bytes);
  await retry();
  expect(upload).toHaveBeenCalledTimes(3);
  expect(decode(upload.mock.calls[2][1]).header).toMatchObject({ creation: one.backup!.creation, index: 0 });
  expect(synth).not.toHaveBeenCalled();
  expect(send).not.toHaveBeenCalled();
});

it("only an explicit approval backs up existing takes from the selected Mac edition", async () => {
  const original = book(["First.", "Last."], [0, 1]);
  vi.spyOn(books, "importBook").mockResolvedValue(original);
  const log = vi.spyOn(console, "log").mockImplementation(() => {});
  const library = await openLibrary(join(dir, "account-personal"), original);
  await render(library, output, options);
  const [take] = library.state.takes;
  delete take.backup; // Previous Mac index format, without consent or model information.
  library.state.takes.push({ ...take, editionID: sha("a different edition") });
  await library.persist();
  upload.mockClear();
  synth.mockClear();
  send.mockClear();
  const args = ["archive-saved", "test.epub"];
  await run(args, dir, async () => "");
  expect(upload).not.toHaveBeenCalled();
  const approval = vi.fn(async () => {
    expect(log.mock.calls.flat().join("\n")).toContain("Katari’s operator");
    return "BACK UP 2 SAVED CLIPS";
  });
  await run(args, dir, approval);
  await run(args, dir, approval);
  expect(approval).toHaveBeenCalledOnce();
  expect(upload).toHaveBeenCalledTimes(2);
  const [a, b] = upload.mock.calls.map(([, init]) => decode(init).header);
  expect(a).toMatchObject({ edition: original.editionID, index: 0, first: 2, count: 2, model: "unknown" });
  expect(a.voices).toContainEqual({ roleId: "narrator", voiceId: "n" });
  expect(b).toMatchObject({ creation: a.creation, index: 1, first: 3 });
  expect(synth).not.toHaveBeenCalled();
  expect(send).not.toHaveBeenCalled();
});

it("lists a profile’s paginated backups and deletes just its selected backup, keeping local audio", async () => {
  vi.spyOn(books, "importBook").mockRejectedValue(new Error("no EPUB"));
  const log = vi.spyOn(console, "log").mockImplementation(() => {});
  const profile = join(dir, "account-personal");
  upload.mockRejectedValueOnce(new Error("lost acknowledgment"));
  await render(await openLibrary(profile, book()), output, options);
  const { creation } = decode(upload.mock.calls[0][1]).header;
  const item = { creation, source: "mac", title: "Demo", count: 1, saved: 1, updated: 100 };
  upload.mockResolvedValueOnce(Response.json({ items: [], next: "next-page" }))
    .mockResolvedValueOnce(Response.json({ items: [item], next: null }))
    .mockResolvedValueOnce(Response.json({}));
  await run(["archive-list"], dir);
  expect(log.mock.calls.flat().join("\n")).toContain(creation);
  await run(["archive-delete", creation], dir);
  await run(["archive-retry"], dir);
  expect(upload.mock.calls.slice(1).map(([url, init]) => [String(url).split("/").at(-1), JSON.parse(String(init?.body))]))
    .toEqual([["archiveList", { cursor: null }], ["archiveList", { cursor: "next-page" }], ["archiveDelete", { creation }]]);
  await render(await openLibrary(profile, book()), output + ".katariaudio");
  expect(await readFile(output + ".katariaudio")).toEqual(await readFile(output));
});

it("lists locally queued takes even offline and never claims an unknown backup was deleted", async () => {
  const log = vi.spyOn(console, "log").mockImplementation(() => {});
  const profile = join(dir, "account-personal");
  upload.mockRejectedValueOnce(new Error("offline"));
  await render(await openLibrary(profile, book()), output, options);
  const { creation } = decode(upload.mock.calls[0][1]).header;
  log.mockClear();
  vi.stubGlobal("fetch", vi.fn().mockRejectedValue(new Error("offline")));
  await expect(run(["archive-list"], dir)).rejects.toThrow(/private archive/);
  expect(log.mock.calls.flat()).toContain(creation);
  vi.stubGlobal("fetch", withArchive(synth));
  upload.mockResolvedValueOnce(Response.json({ items: [], next: null }));
  await expect(run(["archive-delete", "8aee2d96-17fe-4ee9-a08e-5135a0098f09"], dir)).rejects.toThrow(/No matching/);
  expect(upload.mock.calls.every(([url]) => !String(url).endsWith("archiveDelete"))).toBe(true);
  upload.mockResolvedValueOnce(Response.json({}));
  await run(["archive-delete", creation], dir);
  await run(["archive-retry"], dir);
  expect(upload).toHaveBeenCalledTimes(3);
});

it("confirms a remote-only backup under the current profile before deleting it", async () => {
  vi.spyOn(console, "log").mockImplementation(() => {});
  const creation = "673e9237-730d-4455-9673-442e1776ad8d";
  const item = { creation, source: "mac", title: "Earlier book", count: 1, saved: 1 };
  upload.mockResolvedValueOnce(Response.json({ items: [], next: "next" }))
    .mockResolvedValueOnce(Response.json({ items: [item], next: null }))
    .mockResolvedValueOnce(Response.json({}));
  await run(["archive-delete", creation], dir);
  expect(upload.mock.calls.map(([url]) => String(url).split("/").at(-1))).toEqual(["archiveList", "archiveList", "archiveDelete"]);
});

it("keeps keys and pending clips private to their profile, owner and original HTTPS origin", async () => {
  vi.spyOn(books, "importBook").mockRejectedValue(new Error("no EPUB"));
  vi.spyOn(console, "log").mockImplementation(() => {});
  const profile = join(dir, "account-personal");
  upload.mockRejectedValueOnce(new Error("offline"));
  const library = await openLibrary(profile, book());
  await render(library, output, options);
  const key = new Headers(upload.mock.calls[0][1]?.headers).get("X-Katari-Key")!;
  const keyFile = join(profile, (await readdir(profile)).find(file => file.endsWith(".key"))!);
  const index = join(library.directory, "index.json");
  for (const file of [keyFile, index]) expect((await stat(file)).mode & 0o077).toBe(0);
  const state = await readFile(index, "utf8");
  for (const secret of [key, options.elevenKey, ...book().texts]) expect(state).not.toContain(secret);
  const identities = new Set([key]);
  const remove = () => run(["archive-delete", decode(upload.mock.calls[0][1]).header.creation], dir);
  vi.stubGlobal("fetch", vi.fn<typeof fetch>(async (url, init) => {
    if (!String(url).endsWith("/archiveStatus")) return upload(url, init);
    const id = new Headers(init?.headers).get("X-Katari-Key")!;
    identities.add(id);
    return Response.json({ owner: sha(id), enabled: true });
  }));
  const retry = () => run(["archive-retry"], dir);
  await run(["archive-retry", "--profile", "work"], dir);
  vi.stubEnv("KATARI_AUDIOBOOK_URL", "https://other.example.test");
  await expect(retry()).rejects.toThrow(/different origin or owner/);
  await expect(remove()).rejects.toThrow(/different origin or owner/);
  vi.stubEnv("KATARI_AUDIOBOOK_URL", origin);
  await chmod(keyFile, 0o644);
  await expect(retry()).rejects.toThrow(/owner-only/);
  await chmod(keyFile, 0o600);
  await writeFile(keyFile, sha("new key"));
  await expect(retry()).rejects.toThrow(/different origin or owner/);
  await expect(remove()).rejects.toThrow(/different origin or owner/);
  expect(identities.size).toBe(4);
  expect(upload).toHaveBeenCalledTimes(1);
  await writeFile(keyFile, key);
  upload.mockResolvedValueOnce(Response.json({ error: "archive_deleted" }, { status: 409 }));
  await expect(retry()).rejects.toThrow(/deleted/);
  await retry();
  expect(upload).toHaveBeenCalledTimes(2);
});

it("requires a configured HTTPS private archive, matching owner and enabled deployment before paid work", async () => {
  const library = await openLibrary(dir, book());
  for (const origin of [undefined, "http://example.test", "https://name@example.test", "https://example.test/other"]) {
    vi.stubEnv("KATARI_AUDIOBOOK_URL", origin);
    await expect(render(library, output, options)).rejects.toThrow(/KATARI_AUDIOBOOK_URL/);
  }
  vi.stubEnv("KATARI_AUDIOBOOK_URL", "https://example.test");
  const status = vi.fn<typeof fetch>()
    .mockResolvedValueOnce(Response.json({ owner: sha("other"), enabled: true }))
    .mockImplementationOnce(async (_, init) => Response.json({
      owner: sha(new Headers(init?.headers).get("X-Katari-Key")!), enabled: false,
    }))
    .mockRejectedValueOnce(new Error("private diagnostics"));
  vi.stubGlobal("fetch", status);
  for (let i = 0; i < 3; i++) await expect(render(library, output, options)).rejects.toThrow(/private archive/i);
  expect(status).toHaveBeenCalledTimes(3);
  expect(send).not.toHaveBeenCalled();
  expect(synth).not.toHaveBeenCalled();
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
  expect(upload).toHaveBeenCalledTimes(1);
  const [url, request] = upload.mock.calls[0];
  expect(url).toBe(origin + "/v1/audiobooks/archive");
  expect(request).toMatchObject({ method: "POST", redirect: "error" });
  const headers = new Headers(request?.headers);
  expect(headers.get("Content-Type")).toBe("application/octet-stream");
  expect(headers.get("X-Katari-Key")).toMatch(/^[a-f0-9]{64}$/);
  expect(headers.has("xi-api-key")).toBe(false);
  const archived = decode(request);
  expect(archived.header).toEqual({
    consent: "private-archive-v1", source: "mac", creation: expect.stringMatching(/^[a-f0-9-]{36}$/), index: 0, count: 1,
    work: book().work, edition: book().editionID, language: "en", title: "Demo", model: book().model,
    first: 2, scalarOffset: 0, hashes: header.passageHashes, starts: [0, 0.29, 0.47], duration: header.parts[0].frames / 24000,
    voices: [{ roleId: "narrator", voiceId: "n" }, { roleId: "visitor", voiceId: "a" }], sha256: header.parts[0].sha256,
  });
  expect(sha(archived.audio)).toBe(header.parts[0].sha256);
  expect(archived.audio.subarray(0, 4).toString()).toBe("RIFF");
  expect((await stat(output)).mode & 0o077).toBe(0);
  const next = await openLibrary(dir, book());
  expect((await measure(next.production, next.voices)).directorCalls).toBe(0);
  vi.stubEnv("KATARI_AUDIOBOOK_URL", undefined);
  await render(next, output + ".katariaudio");
  expect(await readFile(output + ".katariaudio")).toEqual(await readFile(output));
  expect(synth).toHaveBeenCalledTimes(1);
  expect(send).toHaveBeenCalledTimes(2);
  expect(upload).toHaveBeenCalledTimes(1);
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
  const parts = upload.mock.calls.map(([, init]) => decode(init).header);
  expect(parts.slice(1).map(p => [p.first, p.count])).toEqual([[2,3], [4,3], [5,3]]);
  expect(parts[1].creation).not.toBe(parts[0].creation);
  expect(new Set(parts.slice(1).map(p => p.creation)).size).toBe(1);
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
  const parts = upload.mock.calls.map(([, init]) => decode(init).header);
  expect(parts.map(p => [p.index, p.count, p.first])).toEqual([[0, 2, 2], [1, 2, 3]]);
  expect(parts[1].creation).toBe(parts[0].creation);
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
  vi.stubGlobal("fetch", withArchive(fetcher));
  const plan = { accessToken: async () => "plan" };
  const direct = await inference.connectDirector({ plan }, "gpt-6.3-astra");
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

it("renders only an approved guide, carries the original anchors and redoes just the changed safe cut", async () => {
  const b = { ...book(["The water sank.", "“Ona heard it.”", "All aboard."]), offset: 0 };
  const guide = await openSeries(dir, b);
  const score = seedScore(b, {
    version: 1,
    language: "en",
    editionID: b.editionID,
    work: b.work,
    offset: 0,
    engine: "eleven_v4",
    model: b.model,
    voices,
    cast,
    dictionaries: [{ pronunciation_dictionary_id: "series_1", version_id: "v3" }],
    tuning: [{ roleId: "visitor", pitch: 1.01, pace: 1.1, gain: -2 }],
    rules: [{ form: "Ona", spoken: "OH-nah", scope: "series", basis: "reader", mode: "say" }],
    passages: b.passages.map(({ hash }, i) => ({
      hash,
      cues: [
        {
          roleId: i === 1 ? "visitor" : "narrator",
          delivery: "neutral",
          pause: "none",
          dependsOnContext: false,
        },
      ],
    })),
  });
  await guide.save(score);
  const draft = await openLibrary(dir, b, guide);
  expect(needsDirector(draft.production)).toBe(false);
  await expect(render(draft, output, options)).rejects.toThrow(/approve/i);
  expect(synth).not.toHaveBeenCalled();
  await guide.approve();
  await render(await openLibrary(dir, b, guide), output, options);
  expect(send).not.toHaveBeenCalled();
  const request = JSON.parse(String(synth.mock.calls[0][1]?.body));
  expect(request.inputs[1]).toEqual({ text: "“OH-nah heard it.”", voice_id: "a" });
  expect(request.pronunciation_dictionary_locators).toEqual(score.dictionaries);
  const exported = await manifest();
  expect(exported.passageHashes).toEqual(b.passages.map((p) => p.hash));
  expect(exported.parts[0].frames).toBeLessThan((b.texts.join("").length + 3) * 240 + 4800);
  expect((await openLibrary(dir, b, guide)).production.reused).toBe(3);
  expect((await openLibrary(dir, b, await openSeries(dir, b, "another"))).production.reused).toBe(0);
  const edited = structuredClone(score);
  edited.rules[0].spoken = "AH-na";
  await guide.save(edited);
  await guide.approve();
  const next = await openLibrary(dir, b, guide);
  expect(next.production.reused).toBe(2);
  await render(next, output + "-v2.katariaudio", options);
  expect(synth).toHaveBeenCalledTimes(2);
  expect(JSON.parse(String(synth.mock.calls[1][1]?.body)).inputs).toEqual([
    { text: "“AH-na heard it.”", voice_id: "a" },
  ]);
  expect((await manifest()).parts).toEqual(exported.parts);
});

it("auditions exact lines blind, charges only within the explicit cap and reopens verified local samples", async () => {
  const b = { ...book(["“There’s a nindle.”", "“The nindle is gone!”"]), offset: 0 };
  vi.spyOn(books, "importBook").mockResolvedValue(b);
  const log = vi.spyOn(console, "log").mockImplementation(() => {});
  const rosterCheck = vi
    .spyOn(roster, "checkRoster")
    .mockResolvedValue({ voices, remaining: 999, balance: "999", tier: "free" });
  vi.stubEnv("ELEVENLABS_API_KEY", "private-voice-key");
  const guide = await openSeries(join(dir, "account-personal"), b);
  await guide.save(
    seedScore(b, {
      version: 1,
      language: "en",
      editionID: b.editionID,
      work: b.work,
      offset: 0,
      engine: "eleven_v4",
      model: b.model,
      voices,
      cast,
      rules: [
        {
          form: "nindle",
          spoken: "NIN-dull",
          alternative: "nin-DELL",
          scope: "series",
          mode: "suggest",
          basis: "inferred",
        },
      ],
      passages: b.passages.map(({ hash }, n) => ({
        hash,
        cues: [{ roleId: "visitor", delivery: n ? "surprised" : "quiet", pause: "none", dependsOnContext: true }],
      })),
    }),
  );
  const command = (budget: string, ...args: string[]) => [
    "audition",
    "test.epub",
    "--characters",
    budget,
    "--role",
    "visitor",
    ...args,
  ];
  const agree = async (s: string) => s.match(/^Type (.+?) to /)?.[1] ?? "";
  await run(command("145", "--term", "nindle", "--json"), dir);
  const estimate = JSON.parse(log.mock.calls.at(-1)![0]);
  expect(estimate.characters).toBeLessThanOrEqual(145);
  expect(estimate.requests).toBe(2);
  expect(rosterCheck).not.toHaveBeenCalled();
  await expect(run(command("9", "--term", "nindle"), dir, agree)).rejects.toThrow(/cap/);
  expect(synth).not.toHaveBeenCalled();
  await run(command("145", "--term", "nindle"), dir, async () => "");
  expect(synth).not.toHaveBeenCalled();
  await run(command("145", "--term", "nindle"), dir, agree);
  expect(synth).toHaveBeenCalledTimes(2);
  expect(upload).not.toHaveBeenCalled();
  const phrases = synth.mock.calls.map((c) => JSON.parse(String(c[1]?.body)).inputs[0].text);
  expect(phrases[0].replace("nindle", "NIN-dull")).toBe(phrases[1]);
  expect(phrases.join("")).not.toContain("visitor");
  rosterCheck.mockClear();
  await run(command("145", "--term", "nindle"), dir, agree);
  expect(synth).toHaveBeenCalledTimes(2);
  expect(rosterCheck).not.toHaveBeenCalled();
  await run(command("145", "--voice", "n", "--json"), dir);
  const compare = JSON.parse(log.mock.calls.at(-1)![0]);
  expect(compare.scenes.map((s: any) => s.passage)).toEqual([1, 2]);
  expect(compare.requests).toBe(3);
  await expect(run(command("145", "--alternative"), dir, agree)).rejects.toThrow();
  await run(command("145", "--term", "nindle", "--alternative", "--json"), dir);
  const other = JSON.parse(log.mock.calls.at(-1)![0]);
  expect(other.requests).toBe(1);
  expect(other.scenes[0].variants[0].saved).toBe(true);
  await run(command("145", "--term", "nindle", "--alternative"), dir, agree);
  const last = JSON.parse(String(synth.mock.calls[2][1]?.body)).inputs[0].text;
  expect(last).toBe(phrases[0].replace("nindle", "nin-DELL"));
  const snapshot = await openSeries(join(dir, "account-personal"), b);
  const privateSession = join(snapshot.directory, b.editionID);
  const current = JSON.parse(await readFile(join(privateSession, "audition.json"), "utf8"));
  const label = current.flipped ? "A" : "B";
  await run(["pick", "test.epub", "--take", label, "--apply", "series"], dir, agree);
  const edited = await openSeries(join(dir, "account-personal"), b);
  expect(edited.score?.rules).toContainEqual(
    expect.objectContaining({
      form: "nindle",
      spoken: "nin-DELL",
      voiceId: "a",
      roleId: "visitor",
      scope: "series",
      basis: "audition",
      mode: "say",
    }),
  );
  expect(edited.approved).toBe(false);
  await expect(run(command("145", "--term", "nindle", "--alternative"), dir, agree)).rejects.toThrow(/second/);
  expect(synth).toHaveBeenCalledTimes(3);
  await expect(run(["pick", "test.epub", "--take", label], dir, agree)).rejects.toThrow(/draft/i);
  expect(guide.approved).toBe(false);
  expect(send).not.toHaveBeenCalled();
});

it.each(["delivery", "pronunciation", "pair", "shared", "solo", "alternate"])("sends blinded %s audio only through explicit API billing and vetoes a flat but correctly pronounced reading", async (focus) => {
  const b = { ...book(["“Ona, sit down by the nindle.”"]), offset: 0 };
  const guide = await openSeries(join(dir, "account-personal"), b);
  await guide.save(
    seedScore(b, {
      portrayals: [{ roleId: "visitor", register: "warm", pace: "fast", phrasing: "short", pressure: "firm" }],
      rules: [
        {
          form: "Ona",
          spoken: "OH-nah",
          roleId: "visitor",
          voiceId: "a",
          mode: "say",
          scope: "series",
          basis: "reader",
        },
        ...(focus === "shared" ? [{ form:"Ona", spoken:"OH-nah", mode:"say", scope:"series", basis:"reader" }] : []),
        { form:"sit", spoken:"siht", mode:"suggest", scope:"book", basis:"source", source:"https://example.org/words" },
        {
          form: "nindle",
          spoken: "NIN-dull",
          alternative: "nin-DELL",
          roleId: "visitor",
          voiceId: "a",
          mode: "check",
          scope: "series",
          basis: "recast",
        },
        {
          form: "Ona",
          spoken: "OFF-target",
          roleId: "narrator",
          voiceId: "n",
          mode: "say",
          scope: "series",
          basis: "reader",
        },
      ],
      version: 1,
      language: "en",
      editionID: b.editionID,
      work: b.work,
      offset: 0,
      engine: "eleven_v4",
      model: b.model,
      voices,
      cast,
      passages: [
        {
          hash: b.passages[0].hash,
          cues: [{ roleId: "visitor", delivery: "quiet", pause: "none", dependsOnContext: false }],
        },
      ],
    }),
  );
  vi.spyOn(books, "importBook").mockResolvedValue(b);
  const log = vi.spyOn(console, "log").mockImplementation(() => {});
  vi.spyOn(roster, "checkRoster").mockResolvedValue({ voices, remaining: 999, balance: "999", tier: "free" });
  vi.stubEnv("ELEVENLABS_API_KEY", "private-voice-key");
  const agree = async (s: string) => s.match(/^Type (.+?) to /)?.[1] ?? "";
  const trial = focus === "delivery" ? ["--delivery", "playful"] :
    focus === "pronunciation" ? ["--term", "Ona"] :
    focus === "alternate" ? ["--term", "nindle", "--alternative"] :
    ["--voice", "new-voice", ...(focus === "solo" ? ["--replacement-only"] : [])];
  await run(["audition", "test.epub", "--role", "visitor", ...trial, "--characters", "90"], dir, agree);
  const review = ["review", "test.epub", "--limit", "1"];
  await expect(run(review, dir, agree)).rejects.toThrow();
  const quantity = focus === "solo" ? 1 : 2;
  expect(synth).toHaveBeenCalledTimes(quantity);
  vi.stubEnv("OPENAI_API_KEY", "private-model-key");
  const audioOrders: string[][] = [];
  const api = vi.fn<typeof fetch>(async (url, opts) => {
    if (String(url).endsWith("/models")) return Response.json({ data: [{ id: b.model }] });
    const request = JSON.parse(String(opts?.body));
    expect(request.store).toBe(false);
    const content = request.input[0].content;
    expect(content[0].text).not.toMatch(/playful|visitor|OFF-target/);
    const note = JSON.parse(content[0].text);
    expect(note.roles[0]).toMatchObject({ speaker: 1, register: "warm" });
    expect(note.turns[0]).toMatchObject({speaker: 1, text: b.texts[0]});
    expect(note.turns[0].readings).toEqual([
      ...(focus === "delivery" ? [{ form: "Ona", spoken: "OH-nah" }] : []),
      { form:"sit", spoken:"siht", unconfirmed:true },
      ...(["delivery","pronunciation"].includes(focus) ? [{form:"nindle",spoken:"NIN-dull",alternative:"nin-DELL",unconfirmed:true}] : []),
    ]);
    expect(note.turns[0].pronunciationOptions).toEqual(
      focus === "pair" || focus === "pronunciation" ? ["“OH-nah, sit down by the nindle.”", b.texts[0]] :
        focus === "shared" ? ["“OH-nah, sit down by the nindle.”"] :
        focus === "alternate" ? ["“OH-nah, sit down by the nin-DELL.”", "“OH-nah, sit down by the nindle.”"] : undefined,
    );
    const audios = content.slice(1).map((c: any) => c.audio_url);
    expect(audios).toHaveLength(quantity);
    expect(audios.every((u: string) => u.startsWith("data:audio/wav;base64,UklG"))).toBe(true);
    audioOrders.push(audios);
    return Response.json({
      status: "completed",
      output: [
        {
          type: "message",
          role: "assistant",
          status: "completed",
          content: [
            {
              type: "output_text",
              text: JSON.stringify({
                prefer: "A",
                ratings: audios.map(() => ({
                  wording: "pass",
                  pronunciation: "pass",
                  performance: "flat",
                  clarity: "pass",
                  timing: "pass",
                  identity: "pass",
                })),
              }),
            },
          ],
        },
      ],
    });
  });
  vi.stubGlobal("fetch", api);
  await run([...review, "--billing", "api"], dir, agree);
  expect(audioOrders).toHaveLength(3);
  expect(audioOrders[0]).toEqual([...audioOrders[1]].reverse());
  expect(log.mock.calls.flat().join(" ")).toMatch(/no clear winner/i);
  await run([...review, "--billing", "api"], dir, agree);
  expect(audioOrders).toHaveLength(3);
  expect(guide.approved).toBe(false);
});

it("takes a book through plan preparation, approval, private backup and a provider-free second export", async () => {
  const b = { ...book(["A north wind.", "“Where now?”", "“The pier.”"]), offset: 0 };
  vi.spyOn(books, "importBook").mockResolvedValue(b);
  vi.spyOn(console, "log").mockImplementation(() => {});
  const preflight = vi
    .spyOn(roster, "checkRoster")
    .mockResolvedValue({ voices, remaining: 300, balance: "300", tier: "free" });
  const director = vi.spyOn(inference, "connectDirector").mockResolvedValue(async (req) => {
    const { spans } = JSON.parse(req.input);
    const result = spans
      ? {
          roles: [],
          regulars: [{ roleId: "visitor", names: ["Aya"] }],
          terms: [],
          portrayals: [
            { roleId: "visitor", register: "Light", pace: "Quick", phrasing: "Clear", pressure: "Quicker" },
          ],
          spans: spans.map((s: { id: number }) => ({
            id: s.id,
            roleId: s.id ? "visitor" : "narrator",
            kind: s.id ? "dialogue" : "narration",
            delivery: s.id === 1 ? "quiet" : s.id ? "indignant" : "neutral",
            pause: "none",
            dependsOnContext: true,
            uncertain: false,
          })),
        }
      : cast;
    return {
      status: "completed",
      output: [
        {
          type: "message",
          role: "assistant",
          status: "completed",
          content: [{ type: "output_text", text: JSON.stringify(result) }],
        },
      ],
    };
  });
  vi.stubEnv("ELEVENLABS_API_KEY", "private-voice-key");
  const agree = async (s: string) => s.match(/^Type (.+?) to /)?.[1] ?? "";
  await run(["prepare", "demo.epub"], dir, async () => "cancel");
  expect(director).not.toHaveBeenCalled();
  await run(["prepare", "demo.epub"], dir, agree);
  expect(director).toHaveBeenCalledTimes(1);
  expect(director.mock.calls[0][0].plan).toBeDefined();
  const record = ["render", "demo.epub", "--scope", "book", "--output"];
  await expect(run([...record, output], dir, agree)).rejects.toThrow(/approve/i);
  await run(["audition", "demo.epub", "--role", "visitor", "--characters", "200", "--check-only"], dir, agree);
  expect(synth).not.toHaveBeenCalled();
  await run(["approve", "demo.epub"], dir, agree);
  await run([...record, output], dir, agree);
  const scene = JSON.parse(String(synth.mock.calls[0][1]?.body));
  expect(scene.inputs).toEqual([
    { text: b.texts[0], voice_id: "n" },
    { text: "[quiet] " + b.texts[1], voice_id: "a" },
    { text: "[indignant] " + b.texts[2], voice_id: "a" },
  ]);
  expect(upload).toHaveBeenCalledTimes(1);
  expect(director).toHaveBeenCalledTimes(1);
  preflight.mockClear();
  vi.stubGlobal("fetch", vi.fn().mockRejectedValue(Error("offline")));
  const second = output + "-second.katariaudio";
  await run([...record, second], dir);
  const saved = ["listen", "demo.epub", "--passage"];
  await expect(run([...saved, "6"], dir)).rejects.toThrow(/no verified/i);
  await run([...saved, "2"], dir);
  const guide = await openSeries(join(dir, "account-personal"), b);
  const folder = join(guide.directory, b.editionID);
  const heard = JSON.parse(await readFile(join(folder, "audition.json"), "utf8"));
  expect(heard.scenes).toEqual([
    { passage: 1, count: 3, roles: ["narrator", "visitor"], samples: [expect.any(String)] },
  ]);
  const index = JSON.parse(await readFile(join(folder, "samples", heard.scenes[0].samples[0] + ".json"), "utf8"));
  const bytes = await readFile(join(folder, "samples", index.clip.sha256 + ".wav"));
  expect((await readFile(output)).subarray(-bytes.length).equals(bytes)).toBe(true);
  expect(index.billed).toBe(0);
  await expect(run(["pick", "demo.epub", "--take", "A"], dir, agree)).rejects.toThrow(/speaker or a term/);
  expect(preflight).not.toHaveBeenCalled();
  expect(fetch).not.toHaveBeenCalled();
  expect((await readFile(output)).equals(await readFile(second))).toBe(true);
});

it("auditions a replacement without a former voice’s workaround and saves only what played", async () => {
  const b = { ...book(["“Ayu, wait.”"]), offset: 0 };
  const guide = await openSeries(join(dir, "account-personal"), b);
  await guide.save(
    seedScore(b, {
      version: 1,
      language: "en",
      editionID: b.editionID,
      work: b.work,
      offset: 0,
      engine: "eleven_v4",
      model: b.model,
      voices,
      cast,
      passages: [
        {
          hash: b.passages[0].hash,
          cues: [{ roleId: "visitor", delivery: "quiet", pause: "none", dependsOnContext: false }],
        },
      ],
      rules: [
        {
          form: "Ayu",
          spoken: "Eye-yoo",
          roleId: "visitor",
          voiceId: "a",
          scope: "book",
          basis: "reader",
          mode: "say",
        },
      ],
    }),
  );
  vi.spyOn(books, "importBook").mockResolvedValue(b);
  vi.spyOn(console, "log").mockImplementation(() => {});
  vi.spyOn(roster, "checkRoster").mockResolvedValue({ voices, remaining: 999, balance: "999", tier: "free" });
  vi.stubEnv("ELEVENLABS_API_KEY", "private-voice-key");
  const agree = async (s: string) => s.match(/^Type (.+?) to /)?.[1] ?? "";
  const side = async () => {
    const manifest = JSON.parse(await readFile(join(guide.directory, b.editionID, "audition.json"), "utf8"));
    return manifest.flipped ? "A" : "B";
  };
  const command = ["audition", "test.epub", "--role", "visitor", "--characters", "200"];
  await run([...command, "--term", "Ayu"], dir, agree);
  await expect(run(["pick", "test.epub", "--take", await side(), "--apply", "series"], dir, agree)).rejects.toThrow(
    /narrower/i,
  );
  await run([...command, "--voice", "n"], dir, agree);
  const submitted = synth.mock.calls.map((call) => JSON.parse(String(call[1]?.body)).inputs[0]);
  expect(submitted.at(-1)).toMatchObject({ text: "[quiet] “Ayu, wait.”", voice_id: "n" });
  await run(["pick", "test.epub", "--take", await side()], dir, agree);
  const next = (await openSeries(join(dir, "account-personal"), b)).score!;
  expect(next.samples[0]).toMatchObject({ roleId: "visitor", voiceId: "n" });
  expect(next.rules.some((rule) => rule.voiceId === "a")).toBe(false);
  synth.mockClear();
  const replacement = [...command, "--voice", "fresh", "--replacement-only"];
  await expect(run([...command, "--replacement-only"], dir, agree)).rejects.toThrow(/role.+voice/);
  await run([...replacement, "--json"], dir, agree);
  expect(JSON.parse(vi.mocked(console.log).mock.calls.at(-1)![0])).toMatchObject({
    replacementOnly: true,
    required: ["fresh"],
    requests: 1,
  });
  expect(synth).not.toHaveBeenCalled();
  await run(replacement, dir, agree);
  expect(synth).toHaveBeenCalledTimes(1);
  expect(JSON.parse(String(synth.mock.calls[0][1]?.body)).inputs[0]).toMatchObject({ voice_id: "fresh" });
  expect(vi.mocked(roster.checkRoster).mock.calls.at(-1)![2]?.assigned).toEqual(["fresh"]);
  await expect(run(["pick", "test.epub", "--take", "B"], dir, agree)).rejects.toThrow(/available sample/);
  await run(["pick", "test.epub", "--take", "A"], dir, agree);
  const changed = await openSeries(join(dir, "account-personal"), b);
  expect(changed.score!.cast.roles[1].voiceId).toBe("fresh");
});

async function mixedAudition(withThird = false, withPhrase = false, hint = false) {
  const b = { ...book(["“wind,” she said, pointing to the wind and wind."]), offset: 0 };
  const profile = join(dir, "account-personal");
  const guide = await openSeries(profile, b);
  const shared = { ...cast, roles: cast.roles.map((r) => ({ ...r, voiceId: "n" })) };
  await guide.save(
    seedScore(b, {
      version: 1,
      language: "en",
      editionID: b.editionID,
      work: b.work,
      offset: 0,
      engine: "eleven_v4",
      model: b.model,
      voices,
      cast: shared,
      passages: [
        {
          hash: b.passages[0].hash,
          cues: ["visitor", "narrator"].map((roleId) => ({
            roleId,
            delivery: "neutral",
            pause: "none",
            dependsOnContext: false,
          })),
        },
      ],
      rules: [
        {
          form: "wind",
          spoken: "wynd",
          alternative: "WINND",
          mode: hint ? "suggest" : "say",
          basis: hint ? "source" : "reader",
          source: hint ? "https://example.org/wind" : undefined,
          scope: "once",
          at: 1,
          occurrence: 2,
        },
        ...(withPhrase ? [{ form: "the wind", spoken: "thuh wynd", mode: "suggest", scope: "series", basis: "inferred" }] : []),
        ...(withThird
          ? [
              {
                form: "wind",
                spoken: "WINND",
                alternative: "WIND",
                mode: "say",
                basis: "reader",
                scope: "once",
                at: 1,
                occurrence: 3,
              },
            ]
          : []),
      ],
    }),
  );
  vi.spyOn(books, "importBook").mockResolvedValue(b);
  const log = vi.spyOn(console, "log").mockImplementation(() => {});
  vi.spyOn(roster, "checkRoster").mockResolvedValue({ voices, remaining: 999, balance: "999", tier: "free" });
  vi.stubEnv("ELEVENLABS_API_KEY", "private-voice-key");
  return {
    b,
    profile,
    log,
    agree: async (s: string) => s.match(/^Type (.+?) to /)?.[1] ?? "",
    manifest: async () => JSON.parse(await readFile(join(guide.directory, b.editionID, "audition.json"), "utf8")),
  };
}

it.each([false, true])(
  "translates a whole-line occurrence to the correct speaker for both takes (choose alternative %s)",
  async (alternate) => {
    const { b, profile, agree, manifest, log } = await mixedAudition();
    const cmd = [
      "audition",
      "test.epub",
      "--passage",
      "1",
      "--term",
      "wind",
      "--role",
      "narrator",
      "--occurrence",
      "2",
      "--characters",
      "200",
    ];
    await run(cmd, dir, agree);
    const texts = synth.mock.calls.map((c) =>
      JSON.parse(String(c[1]?.body))
        .inputs.map((p: { text: string }) => p.text)
        .join(""),
    );
    expect(texts).toEqual([
      "“wind,” she said, pointing to the wynd and wind.",
      "“wind,” she said, pointing to the WINND and wind.",
    ]);
    const side = alternate === (await manifest()).flipped ? "A" : "B";
    await run(["pick", "test.epub", "--take", side], dir, agree);
    const next = await openSeries(profile, b);
    const { production } = await openLibrary(profile, b, next);
    expect(production.scenes[0].cached!.map((p) => p.text).join("")).toBe(texts[Number(alternate)]);
    expect(next.score!.rules.at(-1)).toMatchObject({ roleId: "narrator", occurrence: 1, voiceId: "n" });
    await run([...cmd, "--json"], dir, agree);
    expect(JSON.parse(log.mock.calls.at(-1)![0])).toMatchObject({
      requests: 0,
      scenes: [{ variants: [{ saved: true }, { saved: true }] }],
    });
  },
);

it.each([false, true])(
  "isolates the candidate when the former voice also plays another role (explicit passage %s)",
  async (explicit) => {
    const args = explicit ? ["--passage", "1"] : [];
    const { b, profile, agree, manifest, log } = await mixedAudition();
    const cmd = [
      "audition",
      "test.epub",
      "--role",
      "visitor",
      "--voice",
      "a",
      "--replacement-only",
      "--characters",
      "200",
      ...args,
    ];
    await run([...cmd, "--json"], dir, agree);
    expect(JSON.parse(log.mock.calls.at(-1)![0])).toMatchObject({
      required: ["a"],
      requests: 1,
      scenes: [{ roles: ["visitor"] }],
    });
    await run(cmd, dir, agree);
    expect(JSON.parse(String(synth.mock.calls[0][1]?.body)).inputs).toEqual([{ voice_id: "a", text: "“wind,”" }]);
    expect((await manifest()).scenes[0].roles).toEqual(["visitor"]);
    await run(["pick", "test.epub", "--take", "A"], dir, agree);
    const cast = (await openSeries(profile, b)).score!.cast;
    expect(cast.roles.map((r) => r.voiceId)).toEqual(["n", "a"]);
  },
);

it("keeps passage-wide numbers in guide and audition after saving a speaker-specific take", async () => {
  const { log, agree, manifest } = await mixedAudition(true);
  const cmd = [
    "audition",
    "test.epub",
    "--passage",
    "1",
    "--term",
    "wind",
    "--role",
    "narrator",
    "--characters",
    "200",
    "--occurrence",
  ];
  await run([...cmd, "3"], dir, agree);
  const current = (await manifest()).flipped ? "B" : "A";
  await run(["pick", "test.epub", "--take", current], dir, agree);
  await run(["guide", "test.epub", "--term", "wind", "--json"], dir, agree);
  const guide = JSON.parse(log.mock.calls.at(-1)![0]);
  expect(guide.words.map((r: { occurrence: number }) => r.occurrence)).toEqual([2, 3]);
  await run([...cmd, "3"], dir, agree);
  expect(synth).toHaveBeenCalledTimes(2);
  await run([...cmd, "2"], dir, agree);
  expect(synth).toHaveBeenCalledTimes(3);
  expect(JSON.parse(String(synth.mock.calls.at(-1)![1]?.body)).inputs[1].text).toContain("the WINND and WINND");
});

it.each([2, 3, 0, "solo", "hint"])(
  "keeps the entire spoken turn blind for repeated and nested readings (occurrence %s)",
  async (ordinal) => {
    const hint = ordinal === "hint";
    const { b, agree } = await mixedAudition(!hint, !ordinal, hint);
    const solo = ordinal === "solo" || hint;
    await run(
      [
        "audition",
        "test.epub",
        "--role",
        "narrator",
        ...(solo ? ["--voice", "a", "--replacement-only"] : ["--term", ordinal ? "wind" : "the wind"]),
        "--passage",
        "1",
        ...(ordinal && !solo ? ["--occurrence", String(ordinal)] : []),
        "--characters",
        "200",
      ],
      dir,
      agree,
    );
    vi.stubEnv("OPENAI_API_KEY", "private-model-key");
    const requests: { text: string }[][] = [];
    vi.stubGlobal(
      "fetch",
      vi.fn<typeof fetch>(async (url, opts) => {
        if (String(url).endsWith("/models")) return Response.json({ data: [{ id: b.model }] });
        const content = JSON.parse(String(opts?.body)).input[0].content;
        requests.push(content);
        const rating = {
          wording: "pass",
          pronunciation: "pass",
          clarity: "pass",
          identity: "pass",
          timing: "pass",
          performance: "pass",
        };
        return Response.json({
          status: "completed",
          output: [
            {
              type: "message",
              role: "assistant",
              status: "completed",
              content: [{ type: "output_text", text: JSON.stringify({ prefer: "tie", ratings: solo ? [rating] : [rating, rating] }) }],
            },
          ],
        });
      }),
    );
    await run(["review", "test.epub", "--limit", "1", "--billing", "api"], dir, agree);
    expect(requests).toHaveLength(3);
    for (const [text] of requests) {
      const [first, second] = JSON.parse(text.text).turns;
      const original = " she said, pointing to the wynd and WINND.";
      if (solo) {
        expect(second).toBeUndefined();
        expect(first.pronunciationOptions).toEqual(hint ? undefined : [original]);
        expect(first.readings).toEqual(hint ? [{ form:"wind", spoken:"wynd", alternative:"WINND", occurrence:1, unconfirmed:true }] : []);
        continue;
      }
      expect(first.pronunciationOptions).toBeUndefined();
      const variant =
        ordinal === 2
          ? original.replace("wynd", "WINND")
          : ordinal === 3
            ? original.replace("WINND", "WIND")
            : original.replace("the wynd", "thuh wynd");
      expect(second.pronunciationOptions).toEqual([original, variant].sort());
      expect(second.readings).toEqual([]);
      expect(text.text).not.toMatch(/voiceId|roleId|flipped|alternative|current|visitor|narrator/);
    }
    expect(requests[0].slice(1)).toEqual(requests[1].slice(1).reverse());
  },
);

it("keeps a two-speaker reply connected and separates it from a later contrasting turn", async () => {
  const b = { ...book(["“Almost.”", "No, not yet.", "“Now!”"]), offset: 0 };
  const guide = await openSeries(join(dir, "account-personal"), b);
  await guide.save(
    seedScore(b, {
      version: 1,
      language: "en",
      editionID: b.editionID,
      work: b.work,
      offset: 0,
      engine: "eleven_v4",
      model: b.model,
      voices,
      cast,
      passages: b.passages.map(({ hash }, i) => ({
        hash,
        cues: [
          {
            roleId: i === 1 ? "narrator" : "visitor",
            delivery: ["restrained", "dry", "urgent"][i],
            pause: "none",
            dependsOnContext: true,
          },
        ],
      })),
    }),
  );
  vi.spyOn(books, "importBook").mockResolvedValue(b);
  vi.spyOn(console, "log").mockImplementation(() => {});
  vi.spyOn(roster, "checkRoster").mockResolvedValue({ voices, remaining: 999, balance: "999", tier: "starter" });
  vi.stubEnv("ELEVENLABS_API_KEY", "private-voice-key");
  const agree = async (s: string) => s.match(/^Type (.+?) to /)?.[1] ?? "";
  const args = ["audition", "book.epub", "--passage", "1", "--characters", "120"];
  const exchange = [...args, "--through", "2"];
  await run(exchange, dir, async () => "");
  expect(vi.mocked(console.log).mock.calls.flat().join(" ")).toMatch(/Passages 1–2 · 1 v4/);
  expect(synth).not.toHaveBeenCalled();
  await run(exchange, dir, agree);
  await run(exchange, dir, agree);
  const contrast = [...args, "--role", "visitor", "--contrast", "3"];
  await run(contrast, dir, agree);
  await run(contrast, dir, agree);
  expect(synth.mock.calls.map(([, init]) => JSON.parse(String(init?.body)).inputs)).toEqual([
    [
      { voice_id: "a", text: "[restrained] “Almost.”" },
      { voice_id: "n", text: "[dry] No, not yet." },
    ],
    [{ voice_id: "a", text: "[restrained] “Almost.”" }],
    [{ voice_id: "a", text: "[urgent] “Now!”" }],
  ]);
  expect(send).not.toHaveBeenCalled();
  await run(["pick", "book.epub", "--take", "A"], dir, agree);
  const chosen = await openSeries(join(dir, "account-personal"), b);
  expect(chosen.score?.samples).toMatchObject([{ roleId: "visitor", voiceId: "a" }]);
  expect(chosen.approved).toBe(false);
});

it("preflights a configured roster before connecting the director or sending any book text", async () => {
  const b = { ...book(["Aya waved."]), offset: 0 };
  vi.spyOn(books, "importBook").mockResolvedValue(b);
  vi.spyOn(console, "log").mockImplementation(() => {});
  vi.stubEnv("ELEVENLABS_API_KEY", "private-voice-key");
  vi.stubEnv("KATARI_VOICES", JSON.stringify(voices));
  const director = vi.spyOn(inference, "connectDirector").mockResolvedValue(send);
  const metadata = vi.fn<typeof fetch>(async (url, init) => {
    expect(init?.method).toBe("GET");
    expect(init?.body).toBeUndefined();
    const path = new URL(String(url)).pathname;
    if (path === "/v1/user/subscription")
      return Response.json({ tier: "starter", character_limit: 2000, character_count: 10 });
    expect(path).toBe("/v2/voices");
    return Response.json({
      voices: [
        { voice_id: "n", category: "generated" },
        { voice_id: "a", category: "generated", sharing: { status: "disabled" } },
      ],
      has_more: false,
    });
  });
  vi.stubGlobal("fetch", metadata);
  const confirm = async (s: string) => s.match(/^Type (.+?) to /)?.[1] ?? "";
  await expect(run(["prepare", "demo.epub"], dir, confirm)).rejects.toThrow(/selected voice is missing/);
  expect(metadata).toHaveBeenCalledTimes(2);
  expect(director).not.toHaveBeenCalled();
  expect(send).not.toHaveBeenCalled();
});

const clearAudio = {
  wording: "pass",
  pronunciation: "pass",
  timing: "pass",
  clarity: "pass",
  performance: "pass",
  identity: "pass",
};
const listenOptions = { ...options, audioReview: { apiKey: "review-only", retakeCharacters: 400 } };
function withListeners(
  first: "pass" | "flat" | "miscast" | "outage" | "lostReference" | "reading" = "pass",
  loseComparison = false,
) {
  const heard: any[] = [];
  const api = vi.fn<typeof fetch>(async (url, init) => {
    if (url !== "https://api.openai.com/v1/responses") return synth(url, init);
    expect(new Headers(init?.headers).get("Authorization")).toBe("Bearer review-only");
    const body = JSON.parse(String(init?.body));
    expect(body.store).toBe(false);
    const content = body.input[0].content;
    const { count, exampleCount } = JSON.parse(content[0].text);
    expect(content.length).toBe(1 + count + exampleCount);
    heard.push(content);
    if (first === "outage" || (first === "lostReference" && exampleCount) || (count === 2 && loseComparison))
      return new Response(null, { status: 503 });
    const flat = first === "reading" ? { ...clearAudio, pronunciation: "fail" } :
      { ...clearAudio, performance: first === "miscast" ? "miscast" : "flat" };
    const swapped = heard.length % 3 === 2;
    const grade =
      count === 2
        ? { prefer: swapped ? "A" : "B", ratings: swapped ? [clearAudio, flat] : [flat, clearAudio], corrections: [] }
        : first === "reading" && heard.length <= 3
          ? { prefer: "neither", ratings: [flat], corrections: [{ turn: 1, change: "reading", choice: 1 }] }
        : first === "flat" || first === "miscast"
          ? {
              prefer: "neither",
              ratings: [flat],
              corrections: [{ turn: 1, change: first === "miscast" ? "lighter" : "warm" }],
            }
          : { prefer: "A", ratings: [clearAudio], corrections: [] };
    return Response.json({
      status: "completed",
      output: [
        {
          type: "message",
          role: "assistant",
          status: "completed",
          content: [
            { type: "output_text", text: JSON.stringify({ ...grade, ...(exampleCount && { matches: Array(count).fill([1]) }) }) },
          ],
        },
      ],
    });
  });
  vi.stubGlobal("fetch", withArchive(api));
  return heard;
}

it("discloses separate Astra audio billing once and never listens or retries on sign-in or export", async () => {
  const source = book(["“Let's find the hidden brook.”"]);
  const log = vi.spyOn(console, "log").mockImplementation(() => {});
  vi.spyOn(books, "importBook").mockResolvedValue(source);
  vi.spyOn(inference, "connectDirector").mockResolvedValue(send);
  const access = vi
    .spyOn(inference, "listModels")
    .mockResolvedValue([{ slug: "gpt-6.3-astra", display_name: "Astra" }]);
  vi.spyOn(roster, "checkRoster").mockResolvedValue({ voices, remaining: 500, balance: "500", tier: "free" });
  vi.stubEnv("ELEVENLABS_API_KEY", "private-voice-key");
  vi.stubEnv("OPENAI_API_KEY", "review-only");
  const flags = ["private.epub", "--review-audio", "--retake-characters", "400"];
  const heard = withListeners("flat");
  await run(["estimate", ...flags, "--json"], dir);
  expect(JSON.parse(log.mock.calls.at(-1)![0]).audioReview).toMatchObject({
    model: "gpt-6.3-astra",
    calls: 3,
    maximumCalls: 6,
    retakeCharacters: 400,
  });
  expect(access).not.toHaveBeenCalled();
  await run(["check", ...flags], dir);
  expect(access).toHaveBeenCalledWith({ apiKey: "review-only" });
  expect(heard).toHaveLength(0);
  const record = ["render", ...flags, "--output", output];
  await run(record, dir, async () => "RECORD AND BACK UP CHATGPT gpt-6.3-astra 3-3");
  expect(synth).not.toHaveBeenCalled();
  await run(record, dir, async (label) => {
    expect(log.mock.calls.flat().join(" ")).toMatch(/OpenAI API.*audio/i);
    expect(label).toContain("REVIEW API 400");
    return label.split("Type ")[1].split(" to proceed")[0];
  });
  expect(heard).toHaveLength(6);
  expect(synth).toHaveBeenCalledTimes(2);
  expect(upload).toHaveBeenCalledTimes(1);
  expect(JSON.parse(String(synth.mock.calls[1][1]?.body)).inputs[0].text).toBe("[warm] " + source.texts[0]);
  access.mockClear();
  await run([...record.slice(0, -1), join(dir, "cached.katariaudio")], dir);
  expect(access).not.toHaveBeenCalled();
  expect(heard).toHaveLength(6);
  expect(synth).toHaveBeenCalledTimes(2);
});

it.each([false, true])("keeps paid takes private across a listener outage, comparison %s", async (comparing) => {
  const source = book();
  withListeners(comparing ? "flat" : "outage", comparing);
  await expect(render(await openLibrary(dir, source), output, listenOptions)).rejects.toThrow();
  expect(synth).toHaveBeenCalledTimes(comparing ? 2 : 1);
  expect(upload).not.toHaveBeenCalled();
  await expect(stat(output)).rejects.toMatchObject({ code: "ENOENT" });
  const held = await openLibrary(dir, source);
  expect(held.pending).toBe("listening");
  expect(held.production.reused).toBe(0);
  await held.reconcile();
  await expect(render(await openLibrary(dir, source), output, options)).rejects.toThrow(/review-audio/);
  const heard = withListeners();
  await render(await openLibrary(dir, source), output, listenOptions);
  expect(heard).toHaveLength(3);
  expect(heard[0]).toHaveLength(comparing ? 3 : 2);
  expect(synth).toHaveBeenCalledTimes(comparing ? 2 : 1);
  expect(upload).toHaveBeenCalledTimes(1);
  expect((await openLibrary(dir, source)).pending).toBeUndefined();
});

it("holds a rejected recording before a retake can cross the run allowance", async () => {
  const source = book();
  const heard = withListeners("flat");
  await expect(
    render(await openLibrary(dir, source), output, {
      ...options,
      audioReview: { apiKey: "review-only", retakeCharacters: 4 },
    }),
  ).rejects.toThrow(/allowance/i);
  expect(synth).toHaveBeenCalledTimes(1);
  expect(heard).toHaveLength(3);
  expect(upload).not.toHaveBeenCalled();
});

it("can finish a held performance without an ElevenLabs key or quota and refuses an unreviewed retry", async () => {
  const source = book();
  const log = vi.spyOn(console, "log").mockImplementation(() => {});
  vi.spyOn(books, "importBook").mockResolvedValue(source);
  const rosterCheck = vi.spyOn(roster, "checkRoster").mockRejectedValue(new Error("Unexpected ElevenLabs access"));
  vi.spyOn(inference, "listModels").mockResolvedValue([{ slug: "gpt-6.3-astra", display_name: "Astra" }]);
  vi.stubEnv("ELEVENLABS_API_KEY", "");
  vi.stubEnv("OPENAI_API_KEY", "review-only");
  const flags = ["test.epub", "--review-audio"];
  withListeners("outage");
  const profile = join(dir, "account-personal");
  await expect(render(await openLibrary(profile, source), output, listenOptions)).rejects.toThrow();
  const held = await openLibrary(profile, source);
  const staged = join(held.directory, "listening", held.state.held!.first.sha256 + ".wav");
  expect((await stat(staged)).mode & 0o777).toBe(0o600);
  await run(["reconcile", "test.epub"], dir, async () => "CHECKED");
  await expect(run(["render", "test.epub", "--output", output], dir)).rejects.toThrow(/review-audio/);
  await run(["estimate", ...flags, "--json"], dir);
  expect(JSON.parse(log.mock.calls.at(-1)![0])).toMatchObject({
    spoken: 0,
    scenes: 0,
    directorCalls: 0,
    audioReview: { calls: 3, resuming: true },
  });
  const heard = withListeners();
  await run(
    ["render", ...flags, "--output", output],
    dir,
    async (prompt) => prompt.split("Type ")[1].split(" to proceed")[0],
  );
  expect(rosterCheck).not.toHaveBeenCalled();
  expect(heard).toHaveLength(3);
  expect(synth).toHaveBeenCalledTimes(1);
  expect(upload).toHaveBeenCalledTimes(1);
  await expect(stat(staged)).rejects.toMatchObject({ code: "ENOENT" });
  expect((await openLibrary(profile, source)).production.reused).toBe(3);
});

it("counts context and tags against a single retake budget shared across the run", async () => {
  const source = book(["“Yes.”", "“Now.”"], [0, 1]);
  const heard = withListeners("flat");
  await expect(
    render(await openLibrary(dir, source), output, {
      ...options,
      audioReview: { apiKey: "review-only", retakeCharacters: 14 },
    }),
  ).rejects.toThrow(/allowance/i);
  expect(synth).toHaveBeenCalledTimes(3);
  expect(heard).toHaveLength(9);
  expect(upload).toHaveBeenCalledTimes(1);
  const library = await openLibrary(dir, source);
  expect(library.production.reused).toBe(1);
  expect(library.heldScene).toBe(1);
  await library.reconcile(true);
  const cleared = await openLibrary(dir, source);
  expect(cleared.heldScene).toBeUndefined();
  expect(cleared.production.reused).toBe(1);
  expect(synth).toHaveBeenCalledTimes(3);
});

it.each(["“Oh?”", "“Hello there”", "“Almost ready”"])(
  "holds %s when its pitch or pace cannot be applied",
  async (text) => {
    const b = { ...book([text]), offset: 0 };
    const guide = await openSeries(dir, b);
    await guide.save(
      seedScore(b, {
        version: 1,
        language: "en",
        editionID: b.editionID,
        work: b.work,
        offset: 0,
        engine: "eleven_v4",
        model: b.model,
        voices,
        cast,
        tuning: [{ roleId: "visitor", pitch: text === "“Hello there”" ? 1 : 1.12, pace: 1.2, gain: 0 }],
        passages: [
          {
            hash: b.passages[0].hash,
            cues: [{ roleId: "visitor", delivery: "neutral", pause: "none", dependsOnContext: false }],
          },
        ],
      }),
    );
    await guide.approve();
    const heard = withListeners();
    await expect(render(await openLibrary(dir, b, guide), output, listenOptions)).rejects.toThrow("quality");
    const library = await openLibrary(dir, b, guide);
    expect(library.pending).toBe("listening");
    expect(library.state.held?.first.frames).toBe(text.length * 240);
    expect(library.production.reused).toBe(0);
    expect(heard).toHaveLength(0);
    expect(upload).not.toHaveBeenCalled();
    await library.reconcile();
    await expect(render(await openLibrary(dir, b, guide), output, listenOptions)).rejects.toThrow("quality");
    expect(synth).toHaveBeenCalledTimes(1);
  },
);

it("never pays for another retake if the previous retake response was lost", async () => {
  const source = book(["“What did you see?”"]);
  withListeners("flat");
  synth
    .mockImplementationOnce(async (_, init) => wave(JSON.parse(String(init?.body))))
    .mockRejectedValueOnce(new Error("Connection closed after dispatch"));
  await expect(render(await openLibrary(dir, source), output, listenOptions)).rejects.toThrow();
  expect(synth).toHaveBeenCalledTimes(2);
  const held = await openLibrary(dir, source);
  expect(held.pending).toBe("speech");
  await held.reconcile();
  const resumed = await openLibrary(dir, source);
  await expect(render(resumed, output, listenOptions)).rejects.toThrow("quality");
  expect(synth).toHaveBeenCalledTimes(2);
  expect(resumed.needsSynthesis(400)).toBe(false);
  expect(upload).not.toHaveBeenCalled();
  expect((await openLibrary(dir, source)).production.reused).toBe(0);
  await resumed.reconcile(true);
  expect((await openLibrary(dir, source)).needsSynthesis(400)).toBe(true);
});

it("keeps the first voice adjustable after a silent opening divider", async () => {
  const source = book(["***", "“A long first line.”"]);
  const heard = withListeners("miscast");
  await render(await openLibrary(dir, source), output, listenOptions);
  expect(synth).toHaveBeenCalledTimes(1);
  expect(heard).toHaveLength(6);
  expect((await openLibrary(dir, source)).state.fits).toEqual([{ roleId: "visitor", preset: "lighter" }]);
});

it("retakes an approved series cue exactly and saves only the matching performance", async () => {
  const b = { ...book(["“Can you hear Ona?”"]), offset: 0 };
  const guide = await openSeries(dir, b);
  await guide.save(
    seedScore(b, {
      version: 1,
      language: "en",
      editionID: b.editionID,
      work: b.work,
      offset: 0,
      engine: "eleven_v4",
      model: b.model,
      voices,
      cast,
      tuning: [{ roleId: "visitor", pitch: 1.04, pace: 1.08, gain: 0 }],
      rules: [{ form: "Ona", spoken: "OH-nah", scope: "series", basis: "reader", mode: "say" }],
      dictionaries: [{ pronunciation_dictionary_id: "story", version_id: "v1" }],
      passages: [
        {
          hash: b.passages[0].hash,
          cues: [{ roleId: "visitor", delivery: "quiet", pause: "short", dependsOnContext: true }],
        },
      ],
    }),
  );
  await guide.approve();
  const heard = withListeners("flat");
  synth
    .mockImplementationOnce(async (_, init) => wave(JSON.parse(String(init?.body))))
    .mockImplementationOnce(async (_, init) => {
      const data = await wave(JSON.parse(String(init?.body))).json();
      const audio = Buffer.from(data.audio_base64, "base64");
      audio.fill(0, 3600, 4400);
      return Response.json({ ...data, audio_base64: audio.toString("base64") });
    });
  await render(await openLibrary(dir, b, guide), output, listenOptions);
  const [first, next] = synth.mock.calls.map(([, req]) => JSON.parse(String(req?.body)));
  expect(first.inputs[0].text).toBe("[quiet] “Can you hear OH-nah?” [short pause]");
  expect(next).toEqual(first);
  expect(heard).toHaveLength(6);
  expect((await openLibrary(dir, b, guide)).production.reused).toBe(1);
});

it("resumes the same blind speaker check when a listener goes offline between scenes", async () => {
  const source = book(
    ["“A small blue boat had passed the island, headed for the green light across the inlet.”", "“Give me a minute.”"],
    [0, 1],
  );
  const before = withListeners("lostReference");
  await expect(render(await openLibrary(dir, source), output, listenOptions)).rejects.toThrow();
  expect(before).toHaveLength(6);
  expect(before[3]).toHaveLength(3);
  const hold = await openLibrary(dir, source);
  expect(hold.pending).toBe("listening");
  expect(hold.heldScene).toBe(1);
  await hold.reconcile();
  const after = withListeners();
  await render(await openLibrary(dir, source), output, listenOptions);
  expect(after).toHaveLength(3);
  expect(after[0]).toHaveLength(3);
  expect(after[0][2]).toEqual(before[3][2]);
  expect(synth).toHaveBeenCalledTimes(2);
  expect((await openLibrary(dir, source)).production.reused).toBe(2);
});

it("migrates a silent-only legacy index without locking the first spoken role", async () => {
  const source = book(["***", "“A long first line.”"]);
  synth.mockResolvedValueOnce(new Response(null, { status: 429 }));
  await expect(render(await openLibrary(dir, source), output, options)).rejects.toThrow();
  const old = await openLibrary(dir, source);
  expect(old.state.cast?.roles).toHaveLength(2);
  expect(old.state.takes[0].clips[0].frames).toBe(12000);
  delete old.state.fits;
  await old.persist();
  const heard = withListeners("miscast");
  await render(await openLibrary(dir, source), output, listenOptions);
  expect(heard).toHaveLength(6);
  expect((await openLibrary(dir, source)).state.fits).toEqual([{ roleId: "visitor", preset: "lighter" }]);
});

it("keeps real legacy speech locked even at the exact length of a divider", async () => {
  const line = "“" + "a".repeat(48) + "”";
  const source = book([line]);
  await render(await openLibrary(dir, source), output, options);
  const old = await openLibrary(dir, source);
  expect(old.state.takes[0].clips[0].frames).toBe(12000);
  delete old.state.fits;
  await old.persist();
  const revised = await openLibrary(dir, book([line, "“How are you?”"], [0, 1]));
  expect(revised.state.fits).toContainEqual({ roleId: "visitor", preset: "original" });
});

async function draftRecording(profile: string, uncertain = false, second = "“I have another velli.”") {
  const source = { ...book(["“Do you see the velli?”", second], [0, 1]), offset: 0 };
  const series = await openSeries(profile, source, "Star ferry");
  await series.save(seedScore(source, {
    version: 1, language: "en", editionID: source.editionID, work: source.work, offset: 0,
    engine: "eleven_v4", model: source.model, voices, cast,
    rules: [{ form: "velli", spoken: "VEH-lee", scope: "book", basis: "inferred", mode: "suggest" }],
    passages: source.passages.map(({ hash }) => ({
      hash, cues: [{ roleId: "visitor", delivery: "quiet", pause: "none", dependsOnContext: false, uncertain }],
    })),
  }));
  return { source, series };
}

it("reserves the longer pronunciation on later lines before spending on the first retry", async () => {
  const { series, source } = await draftRecording(dir, false, "“One velli, two velli.”");
  const open = () => openLibrary(dir, source, series, true);
  const costs = (retakeCharacters: number) => ({ ...options, audioReview: { apiKey: "review-only", retakeCharacters } });
  const retry = "[quiet] “Do you see the VEH-lee?”".length;
  const extra = 2 * ("VEH-lee".length - "velli".length);
  withListeners("reading");
  await expect(render(await open(), output, costs(retry + extra - 1))).rejects.toThrow(/allowance/);
  expect(synth).toHaveBeenCalledTimes(1);
  expect(upload).not.toHaveBeenCalled();
  const held = await open();
  expect(held.state.held?.retakeDispatched).toBeUndefined();
  await held.reconcile();
  withListeners("reading");
  await render(await open(), output, costs(retry + extra));
  expect(synth).toHaveBeenCalledTimes(3);
  expect(JSON.parse(String(synth.mock.calls[2][1]?.body)).inputs[0].text).toBe("[quiet] “One VEH-lee, two VEH-lee.”");
});

it("checks the later request size before it can lock an unusable draft reading", async () => {
  const { series, source } = await draftRecording(dir, false, "“" + "velli ".repeat(260) + "velli.”");
  const open = () => openLibrary(dir, source, series, true);
  withListeners("reading");
  await expect(render(await open(), output, {
    ...options, audioReview: { apiKey: "review-only", retakeCharacters: 5000 },
  })).rejects.toThrow(/later scene/);
  expect(synth).toHaveBeenCalledTimes(1);
  const held = await open();
  expect(held.state.decisions).toBeUndefined();
  expect(held.state.held?.retakeDispatched).toBeUndefined();
  await expect(measure(held.production, voices, { reviewAudio: true, retakeCharacters: 0 })).resolves.toMatchObject({ scenes: 2 });
});

it("uses one explicit checked draft confirmation, preserves the source and leaves series approvals alone", async () => {
  const profile = join(dir, "account-personal");
  const { source, series } = await draftRecording(profile);
  const log = vi.spyOn(console, "log").mockImplementation(() => {});
  vi.spyOn(books, "importBook").mockResolvedValue(source);
  vi.spyOn(inference, "listModels").mockResolvedValue([{ slug: "gpt-6.3-astra", display_name: "Astra" }]);
  vi.spyOn(roster, "checkRoster").mockResolvedValue({ voices, remaining: 500, balance: "500", tier: "free" });
  vi.stubEnv("ELEVENLABS_API_KEY", "private-voice-key");
  vi.stubEnv("OPENAI_API_KEY", "review-only");
  const flags = ["private.epub", "--series", "Star ferry", "--review-audio", "--retake-characters", "400"];
  const heard = withListeners("reading");
  await run(["estimate", ...flags, "--json"], dir);
  expect(JSON.parse(log.mock.calls.at(-1)![0])).toMatchObject({
    approved: false, directorCalls: 0, audioReview: { draft: true, calls: 6, maximumCalls: 12 },
  });
  const record = ["render", ...flags, "--output", output];
  await run(record, dir, async () => "RECORD AND BACK UP CHATGPT gpt-6.3-astra 1-2 REVIEW API 400");
  expect(synth).not.toHaveBeenCalled();
  const accept = vi.fn(async (message: string) => {
    expect(message).toContain("REVIEW API 400 DRAFT");
    expect(log.mock.calls.flat().join(" ")).toContain("Your series approvals stay unchanged.");
    return message.split("Type ")[1].split(" to proceed")[0];
  });
  await run(record, dir, accept);
  expect(accept).toHaveBeenCalledOnce();
  expect(heard).toHaveLength(9);
  expect(send).not.toHaveBeenCalled();
  expect(upload).toHaveBeenCalledTimes(2);
  expect(synth.mock.calls.map(([, init]) => JSON.parse(String(init?.body)).inputs)).toEqual([
    [{ voice_id: "a", text: "[quiet] “Do you see the velli?”" }],
    [{ voice_id: "a", text: "[quiet] “Do you see the VEH-lee?”" }],
    [{ voice_id: "a", text: "[quiet] “I have another VEH-lee.”" }],
  ]);
  const saved = await openSeries(profile, source, "Star ferry");
  expect(saved.approved).toBe(false);
  expect(saved.hash).toBe(series.hash);
  expect((await openLibrary(profile, source, saved, true)).production.reused).toBe(2);
  expect((await openLibrary(profile, source, saved)).production.reused).toBe(0);
  await run([...record.slice(0, -1), join(dir, "again.katariaudio")], dir, accept);
  expect(accept).toHaveBeenCalledOnce();
  expect(synth).toHaveBeenCalledTimes(3);
  await saved.approve();
  expect((await openLibrary(profile, source, saved, true)).production.reused).toBe(0);
});

it("recovers the exact compared pronunciation after the listeners disconnect, without buying either take twice", async () => {
  const { series, source } = await draftRecording(dir);
  const open = () => openLibrary(dir, source, series, true);
  withListeners("reading", true);
  await expect(render(await open(), output, listenOptions)).rejects.toThrow();
  expect(synth).toHaveBeenCalledTimes(2);
  expect(upload).not.toHaveBeenCalled();
  const held = await open();
  expect(held.state.held?.correction?.choices).toEqual([1]);
  expect(held.state.decisions).toBeUndefined();
  await held.reconcile();
  const tampered = await open();
  tampered.state.held!.correction!.choices = [2];
  const heard = withListeners();
  await expect(render(tampered, output, listenOptions)).rejects.toThrow(/pronunciation comparison/);
  const truncated = await open();
  delete truncated.state.held!.correction;
  await expect(render(truncated, output, listenOptions)).rejects.toThrow(/pronunciation comparison/);
  await expect(render(await open(), output, {
    ...options, audioReview: { apiKey: "review-only", retakeCharacters: 1 },
  })).rejects.toThrow(/allowance/);
  await (await open()).reconcile();
  expect(heard).toHaveLength(0);
  await render(await open(), output, listenOptions);
  expect(heard).toHaveLength(6);
  expect(synth).toHaveBeenCalledTimes(3);
  expect(JSON.parse(String(synth.mock.calls[2][1]?.body)).inputs[0].text).toContain("VEH-lee");
  expect((await open()).state.decisions?.[series.hash!]).toEqual([
    { roleId: "visitor", name: "velli", spoken: "VEH-lee" },
  ]);
});

it("cannot silently promote an uncertain, changed or unchecked draft", async () => {
  const { series, source } = await draftRecording(dir, true);
  const uncertain = await openLibrary(dir, source, series, true);
  await expect(render(uncertain, output, listenOptions)).rejects.toThrow(/uncertain speakers/);
  await series.save({ ...series.score!, passages: series.score!.passages.map(p => ({
    ...p, cues: p.cues.map(c => ({ ...c, uncertain: false })),
  })) });
  await expect(render(uncertain, output, listenOptions)).rejects.toThrow(/Refresh/);
  await expect(render(await openLibrary(dir, source, series, true), output, options)).rejects.toThrow(/requires audio review/);
  expect(synth).not.toHaveBeenCalled();
  expect(upload).not.toHaveBeenCalled();
});

function suggestVelli() {
  send.mockResolvedValueOnce({ status: "completed", output: [{
    status: "completed", type: "message", role: "assistant", content: [{ type: "output_text",
      text: JSON.stringify({ ...cast, pronunciations: [{ name: "velli", reading: "VEH-lee" }] }) }],
  }] });
}

it("reserves later undirected occurrences and never buys a retry that could strand a long passage", async () => {
  const source = book(["“Take this velli.”", "“" + "velli ".repeat(260) + "velli.”"], [0, 1]);
  suggestVelli();
  withListeners("reading");
  await expect(render(await openLibrary(dir, source), output, listenOptions)).rejects.toThrow(/later scene/);
  expect(synth).toHaveBeenCalledTimes(1);
  expect(upload).not.toHaveBeenCalled();
});

it("uses printed names when extending a recording originally made without listeners", async () => {
  const first = book(["“I found the velli.”"]);
  suggestVelli();
  await render(await openLibrary(dir, first), output, options);
  const second = book([...first.texts, "“Take this velli.”"], [0, 1]);
  const heard = withListeners();
  await render(await openLibrary(dir, second), join(dir, "second.katariaudio"), listenOptions);
  expect(heard).toHaveLength(3);
  expect(JSON.parse(heard[0][0].text).readingOptions).toBeUndefined();
  expect(synth).toHaveBeenCalledTimes(2);
});

it("resumes old shared-voice cues only when no speaker-dependent decision is needed", async () => {
  await render(await openLibrary(dir, book(["“Welcome.”"])), output, options);
  const source = book(["“Take the velli.”"]);
  const open = () => openLibrary(dir, source);
  const legacy = await open();
  legacy.state.cast!.roles.push({ roleId: "keeper", voiceId: "a", aliases: [], description: "Quiet" });
  legacy.state.directed = {
    key: books.sceneKey(source, legacy.production.scenes[0]),
    cues: [{ voiceId: "a", delivery: "neutral", pause: "none", dependsOnContext: false }],
  };
  delete legacy.state.decisions;
  await legacy.persist();
  synth.mockClear();
  send.mockClear();
  const second = join(dir, "legacy.katariaudio");
  const withReading = await open();
  expect(withReading.state.decisions?.standalone).toEqual([]);
  await expect(render(withReading, second, listenOptions)).rejects.toThrow(/ambiguous/);
  withReading.production.readingProfile!.saved = [{ name: "velli", spoken: "VEH-lee", roleId: "keeper" }];
  await expect(render(withReading, second, options)).rejects.toThrow(/ambiguous/);
  expect(synth).not.toHaveBeenCalled();
  await render(await open(), second, options);
  expect(send).not.toHaveBeenCalled();
  expect(synth).toHaveBeenCalledTimes(1);
  expect((await open()).state.decisions?.standalone).toEqual([]);
});

it("preserves a newly directed hint through an interruption while extending a legacy cast", async () => {
  await render(await openLibrary(dir, book(["“Who are you?”"])), output, options);
  const source = book(["“Take the velli.”"]);
  const open = () => openLibrary(dir, source);
  const direct = send.getMockImplementation()!;
  send.mockImplementationOnce(async request => {
    const result = await direct(request);
    const text = result.output[0].content[0];
    text.text = JSON.stringify({ ...JSON.parse(text.text), pronunciations: [{ name: "velli", reading: "VEH-lee" }] });
    return result;
  });
  const second = join(dir, "new.katariaudio");
  const before = withListeners("outage");
  await expect(render(await open(), second, listenOptions)).rejects.toThrow();
  const pending = await open();
  expect(pending.state.decisions?.standalone).toEqual([]);
  expect(JSON.parse(before[0][0].text).readingOptions[0].name).toBe("velli");
  await pending.reconcile();
  const after = withListeners();
  await render(await open(), second, listenOptions);
  expect(after[0][0].text).toEqual(before[0][0].text);
  expect(synth).toHaveBeenCalledTimes(2);
});

it("bounds previously selected readings even when the next speaker is unknown", async () => {
  suggestVelli();
  withListeners("reading");
  await render(await openLibrary(dir, book(["Here is the velli."])), output, listenOptions);
  // The estimate assigns dialogue to the visitor. The narrator has a longer reading.
  const line = (count: number) => book(["“" + "velli ".repeat(count) + "vellium.”"]);
  const ready = await openLibrary(dir, line(20));
  expect(ready.state.decisions?.standalone?.[0].roleId).toBe("narrator");
  const q = await measure(ready.production, ready.voices);
  expect(q.maxTagged).toBe(q.characters + 40 + "[disappointed]  [short pause]".length);
  const tooLong = await openLibrary(dir, line(260));
  send.mockClear();
  synth.mockClear();
  await expect(measure(tooLong.production, tooLong.voices)).rejects.toThrow(/saved pronunciation/);
  await expect(render(tooLong, join(dir, "long.katariaudio"), listenOptions)).rejects.toThrow(/saved pronunciation/);
  expect(send).not.toHaveBeenCalled();
  expect(synth).not.toHaveBeenCalled();
});

it.each([false, true])("resumes a prior standalone hold with newly eligible hints, comparison %s", async comparing => {
  const source = book(["“Take the velli.”"]);
  withListeners(comparing ? "flat" : "outage", comparing);
  await expect(render(await openLibrary(dir, source), output, listenOptions)).rejects.toThrow();
  const old = await openLibrary(dir, source);
  // Prior signatures covered the exact script but omitted the director's hints.
  old.state.cast!.pronunciations.push({ name: "velli", reading: "VEH-lee" });
  await old.reconcile();
  const heard = withListeners();
  // Current holds must reject a changed option list, even when they had no options originally.
  await expect(render(await openLibrary(dir, source), output, listenOptions)).rejects.toThrow(/exact held edition/);
  expect(heard).toHaveLength(0);
  delete old.state.held!.version;
  await old.persist();
  await render(await openLibrary(dir, source), output, listenOptions);
  expect(heard).toHaveLength(3);
  expect(synth).toHaveBeenCalledTimes(comparing ? 2 : 1);
  expect((await openLibrary(dir, source)).state.decisions?.standalone).toEqual([
    { name: "velli", roleId: "visitor", spoken: "velli" },
  ]);
});

it("checks the proposed spelling and the next same-speaker scene for a freshly imported standalone book", async () => {
  const source = book(["“Do you see the velli?”", "“I have another velli.”"], [0, 1]);
  suggestVelli();
  const heard = withListeners("reading");
  await render(await openLibrary(dir, source), output, listenOptions);
  expect(heard).toHaveLength(9);
  expect(synth.mock.calls.map(([, init]) => JSON.parse(String(init?.body)).inputs[0].text)).toEqual([
    source.texts[0], "“Do you see the VEH-lee?”", "“I have another VEH-lee.”",
  ]);
  const saved = await openLibrary(dir, book(["“This velli!”"]));
  const quote = await measure(saved.production, saved.voices);
  expect(quote.spoken).toBe("“This VEH-lee!”".length);
  expect(saved.state.decisions?.standalone?.[0]).toMatchObject({ roleId: "visitor", name: "velli", spoken: "VEH-lee" });
});
