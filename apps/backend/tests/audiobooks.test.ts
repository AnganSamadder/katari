import auditions from "../../../fixtures/narration/expected-roles.json";
import { createHash, randomBytes, randomUUID } from "node:crypto";
import { convexTest, type TestConvex } from "convex-test";
import { afterEach, beforeEach, expect, test, vi } from "vitest";
import { internal } from "../convex/_generated/api";
import type { Id } from "../convex/_generated/dataModel";
import schema from "../convex/schema";
import * as config from "../convex/config";

const modules = import.meta.glob("../convex/**/*.{ts,js}");
const key = randomBytes(32).toString("hex");
const reader = randomBytes(32).toString("hex");
const hash = (text: string | Uint8Array) => createHash("sha256").update(text).digest("hex");
const original = ["A lantern rose. 🏮", "Mira ran."];
const price = [...original.join("")].length;
const initial = 500;
const voices = [{ voiceId: "n", style: "warm", language: "*" }, { voiceId: "m", style: "dry", language: "*" }];

function direct(body: { input: string }, pronunciations: { name: string; reading: string }[] = []) {
  const { spans } = JSON.parse(body.input);
  const reply = {
    roles: [{ roleId: "narrator", voiceId: "n", description: "Warm", aliases: [] },
      { roleId: "mira", voiceId: "m", description: "Quick", aliases: ["Mira"] }],
    pronunciations,
    spans: spans?.map(({ id, text }: { id: string; text: string }) => ({
      id, roleId: /^[“「]/.test(text) ? "mira" : "narrator", kind: /^[“「]/.test(text) ? "dialogue" : "narration",
      delivery: "neutral", pause: "none", uncertain: false, dependsOnContext: text === "“Wait!”",
    })),
  };
  return Response.json({ status: "completed", output: [{
    type: "message", role: "assistant", status: "completed",
    content: [{ type: "output_text", text: JSON.stringify(reply) }],
  }] });
}

// Ten milliseconds per Unicode scalar, with a 100 ms silent splice between turns.
function recording(inputs: { text: string; voice_id: string }[], signal = "\x10\x10") {
  const characters: string[] = [];
  const starts: number[] = [];
  const ends: number[] = [];
  let pcm = "";
  const voice_segments = inputs.map(({ text, voice_id }, i) => {
    if (i) pcm += "\0".repeat(2400 * 2);
    const first = characters.length;
    for (const character of text) {
      characters.push(character);
      starts.push(pcm.length / 48000);
      pcm += (i && signal !== "\x10\x10" ? "\x08\x08" : signal).repeat(240);
      ends.push(pcm.length / 48000);
    }
    return {
      voice_id, dialogue_input_index: i, character_start_index: first, character_end_index: characters.length,
      start_time_seconds: starts[first], end_time_seconds: ends.at(-1),
    };
  });
  return Response.json({
    audio_base64: btoa(pcm), voice_segments,
    alignment: { characters, character_start_times_seconds: starts, character_end_times_seconds: ends },
  }, { headers: { "request-id": "take", "character-cost": String(characters.length) } });
}

let t: TestConvex<typeof schema>;
const render = vi.fn(recording);
const provider = vi.fn<typeof fetch>(async (url, options) => {
  const body = JSON.parse(String(options?.body));
  if (url === "https://api.openai.com/v1/responses") return direct(body);
  if (url === "https://api.elevenlabs.io/v1/text-to-dialogue/with-timestamps?output_format=pcm_24000") {
    return render(body.inputs);
  }
  throw new Error("Unexpected outbound request");
});

beforeEach(() => {
  vi.useFakeTimers();
  vi.stubEnv("APPLE_ENVIRONMENT", undefined);
  vi.stubEnv("TEST_CREDIT_CAP", String(initial));
  vi.stubEnv("KATARI_GENERATION_ENABLED", "true");
  vi.stubEnv("KATARI_VOICES", JSON.stringify(voices));
  vi.stubEnv("KATARI_CATALOG_OWNER", hash(key));
  vi.stubEnv("OPENAI_API_KEY", "fixture");
  vi.stubEnv("ELEVENLABS_API_KEY", "fixture");
  vi.stubGlobal("fetch", provider);
  t = convexTest(schema, modules);
});

afterEach(() => {
  vi.restoreAllMocks();
  vi.useRealTimers();
  vi.unstubAllEnvs();
  vi.unstubAllGlobals();
  vi.resetAllMocks();
});

function grant() {
  return t.mutation(internal.credits.grant, { owner: hash(key), key: "test", amount: initial });
}

async function balance() {
  return (await call("account", {})).balance;
}

function post(route: string, body: object, secret = key) {
  return t.fetch("/v1/audiobooks/" + route, {
    method: "POST", body: JSON.stringify(body),
    headers: { "Content-Type": "application/json", ...(secret && { "X-Katari-Key": secret }) },
  });
}

type Job = {
  id: Id<"books">; state: string; used: number;
  parts: { id: Id<"parts">; sha256: string; frames: number; starts: number[] }[];
};
type Quote = { token: string; credits: number; balance: number; reused: number; uploads: number[] };
type Routes = {
  account: { balance: number }; quote: Quote; start: Job; cancel: Job; status: Job; delete: object; vote: object;
};

async function call<R extends keyof Routes>(route: R, body: object, secret = key): Promise<Routes[R]> {
  const response = await post(route, body, secret);
  const result = await response.json();
  expect(response.status, route + " " + JSON.stringify(result)).toBe(200);
  return result;
}

async function denied(route: string, body: object, secret = key) {
  const response = await post(route, body, secret);
  expect(response.status).toBeGreaterThanOrEqual(400);
  expect(response.status).toBeLessThan(500);
  const result = await response.json();
  expect(result).toEqual({ error: expect.stringMatching(/^[a-z_]+$/) });
  return result.error;
}

function selection(texts = original) {
  return {
    work: hash("The Lantern"), language: "en", model: "gpt-6.3-astra", narrator: "n",
    passages: texts.map(text => ({ hash: hash(text), count: [...text].length })), chapters: [0],
  };
}

async function prepare(texts = original, secret = key, chapters = [0], language = "en") {
  const input = { ...selection(texts), chapters, language };
  const quote = await call("quote", input, secret);
  const order = {
    ...input, token: quote.token, request: randomUUID(), approved: true, maxCredits: quote.credits,
    ...(quote.credits && { title: "The Lantern", texts: quote.uploads.map(i => texts[i]), archiveConsent: "private-archive-v1" }),
  };
  return { quote, order };
}

async function finish({ id }: Job, secret = key) {
  // Drain immediate workers without jumping ahead to their 12-minute watchdogs.
  await t.finishAllScheduledFunctions(() => vi.advanceTimersByTime(10));
  return call("status", { id }, secret);
}

async function audio(part: Job["parts"][number], secret = key) {
  const response = await post("audio", { id: part.id }, secret);
  expect(response.status).toBe(200);
  expect(response.headers.get("content-type")).toBe("audio/wav");
  expect(response.headers.get("cache-control")).toContain("no-store");
  const bytes = new Uint8Array(await response.arrayBuffer());
  expect(new TextDecoder().decode(bytes.slice(0, 4))).toBe("RIFF");
  expect(bytes.length).toBe(44 + 2 * part.frames);
  expect(hash(bytes)).toBe(part.sha256);
  return bytes;
}

test("one paid start, free replay without uploading prose, and a paid single-passage edit", async () => {
  await grant();
  const { quote, order } = await prepare();
  expect(quote).toMatchObject({ credits: price, balance: initial, reused: 0, total: 2 });
  expect(provider).not.toHaveBeenCalled();

  const started = await call("start", order);
  expect(started.state).toBe("queued");
  expect((await call("start", order)).id).toBe(started.id);
  expect(await balance()).toBe(initial - price);
  const book = await finish(started);
  expect(book).toMatchObject({ state: "ready", completed: 2, used: price, narrator: "n", shared: false });
  expect(book).toMatchObject({ cast: [
    { id: "narrator", name: "Narrator", voice: "warm" },
    { id: "mira", name: "Mira", voice: "dry" },
  ] });
  expect(book.parts).toHaveLength(1);
  const firstFrames = [...original[0]].length * 240;
  expect(book.parts[0]).toMatchObject({ first: 0, starts: [0, firstFrames + 2400] });
  const bytes = await audio(book.parts[0]);
  expect((await call("start", order)).id).toBe(started.id);
  expect(render).toHaveBeenCalledOnce();

  provider.mockClear();
  const replay = await prepare();
  expect(replay.quote).toMatchObject({ credits: 0, balance: initial - price, reused: 2 });
  expect(replay.order).not.toHaveProperty("texts");
  expect(await denied("start", { ...replay.order, texts: original })).toBe("invalid_input");
  const copy = await call("start", replay.order);
  expect(copy).toMatchObject({ state: "ready", used: 0 });
  expect((await audio(copy.parts[0])).length).toBe(bytes.length);
  expect(copy.parts[0].sha256).toBe(book.parts[0].sha256);
  expect(provider).not.toHaveBeenCalled();

  const replacement = "Mira waited.";
  const edit = await prepare([original[0], replacement]);
  expect(edit.quote).toMatchObject({ credits: replacement.length, reused: 1, balance: initial - price });
  const revision = await finish(await call("start", edit.order));
  expect(revision).toMatchObject({ state: "ready", used: replacement.length, completed: 2 });
  expect(render).toHaveBeenCalledTimes(2);
  expect(render).toHaveBeenLastCalledWith([{ text: replacement, voice_id: "n" }]);
  expect(await balance()).toBe(initial - price - replacement.length);
  const reused = await audio(revision.parts[0]);
  expect(revision.parts[0].frames).toBe(firstFrames + 1200);
  expect(hash(reused.subarray(44))).toBe(hash(bytes.subarray(44, reused.length)));
  expect(await t.query(ctx => ctx.db.query("scripts").first())).toBeNull();

  // A replay retains the shared file even after the first private manifest is erased.
  await call("delete", { id: book.id });
  await denied("audio", { id: book.parts[0].id });
  await audio(copy.parts[0]);
});

test("authentication, approval, exact text and an affordable bound precede any paid provider request", async () => {
  await denied("quote", selection(), "");
  await denied("quote", selection(), "malformed");
  const { order } = await prepare();
  expect(await denied("start", order)).toBe("insufficient_credits");
  await grant();
  const { order: approved } = await prepare();
  expect(await denied("start", { ...approved, approved: undefined })).toBe("invalid_input");
  expect(await denied("start", { ...approved, maxCredits: price - 1 })).toBe("stale");
  expect(await denied("start", { ...approved, texts: [original[0], "Mira sat."] })).toBe("invalid_input");
  expect(await denied("start", { ...approved, texts: undefined })).toBe("invalid_input");
  expect(await denied("start", { ...approved, token: hash("stale") })).toBe("stale");
  await t.finishAllScheduledFunctions(vi.runAllTimers);
  expect(await balance()).toBe(initial);
  expect(provider).not.toHaveBeenCalled();
});

test("an active order cannot be skipped while quoting the same work on another device", async () => {
  await grant();
  const { order } = await prepare();
  const running = await call("start", order);
  expect(await denied("quote", selection())).toBe("busy");
  const second = { ...order, request: randomUUID() };
  expect(await denied("start", second)).toBe("busy");
  await finish(running);
  expect(await denied("start", second)).toBe("stale");
  expect((await prepare()).quote.credits).toBe(0);
  expect(await balance()).toBe(initial - price);
  expect(render).toHaveBeenCalledOnce();
});

test("cancelling before dispatch releases the hold and scheduled work cannot restart it", async () => {
  await grant();
  const { order } = await prepare();
  const { id } = await call("start", order);
  expect(await balance()).toBe(initial - price);
  await denied("cancel", { id }, reader);
  expect((await call("cancel", { id })).state).toBe("cancelled");
  await t.finishAllScheduledFunctions(vi.runAllTimers);
  expect((await call("status", { id })).state).toBe("cancelled");
  expect(await balance()).toBe(initial);
  expect(provider).not.toHaveBeenCalled();
});

test.each(["cancel", "delete"] as const)("%s during provider speech preserves only the requested work", async action => {
  await grant();
  const { order } = await prepare(original, key, [0, 1]);
  const job = await call("start", order);
  const { id } = job;
  let receipt;
  vi.stubGlobal("fetch", async (...args: Parameters<typeof fetch>) => {
    const response = await provider(...args);
    if (String(args[0]).includes("elevenlabs.io")) {
      receipt = await call("cancel", { id });
      await call(action, { id });
    }
    return response;
  });
  await t.finishAllScheduledFunctions(() => vi.advanceTimersByTime(10));
  expect(receipt).toMatchObject({ state: "running", stopping: true });
  expect(render).toHaveBeenCalledOnce();
  expect(await t.run(ctx => ctx.db.query("scripts").collect())).toEqual([]);
  if (action === "delete") {
    await denied("status", { id });
    expect(await balance()).toBe(initial);
    expect(await t.run(ctx => ctx.db.system.query("_storage").collect())).toEqual([]);
    return;
  }
  const book = await call("status", { id });
  const used = [...original[0]].length;
  expect(book).toMatchObject({ state: "cancelled", completed: 1, used });
  expect(await balance()).toBe(initial - used);
  await audio(book.parts[0]);
  expect(await denied("audio", { id: book.parts[0].id }, reader)).toBe("access_denied");
  expect((await prepare(original, key, [0, 1])).quote).toMatchObject({ reused: 1, credits: price - used });
});

test("stop during direction never dispatches speech", async () => {
  await grant();
  const { order } = await prepare();
  const job = await call("start", order);
  vi.stubGlobal("fetch", async (...args: Parameters<typeof fetch>) => {
    await call("cancel", { id: job.id });
    return provider(...args);
  });
  expect(await finish(job)).toMatchObject({ state: "cancelled", used: 0 });
  expect(render).not.toHaveBeenCalled();
  expect(await balance()).toBe(initial);
});

test("private recordings, votes, audio and deletion stay with the buyer", async () => {
  await grant();
  const { order } = await prepare();
  const { id, parts } = await finish(await call("start", order));
  const clip = { id: parts[0].id };
  expect((await prepare(original, reader)).quote).toMatchObject({ credits: price, reused: 0, shared: false });
  await denied("status", { id }, reader);
  expect(await denied("audio", clip, reader)).toBe("access_denied");
  await denied("vote", { id, recommend: true }, reader);
  await denied("delete", { id }, reader);
  expect(await call("vote", { id, recommend: true })).toEqual({});
  expect(await call("status", { id })).toMatchObject({ recommended: true });
  expect(await call("vote", { id, recommend: false })).toEqual({});
  await audio(parts[0]);
  expect(await call("delete", { id })).toEqual({});
  await t.finishAllScheduledFunctions(vi.runAllTimers);
  await denied("status", { id });
  await denied("audio", clip);
  expect((await prepare()).quote.credits).toBe(price);
});

test("the private release blocks earlier transfers even with a matching EPUB and a current purchase", async () => {
  await grant();
  const master = await finish(await call("start", (await prepare()).order));
  const jobId = master.id;
  const owner = hash(reader);
  const proof = { evidence: "older release", expiresAt: Date.now() + 60_000 };
  const previous = await t.run(async ctx => {
    const book = (await ctx.db.get(jobId))!;
    const { work, language } = book;
    const publicationId = await ctx.db.insert("publications", {
      jobId, work, language, access: "entitled", ...proof,
    });
    await ctx.db.insert("entitlements", { jobId, owner, publicationId, work, language, ...proof });
    const copy = await ctx.db.insert("books", {
      work, language, owner, parent: jobId, token: "legacy", request: "legacy", state: "ready",
      model: book.model, config: book.config, completed: 2, total: 2, cast: book.cast, narrator: book.narrator,
      attempt: 1, used: 0, credits: 0, updated: Date.now(),
    });
    const { _id, _creationTime, ...take } = (await ctx.db.get(master.parts[0].id))!;
    await ctx.db.patch(take.asset, { references: 2 });
    return { id: copy, part: await ctx.db.insert("parts", { ...take, book: copy, license: jobId }) };
  });
  expect((await prepare(original, reader)).quote).toMatchObject({ credits: price, reused: 0, shared: false });
  expect(await call("status", { id: previous.id }, reader)).toMatchObject({ catalogUnavailable: true, cast: [] });
  for (const route of ["audio", "authorize"]) {
    expect(await denied(route, { id: previous.part }, reader)).toBe("access_denied");
  }
  await expect(t.mutation(internal.catalog.entitle, { jobId, owner, ...proof })).rejects.toThrow("disabled");
  await expect(t.mutation(internal.catalog.grant, {
    editions: [{ jobId, access: "global", ...proof }],
  })).rejects.toThrow("disabled");
  await t.mutation(internal.catalog.withdraw, { jobIds: [jobId] });
  await call("delete", { id: previous.id }, reader);
  await audio(master.parts[0]);
  expect((await prepare()).quote).toMatchObject({ credits: 0, reused: 2, shared: false });
});

test("an old global release cannot leak through the work or revised-edition indexes", async () => {
  await grant();
  const lines = Array.from({ length: 8 }, (_, i) => "A bright boat went past landing " + i + ".");
  const master = await finish(await call("start", (await prepare(lines)).order));
  const { work, language } = selection(lines);
  await t.run(async ctx => {
    await ctx.db.insert("publications", {
      jobId: master.id, work, language, access: "global", evidence: "previous release", expiresAt: Date.now() + 60_000,
    });
    const keys = await ctx.db.query("editionKeys").withIndex("by_book", q => q.eq("book", master.id)).collect();
    expect(keys.length).toBeGreaterThanOrEqual(2);
    for (const { key, book, owner } of keys)
      await ctx.db.insert("editionKeys", { key, book, language, owner, scope: "catalog" });
  });
  const expected = { credits: lines.reduce((n, line) => n + [...line].length, 0), reused: 0, shared: false };
  expect(await call("quote", selection(lines), reader)).toMatchObject(expected);
  const revised = { ...selection(lines), work: hash("A new edition") };
  expect(await call("quote", revised, reader)).toMatchObject(expected);
  expect(await call("quote", revised)).toMatchObject({ credits: 0, reused: lines.length, shared: false });
  await denied("audio", { id: master.parts[0].id }, reader);
  await audio(master.parts[0]);
});

test("the private release ignores old contribution flags and accepts withdrawals only", async () => {
  vi.stubEnv("KATARI_CONTRIBUTIONS_ENABLED", "true");
  vi.stubEnv("KATARI_CATALOG_OWNER", undefined);
  await grant();
  const book = await finish(await call("start", (await prepare()).order));
  const request = { id: book.id, consent: "reader-stream-v1" };
  expect(book).toMatchObject({ contribution: null });
  expect(await denied("contribute", { ...request, enabled: true })).toBe("disabled");
  await expect(t.mutation(internal.catalog.approve, { editions: [] })).rejects.toThrow("disabled");
  await expect(t.query(internal.catalog.submissions, { cursor: null })).rejects.toThrow("disabled");
  const offerId = await t.run(async ctx => {
    const { owner, work, language, total, updated } = (await ctx.db.get(book.id))!;
    return ctx.db.insert("catalogOffers", { jobId: book.id, owner, work, language, total, updated, consent: request.consent });
  });
  expect(await call("status", { id: book.id })).toMatchObject({ contribution: "pending" });
  expect((await post("contribute", { ...request, enabled: false })).status).toBe(200);
  expect(await t.run(ctx => ctx.db.get(offerId))).toBeNull();
});

test("a licensed master becomes free only for an entitled reader and revocation blocks existing clips", async () => {
  vi.spyOn(config, "catalogTransfersEnabled").mockReturnValue(true);
  await grant();
  const { order } = await prepare();
  const { id: jobId } = await finish(await call("start", order));
  const proof = { evidence: "review-42", expiresAt: Date.now() + 86_400_000 };
  const ticket = { jobId, owner: hash(reader) };
  await t.mutation(internal.catalog.grant, { editions: [{ ...proof, jobId, access: "entitled" }] });
  expect((await prepare(original, reader)).quote.credits).toBe(price);
  await t.mutation(internal.catalog.entitle, { ...proof, ...ticket });
  const entitled = await prepare(original, reader);
  expect(entitled.quote).toMatchObject({ credits: 0, reused: 2, shared: true, balance: 0 });
  provider.mockClear();
  const shared = await call("start", entitled.order, reader);
  expect(shared).toMatchObject({ state: "ready", shared: true, used: 0 });
  expect(await (await post("authorize", { id: shared.parts[0].id }, reader)).json()).toEqual({});
  await denied("authorize", { id: shared.parts[0].id });
  await audio(shared.parts[0], reader);
  await t.mutation(internal.catalog.revoke, ticket);
  expect(await denied("authorize", { id: shared.parts[0].id }, reader)).toBe("access_denied");
  await denied("audio", { id: shared.parts[0].id }, reader);
  expect(await call("status", { id: shared.id }, reader)).toMatchObject({ catalogUnavailable: true, cast: [] });
  const { request, token } = entitled.order;
  expect(await (await post("receipt", { request, token }, reader)).json())
    .toMatchObject({ status: { id: shared.id, catalogUnavailable: true, used: 0 } });
  await denied("status", { id: shared.id });
  expect((await prepare(original, reader)).quote.credits).toBe(price);
  await t.mutation(internal.catalog.entitle, { ...proof, ...ticket });
  expect(await call("status", { id: shared.id }, reader)).toMatchObject({ catalogUnavailable: false });
  await audio(shared.parts[0], reader);
  const beforeWithdrawal = await prepare(original, reader);
  await t.mutation(internal.catalog.withdraw, { jobIds: [jobId] });
  await denied("start", beforeWithdrawal.order, reader);
  await denied("audio", { id: shared.parts[0].id }, reader);
  expect(provider).not.toHaveBeenCalled();
});

test.each([[422, "failed"], [502, "uncertain"]] as const)(
  "a provider HTTP %i is %s and replaying the request never dispatches again",
  async (status, state) => {
    await grant();
    render.mockReturnValueOnce(new Response("private provider diagnostics", { status }));
    const { order } = await prepare();
    const book = await finish(await call("start", order));
    expect(book).toMatchObject({ state, completed: 0, parts: [] });
    expect(JSON.stringify(book)).not.toContain("private provider diagnostics");
    expect(await call("start", order)).toMatchObject({ id: book.id, state });
    await t.finishAllScheduledFunctions(vi.runAllTimers);
    expect(render).toHaveBeenCalledOnce();
    expect(await balance()).toBe(initial);
  },
);

test("a failed second chapter charges only delivered audio and a fresh quote reuses the first", async () => {
  await grant();
  render.mockImplementationOnce(recording).mockReturnValueOnce(new Response(null, { status: 502 }));
  const { order } = await prepare(original, key, [0, 1]);
  const book = await finish(await call("start", order));
  const used = [...original[0]].length;
  expect(book).toMatchObject({ state: "uncertain", completed: 1, used });
  await audio(book.parts[0]);
  expect(await balance()).toBe(initial - used);
  const retry = await prepare(original, key, [0, 1]);
  expect(retry.quote).toMatchObject({ reused: 1, credits: price - used });
  expect(render).toHaveBeenCalledTimes(2);
});

test("a lost acknowledgement can be recovered without another submission", async () => {
  await grant();
  const { order } = await prepare();
  const { request, token } = order;
  const book = await finish(await call("start", order));
  expect(await (await post("receipt", { request, token })).json()).toEqual({ status: book });
  expect(await (await post("receipt", { request, token }, reader)).json()).toEqual({ status: null });
  expect(await denied("receipt", { request, token: hash("other") })).toBe("stale");
  expect(render).toHaveBeenCalledOnce();
});

test("a paid chapter survives a new title after the following chapter failed", async () => {
  await grant();
  const chapter = Array.from({ length: 10 }, (_, i) => "The lantern passed landing " + i + ".");
  const text = [...chapter, "Another chapter."];
  const { order } = await prepare(text, key, [0, chapter.length]);
  render.mockImplementationOnce(recording).mockReturnValueOnce(new Response(null, { status: 502 }));
  const book = await finish(await call("start", order));
  expect(book).toMatchObject({ state: "uncertain", completed: chapter.length });
  const changed = { ...selection(text), chapters: order.chapters, work: hash("Corrected title") };
  expect(await call("quote", changed)).toMatchObject({ credits: text.at(-1)!.length, reused: 10 });
  expect(await call("quote", changed, reader)).toMatchObject({ reused: 0 });
});

test("an empty receipt closes the exact late request before releasing the phone's pending order", async () => {
  await grant();
  const { order } = await prepare();
  const { request, token } = order;
  for (let i = 0; i < 2; i++) {
    expect(await (await post("receipt", { request, token })).json()).toEqual({ status: null });
  }
  expect(await denied("start", order)).toBe("stale");
  expect(await balance()).toBe(initial);
  expect(provider).not.toHaveBeenCalled();
  const completed = await finish(await call("start", { ...order, request: randomUUID() }));
  expect(completed.used).toBe(price);
  expect(render).toHaveBeenCalledOnce();
});

test("the deployment-wide daily limit counts dispatched scenes even on a provider failure", async () => {
  vi.stubEnv("KATARI_DAILY_SCENES", "1");
  await grant();
  render.mockImplementationOnce(() => new Response("private", { status: 502 }));
  const first = await finish(await call("start", (await prepare()).order));
  expect(first.state).toBe("uncertain");
  const next = await finish(await call("start", (await prepare()).order));
  expect(next).toMatchObject({ state: "failed", error: "rate_limited", used: 0 });
  expect(await balance()).toBe(initial);
  expect(render).toHaveBeenCalledOnce();
});

test("a private addition remains available and reusable after revoking the catalog master", async () => {
  vi.spyOn(config, "catalogTransfersEnabled").mockReturnValue(true);
  await grant();
  const source = await finish(await call("start", (await prepare()).order));
  const proof = { evidence: "licensed 17", expiresAt: Date.now() + 86_400_000 };
  const ticket = { jobId: source.id, owner: hash(reader) };
  await t.mutation(internal.catalog.grant, { editions: [{ ...proof, jobId: source.id, access: "entitled" }] });
  await t.mutation(internal.catalog.entitle, { ...proof, ...ticket });
  await t.mutation(internal.credits.grant, { owner: hash(reader), key: "trial", amount: initial });
  const addition = "“Wait!”";
  const edition = [...original, addition];
  const mixed = await prepare(edition, reader);
  expect(mixed.quote).toMatchObject({ credits: addition.length, shared: true, reused: 2 });
  const book = await finish(await call("start", mixed.order, reader), reader);
  expect(book.parts).toMatchObject([{ licensed: true }, { licensed: false }]);
  await t.mutation(internal.catalog.revoke, ticket);
  await denied("audio", { id: book.parts[0].id }, reader);
  expect(await call("status", { id: book.id }, reader)).toMatchObject({ catalogUnavailable: true });
  await audio(book.parts[1], reader);
  const next = await prepare([addition], reader);
  expect(next.quote).toMatchObject({ credits: 0, reused: 1, shared: false });
  const privateBook = await finish(await call("start", next.order, reader), reader);
  await audio(privateBook.parts[0], reader);
  expect((await prepare(edition, reader)).quote).toMatchObject({ credits: price, reused: 1, shared: false });
  expect((await prepare(["A different speaker.", addition], reader)).quote.reused).toBe(0);
});

test("a failed scene does not invalidate its paid neighbor when the context stays the same", async () => {
  await grant();
  const passages = [...Array.from({ length: 31 }, (_, i) => "Line " + i + "."), "“Wait!”", "Mira called."];
  render.mockImplementationOnce(recording).mockImplementationOnce(() => new Response("", { status: 502 }));
  const partial = await finish(await call("start", (await prepare(passages)).order));
  expect(partial).toMatchObject({ completed: 32, state: "uncertain" });
  expect((await prepare(passages)).quote).toMatchObject({ reused: 32, credits: "Mira called.".length });
  passages[32] = "He called.";
  expect((await prepare(passages)).quote).toMatchObject({ reused: 31, credits: "“Wait!”He called.".length });
});

test("later chapters cannot push the first paid chapter out of a book estimate", async () => {
  await grant();
  const chapters = Array.from({ length: 35 }, (_, i) => "Chapter " + (i + 1));
  for (const chapter of chapters) {
    const book = await finish(await call("start", (await prepare([chapter])).order));
    expect(book.state).toBe("ready");
  }
  const { order, quote } = await prepare(chapters);
  expect(quote).toMatchObject({ credits: 0, reused: chapters.length });
  provider.mockClear();
  const replay = await call("start", order);
  expect(replay).toMatchObject({ completed: 24, state: "queued", used: 0 });
  expect(await finish(replay)).toMatchObject({ completed: chapters.length, state: "ready", used: 0 });
  expect(provider).not.toHaveBeenCalled();
  expect((await prepare([chapters[0]])).quote.credits).toBe(0);
});

test("an edition with different title metadata reuses only verified lines in the reader's scope", async () => {
  await grant();
  const source = Array.from({length: 10}, (_, i) => "A little lantern " + i + ".");
  await finish(await call("start", (await prepare(source)).order));
  const revised = [...source.slice(0, 4), "A bell rang.", ...source.slice(4)];
  const body = { ...selection(revised), work: hash("A Different Title") };
  expect((await call("quote", body, reader)).credits).toBe(revised.join("").length);
  const quote = await call("quote", body);
  expect(quote).toMatchObject({ credits: "A bell rang.".length, reused: 10 });
  const book = await finish(await call("start", {
    ...body, texts: quote.uploads.map(i => revised[i]), title: "A Different Title", request: randomUUID(),
    approved: true, maxCredits: quote.credits, token: quote.token,
  }));
  expect(book).toMatchObject({ state: "ready", used: "A bell rang.".length });
  expect(render).toHaveBeenCalledTimes(2);
});

test("reader consent and independent review are both required, and withdrawing revokes reuse", async () => {
  vi.spyOn(config, "catalogTransfersEnabled").mockReturnValue(true);
  vi.stubEnv("KATARI_CATALOG_OWNER", undefined);
  await grant();
  const book = await finish(await call("start", (await prepare()).order));
  const contribute = { id: book.id, enabled: true, consent: "reader-stream-v1" };
  expect(await denied("contribute", contribute)).toBe("disabled");
  vi.stubEnv("KATARI_CONTRIBUTIONS_ENABLED", "true");
  expect(await denied("contribute", { id: book.id, enabled: true })).toBe("invalid_input");
  expect(await denied("contribute", contribute, reader)).toBe("access_denied");
  expect(await (await post("contribute", contribute)).json()).toMatchObject({ contribution: "pending" });
  expect((await prepare(original, reader)).quote.credits).toBe(price);
  const {offers} = await t.query(internal.catalog.submissions, {cursor: null});
  expect(offers).toHaveLength(1);
  const permit = { offerId: offers[0].offerId, access: "global" as const, evidence: "catalog grant 413",
    expiresAt: Date.now() + 60000 };
  await t.mutation(internal.catalog.approve, { editions: [permit] });
  expect(await call("status", { id: book.id })).toMatchObject({ contribution: "published" });
  const cleared = await prepare(original, reader);
  expect(cleared.quote.credits).toBe(0);
  const second = await finish(await call("start", cleared.order, reader), reader);
  // The publisher's director knew Mira from a different chapter, but she never spoke in this offer.
  expect(second).toMatchObject({ cast: [{ id: "narrator", name: "Narrator", voice: "warm" }] });
  await audio(second.parts[0], reader);
  await denied("contribute", { ...contribute, id: second.id }, reader);
  expect(await (await post("contribute", { ...contribute, enabled:false })).json())
    .toMatchObject({ contribution: "eligible", shared: false });
  await denied("audio", { id: second.parts[0].id }, reader);
  await audio(book.parts[0]);
  expect((await prepare(original, reader)).quote.credits).toBe(price);
});

test("section ornaments are timed pauses, never a separate paid line of dialogue", async () => {
  await grant();
  const source = ["***", original[0], "◇", "＊＊＊", original[1]];
  const book = await finish(await call("start", (await prepare(source)).order));
  expect(book).toMatchObject({ state: "ready", completed: 5, credits: price, used: price });
  expect(render.mock.calls.map(([spans]) => spans.map(s => s.text))).toEqual([[original[0]], [original[1]]]);
  const beat = await audio(book.parts[2]);
  expect(beat.subarray(44).every(n => n === 0)).toBe(true);
  expect(book.parts[2].starts).toEqual([0, 12000]);
  expect(await balance()).toBe(initial - price);
});

test("a repeated approval cannot double-reserve a paid job", async () => {
  await grant();
  const { order } = await prepare();
  const [a,b] = await Promise.all([call("start", order), call("start", order)]);
  expect(a.id).toBe(b.id);
  expect(await balance()).toBe(initial - price);
  await finish(a);
  expect(render).toHaveBeenCalledOnce();
});

test("a repair uploads only the new material and one authorized neighbor on each side", async () => {
  await grant();
  const source = ["One.", "Two.", "Three.", "Four.", "Five.", "Six."];
  await finish(await call("start", (await prepare(source)).order));
  const revised = [...source.slice(0,3), "One new line.", ...source.slice(3)];
  const body = selection(revised);
  const quote = await call("quote", body);
  expect(quote).toMatchObject({ uploads: [2,3,4], credits: 13 });
  const request = { ...body, title: "The Lantern", request: randomUUID(), approved: true,
    token: quote.token, maxCredits: quote.credits };
  expect(await denied("start", { ...request, texts: revised })).toBe("invalid_input");
  const repair = await finish(await call("start", { ...request, texts: revised.slice(2,5) }));
  expect(repair).toMatchObject({ state: "ready", completed: 7, used: 13 });
  expect(render).toHaveBeenLastCalledWith([{text: "One new line.", voice_id: "n"}]);
});

test.each(["en", "ja"] as const)("Paper Ferry %s bills just the insertion before attributed speech", async language => {
  await grant();
  const { base, insertAfter, insertion } = auditions[language];
  const spoken = base.map(p => p.spans.map(s => s.spoken).join(""));
  const original = await finish(await call("start", (await prepare(spoken, key, [0], language)).order));
  expect(render.mock.calls[0][0].some(span => span.voice_id === "m")).toBe(true);

  const added = insertion.spans.map(s => s.spoken).join("");
  spoken.splice(base.findIndex(p => p.id === insertAfter) + 1, 0, added);
  const { quote, order } = await prepare(spoken, key, [0], language);
  const cost = [...added].length;
  expect(quote).toMatchObject({ credits: cost, reused: 10, uploads: [3, 4, 5] });
  const revised = await finish(await call("start", order));
  expect(revised).toMatchObject({ used: cost, completed: 11 });
  expect(revised.parts.map(part => part.starts.length)).toEqual([4, 1, 6]);
  expect(render).toHaveBeenLastCalledWith([{ text: added, voice_id: "n" }]);
  expect((await prepare(spoken, key, [0], language)).quote.credits).toBe(0);
  expect(await balance()).toBe(initial - original.used - cost);
});

test("a changed speaker cue also re-records a dependent reply", async () => {
  await grant();
  const source = ["Mira called.", "“Wait!”", "He stopped."];
  await finish(await call("start", (await prepare(source)).order));
  const { quote } = await prepare(["The ferryman called.", ...source.slice(1)]);
  expect(quote).toMatchObject({ reused: 1, credits: "The ferryman called.“Wait!”".length });
});

test("a contextual reply at the chapter break stays free when chapters are combined", async () => {
  await grant();
  const one = ["Mira called.", "“Wait!”"], two = ["He stopped."];
  for (const chapter of [one, two]) await finish(await call("start", (await prepare(chapter)).order));
  const { quote } = await prepare([...one, ...two], key, [0, 2]);
  expect(quote).toMatchObject({ credits: 0, reused: 3, uploads: [] });
});

test("a managed client without the new approval can recover an order without retaining its title", async () => {
  await grant();
  const { order } = await prepare();
  const { archiveConsent, ...legacy } = order;
  expect(archiveConsent).toBe("private-archive-v1");
  expect(await denied("start", { ...legacy, archiveConsent: "allow-sharing" })).toBe("invalid_input");
  const first = await finish(await call("start", legacy));
  expect((await call("start", order)).id).toBe(first.id);
  const result = await t.query(internal.archive.inspect, { id: first.id });
  expect(result.recording.title).toBeNull();
  expect(result.parts).toHaveLength(1);
});

test("the operator sees managed paid and reused audio, never secrets or the original script", async () => {
  await grant();
  const { order } = await prepare();
  const first = await finish(await call("start", order));
  expect((await call("start", order)).id).toBe(first.id);
  const again = await finish(await call("start", (await prepare()).order));
  const edited = await finish(await call("start", (await prepare([original[0], "Mira paused."])).order));
  const list = await t.query(internal.archive.list, { source: "managed" });
  expect(list.items.map(r => r.id)).toEqual([edited.id, again.id, first.id]);
  expect(list.items[0]).toMatchObject({ state: "ready", title: "The Lantern", source: "managed",
    owner: hash(key), saved: 2, count: 2, unit: "passages" });
  const managed = list.items.filter(r => r.source === "managed");
  expect(managed[2].selection).toMatch(/^[a-f0-9]{64}$/);
  expect(managed[1].selection).toBe(managed[2].selection);
  expect(managed[0].selection).not.toBe(managed[2].selection);
  const master = await t.query(internal.archive.inspect, { id: first.id });
  const copy = await t.query(internal.archive.inspect, { id: again.id });
  const edit = await t.query(internal.archive.inspect, { id: edited.id });
  expect(master.parts[0]).toMatchObject({ sha256: first.parts[0].sha256, origin: { kind: "generated" },
    first: 0, hashes: original.map(hash), speakers: [["narrator"], ["narrator"]] });
  expect(hash(new Uint8Array(await t.mutation(internal.archive.read, { id: master.parts[0].id }))))
    .toBe(first.parts[0].sha256);
  expect(copy.parts[0]).toMatchObject({ file: master.parts[0].file, origin: { kind: "reuse", sha256: first.parts[0].sha256 } });
  expect(edit.parts[0]).toMatchObject({ origin: { kind: "slice", sha256: first.parts[0].sha256, offset: 0 } });
  expect(edit.parts[0].file).not.toBe(master.parts[0].file);
  const serialized = JSON.stringify([list, master, edit]);
  for (const hidden of [key, ...original, order.token, order.request, "aliases", "pronunciations", "description", "https://"]) {
    expect(serialized).not.toContain(hidden);
  }
  expect((await post("archiveList", { source: "managed", cursor: null }, reader)).status).toBe(400);
  for (const route of ["inspect", "archive:inspect", "archiveOperator", "transfer"]) {
    expect((await post(route, { id: first.id })).status).toBe(400);
  }
  await call("delete", { id: first.id });
  await expect(t.query(internal.archive.inspect, { id: first.id })).rejects.toThrow("access_denied");
  expect((await t.query(internal.archive.inspect, { id: again.id })).parts[0].file).toBe(master.parts[0].file);
});

// Exercise the public quote, approval and scheduled worker. The first three
// calls assess the unedited voice. Round two interchanges its A/B labels.
const clear = {
  wording: "pass",
  pronunciation: "pass",
  clarity: "pass",
  timing: "pass",
  identity: "pass",
  performance: "pass",
};

function enableListening(fault?: Partial<Record<keyof typeof clear, string>>, change?: string, rejectSecond = false) {
  vi.stubEnv("KATARI_AUDIO_REVIEW", "true");
  vi.stubEnv("KATARI_DAILY_SCENES", "12");
  const heard: string[][] = [];
  render.mockImplementationOnce(recording).mockImplementationOnce((inputs) => recording(inputs, "\x15\x15"));
  provider.mockImplementation(async (url, options) => {
    const input = JSON.parse(String(options?.body));
    if (url === "https://api.elevenlabs.io/v1/text-to-dialogue/with-timestamps?output_format=pcm_24000")
      return render(input.inputs);
    if (url !== "https://api.openai.com/v1/responses") throw new Error("Unexpected provider");
    if (typeof input.input === "string")
      return direct(input, change === "reading" ? [{ name: "mirea", reading: "MEE-ray-ah" }] : []);
    const content = input.input[0].content;
    heard.push(content.slice(1).map((x: { audio_url: string }) => x.audio_url));
    const bad = { ...clear, ...fault };
    const { count, exampleCount } = JSON.parse(content[0].text);
    const first = count === 1;
    const reversed = heard.length % 3 === 2;
    const correction = change === "reading" ? [{ turn: 1, change, choice: 1 }] : change ? [{ turn: 1, change }] : [];
    const needsFix = fault && heard.length <= 3;
    const response = first
      ? {
          prefer: needsFix ? "neither" : "A",
          ratings: [needsFix ? bad : clear],
          corrections: needsFix ? correction : [],
        }
      : rejectSecond
        ? { prefer: "neither", ratings: [bad, bad], corrections: [] }
        : { prefer: reversed ? "A" : "B", ratings: reversed ? [clear, bad] : [bad, clear], corrections: [] };
    return Response.json({
      status: "completed",
      output: [
        {
          type: "message",
          role: "assistant",
          status: "completed",
          content: [
            { type: "output_text", text: JSON.stringify({ ...response, ...(exampleCount && { matches: [[1]] }) }) },
          ],
        },
      ],
    });
  });
  return heard;
}

test("the reader consents to listening in the quote, then reuses the result offline from the providers", async () => {
  await grant();
  const heard = enableListening();
  const { quote, order } = await prepare();
  expect(quote).toMatchObject({ audioReview: "astra-v1", credits: price });
  expect(await denied("start", order)).toBe("stale");
  expect(provider).not.toHaveBeenCalled();
  const start = { ...order, audioReview: "astra-v1" };
  const job = await finish(await call("start", start));
  expect(job).toMatchObject({ state: "ready", used: price });
  expect(heard).toHaveLength(3);
  expect(heard.every((row) => row.length === 1 && row[0].startsWith("data:audio/wav;base64,UklG"))).toBe(true);
  expect(await call("start", start)).toMatchObject({ id: job.id });
  const repeated = await prepare();
  expect(repeated.quote).not.toHaveProperty("audioReview");
  expect(repeated.quote.credits).toBe(0);
  expect((await finish(await call("start", repeated.order))).used).toBe(0);
  expect(heard).toHaveLength(3);
  expect(render).toHaveBeenCalledTimes(1);
});

test("a failed hearing can get one independently reviewed retake, charged to the reader once", async () => {
  await grant();
  const heard = enableListening({ performance: "flat" }, "warm");
  const { order } = await prepare();
  const job = await finish(await call("start", { ...order, audioReview: "astra-v1" }));
  expect(job).toMatchObject({ state: "ready", used: price });
  expect(heard).toHaveLength(6);
  expect(render).toHaveBeenCalledTimes(2);
  const second = render.mock.calls[1][0];
  expect(second[0]).toEqual({ voice_id: "n", text: "[warm] " + original[0] });
  expect(await balance()).toBe(initial - price);
  await audio(job.parts[0]);
});

test("one approval covers hearing an invented word, correcting only that speaker and keeping it in the next order", async () => {
  await grant();
  const heard = enableListening({ pronunciation: "fail" }, "reading");
  const texts = ["“Is that mirea?”", "Mira held the mirea."];
  const { quote, order } = await prepare(texts);
  expect(provider).not.toHaveBeenCalled();
  const job = await finish(await call("start", { ...order, audioReview: "astra-v1" }));
  expect(job).toMatchObject({ state: "ready", used: quote.credits });
  expect(heard).toHaveLength(6);
  expect(render.mock.calls.map(([inputs]) => inputs.map(i => i.text))).toEqual([
    texts, ["“Is that MEE-ray-ah?”", texts[1]],
  ]);
  const saved = await t.run(async ctx => ctx.db.get(job.id));
  expect(saved?.cast?.readings).toEqual([
    { roleId: "mira", name: "mirea", spoken: "MEE-ray-ah" },
    { roleId: "narrator", name: "mirea", spoken: "mirea" },
  ]);
  expect(JSON.stringify(job)).not.toContain("MEE-ray-ah");
  const clip = await t.run(async ctx => ctx.db.get(job.parts[0].id));
  expect(clip?.hashes).toEqual(texts.map(hash));
  expect(clip?.starts).toHaveLength(2);
  expect(clip?.providerCost).toBe(quote.credits * 2 + "MEE-ray-ah".length - "mirea".length);
  const next = ["“Take my mirea.”", "The mirea glowed."];
  const another = await prepare(next);
  expect(await finish(await call("start", { ...another.order, audioReview: "astra-v1" })))
    .toMatchObject({ state: "ready", used: another.quote.credits });
  expect(render.mock.calls[2][0].map(i => i.text)).toEqual(["“Take my MEE-ray-ah.”", next[1]]);
  expect(await balance()).toBe(initial - quote.credits - another.quote.credits);
  expect((await prepare(texts)).quote.credits).toBe(0);
  expect(render).toHaveBeenCalledTimes(3);
  expect(heard).toHaveLength(9);
});

test("extending a partly reused legacy recording keeps its printed names for the existing cast", async () => {
  await grant();
  enableListening(undefined, "reading");
  vi.stubEnv("KATARI_AUDIO_REVIEW", "false");
  const old = ["“I found a mirea.”"];
  const { order } = await prepare(old);
  const prior = await finish(await call("start", order));
  expect((await t.run(ctx => ctx.db.get(prior.id)))?.cast?.readings).toBeUndefined();
  vi.stubEnv("KATARI_AUDIO_REVIEW", "true");
  const heard = enableListening(undefined, "reading");
  const addition = "“Is the mirea yours?”";
  const extended = await prepare([...old, addition], key, [0, 1]);
  expect(extended.quote.credits).toBe(addition.length);
  const job = await finish(await call("start", { ...extended.order, audioReview: "astra-v1" }));
  expect(job).toMatchObject({ state: "ready", used: addition.length });
  expect(heard).toHaveLength(3);
  for (const [, options] of provider.mock.calls) {
    const { input } = JSON.parse(String(options!.body));
    if (Array.isArray(input)) expect(JSON.parse(input[0].content[0].text).readingOptions).toBeUndefined();
  }
  expect((await t.run(ctx => ctx.db.get(job.id)))?.cast?.readings).toContainEqual({
    roleId: "mira", name: "mirea", spoken: "mirea",
  });
});

test("a rejected pronunciation comparison cannot save a reading, clip, or charge", async () => {
  await grant();
  enableListening({ pronunciation: "fail" }, "reading", true);
  const { order } = await prepare(["The mirea glowed."]);
  const job = await finish(await call("start", { ...order, audioReview: "astra-v1" }));
  expect(job).toMatchObject({ state: "failed", used: 0, error: "quality_hold", parts: [] });
  expect(render.mock.calls[1][0][0].text).toEqual("The MEE-ray-ah glowed.");
  expect((await t.run(async ctx => ctx.db.get(job.id)))?.cast?.readings).toBeUndefined();
  expect(await balance()).toBe(initial);
});

test("a second failure delivers no bad audio and releases all undelivered credits", async () => {
  await grant();
  const heard = enableListening({ wording: "fail" }, undefined, true);
  const { order } = await prepare();
  const job = await finish(await call("start", { ...order, audioReview: "astra-v1" }));
  expect(job).toMatchObject({ state: "failed", used: 0, error: "quality_hold", parts: [] });
  expect(await balance()).toBe(initial);
  expect(heard).toHaveLength(6);
  expect(render).toHaveBeenCalledTimes(2);
  expect((await prepare()).quote.credits).toBe(price);
});

test("retakes respect the same atomic daily limit as speech and disabled review invalidates the old quote", async () => {
  await grant();
  const heard = enableListening({ wording: "fail" });
  vi.stubEnv("KATARI_DAILY_SCENES", "1");
  const { order } = await prepare();
  const checked = { ...order, audioReview: "astra-v1" };
  vi.stubEnv("KATARI_AUDIO_REVIEW", undefined);
  expect(await denied("start", checked)).toBe("stale");
  vi.stubEnv("KATARI_AUDIO_REVIEW", "true");
  const job = await finish(await call("start", checked));
  expect(job).toMatchObject({ state: "failed", used: 0, error: "rate_limited", parts: [] });
  expect(render).toHaveBeenCalledTimes(1);
  expect(heard).toHaveLength(3);
  expect(await balance()).toBe(initial);
});

test("continuity uses only newly checked clips in this order, never a cached scene", async () => {
  await grant();
  const heard = enableListening();
  const lines = [1, 2, 3].map(
    (n) =>
      "“Will you be ready to meet us at the mountain pass after the rain has stopped and the sun sets on day " +
      n +
      "?”",
  );
  const { order } = await prepare(lines.slice(0, 2), key, [0, 1]);
  const book = await finish(await call("start", { ...order, audioReview: "astra-v1" }));
  expect(book).toMatchObject({ state: "ready", completed: 2 });
  expect(heard.map((r) => r.length)).toEqual([1, 1, 1, 2, 2, 2]);
  expect(heard[3][1]).toBe(heard[0][0]);
  const again = await prepare([lines[0], lines[2]], key, [0, 1]);
  expect(again.quote.reused).toBe(1);
  expect(await finish(await call("start", { ...again.order, audioReview: "astra-v1" }))).toMatchObject({
    state: "ready",
  });
  expect(heard.slice(6).map((r) => r.length)).toEqual([1, 1, 1]);
});

test.each([1, 4])("stopping at listener %i cannot publish or initiate another take", async (during) => {
  await grant();
  const heard = enableListening({ performance: "flat" }, "warm");
  const { order } = await prepare();
  const job = await call("start", { ...order, audioReview: "astra-v1" });
  vi.stubGlobal("fetch", async (...args: Parameters<typeof fetch>) => {
    const result = provider(...args);
    if (heard.length === during) await call("cancel", { id: job.id });
    return result;
  });
  expect(await finish(job)).toMatchObject({ state: "cancelled", used: 0, parts: [] });
  expect(render).toHaveBeenCalledTimes(during === 1 ? 1 : 2);
  expect(await balance()).toBe(initial);
});

test("an unavailable listener cannot degrade into an unchecked recording or a second bill", async () => {
  await grant();
  const heard = enableListening();
  const { order } = await prepare();
  const job = await call("start", { ...order, audioReview: "astra-v1" });
  vi.stubGlobal("fetch", async (...args: Parameters<typeof fetch>) => {
    const result = provider(...args);
    return heard.length === 2 ? new Response(null, { status: 503 }) : result;
  });
  expect(await finish(job)).toMatchObject({ state: "uncertain", used: 0, parts: [] });
  expect(render).toHaveBeenCalledTimes(1);
  expect(heard).toHaveLength(3);
  expect(await balance()).toBe(initial);
});

test("a newly fitted voice keeps its pace and voice ID through another order and free reuse", async () => {
  await grant();
  const heard = enableListening({ identity: "fail" }, "springier");
  const a = "“We can race to the gate if you like.”";
  const b = "“You know I always win.”";
  const first = await prepare([a]);
  const job = await finish(await call("start", { ...first.order, audioReview: "astra-v1" }));
  expect(job).toMatchObject({ state: "ready", used: a.length });
  expect(job.parts[0].frames).toBeLessThan(240 * a.length);
  expect(heard).toHaveLength(6);
  expect(render).toHaveBeenCalledTimes(1);
  const next = await prepare([a, b], key, [0, 1]);
  expect(next.quote.reused).toBe(1);
  const book = await finish(await call("start", { ...next.order, audioReview: "astra-v1" }));
  expect(book).toMatchObject({ state: "ready", used: b.length });
  expect(heard).toHaveLength(9);
  expect(render).toHaveBeenCalledTimes(2);
  expect(render.mock.calls.map(([inputs]) => inputs[0].voice_id)).toEqual(["m", "m"]);
  expect(book.parts[0].sha256).toBe(job.parts[0].sha256);
  expect(book.parts[1].frames).toBe(Math.round((240 * b.length) / 1.128));
  const stored = await t.run((ctx) => ctx.db.query("books").collect());
  for (const row of stored) expect(row.cast?.fits).toContainEqual({ roleId: "mira", preset: "springier" });
});

test("disabling listening after speech was requested cannot publish the take or pay for a retry", async () => {
  await grant();
  const heard = enableListening({ performance: "flat" }, "warm");
  const { order } = await prepare();
  const job = await call("start", { ...order, audioReview: "astra-v1" });
  vi.stubGlobal("fetch", async (...args: Parameters<typeof fetch>) => {
    const result = await provider(...args);
    if (heard.length) vi.stubEnv("KATARI_AUDIO_REVIEW", "false");
    return result;
  });
  expect(await finish(job)).toMatchObject({ state: "failed", used: 0, parts: [] });
  expect(render).toHaveBeenCalledTimes(1);
  expect(heard).toHaveLength(3);
  expect(await balance()).toBe(initial);
});

test("an unchecked first appearance after a checked scene locks the original sound", async () => {
  await grant();
  const heard = enableListening();
  const a = "A stranger climbed the stairs.";
  const b = "“There is a letter for me.”";
  const first = await prepare([a]);
  expect(await finish(await call("start", { ...first.order, audioReview: "astra-v1" }))).toMatchObject({
    state: "ready",
  });
  vi.stubEnv("KATARI_AUDIO_REVIEW", "false");
  const second = await prepare([a, b], key, [0, 1]);
  expect(second.quote.reused).toBe(1);
  const next = await finish(await call("start", second.order));
  expect(next).toMatchObject({ state: "ready", used: b.length });
  const saved = await t.run((ctx) => ctx.db.get(next.id as Id<"books">));
  expect(saved?.cast?.fits).toContainEqual({ roleId: "mira", preset: "original" });
  expect(heard).toHaveLength(3);
});

test("does not start a billable retake when the worker cannot reserve time for its comparison", async () => {
  await grant();
  const heard = enableListening({ performance: "flat" }, "warm");
  const { order } = await prepare();
  const job = await call("start", { ...order, audioReview: "astra-v1" });
  let delayed = false;
  vi.stubGlobal("fetch", async (...args: Parameters<typeof fetch>) => {
    const result = await provider(...args);
    if (heard.length === 3 && !delayed) {
      delayed = true;
      vi.setSystemTime(Date.now() + 4 * 60_000);
    }
    return result;
  });
  const result = await finish(job);
  expect(delayed).toBe(true);
  expect(render).toHaveBeenCalledTimes(1);
  expect(heard).toHaveLength(3);
  expect(result).toMatchObject({ state: "failed", error: "quality_hold", used: 0, parts: [] });
  expect(await balance()).toBe(initial);
});
