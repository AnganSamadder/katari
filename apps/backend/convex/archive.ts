import { ConvexError, v } from "convex/values";
import type { Doc } from "./_generated/dataModel";
import { internalMutation, internalQuery } from "./_generated/server";
import { digest } from "./config";
import { assignment, cursor, localSource } from "./localArchive";
import { origin, state } from "./schema";

// Operator tools only. No reader route calls these functions. Existing managed
// orders and local backups are the archive, with one lifecycle for each file.
const source = v.union(v.literal("managed"), localSource);
const recordingId = v.union(v.id("books"), v.id("recordings"));
const partId = v.union(v.id("parts"), v.id("recordingParts"));
const summary = v.object({
  id: recordingId, source, owner: v.string(), title: v.union(v.string(), v.null()),
  work: v.string(), language: v.string(), model: v.string(), state: v.union(state, v.literal("partial")),
  created: v.number(), updated: v.number(), saved: v.number(), count: v.number(),
  unit: v.union(v.literal("clips"), v.literal("passages")),
  edition: v.optional(v.string()), selection: v.optional(v.string()),
});

function describe(b: Doc<"books"> | Doc<"recordings">) {
  const common = {
    id: b._id, owner: b.owner, title: b.title ?? null, work: b.work,
    language: b.language, model: b.model, created: b._creationTime, updated: b.updated,
  };
  if ("source" in b) return {
    ...common, source: b.source, saved: b.saved, count: b.count, unit: "clips" as const, edition: b.edition,
    state: b.saved === b.count ? "ready" as const : "partial" as const,
  };
  return {
    ...common, source: "managed" as const, saved: b.completed, count: b.total, unit: "passages" as const,
    state: b.state, selection: b.selection,
  };
}

export const list = internalQuery({
  args: { source, cursor: v.optional(cursor) },
  returns: v.object({ items: v.array(summary), next: cursor }),
  handler: async (ctx, { source, cursor }) => {
    const options = { cursor: cursor ?? null, numItems: 32 };
    const page = source === "managed"
      ? await ctx.db.query("books").order("desc").paginate(options)
      : await ctx.db.query("recordings").withIndex("by_source", q => q.eq("source", source)).order("desc").paginate(options);
    const items = page.page.filter(b => !("state" in b) || b.state !== "deleting").map(describe);
    return { items, next: page.isDone ? null : page.continueCursor };
  },
});

const part = v.object({
  index: v.optional(v.number()),
  id: partId, file: v.id("_storage"), sha256: v.string(), first: v.number(), scalarOffset: v.number(),
  hashes: v.array(v.string()), starts: v.array(v.number()), duration: v.number(),
  voices: v.array(assignment), speakers: v.optional(v.array(v.array(v.string()))),
  origin: v.optional(origin), licensed: v.boolean(),
});

// Positions use EPUB passage indices for local recordings, selection-relative
// indices for managed jobs. Times are in seconds regardless of the file format.
export const inspect = internalQuery({
  args: { id: recordingId, cursor: v.optional(cursor) },
  returns: v.object({ recording: summary, parts: v.array(part), next: cursor }),
  handler: async (ctx, { id, cursor }) => {
    const b = await ctx.db.get(id);
    if (!b || ("state" in b && b.state === "deleting")) throw new ConvexError("access_denied");
    const options = { cursor: cursor ?? null, numItems: 16 };
    if ("source" in b) {
      const page = await ctx.db.query("recordingParts").withIndex("by_recording_index", q =>
        q.eq("recording", b._id)).paginate(options);
      const parts = page.page.map(({ _id: id, index, file, sha256, first, scalarOffset, hashes, starts, duration, voices }) =>
        ({ id, index, file, sha256, first, scalarOffset, hashes, starts, duration, voices, licensed: false }));
      return { recording: describe(b), parts, next: page.isDone ? null : page.continueCursor };
    }
    const page = await ctx.db.query("parts").withIndex("by_book", q => q.eq("book", b._id)).paginate(options);
    const voices = (b.cast?.roles ?? []).map(({ roleId, voiceId }) => ({ roleId, voiceId }));
    const parts = await Promise.all(page.page.map(async p => {
      const asset = await ctx.db.get(p.asset);
      if (!asset) throw new ConvexError("not_ready");
      return {
        id: p._id, file: asset.file, sha256: p.sha256, first: p.first, scalarOffset: 0, hashes: p.hashes,
        starts: p.starts.map(n => n / 24_000), duration: p.frames / 24_000,
        voices, speakers: p.speakers, origin: p.origin, licensed: !!p.license,
      };
    }));
    return { recording: describe(b), parts, next: page.isDone ? null : page.continueCursor };
  },
});

// Convex supports reading the blob in a mutation. Check that the parent still
// exists in the same transaction. Never mint a reusable URL or accept a file ID.
export const read = internalMutation({
  args: { id: partId }, returns: v.bytes(),
  handler: async (ctx, { id }) => {
    const p = await ctx.db.get(id);
    if (!p) throw new ConvexError("access_denied");
    let file;
    if ("book" in p) {
      const book = await ctx.db.get(p.book);
      if (!book || book.state === "deleting") throw new ConvexError("access_denied");
      file = (await ctx.db.get(p.asset))?.file;
    } else {
      if (!await ctx.db.get(p.recording)) throw new ConvexError("access_denied");
      file = p.file;
    }
    const data = file && await ctx.storage.get(file);
    if (!data) throw new ConvexError("not_ready");
    const bytes = await data.arrayBuffer();
    if (await digest(new Uint8Array(bytes)) !== p.sha256) throw new ConvexError("not_ready");
    return bytes;
  },
});
