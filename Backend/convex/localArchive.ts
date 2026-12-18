import { defineTable } from "convex/server";
import { ConvexError, v } from "convex/values";
import { z } from "zod";
import { internal } from "./_generated/api";
import type { Id } from "./_generated/dataModel";
import { internalMutation, internalQuery, type MutationCtx, type QueryCtx } from "./_generated/server";
import { digest } from "./config";
import { castSchema } from "./director";
import { selection } from "./planning";
import { wavHeader } from "./synthesis";

// Local clients assert their own metadata. Keep their recordings out of the
// managed production, credit ledger, edition matching and publication tables.
const account = { owner: v.string() };
const identity = { ...account, creation: v.string() };
export const localSource = v.union(v.literal("mac"), v.literal("iphone"));
export const assignment = v.object({ roleId: v.string(), voiceId: v.string() });
export const cursor = v.union(v.string(), v.null());
export const localArchiveTables = {
  recordings: defineTable({
    ...identity, source: localSource, edition: v.string(), work: v.string(), language: v.string(),
    title: v.string(), model: v.string(), count: v.number(), saved: v.number(), updated: v.number(),
    first: v.optional(v.number()), voice: v.optional(v.string()),
    consent: v.literal("private-archive-v1"),
  }).index("by_owner_creation", ["owner", "creation"]).index("by_owner", ["owner"])
    .index("by_source", ["source"])
    .index("by_chapter", ["owner", "edition", "model", "voice", "first"]),
  recordingParts: defineTable({
    recording: v.id("recordings"), index: v.number(), first: v.number(), scalarOffset: v.number(),
    hashes: v.array(v.string()), starts: v.array(v.number()), duration: v.number(),
    voices: v.array(assignment), sha256: v.string(), file: v.id("_storage"),
    replayKey: v.optional(v.string()),
  }).index("by_recording_index", ["recording", "index"]).index("by_replay", ["replayKey"]),
  removedRecordings: defineTable(identity).index("by_owner_creation", ["owner", "creation"]),
  archiveDays: defineTable({ day: v.number(), bytes: v.number(), parts: v.number(), misses: v.number() })
    .index("by_day", ["day"]),
};

const sha = selection.shape.work;
const header = z.strictObject({
  consent: z.literal("private-archive-v1"), creation: z.uuidv4().lowercase(), source: z.enum(["mac", "iphone"]),
  count: z.int().min(1).max(3000), index: z.int().nonnegative(),
  edition: sha, work: sha, language: z.string().max(32).regex(/^[a-zA-Z]{2,8}(-[a-zA-Z0-9]{1,8})*$/),
  title: z.string().max(512).refine(t => !/[\uD800-\uDFFF]/u.test(t)),
  model: z.union([selection.shape.model, z.enum(["eleven_flash_v2_5", "eleven_multilingual_v2", "unknown"])]),
  first: z.int().nonnegative(), scalarOffset: z.int().nonnegative(), sha256: sha,
  request: sha.optional(),
  starts: z.array(z.number().nonnegative()).min(1).max(2000), duration: z.number().positive().max(3600),
  hashes: z.array(sha).min(1).max(2000),
  voices: z.array(castSchema.shape.roles.element.pick({ roleId: true, voiceId: true })).max(40),
});

const headerLimit = 256 * 1024;
export const uploadLimit = 4 + headerLimit + 10_000_000;
function envelope(packet: ArrayBuffer) {
  if (packet.byteLength > uploadLimit) throw new ConvexError("too_large");
  if (packet.byteLength < 5) throw new ConvexError("invalid_input");
  const length = new DataView(packet).getUint32(0, true);
  if (length > headerLimit || length + 4 >= packet.byteLength) throw new ConvexError("invalid_input");
  let value;
  try { value = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(new Uint8Array(packet, 4, length))); }
  catch { throw new ConvexError("invalid_input"); }
  const result = header.safeParse(value);
  if (!result.success) throw new ConvexError("invalid_input");
  const h = result.data;
  const audio = new Uint8Array(packet, 4 + length);
  if (h.index >= h.count || h.starts.length !== h.hashes.length ||
      h.starts.some((s, i) => s >= h.duration || (i > 0 && s <= h.starts[i - 1])) ||
      new Set(h.voices.map(r => r.roleId)).size !== h.voices.length) throw new ConvexError("invalid_input");
  if (h.source === "mac") {
    if (h.request || h.model.startsWith("eleven_") || h.scalarOffset !== 0 || h.starts[0] !== 0 ||
        audio.length <= 44 || audio.length > 10_000_000 || audio.length % 2 ||
        Math.abs(h.duration * 24_000 - (audio.length - 44) / 2) > 0.001) throw new ConvexError("invalid_input");
    const canonical = wavHeader(audio.length - 44);
    if (!canonical.every((x, i) => audio[i] === x)) throw new ConvexError("invalid_input");
  } else if (!h.model.startsWith("eleven_") || h.voices.length !== 1 || h.voices[0].roleId !== "narrator" ||
      audio.length > 8_000_000 || audio.length < 4 ||
      !((audio[0] === 0xff && (audio[1] & 0xe0) === 0xe0) ||
        (audio[0] === 73 && audio[1] === 68 && audio[2] === 51))) throw new ConvexError("invalid_input");
  return { h, audio };
}

function recording(ctx: QueryCtx, owner: string, creation: string) {
  return ctx.db.query("recordings").withIndex("by_owner_creation", q =>
    q.eq("owner", owner).eq("creation", creation)).unique();
}

function part(ctx: QueryCtx, recording: Id<"recordings">, index: number) {
  return ctx.db.query("recordingParts").withIndex("by_recording_index", q =>
    q.eq("recording", recording).eq("index", index)).unique();
}

function removed(ctx: QueryCtx, owner: string, creation: string) {
  return ctx.db.query("removedRecordings").withIndex("by_owner_creation", q =>
    q.eq("owner", owner).eq("creation", creation)).unique();
}

async function daily(ctx: QueryCtx) {
  const day = Math.floor(Date.now() / 86_400_000);
  const row = await ctx.db.query("archiveDays").withIndex("by_day", q => q.eq("day", day)).unique();
  const cap = Number(process.env.KATARI_ARCHIVE_DAILY_BYTES);
  return { day, row, cap: Number.isSafeInteger(cap) && cap > 0 ? cap : 0 };
}

export const status = internalQuery({
  args: account, returns: v.object({ owner: v.string(), enabled: v.boolean() }),
  handler: async (ctx, { owner }) => {
    const { row, cap } = await daily(ctx);
    return { owner, enabled: (row?.bytes ?? 0) < cap && (row?.parts ?? 0) < 10_000 };
  },
});

// Identity, the immutable manifest, the daily allowance and the new file all
// commit together. A retry after losing the response cannot save a second copy.
export const store = internalMutation({
  args: { ...account, packet: v.bytes() },
  returns: v.object({ archived: v.literal(true), creation: v.string(), index: v.number(), sha256: v.string() }),
  handler: async (ctx, { owner, packet }) => {
    const { h, audio } = envelope(packet);
    const { creation, count, source, model, work, language, edition, consent, title, request, ...take } = h;
    const replayKey = request && owner + ":" + request;
    const voice = source === "iphone" ? take.voices[0].voiceId : undefined;
    if (await digest(audio) !== take.sha256) throw new ConvexError("invalid_input");
    if (await removed(ctx, owner, creation)) throw new ConvexError("archive_deleted");
    const ack = { archived: true as const, creation, index: take.index, sha256: take.sha256 };
    const book = await recording(ctx, owner, creation);
    if (book) {
      if ((book.voice && book.voice !== voice) || book.source !== source || book.model !== model ||
          book.work !== work || book.language !== language ||
          book.edition !== edition || book.title !== title || book.count !== count) throw new ConvexError("archive_conflict");
      const prior = await part(ctx, book._id, take.index);
      if (prior) {
        if (prior.replayKey !== replayKey || prior.sha256 !== take.sha256 || prior.first !== take.first || prior.scalarOffset !== take.scalarOffset ||
            prior.duration !== take.duration || !sameList(prior.hashes, take.hashes) || !sameList(prior.starts, take.starts) ||
            prior.voices.length !== take.voices.length || prior.voices.some((v, i) =>
              v.roleId !== take.voices[i].roleId || v.voiceId !== take.voices[i].voiceId)) {
          throw new ConvexError("archive_conflict");
        }
        return ack;
      }
    }
    const { row, day, cap } = await daily(ctx);
    if (!cap) throw new ConvexError("disabled");
    const bytes = (row?.bytes ?? 0) + packet.byteLength, parts = (row?.parts ?? 0) + 1;
    if (bytes > cap || parts > 10_000) throw new ConvexError("rate_limited");
    if (row) await ctx.db.patch(row._id, { bytes, parts });
    else await ctx.db.insert("archiveDays", { day, bytes, parts, misses: 0 });
    const updated = Date.now();
    const id = book?._id ?? await ctx.db.insert("recordings", {
      owner, creation, source, edition, work, language, title, model, count, consent, saved: 1, updated, voice, first: take.first,
    });
    const file = await ctx.storage.store(new Blob([audio], { type: source === "mac" ? "audio/wav" : "audio/mpeg" }));
    await ctx.db.insert("recordingParts", { ...take, recording: id, file, replayKey });
    if (book) await ctx.db.patch(id, {
      saved: book.saved + 1, updated, voice, first: Math.min(book.first ?? take.first, take.first),
    });
    return ack;
  },
});

function sameList<T>(a: T[], b: T[]) {
  return a.length === b.length && a.every((value, i) => value === b[i]);
}

export const mine = internalQuery({
  args: { ...account, cursor },
  returns: v.object({ items: v.array(v.object({
    creation: v.string(), source: localSource, title: v.string(), count: v.number(), saved: v.number(), updated: v.number(),
    first: v.optional(v.number()), voice: v.optional(v.string()), model: v.string(),
  })), next: cursor }),
  handler: async (ctx, { owner, cursor }) => {
    const page = await ctx.db.query("recordings").withIndex("by_owner", q => q.eq("owner", owner))
      .order("desc").paginate({ cursor, numItems: 32 });
    return {
      items: page.page.map(({ creation, source, title, count, saved, updated, first, model, voice }) =>
        ({ creation, source, title, count, saved, updated, first, model, voice })),
      next: page.isDone ? null : page.continueCursor,
    };
  },
});

// Older readers sometimes split the same chapter around an excerpt. Give a
// fresh phone a bounded set of its own request hashes to try against its EPUB.
// History alone never grants playback or establishes a text match.
export const history = internalQuery({
  args: { ...account, edition: v.string(), model: v.string(), voice: v.string(), first: v.number(), end: v.number() },
  returns: v.object({ requests: v.array(v.string()) }),
  handler: async (ctx, { owner, edition, model, voice, first, end }) => {
    const books = await ctx.db.query("recordings").withIndex("by_chapter", q =>
      q.eq("owner", owner).eq("edition", edition).eq("model", model).eq("voice", voice)
        .gte("first", first).lt("first", end)).order("desc").take(12);
    const requests = new Set<string>();
    let remaining = 24;
    for (const book of books) {
      if (book.source !== "iphone") continue;
      const parts = await ctx.db.query("recordingParts").withIndex("by_recording_index", q =>
        q.eq("recording", book._id)).take(Math.min(12, remaining));
      for (const p of parts) {
        if (p.first >= first && p.first < end && p.replayKey?.startsWith(owner + ":")) {
          requests.add(p.replayKey.slice(owner.length + 1));
        }
      }
      remaining -= parts.length;
      if (!remaining) break;
    }
    return { requests: [...requests] };
  },
});

// The phone hashes the exact request including the edition, voice, language,
// model, text and offsets. Recover only from the caller's own private history.
export const match = internalQuery({
  args: { ...account, requests: v.array(v.string()) },
  returns: v.object({ clips: v.array(v.object({
    request: v.string(), creation: v.string(), index: v.number(), edition: v.string(),
    model: v.string(), voice: v.string(), first: v.number(), scalarOffset: v.number(),
    hashes: v.array(v.string()), starts: v.array(v.number()), duration: v.number(), sha256: v.string(),
  })) }),
  handler: async (ctx, { owner, requests }) => {
    const clips = [];
    for (const request of new Set(requests)) {
      const hit = await ctx.db.query("recordingParts").withIndex("by_replay", q =>
        q.eq("replayKey", owner + ":" + request)).order("desc").first();
      if (!hit) continue;
      const book = await ctx.db.get(hit.recording);
      if (book?.owner !== owner || book.source !== "iphone") continue;
      const { index, first, scalarOffset, hashes, starts, duration, sha256 } = hit;
      clips.push({ request, creation: book.creation, edition: book.edition, model: book.model, voice: hit.voices[0].voiceId,
        index, first, scalarOffset, hashes, starts, duration, sha256 });
    }
    return { clips };
  },
});

export const audio = internalQuery({
  args: { ...identity, index: v.number() },
  returns: v.object({ file: v.id("_storage"), source: localSource }),
  handler: async (ctx, { owner, creation, index }) => {
    const book = await recording(ctx, owner, creation);
    const take = book && await part(ctx, book._id, index);
    if (!take) throw new ConvexError("access_denied");
    return { file: take.file, source: book.source };
  },
});

async function erase(ctx: MutationCtx, id: Id<"recordings">) {
  const parts = await ctx.db.query("recordingParts").withIndex("by_recording_index", q =>
    q.eq("recording", id)).take(64);
  for (const p of parts) {
    await ctx.storage.delete(p.file);
    await ctx.db.delete(p._id);
  }
  if (parts.length === 64) await ctx.scheduler.runAfter(0, internal.localArchive.cleanup, { id });
}

export const cleanup = internalMutation({
  args: { id: v.id("recordings") }, returns: v.null(),
  handler: async (ctx, { id }): Promise<null> => {
    if (!await ctx.db.get(id)) await erase(ctx, id);
    return null;
  },
});

export const remove = internalMutation({
  args: identity, returns: v.null(),
  handler: async (ctx, { owner, creation }) => {
    if (await removed(ctx, owner, creation)) return null;
    const book = await recording(ctx, owner, creation);
    if (book) {
      await ctx.db.delete(book._id);
      await erase(ctx, book._id);
    } else {
      // A cancellation can beat the first upload. Bound empty tombstones too.
      const { row, day } = await daily(ctx);
      const misses = (row?.misses ?? 0) + 1;
      if (misses > 1000) throw new ConvexError("rate_limited");
      if (row) await ctx.db.patch(row._id, { misses });
      else await ctx.db.insert("archiveDays", { day, bytes: 0, parts: 0, misses });
    }
    await ctx.db.insert("removedRecordings", { owner, creation });
    return null;
  },
});
