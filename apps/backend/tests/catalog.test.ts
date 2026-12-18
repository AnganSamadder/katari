import { convexTest, type TestConvex } from "convex-test";
import { afterEach, beforeEach, expect, test, vi } from "vitest";
import { internal } from "../convex/_generated/api";
import type { Id } from "../convex/_generated/dataModel";
import {
  authorizeCatalog, contribute, contributionState, popularVoice, removeVotes, vote,
} from "../convex/catalog";
import { related } from "../convex/editions";
import * as config from "../convex/config";
import schema from "../convex/schema";

const modules = import.meta.glob("../convex/**/*.{ts,js}");
const publisher = "00".repeat(32);
const owner = "aa".repeat(32);
const other = "bb".repeat(32);
const third = "cc".repeat(32);
const work = "11".repeat(32);
const language = "en";
const now = Date.UTC(2026, 11, 14);
const proof = { evidence: "clearance/145", expiresAt: now + 60_000 };
const catalog = internal.catalog;

beforeEach(() => {
  // Keep the future rights/withdrawal workflow exercised without a runtime bypass.
  vi.spyOn(config, "catalogTransfersEnabled").mockReturnValue(true);
  vi.stubEnv("KATARI_CATALOG_OWNER", publisher);
  vi.stubEnv("KATARI_CONTRIBUTIONS_ENABLED", undefined);
  vi.setSystemTime(now);
});
afterEach(() => {
  vi.restoreAllMocks();
  vi.useRealTimers();
  vi.unstubAllEnvs();
});

async function candidates(t: TestConvex<typeof schema>, owner: string, work: string, language: string) {
  const ids: Id<"books">[] = [];
  for (const access of ["global", "entitled"] as const) {
    let cursor: string | null = null;
    do {
      const page: { ids: Id<"books">[]; next: string | null } =
        await t.query(catalog.candidates, { owner, work, language, access, cursor });
      ids.push(...page.ids);
      cursor = page.next;
    } while (cursor);
  }
  return ids;
}

function readerActions(t: TestConvex<typeof schema>, jobId: Id<"books">) {
  return {
    set: (enabled: boolean) => t.mutation(async ctx => contribute(ctx, (await ctx.db.get(jobId))!, enabled)),
    state: () => t.query(async ctx => contributionState(ctx, (await ctx.db.get(jobId))!)),
    read: () => t.query(ctx => authorizeCatalog(ctx, other, jobId)),
    lookup: () => candidates(t, other, work, language),
    offers: async () => (await t.query(catalog.submissions, { cursor: null })).offers,
  };
}

test("reader offers require explicit enablement, completed private work and positive spend", async () => {
  const t = convexTest(schema, modules);
  const jobId = await book(t, owner);
  const actions = readerActions(t, jobId);
  expect(await actions.state()).toBeNull();
  await expect(actions.set(true)).rejects.toThrow("disabled");
  await actions.set(false);
  vi.stubEnv("KATARI_CONTRIBUTIONS_ENABLED", "true");
  expect(await actions.state()).toBe("eligible");
  for (const id of [await book(t), await book(t, owner, jobId)]) {
    await expect(readerActions(t, id).set(true)).rejects.toThrow("access_denied");
  }
  for (const patch of [{ used: 0 }, { completed: 0 }, { state: "failed" as const }]) {
    await t.run(ctx => ctx.db.patch(jobId, { used: 1, completed: 1, ...patch }));
    expect(await actions.state()).toBeNull();
    await expect(actions.set(true)).rejects.toThrow("access_denied");
  }
  expect(await actions.offers()).toEqual([]);
});

test("review sees only the offered recording's ordered fingerprints and stops on withdrawal", async () => {
  const t = convexTest(schema, modules);
  vi.stubEnv("KATARI_CONTRIBUTIONS_ENABLED", "true");
  await book(t, other);
  const jobId = await book(t, owner);
  const actions = readerActions(t, jobId);
  const parts = Array.from({ length: 17 }, (_, first) => ({
    first, hashes: [first.toString(16).padStart(64, "0")], sha256: "ef".repeat(32),
  }));
  await t.run(async ctx => {
    await ctx.db.patch(jobId, { completed: 17, total: 17 });
    const file = await ctx.storage.store(new Blob(["recording"]));
    const asset = await ctx.db.insert("assets", { file, references: 17 });
    for (const part of [...parts].reverse()) {
      await ctx.db.insert("parts", { ...part, asset, book: jobId, frames: 1, starts: [0],
        cuts: [0, 1], contextual: [false], providerId: "private" });
    }
  });
  await actions.set(true);
  await actions.set(true);
  const offers = await actions.offers();
  const { offerId } = offers[0];
  expect(offers).toEqual([{ offerId, jobId, work, language }]);
  expect(await actions.state()).toBe("pending");
  expect(await actions.read()).toBe(false);
  expect(await actions.lookup()).toEqual([]);
  const page = await t.query(catalog.inspect, { offerId, cursor: null });
  expect(page.parts).toEqual(parts.slice(0, 16));
  expect(page.next).toBeTruthy();
  expect(await t.query(catalog.inspect, { offerId, cursor: page.next }))
    .toEqual({ parts: parts.slice(16), roles: [], next: null });
  await actions.set(false);
  await expect(t.query(catalog.inspect, { offerId, cursor: page.next })).rejects.toThrow("access_denied");
  expect(await actions.offers()).toEqual([]);
});

test("an offer requires independent clearance and can be withdrawn while disabled", async () => {
  const t = convexTest(schema, modules);
  vi.stubEnv("KATARI_CONTRIBUTIONS_ENABLED", "true");
  const jobId = await book(t, owner);
  const actions = readerActions(t, jobId);
  const landmarks = ["a".repeat(48), "b".repeat(48)];
  const matches = () => t.action(ctx => related(ctx, other, language, landmarks));
  await t.run(ctx => ctx.db.patch(jobId, { landmarks }));
  await actions.set(true);
  const [{ offerId }] = await actions.offers();
  const entry = { ...proof, offerId, access: "global" as const };
  const approve = () => t.mutation(catalog.approve, { editions: [entry] });
  await expect(t.mutation(catalog.grant, { editions: [{ jobId, ...proof, access: "global" }] }))
    .rejects.toThrow("invalid_publication");
  await expect(t.mutation(catalog.approve, { editions: [entry, { ...entry, evidence: " " }] }))
    .rejects.toThrow("invalid_publication");
  expect(await matches()).toEqual([]);
  await approve();
  await approve();
  expect(await matches()).toEqual([jobId]);
  expect(await actions.state()).toBe("published");
  expect(await actions.lookup()).toEqual([jobId]);
  expect(await actions.read()).toBe(true);
  vi.stubEnv("KATARI_CONTRIBUTIONS_ENABLED", "false");
  await expect(approve()).rejects.toThrow("invalid_publication");
  await expect(t.query(catalog.inspect, { offerId, cursor: null })).rejects.toThrow("access_denied");
  expect(await actions.state()).toBe("pending");
  expect(await actions.lookup()).toEqual([]);
  expect(await actions.read()).toBe(false);
  await actions.set(false);
  await actions.set(false);
  expect(await matches()).toEqual([]);
  expect(await actions.state()).toBeNull();
  vi.stubEnv("KATARI_CONTRIBUTIONS_ENABLED", "true");
  expect(await actions.state()).toBe("eligible");
  expect(await actions.read()).toBe(false);
  await expect(approve()).rejects.toThrow("invalid_publication");
});

test("a changed job or new offer cannot inherit prior approval or purchase access", async () => {
  const t = convexTest(schema, modules);
  vi.stubEnv("KATARI_CONTRIBUTIONS_ENABLED", "true");
  const jobId = await book(t, owner);
  const actions = readerActions(t, jobId);
  const approve = (offerId: Id<"catalogOffers">) =>
    t.mutation(catalog.approve, { editions: [{ offerId, access: "entitled", ...proof }] });
  await actions.set(true);
  const [first] = await actions.offers();
  await approve(first.offerId);
  expect(await actions.read()).toBe(false);
  await t.mutation(catalog.entitle, { ...proof, owner: other, jobId });
  expect(await actions.read()).toBe(true);
  await t.run(ctx => ctx.db.patch(jobId, { updated: now + 1 }));
  expect(await actions.read()).toBe(false);
  await expect(approve(first.offerId)).rejects.toThrow("invalid_publication");
  await actions.set(false);
  await actions.set(true);
  const [second] = await actions.offers();
  expect(second.offerId).not.toBe(first.offerId);
  await expect(approve(first.offerId)).rejects.toThrow("invalid_publication");
  await approve(second.offerId);
  expect(await actions.read()).toBe(false);
  await t.mutation(catalog.withdraw, { jobIds: [jobId] });
  expect(await actions.state()).toBe("eligible");
  await expect(approve(second.offerId)).rejects.toThrow("invalid_publication");
});

function book(t: TestConvex<typeof schema>, owner = publisher, parent?: Id<"books">) {
  return t.run(ctx => ctx.db.insert("books", {
    owner, work, language, state: "ready", parent,
    request: "test", token: "test", model: "test", config: "test",
    total: 1, completed: 1, credits: 1, used: 1, attempt: 1, updated: now,
  }));
}

test("publication requires reviewed operator masters and proof for the entire batch", async () => {
  const t = convexTest(schema, modules);
  const jobId = await book(t);
  const entry = { jobId, ...proof, access: "global" } as const;
  const personal = await book(t, owner);
  const derived = await book(t, publisher, personal);
  const unfinished = await book(t);
  await t.run(ctx => ctx.db.patch(unfinished, { state: "failed" }));
  const partial = await book(t);
  await t.run(ctx => ctx.db.patch(partial, { completed: 0 }));
  for (const invalid of [{ jobId: personal }, { jobId: derived }, { jobId: unfinished }, { jobId: partial },
    { evidence: "  " }, { expiresAt: now }, { expiresAt: Infinity }]) {
    await expect(t.mutation(catalog.grant, { editions: [entry, { ...entry, ...invalid }] }))
      .rejects.toThrow("invalid_publication");
    expect(await candidates(t, owner, work, language)).toEqual([]);
  }
  vi.stubEnv("KATARI_CATALOG_OWNER", undefined);
  await expect(t.mutation(catalog.grant, { editions: [entry] })).rejects.toThrow("invalid_publication");
});

test("catalog lookup and each read enforce the current edition, operator, state and expiry", async () => {
  const t = convexTest(schema, modules);
  const jobId = await book(t);
  const access = () => t.query(ctx => authorizeCatalog(ctx, owner, jobId));
  const lookup = () => candidates(t, owner, work, language);
  expect(await access()).toBe(false);
  const entry = { jobId, ...proof, access: "global" } as const;
  await t.mutation(catalog.grant, { editions: [entry, entry] });
  await expect(t.mutation(catalog.grant, { editions: [{ ...entry, access: "entitled" }] }))
    .rejects.toThrow("withdraw_before_replacing");
  expect(await access()).toBe(true);
  expect(await lookup()).toEqual([jobId]);
  expect(await candidates(t, owner, work, "ja")).toEqual([]);
  expect(await candidates(t, owner, "22".repeat(32), language)).toEqual([]);
  vi.stubEnv("KATARI_CATALOG_OWNER", other);
  expect(await access()).toBe(false);
  vi.stubEnv("KATARI_CATALOG_OWNER", publisher);
  await t.run(ctx => ctx.db.patch(jobId, { language: "ja" }));
  expect(await lookup()).toEqual([]);
  expect(await access()).toBe(false);
  await t.run(ctx => ctx.db.patch(jobId, { language, state: "failed" }));
  expect(await access()).toBe(false);
  await t.run(ctx => ctx.db.patch(jobId, { state: "ready" }));
  expect(await access()).toBe(true);
  vi.setSystemTime(proof.expiresAt);
  expect(await access()).toBe(false);
  expect(await lookup()).toEqual([]);
});

test("purchases apply only to one reader and grant, and can expire or be revoked", async () => {
  const t = convexTest(schema, modules);
  const jobId = await book(t);
  const second = await book(t);
  const editions = [jobId, second].map(jobId => ({ ...proof, jobId, access: "entitled" as const }));
  const purchase = { jobId, owner, evidence: "redemption/321", expiresAt: now + 30_000 };
  const read = (reader = owner) => t.query(ctx => authorizeCatalog(ctx, reader, jobId));
  await t.mutation(catalog.grant, { editions });
  expect(await read()).toBe(false);
  for (const invalid of [{ evidence: "" }, { owner: "invalid" }, { expiresAt: proof.expiresAt + 1 }]) {
    await expect(t.mutation(catalog.entitle, { ...purchase, ...invalid })).rejects.toThrow("invalid_entitlement");
  }
  await t.mutation(catalog.entitle, purchase);
  await t.mutation(catalog.entitle, purchase);
  expect(await read()).toBe(true);
  expect(await read(other)).toBe(false);
  expect(await candidates(t, other, work, language)).toEqual([]);
  expect(await candidates(t, owner, work, language)).toEqual([jobId]);
  await t.mutation(catalog.revoke, { owner, jobId });
  expect(await read()).toBe(false);
  await t.mutation(catalog.entitle, purchase);
  await t.mutation(catalog.withdraw, { jobIds: [jobId, second] });
  expect(await read()).toBe(false);
  await t.mutation(catalog.grant, { editions });
  expect(await read()).toBe(false);
  await t.mutation(catalog.entitle, purchase);
  expect(await read()).toBe(true);
  vi.setSystemTime(purchase.expiresAt);
  expect(await read()).toBe(false);
});

test("other readers' licensed editions cannot hide a playable recording", async () => {
  const t = convexTest(schema, modules);
  const jobId = await book(t);
  const licensed = await Promise.all(Array.from({ length: 10 }, () => book(t)));
  await t.mutation(catalog.grant, { editions: [
    { jobId, ...proof, access: "global" },
    ...licensed.map(id => ({ jobId: id, ...proof, access: "entitled" as const })),
  ] });
  await t.mutation(catalog.entitle, { jobId: licensed[0], owner, ...proof });
  expect(await candidates(t, owner, work, language)).toEqual([jobId, licensed[0]]);
  expect(await candidates(t, other, work, language)).toEqual([jobId]);
});

test("a metadata change still finds a playable recording behind many restricted matches", async () => {
  const t = convexTest(schema, modules);
  const keys = ["a".repeat(48), "b".repeat(48), "c".repeat(48)];
  const playable = await book(t);
  const others = await Promise.all(Array.from({ length: 40 }, () => book(t)));
  await t.run(async ctx => {
    await ctx.db.patch(playable, { landmarks: keys.slice(0, 2) });
    for (const id of others) await ctx.db.patch(id, { landmarks: keys });
  });
  await t.mutation(catalog.grant, { editions: [
    { jobId: playable, ...proof, access: "global" },
    ...others.map(jobId => ({ jobId, ...proof, access: "entitled" as const })),
  ] });
  expect(await t.action(ctx => related(ctx, other, language, keys))).toEqual([playable]);
});

test("withdrawn grants never hide a still-entitled short edition on the next page", async () => {
  const t = convexTest(schema, modules);
  const first = await book(t);
  const withdrawn = await Promise.all(Array.from({ length: 34 }, () => book(t)));
  const editions = [first, ...withdrawn].map(jobId => ({ jobId, ...proof, access: "entitled" as const }));
  await t.mutation(catalog.grant, { editions });
  for (const { jobId } of editions) {
    await t.mutation(catalog.entitle, { jobId, owner, ...proof, expiresAt: proof.expiresAt - Number(jobId === first) });
  }
  await t.mutation(catalog.withdraw, { jobIds: withdrawn });
  expect(await candidates(t, owner, work, language)).toEqual([first]);
});

test("one retractable vote per reader, work and language, with a three-reader threshold", async () => {
  const t = convexTest(schema, modules);
  const cast = (owner: string, id: string | null = "voice_1", lang = language) =>
    t.mutation(ctx => vote(ctx, owner, work, lang, id));
  const top = () => t.query(ctx => popularVoice(ctx, work, language));
  await expect(cast(owner, "a sentence.")).rejects.toThrow("invalid_vote");
  await cast(owner);
  await cast(owner);
  await cast(other);
  await cast(third, "voice_1", "ja");
  expect(await top()).toBeNull();
  await cast(third);
  expect(await top()).toBe("voice_1");
  expect(await t.query(ctx => popularVoice(ctx, "22".repeat(32), language))).toBeNull();
  await cast(owner, "voice_2");
  expect(await top()).toBeNull();
  await cast(other, "voice_2");
  await cast(third, "voice_2");
  expect(await top()).toBe("voice_2");
  await cast(third, null);
  await cast(third, null);
  expect(await top()).toBeNull();
  await cast(third, "voice_2");
  expect(await t.mutation(ctx => removeVotes(ctx, third))).toBe(false);
  expect(await top()).toBeNull();
  expect(await t.run(ctx => ctx.db.query("narratorCounts").collect())).toMatchObject([
    { work, language, voiceId: "voice_2", count: 2 },
  ]);
});

test("account cleanup can resume without retaining solitary votes or counts", async () => {
  const t = convexTest(schema, modules);
  await t.mutation(async ctx => {
    for (let i = 0; i < 51; i++) {
      await vote(ctx, owner, i.toString(16).padStart(64, "0"), language, "voice_1");
    }
  });
  expect(await t.mutation(ctx => removeVotes(ctx, owner))).toBe(true);
  expect(await t.mutation(ctx => removeVotes(ctx, owner))).toBe(false);
  expect(await t.run(ctx => ctx.db.query("narratorVotes").first())).toBeNull();
  expect(await t.run(ctx => ctx.db.query("narratorCounts").first())).toBeNull();
});
