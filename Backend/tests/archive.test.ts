import { createHash, randomBytes, randomUUID } from "node:crypto";
import { convexTest } from "convex-test";
import { afterEach, beforeEach, expect, test, vi } from "vitest";
import { internal } from "../convex/_generated/api";
import schema from "../convex/schema";
import { wav } from "../convex/synthesis";

const modules = import.meta.glob("../convex/**/*.{ts,js}");
const alpha = randomBytes(32).toString("hex"), beta = randomBytes(32).toString("hex");
const hash = (s: string | Uint8Array) => createHash("sha256").update(s).digest("hex");
const clip = wav(new Uint8Array(4800));
const part = {
  consent: "private-archive-v1", creation: randomUUID(), source: "mac", index: 0, count: 2,
  edition: hash("edition"), work: hash("work"), language: "en", title: "River", model: "gpt-6.3-astra",
  first: 5, scalarOffset: 0, hashes: [hash("The river.")], starts: [0], duration: 0.1,
  voices: [{ roleId: "narrator", voiceId: "voice" }], sha256: hash(clip),
};
const creation = { creation: part.creation };
const item = { ...creation, index: 0 };
const db = () => convexTest(schema, modules);
let t: ReturnType<typeof db>;
beforeEach(() => {
  t = db();
  vi.stubEnv("KATARI_ARCHIVE_DAILY_BYTES", "100000000");
});
afterEach(() => { vi.unstubAllEnvs(); vi.useRealTimers(); });

function post(route: string, payload: object, key = alpha) {
  const raw = payload instanceof ArrayBuffer;
  return t.fetch("/v1/audiobooks/" + route, {
    method: "POST", headers: { "Content-Type": raw ? "application/octet-stream" : "application/json", "X-Katari-Key": key },
    body: raw ? payload : JSON.stringify(payload),
  });
}

async function json(route: string, body: object, key = alpha) {
  const r = await post(route, body, key);
  expect(r.status, route).toBe(200);
  return r.json();
}

function pack(metadata: object = part, audio: Uint8Array = clip) {
  const data = new TextEncoder().encode(JSON.stringify(metadata));
  const packet = new Uint8Array(4 + data.length + audio.byteLength);
  new DataView(packet.buffer).setUint32(0, data.length, true);
  packet.set(data, 4);
  packet.set(audio, 4 + data.length);
  return packet.buffer;
}

test("each local take is durable before the rest of the book arrives, with account-only replay", async () => {
  expect(await json("archiveStatus", {})).toEqual({ enabled: true, owner: hash(alpha) });
  expect(await json("archive", pack())).toEqual({ ...item, sha256: part.sha256, archived: true });
  const request = { cursor: null };
  expect(await json("archiveList", request)).toMatchObject({
    items: [{ ...creation, saved: 1, count: 2, source: "mac", title: "River" }], next: null,
  });
  const audio = await post("archiveAudio", item);
  expect(audio.status).toBe(200);
  expect(audio.headers.get("cache-control")).toContain("no-store");
  expect(audio.headers.get("content-type")).toBe("audio/wav");
  expect(new Uint8Array(await audio.arrayBuffer())).toEqual(clip);
  expect(await json("archiveList", request, beta)).toEqual({ items: [], next: null });
  expect((await post("archiveAudio", item, beta)).status).toBe(403);
  expect((await post("archiveList", { ...request, owner: hash(alpha) }, beta)).status).toBe(400);
  expect((await post("archive", pack(), "")).status).toBe(403);
  expect(await t.run(ctx => ctx.db.query("books").first())).toBeNull();
  expect(await t.run(ctx => ctx.db.query("editionKeys").first())).toBeNull();
});

test("only the same owner can recover a chapter by its exact personal narration requests", async () => {
  const audio = Uint8Array.of(0xff, 0xfb, 0x90, 0x00, ...new Uint8Array(413));
  const request = hash("exact edition, voice, text and position");
  const phone = { ...part, source: "iphone", model: "eleven_flash_v2_5", request, count: 1,
    duration: 0.026, scalarOffset: 6, sha256: hash(audio) };
  await json("archive", pack(phone, audio));
  const chapter = { edition: phone.edition, voice: phone.voices[0].voiceId, model: phone.model, first: 5, end: 9 };
  expect(await json("archiveHistory", chapter)).toEqual({ requests: [request] });
  for (const mismatch of [{ first: 6 }, { end: 5, first: 2 }, { edition: hash("other") },
    { voice: "other" }, { model: "eleven_multilingual_v2" }]) {
    expect(await json("archiveHistory", { ...chapter, ...mismatch })).toEqual({ requests: [] });
  }
  expect(await json("archiveHistory", chapter, beta)).toEqual({ requests: [] });
  expect((await post("archiveHistory", { ...chapter, owner: hash(alpha) }, beta)).status).toBe(400);
  expect((await post("archiveHistory", { ...chapter, end: 4 })).status).toBe(400);
  const query = { requests: [request, hash("not a match")] };
  expect(await json("archiveMatch", query, beta)).toEqual({ clips: [] });
  expect((await post("archiveMatch", { ...query, owner: hash(alpha) }, beta)).status).toBe(400);
  expect((await post("archiveMatch", { requests: Array(13).fill(request) })).status).toBe(400);
  expect((await post("archive", pack({ ...phone, request: hash("different") }, audio))).status).toBe(409);
  vi.stubEnv("KATARI_ARCHIVE_DAILY_BYTES", "0");
  const expected = { ...item, request, edition: phone.edition, first: phone.first, scalarOffset: 6,
    hashes: phone.hashes, sha256: phone.sha256, duration: phone.duration, starts: [0],
    model: phone.model, voice: phone.voices[0].voiceId };
  expect(await json("archiveMatch", query)).toEqual({ clips: [expected] });
  const result = await post("archiveAudio", item);
  expect(result.headers.get("content-type")).toBe("audio/mpeg");
  expect(new Uint8Array(await result.arrayBuffer())).toEqual(audio);
  await json("archiveDelete", creation);
  expect(await json("archiveMatch", query)).toEqual({ clips: [] });
  expect(await json("archiveHistory", chapter)).toEqual({ requests: [] });
});

test("a historical Mac recording can lack the original director model", async () => {
  await json("archive", pack({ ...part, model: "unknown" }));
  expect((await t.query(internal.archive.list, { source: "mac" })).items[0].model).toBe("unknown");
});

test("out-of-order iPhone clips, duplicates and lost replies never replace an accepted take", async () => {
  const audio = Uint8Array.of(0xff, 0xfb, 0x90, 0x00, ...new Uint8Array(413));
  const phone = { ...part, source: "iphone", index: 1, model: "eleven_flash_v2_5",
    duration: 0.026, scalarOffset: 6, sha256: hash(audio) };
  const packet = pack(phone, audio);
  const ack = await json("archive", packet);
  expect(await json("archive", packet)).toEqual(ack);
  for (const change of [
    { title: "Replacement" }, { count: 3 }, { first: 2 }, { hashes: [hash("other")] }, { starts: [0.01] },
    { duration: 0.08 }, { voices: [{ roleId: "narrator", voiceId: "changed" }] },
  ]) {
    const r = await post("archive", pack({ ...phone, ...change }, audio));
    expect(r.status).toBe(409);
    expect(await r.json()).toEqual({ error: "archive_conflict" });
  }
  const alternate = audio.slice();
  alternate[15]++;
  expect((await post("archive", pack({ ...phone, sha256: hash(alternate) }, alternate))).status).toBe(409);
  const beginning = { ...phone, index: 0, scalarOffset: 0, first: 1 };
  expect((await post("archive", pack({
    ...beginning, voices: [{ roleId: "narrator", voiceId: "changed" }],
  }, audio))).status).toBe(409);
  await json("archive", pack(beginning, audio));
  const saved = await post("archiveAudio", { ...item, index: 1 });
  expect(saved.headers.get("content-type")).toBe("audio/mpeg");
  expect(new Uint8Array(await saved.arrayBuffer())).toEqual(audio);
  expect(await json("archiveList", { cursor: null })).toMatchObject({
    items: [{ saved: 2, count: 2, source: "iphone", first: 1, voice: "voice", model: "eleven_flash_v2_5" }],
  });
  expect(await t.run(ctx => ctx.db.system.query("_storage").collect())).toHaveLength(2);
});

test("the same creation ID on two accounts never links them, even on delete and retry", async () => {
  await json("archive", pack());
  await json("archive", pack(), beta);
  await json("archiveDelete", creation);
  await json("archiveDelete", creation);
  expect((await post("archiveAudio", item)).status).toBe(403);
  expect((await post("archiveAudio", item, beta)).status).toBe(200);
  expect(await json("archiveList", { cursor: null })).toEqual({ items: [], next: null });
  const delayed = await post("archive", pack({ ...part, index: 1 }));
  expect(delayed.status).toBe(409);
  expect(await delayed.json()).toEqual({ error: "archive_deleted" });
  const early = { creation: randomUUID() };
  await json("archiveDelete", early);
  expect((await post("archive", pack({ ...part, ...early }))).status).toBe(409);
  expect(await t.run(ctx => ctx.db.system.query("_storage").collect())).toHaveLength(1);
});

test("unknown fields, provider secrets, wrong consent, corrupt audio and invalid timings never reach storage", async () => {
  for (const invalid of [
    { owner: hash(beta) }, { request: hash("phone only") }, { apiKey: "secret" }, { texts: ["test"] }, { consent: "reader-stream-v1" },
    { creation: "guess" }, { index: 2 }, { index: -1 }, { count: 3001 }, { duration: 1 },
    { sha256: hash("other") }, { starts: [] }, { starts: [0, 0.1], hashes: [...part.hashes, ...part.hashes] },
    { voices: [{ ...part.voices[0], aliases: ["Alias"] }] }, { source: "managed" }, { model: "eleven_flash_v2_5" },
  ]) expect((await post("archive", pack({ ...part, ...invalid }))).status).toBe(400);
  const fake = new Uint8Array(clip.length);
  for (const bytes of [new ArrayBuffer(0), new ArrayBuffer(8), pack({ ...part, sha256: hash(fake) }, fake)]) {
    expect((await post("archive", bytes)).status).toBe(400);
  }
  expect((await post("archive", part)).status).toBe(400);
  expect((await post("archiveList", pack())).status).toBe(400);
  expect(await t.run(ctx => ctx.db.query("recordings").first())).toBeNull();
  expect(await t.run(ctx => ctx.db.system.query("_storage").first())).toBeNull();
});

test("retries do not spend the upload allowance, and disabling new writes keeps owner access and deletion", async () => {
  vi.useFakeTimers();
  const packet = pack();
  vi.stubEnv("KATARI_ARCHIVE_DAILY_BYTES", String(packet.byteLength));
  const first = await json("archive", packet);
  expect(await json("archiveStatus", {})).toMatchObject({ enabled: false });
  expect(await json("archive", packet)).toEqual(first);
  expect(await (await post("archive", pack({ ...part, index: 1 }))).json()).toEqual({ error: "rate_limited" });
  vi.setSystemTime(Date.now() + 86_400_000);
  expect(await json("archiveStatus", {})).toMatchObject({ enabled: true });
  vi.stubEnv("KATARI_ARCHIVE_DAILY_BYTES", undefined);
  expect(await (await post("archive", pack({ ...part, index: 1 }))).json()).toEqual({ error: "disabled" });
  expect(await json("archive", packet)).toEqual(first);
  expect((await post("archiveAudio", item)).status).toBe(200);
  await json("archiveDelete", creation);
  expect(await t.run(ctx => ctx.db.system.query("_storage").first())).toBeNull();
});

test("deletion immediately hides long backups and clears all batches without leaving audio", async () => {
  vi.useFakeTimers();
  for (let index = 0; index < 66; index++) {
    await json("archive", pack({ ...part, index, count: 66, first: index }));
  }
  await json("archiveDelete", creation);
  expect((await post("archiveAudio", { ...creation, index: 65 })).status).toBe(403);
  await t.finishAllScheduledFunctions(vi.runAllTimers);
  expect(await t.run(ctx => ctx.db.system.query("_storage").first())).toBeNull();
  expect(await t.run(ctx => ctx.db.query("recordingParts").first())).toBeNull();
  expect(await t.run(ctx => ctx.db.query("recordings").first())).toBeNull();
});

test("operator tools page both accounts by source and inspect private audio without a public URL", async () => {
  for (let i = 0; i < 17; i++) await json("archive", pack({ ...part, index: 16 - i, count: 17, first: 16 - i }));
  await json("archive", pack(), beta);
  const archive = await t.query(internal.archive.list, { source: "mac" });
  expect(archive.items).toMatchObject([
    { owner: hash(beta), state: "partial", saved: 1 }, { owner: hash(alpha), state: "ready", saved: 17 },
  ]);
  const id = archive.items[1].id;
  const start = await t.query(internal.archive.inspect, { id });
  expect(start.next).toBeTruthy();
  const end = await t.query(internal.archive.inspect, { id, cursor: start.next });
  expect(end.next).toBeNull();
  expect([...start.parts, ...end.parts]).toMatchObject(Array.from({ length: 17 }, (_, i) => ({ index: i, first: i })));
  expect(JSON.stringify(start)).not.toMatch(/https?:|private-archive-v1/);
  const take = start.parts[0];
  expect(new Uint8Array(await t.mutation(internal.archive.read, { id: take.id }))).toEqual(clip);
  await t.run(async ctx => {
    await ctx.db.patch(take.id, { sha256: hash("different audio") });
  });
  await expect(t.mutation(internal.archive.read, { id: take.id })).rejects.toThrow("not_ready");
  await json("archiveDelete", creation);
  await expect(t.query(internal.archive.inspect, { id })).rejects.toThrow("access_denied");
  await expect(t.mutation(internal.archive.read, { id: take.id })).rejects.toThrow("access_denied");
  expect((await t.query(internal.archive.list, { source: "mac" })).items).toHaveLength(1);
});
