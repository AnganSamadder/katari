import { examples } from "../continuity";
import { ConvexError, v } from "convex/values";
import { internal } from "./_generated/api";
import type { Doc, Id } from "./_generated/dataModel";
import { internalMutation, internalQuery, type MutationCtx, type QueryCtx } from "./_generated/server";
import { authorizeCatalog, catalogRoles, contribute, contributionState, popularVoice, vote } from "./catalog";
import { balance, hold, settle } from "./credits";
import { audioReview, enabled, voicesFor } from "./config";
import { cursor, forgetEdition, indexEdition, landmarks, matches as matchEditions } from "./editions";
import { cast, take } from "./schema";
import type { Candidate, Script } from "./planning";

const account = { owner: v.string() };
const identity = { ...account, work: v.string(), language: v.string() };
const owned = { ...account, id: v.id("books") };
const requestKey = { ...account, request: v.string(), token: v.string() };
const ticket = { id: v.id("books"), attempt: v.number() };

async function canRead(ctx: QueryCtx, book: Doc<"books">, owner: string) {
  if (book.state === "deleting") return false;
  if (book.owner !== owner) return await authorizeCatalog(ctx, owner, book._id);
  return !book.parent || await authorizeCatalog(ctx, owner, book.parent);
}

async function mine(ctx: QueryCtx, { owner, id }: { owner: string; id: Id<"books"> }, checkGrant = true) {
  const book = await ctx.db.get(id);
  if (!book || book.owner !== owner || (checkGrant && !await canRead(ctx, book, owner))) {
    throw new ConvexError("access_denied");
  }
  return book;
}

function parts(ctx: QueryCtx, book: Id<"books">) {
  return ctx.db.query("parts").withIndex("by_book", q => q.eq("book", book)).take(3000);
}

function byWork(ctx: QueryCtx, { owner, work, language }: { owner: string; work: string; language: string }) {
  return ctx.db.query("books").withIndex("by_owner_work", q =>
    q.eq("owner", owner).eq("work", work).eq("language", language)).order("desc");
}

export const options = internalQuery({
  args: identity,
  handler: async (ctx, args) => {
    const { owner, work, language } = args;
    const last = await byWork(ctx, args).first();
    // An active order is absent from history. It could finish after this
    // snapshot and before enqueue, retaining the same ID but changing the price.
    if (last && active(last)) throw new ConvexError("busy");
    return { latest: last?._id ?? null, balance: await balance(ctx, owner),
      popular: await popularVoice(ctx, work, language) };
  },
});

export const matches = internalQuery({
  args: { ...account, language: v.string(), keys: v.array(v.string()), cursor },
  returns: v.object({ hits: v.array(v.id("books")), next: cursor }),
  handler: (ctx, args) => matchEditions(ctx, args, id => authorizeCatalog(ctx, args.owner, id)),
});

export const history = internalQuery({
  args: { ...identity, cursor: v.union(v.null(), v.string()) },
  handler: async (ctx, args) => {
    const page = await byWork(ctx, args).paginate({ cursor: args.cursor, numItems: 32 });
    return {
      ids: page.page.filter(b => b.completed && !active(b) && b.state !== "deleting").map(b => b._id),
      next: page.isDone ? null : page.continueCursor,
    };
  },
});

export const candidate = internalQuery({
  args: owned,
  handler: async (ctx, { owner, id }): Promise<Candidate | null> => {
    const b = await ctx.db.get(id);
    if (!b?.cast || !b.narrator || active(b) || !b.completed || b.state === "deleting") return null;
    const entitled = await canRead(ctx, b, owner);
    if (!entitled && b.owner !== owner) return null;
    const rows = await parts(ctx, id);
    if (!entitled && rows.every(p => p.license)) return null;
    return {
      id, work: b.work, parent: !entitled ? undefined : b.owner === owner ? b.parent : id, narrator: b.narrator,
      cast: b.owner === owner ? b.cast : {
        roles: catalogRoles(b, rows).map(role => ({ ...role, aliases: [], description: "Recorded voice" })),
        pronunciations: [],
      },
      parts: rows.map(p => ({
        id: p._id, hashes: !entitled && p.license ? p.hashes.map(() => "") : p.hashes,
        previousHash: p.previousHash, nextHash: p.nextHash,
        contextual: p.contextual, cuts: p.cuts.map(c => c !== null), licensed: b.owner !== owner || !!p.license,
      })),
    };
  },
});

export const status = internalQuery({
  args: owned,
  handler: async (ctx, args) => {
    const b = await mine(ctx, args, false);
    if (b.state === "deleting") throw new ConvexError("access_denied");
    const catalogUnavailable = !await canRead(ctx, b, args.owner);
    const rows = await parts(ctx, b._id);
    // A reader can still recover their own order receipt and release a pending
    // purchase after a grant expires. Part IDs never grant access to the file.
    const recommendation = await ctx.db.query("narratorVotes").withIndex("by_owner_edition", q =>
      q.eq("owner", b.owner).eq("work", b.work).eq("language", b.language)).unique();
    const styles = new Map(voicesFor(b.language).map(v => [v.voiceId, v.style]));
    // Share display names only. The director's private notes can contain plot details.
    const roles = catalogUnavailable ? [] : b.cast?.roles ?? [];
    return {
      id: b._id, state: b.state, shared: !!b.parent, narrator: b.narrator ?? null,
      cast: roles.map(role => ({
        id: role.roleId,
        name: role.roleId === "narrator" ? "Narrator" : role.aliases[0] ?? role.roleId.replace(/[_-]/g, " "),
        voice: styles.get(role.voiceId) ?? "Recorded voice",
      })),
      error: b.error ?? null, total: b.total, completed: b.completed, credits: b.credits, used: b.used,
      stopping: b.speech === "stopping",
      recommended: !!b.narrator && recommendation?.voiceId === b.narrator,
      catalogUnavailable, contribution: await contributionState(ctx, b),
      parts: rows.map(p => ({
        id: p._id, first: p.first, frames: p.frames, starts: p.starts, sha256: p.sha256, licensed: !!p.license,
      })),
    };
  },
});

export const audio = internalQuery({
  args: { ...account, id: v.id("parts") },
  handler: async (ctx, { owner, id }) => {
    const p = await ctx.db.get(id);
    if (!p) throw new ConvexError("access_denied");
    const b = await mine(ctx, { owner, id: p.book }, false);
    if (b.state === "deleting" || (p.license && !await authorizeCatalog(ctx, owner, p.license))) {
      throw new ConvexError("access_denied");
    }
    const asset = await ctx.db.get(p.asset);
    if (!asset) throw new ConvexError("not_ready");
    return asset.file;
  },
});

export const recommend = internalMutation({
  args: { ...owned, recommend: v.boolean(), approvedVoices: v.array(v.string()) },
  returns: v.null(),
  handler: async (ctx, args) => {
    const b = await mine(ctx, args, args.recommend);
    if (args.recommend && (b.state !== "ready" || !b.narrator || !args.approvedVoices.includes(b.narrator))) {
      throw new ConvexError("invalid_vote");
    }
    await vote(ctx, b.owner, b.work, b.language, args.recommend ? b.narrator! : null);
    return null;
  },
});

export const offer = internalMutation({
  args: { ...owned, enabled: v.boolean() }, returns: v.null(),
  handler: async (ctx, args) => {
    await contribute(ctx, await mine(ctx, args, args.enabled), args.enabled);
    return null;
  },
});

function active(b: Doc<"books">) {
  return b.state === "queued" || b.state === "running";
}

async function prior(ctx: QueryCtx, { owner, request, token }: { owner: string; request: string; token: string }) {
  const b = await ctx.db.query("books").withIndex("by_owner_request", q =>
    q.eq("owner", owner).eq("request", request)).unique();
  if (b && b.token !== token) throw new ConvexError("stale");
  return b?._id ?? null;
}
export const existing = internalQuery({ args: requestKey, handler: prior });

function closed(ctx: QueryCtx, { owner, request }: { owner: string; request: string }) {
  return ctx.db.query("closedRequests").withIndex("by_owner_request", q =>
    q.eq("owner", owner).eq("request", request)).unique();
}

// Returning an empty receipt lets the phone discard its order. Record that
// decision in the same transaction that checked for a committed reservation.
export const receipt = internalMutation({
  args: requestKey, returns: v.union(v.null(), v.id("books")),
  handler: async (ctx, args) => {
    const id = await prior(ctx, args);
    if (id) return id;
    if (!await closed(ctx, args)) {
      await ctx.db.insert("closedRequests", { owner: args.owner, request: args.request });
    }
    return null;
  },
});

async function dispatch(ctx: MutationCtx, id: Id<"books">, attempt: number) {
  await ctx.scheduler.runAfter(0, internal.worker.perform, { id, attempt });
  // An action can disappear after a charge. Stop and reconcile instead of replaying it.
  await ctx.scheduler.runAfter(12 * 60_000, internal.jobs.timeout, { id, attempt });
}

export const enqueue = internalMutation({
  args: {
    ...identity, ...requestKey, model: v.string(), config: v.string(),
    title: v.optional(v.string()), selection: v.string(),
    archiveConsent: v.optional(v.literal("private-archive-v1")),
    audioReview: v.optional(v.literal("astra-v1")),
    landmarks: v.array(v.string()), related: v.array(v.id("books")),
    total: v.number(), credits: v.number(), parent: v.optional(v.id("books")),
    cast: v.optional(cast), narrator: v.optional(v.string()),
    latest: v.union(v.id("books"), v.null()), pages: v.array(v.object({ first: v.number(), json: v.string() })),
  },
  returns: v.id("books"),
  handler: async (ctx, { latest, pages, ...args }): Promise<Id<"books">> => {
    const found = await prior(ctx, args);
    if (found) return found;
    if (await closed(ctx, args)) throw new ConvexError("stale");
    const last = await byWork(ctx, args).first();
    if ((last?._id ?? null) !== latest) throw new ConvexError("stale");
    if (last && active(last)) throw new ConvexError("busy");
    if (args.parent && !await authorizeCatalog(ctx, args.owner, args.parent)) throw new ConvexError("access_denied");
    for (const state of ["queued", "running"] as const) {
      const occupied = await ctx.db.query("books").withIndex("by_owner_state", q =>
        q.eq("owner", args.owner).eq("state", state)).take(3);
      if (occupied.length >= 3) throw new ConvexError("busy");
    }
    const id = await ctx.db.insert("books", {
      ...args, state: "queued", completed: 0, used: 0, attempt: 1, updated: Date.now(),
    });
    if (args.credits) await hold(ctx, args.owner, id, args.credits);
    const first = await ctx.db.insert("scripts", { book: id, ...pages[0] });
    for (const page of pages.slice(1)) await ctx.db.insert("scripts", { book: id, ...page });
    const scripts: Script[] = JSON.parse(pages[0].json);
    if (!scripts[0].source || !await attachExisting(ctx, (await ctx.db.get(id))!, first, scripts)) {
      await dispatch(ctx, id, 1);
    }
    return id;
  },
});

async function clearPages(ctx: MutationCtx, id: Id<"books">) {
  for (const page of await ctx.db.query("scripts").withIndex("by_book", q => q.eq("book", id)).take(200)) {
    await ctx.db.delete(page._id);
  }
}

async function stop(ctx: MutationCtx, b: Doc<"books">, state: "cancelled" | "failed" | "uncertain", error?: string) {
  if (!active(b)) return;
  if (b.credits) await settle(ctx, b.owner, b._id, b.used);
  await clearPages(ctx, b._id);
  if (b.completed) {
    const delivered = (await parts(ctx, b._id)).flatMap(p => p.hashes.map(hash => ({ hash })));
    await indexEdition(ctx, { ...b, landmarks: landmarks(delivered) });
  }
  await ctx.db.patch(b._id, { state, error, speech: undefined, updated: Date.now() });
}

export const cancel = internalMutation({
  args: owned, returns: v.null(),
  handler: async (ctx, args) => {
    const book = await mine(ctx, args, false);
    if (book.state === "running" && book.speech) {
      // One approved request may already be billable. Finish just that take.
      await ctx.db.patch(book._id, { speech: "stopping", updated: Date.now() });
    } else await stop(ctx, book, "cancelled");
    return null;
  },
});

export const timeout = internalMutation({
  args: ticket, returns: v.null(),
  handler: async (ctx, { id, attempt }) => {
    const b = await ctx.db.get(id);
    if (b?.attempt === attempt) await stop(ctx, b, "uncertain", "unknown_outcome");
    return null;
  },
});

export const fail = internalMutation({
  args: { ...ticket, uncertain: v.boolean(), error: v.string() }, returns: v.null(),
  handler: async (ctx, { id, attempt, error, uncertain }) => {
    const b = await ctx.db.get(id);
    if (b?.attempt === attempt) {
      if (!uncertain && b.speech === "stopping") await stop(ctx, b, "cancelled");
      else await stop(ctx, b, uncertain ? "uncertain" : "failed", error);
    }
    return null;
  },
});

async function reserveSpeech(ctx: MutationCtx, book: Doc<"books">) {
  if (process.env.KATARI_DAILY_SCENES === undefined && !book.audioReview) return true;
  const limit = Number(process.env.KATARI_DAILY_SCENES);
  const day = Math.floor(Date.now() / 86_400_000);
  const meter = await ctx.db.query("productionDays").withIndex("by_day", q => q.eq("day", day)).unique();
  if (!Number.isSafeInteger(limit) || limit <= (meter?.scenes ?? 0)) {
    await stop(ctx, book, "failed", "rate_limited");
    return false;
  }
  if (meter) await ctx.db.patch(meter._id, { scenes: meter.scenes + 1 });
  else await ctx.db.insert("productionDays", { day, scenes: 1 });
  return true;
}

export const claim = internalMutation({
  args: ticket,
  handler: async (ctx, { id, attempt }) => {
    const book = await ctx.db.get(id);
    if (book?.attempt !== attempt || book.state !== "queued") return null;
    if (!await canRead(ctx, book, book.owner)) {
      await stop(ctx, book, "failed", "access_denied");
      return null;
    }
    const page = await ctx.db.query("scripts").withIndex("by_book", q => q.eq("book", id)).first();
    const scripts: Script[] = page ? JSON.parse(page.json) : [];
    const scene = scripts.find(s => s.first === book.completed);
    if (!scene) throw new ConvexError("stale");
    if (scene.source && await attachExisting(ctx, book, page!._id, scripts)) return null;
    if (!scene.source && !scene.rest && !await reserveSpeech(ctx, book)) return null;
    await ctx.db.patch(id, { state: "running", updated: Date.now() });
    return { book, scene, endOfPage: scene === scripts.at(-1) ? page!._id : null };
  },
});

export const current = internalQuery({
  args: ticket, returns: v.boolean(),
  handler: async (ctx, { id, attempt }) => {
    const book = await ctx.db.get(id);
    return book?.state === "running" && book.attempt === attempt && book.speech !== "stopping" &&
      await canRead(ctx, book, book.owner);
  },
});

// Serialize Stop with the last check before a provider call. Earlier stops
// release the hold immediately. Delete always wins, even during dispatch.
export const dispatchSpeech = internalMutation({
  args: ticket, returns: v.boolean(),
  handler: async (ctx, { id, attempt }) => {
    const book = await ctx.db.get(id);
    if (book?.state !== "running" || book.attempt !== attempt || book.speech ||
        book.audioReview !== audioReview() || !enabled() ||
        !await canRead(ctx, book, book.owner)) return false;
    await ctx.db.patch(id, { speech: "dispatched", updated: Date.now() });
    return true;
  },
});

// Never treat an ambiguous network result as a reason to retry. Only the
// worker that heard a completed take can claim one fresh performance.
export const dispatchRetake = internalMutation({
  args: ticket, returns: v.boolean(),
  handler: async (ctx, { id, attempt }) => {
    const book = await ctx.db.get(id);
    if (book?.state !== "running" || book.attempt !== attempt || book.speech !== "dispatched" ||
        !book.audioReview || book.audioReview !== audioReview() || !enabled() ||
        !await canRead(ctx, book, book.owner) || !await reserveSpeech(ctx, book)) return false;
    await ctx.db.patch(id, { speech: "retaking", updated: Date.now() });
    return true;
  },
});

async function resolveSource(ctx: QueryCtx, book: Doc<"books">, part: Id<"parts">) {
  const p = await ctx.db.get(part);
  const from = p && await ctx.db.get(p.book);
  if (!p || !from || from.state === "deleting" || from.language !== book.language ||
      (from.work !== book.work && !book.related?.includes(from._id))) throw new ConvexError("access_denied");
  const license = from.owner === book.owner ? p.license : from._id;
  if (license && (license !== book.parent || !await authorizeCatalog(ctx, book.owner, license))) {
    throw new ConvexError("access_denied");
  }
  const asset = await ctx.db.get(p.asset);
  if (!asset) throw new ConvexError("stale");
  return { p, asset, license };
}

// Never send a previous order, a catalog recording or a reused clip as
// a reference. One verified asset from this job bounds storage reads.
export const reference = internalQuery({
  args: { ...ticket, roles: v.array(v.string()) },
  handler: async (ctx, { id, attempt, roles }) => {
    const book = await ctx.db.get(id);
    if (book?.state !== "running" || book.attempt !== attempt || !book.audioReview ||
        book.audioReview !== audioReview() || !enabled() || !await canRead(ctx, book, book.owner))
      throw new ConvexError("access_denied");
    const recent = await ctx.db.query("parts").withIndex("by_book", q => q.eq("book", id)).order("desc").take(8);
    for (const part of recent) {
      if (part.origin?.kind !== "generated" || part.license || part.checked !== book.audioReview) continue;
      const ranges = examples(part, roles);
      if (!ranges.length) continue;
      const asset = await ctx.db.get(part.asset);
      if (!asset) throw new ConvexError("stale");
      return { file: asset.file, sha256: part.sha256, frames: part.frames, ranges };
    }
    return null;
  },
});

export const source = internalQuery({
  args: { ...ticket, part: v.id("parts") },
  handler: async (ctx, { id, attempt, part }) => {
    const b = await ctx.db.get(id);
    if (b?.state !== "running" || b.attempt !== attempt) throw new ConvexError("access_denied");
    const { p, asset, license } = await resolveSource(ctx, b, part);
    return { p, file: asset.file, license };
  },
});

async function advance(ctx: MutationCtx, b: Doc<"books">, completed: number, used: number,
                       cast: Doc<"books">["cast"], endOfPage: Id<"scripts"> | null) {
  const done = completed === b.total;
  if (completed > b.total || used > b.credits || (done && used !== b.credits)) throw new ConvexError("stale");
  if (endOfPage) await ctx.db.delete(endOfPage);
  const narrator = cast?.roles.find(r => r.roleId === "narrator")?.voiceId ?? b.narrator;
  await ctx.db.patch(b._id, {
    cast, narrator, completed, used, speech: undefined, updated: Date.now(), state: done ? "ready" : "queued", attempt: b.attempt + 1,
  });
  if (done) {
    await indexEdition(ctx, b);
    if (b.credits) await settle(ctx, b.owner, b._id, used);
  } else if (b.speech === "stopping") {
    await stop(ctx, { ...b, cast, narrator, completed, used }, "cancelled");
  } else await dispatch(ctx, b._id, b.attempt + 1);
}

// A clean match needs only references. Attach up to one page in the same
// transaction so the reader can start listening immediately, even for a book.
async function attachExisting(ctx: MutationCtx, b: Doc<"books">, page: Id<"scripts">, scripts: Script[]) {
  let completed = b.completed;
  let exhausted = false;
  for (const scene of scripts) {
    if (scene.first < completed) continue;
    if (scene.first !== completed || scene.source?.from !== 0) break;
    const { p, asset, license } = await resolveSource(ctx, b, scene.source.id);
    if (p.hashes.length !== scene.count) break;
    const { frames, sha256, starts, cuts, hashes, contextual } = p;
    await ctx.db.patch(asset._id, { references: asset.references + 1 });
    await ctx.db.insert("parts", {
      book: b._id, first: completed, asset: asset._id, license, frames, sha256, starts, cuts, hashes, contextual,
      origin: { kind: "reuse", part: p._id, sha256, offset: 0 },
      previousHash: p.previousHash, nextHash: p.nextHash, speakers: p.speakers,
    });
    completed += scene.count;
    exhausted = scene === scripts.at(-1);
  }
  if (completed === b.completed) return false;
  await advance(ctx, b, completed, b.used, b.cast, exhausted ? page : null);
  return true;
}

export const complete = internalMutation({
  args: {
    ...ticket, endOfPage: v.union(v.id("scripts"), v.null()), cast: v.optional(cast), cost: v.number(),
    clip: v.object({ ...take, license: v.optional(v.id("books")), providerCost: v.optional(v.number()), providerId: v.optional(v.string()) }),
    file: v.id("_storage"), heard: v.optional(v.string()),
  },
  returns: v.boolean(),
  handler: async (ctx, { id, attempt, endOfPage, clip, cost, cast, file, heard }): Promise<boolean> => {
    const b = await ctx.db.get(id);
    if (b?.state !== "running" || b.attempt !== attempt) return false;
    if (!await canRead(ctx, b, b.owner) || (clip.license && clip.license !== b.parent)) {
      await stop(ctx, b, "failed", "access_denied");
      return false;
    }
    const checking = b.audioReview && (cost > 0 || clip.origin?.kind === "generated");
    if (checking && b.speech === "stopping") {
      await stop(ctx, b, "cancelled");
      return false;
    }
    if (checking && (heard !== clip.sha256 || b.audioReview !== audioReview() || !enabled() ||
        (b.speech !== "dispatched" && b.speech !== "retaking"))) {
      await stop(ctx, b, "failed", "quality_hold");
      return false;
    }
    const asset = await ctx.db.insert("assets", { file, references: 1 });
    await ctx.db.insert("parts", { ...clip, asset, book: id, first: b.completed, checked: checking ? b.audioReview : undefined });
    await advance(ctx, b, b.completed + clip.hashes.length, b.used + cost, cast, endOfPage);
    return true;
  },
});

// Logical removal takes effect immediately. Physical removal is batched and keeps
// shared files alive only while another permission-checked manifest references them.
async function erase(ctx: MutationCtx, id: Id<"books">) {
  const rows = await ctx.db.query("parts").withIndex("by_book", q => q.eq("book", id)).take(64);
  for (const p of rows) {
    const asset = await ctx.db.get(p.asset);
    if (asset && asset.references === 1) {
      await ctx.storage.delete(asset.file);
      await ctx.db.delete(asset._id);
    } else if (asset) await ctx.db.patch(asset._id, { references: asset.references - 1 });
    await ctx.db.delete(p._id);
  }
  if (rows.length === 64) await ctx.scheduler.runAfter(0, internal.jobs.cleanup, { id });
  else await ctx.db.delete(id);
}
export const cleanup = internalMutation({
  args: { id: v.id("books") }, returns: v.null(),
  handler: async (ctx, { id }): Promise<null> => {
    if ((await ctx.db.get(id))?.state === "deleting") await erase(ctx, id);
    return null;
  },
});

export const remove = internalMutation({
  args: owned, returns: v.null(),
  handler: async (ctx, args) => {
    const b = await ctx.db.get(args.id);
    if (!b || b.state === "deleting") return null;
    if (b.owner !== args.owner) throw new ConvexError("access_denied");
    await stop(ctx, b, "cancelled");
    await ctx.db.insert("closedRequests", { owner: b.owner, request: b.request });
    await contribute(ctx, b, false);
    await forgetEdition(ctx, b._id);
    const recommendation = await ctx.db.query("narratorVotes").withIndex("by_owner_edition", q =>
      q.eq("owner", b.owner).eq("work", b.work).eq("language", b.language)).unique();
    if (recommendation?.voiceId === b.narrator) await vote(ctx, b.owner, b.work, b.language, null);
    await ctx.db.patch(b._id, { state: "deleting" });
    await erase(ctx, b._id);
    return null;
  },
});
