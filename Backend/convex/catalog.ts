import { defineTable } from "convex/server";
import { ConvexError, v, type Infer } from "convex/values";
import type { Doc, Id } from "./_generated/dataModel";
import { internalMutation, internalQuery, type MutationCtx, type QueryCtx } from "./_generated/server";
import { catalogTransfersEnabled } from "./config";
import { shareEdition } from "./editions";

const edition = { work: v.string(), language: v.string() };
const proof = { evidence: v.string(), expiresAt: v.number() };
const rights = { access: v.union(v.literal("global"), v.literal("entitled")), ...proof };
const publication = v.object({ jobId: v.id("books"), ...rights });
const offerId = v.id("catalogOffers");
const consent = "reader-stream-v1";
const reader = { jobId: v.id("books"), owner: v.string() };

export const catalogTables = {
  catalogOffers: defineTable({
    ...reader, ...edition, consent: v.string(), updated: v.number(), total: v.number(),
  }).index("by_job", ["jobId"]),
  publications: defineTable({ ...edition, ...publication.fields, offerId: v.optional(offerId) })
    .index("by_job", ["jobId"])
    .index("by_edition_access_expiry", ["work", "language", "access", "expiresAt"]),
  entitlements: defineTable({ ...reader, ...edition, ...proof, publicationId: v.id("publications") })
    .index("by_job_owner", ["jobId", "owner"])
    .index("by_owner_edition_expiry", ["owner", "work", "language", "expiresAt"]),
  narratorVotes: defineTable({ ...edition, owner: v.string(), voiceId: v.string() })
    .index("by_owner_edition", ["owner", "work", "language"]),
  narratorCounts: defineTable({ ...edition, voiceId: v.string(), count: v.number() })
    .index("by_edition_voice", ["work", "language", "voiceId"])
    .index("by_edition_count", ["work", "language", "count"]),
};

const digest = /^[a-f0-9]{64}$/;

function validEdition({ work, language }: { work: string; language: string }) {
  return digest.test(work) && language.length <= 32 && /^[a-zA-Z]{2,3}(-[a-zA-Z0-9]{1,8})*$/.test(language);
}

function finished(job: Doc<"books"> | null): job is Doc<"books"> {
  return !!job && job.state === "ready" && !job.parent && validEdition(job) &&
    Number.isSafeInteger(job.total) && job.total > 0 && job.completed === job.total &&
    digest.test(job.owner);
}

function requireTransfers() {
  if (!catalogTransfersEnabled()) throw new ConvexError("disabled");
}

function acceptingOffers() {
  return catalogTransfersEnabled() && process.env.KATARI_CONTRIBUTIONS_ENABLED === "true";
}

function eligible(job: Doc<"books">) {
  return acceptingOffers() && finished(job) &&
    job.owner !== process.env.KATARI_CATALOG_OWNER && Number.isSafeInteger(job.used) && job.used > 0;
}

function liveOffer(job: Doc<"books"> | null, offer: Doc<"catalogOffers"> | null): job is Doc<"books"> {
  return !!job && !!offer && eligible(job) && offer.consent === consent && job._id === offer.jobId &&
    job.owner === offer.owner && job.work === offer.work && job.language === offer.language &&
    job.updated === offer.updated && job.total === offer.total;
}

function validProof({ evidence, expiresAt }: { evidence: string; expiresAt: number }) {
  return evidence.trim().length > 0 && evidence.length <= 512 &&
    Number.isSafeInteger(expiresAt) && expiresAt > Date.now() && expiresAt <= 8.64e15;
}

function published(ctx: QueryCtx, jobId: Id<"books">) {
  return ctx.db.query("publications").withIndex("by_job", q => q.eq("jobId", jobId)).unique();
}

function offered(ctx: QueryCtx, jobId: Id<"books">) {
  return ctx.db.query("catalogOffers").withIndex("by_job", q => q.eq("jobId", jobId)).unique();
}

function entitlement(ctx: QueryCtx, jobId: Id<"books">, owner: string) {
  return ctx.db.query("entitlements").withIndex("by_job_owner", q =>
    q.eq("jobId", jobId).eq("owner", owner)).unique();
}

async function unpublish(ctx: MutationCtx, grant: Doc<"publications">) {
  await shareEdition(ctx, grant.jobId, false);
  await ctx.db.delete(grant._id);
}

// The caller has checked ownership. A new opt-in after withdrawal gets a fresh ID.
export async function contribute(ctx: MutationCtx, job: Doc<"books">, enabled: boolean) {
  const prior = await offered(ctx, job._id);
  if (!enabled) {
    if (prior) {
      const grant = await published(ctx, job._id);
      if (grant?.offerId === prior._id) await unpublish(ctx, grant);
      await ctx.db.delete(prior._id);
    }
    return;
  }
  if (!acceptingOffers()) throw new ConvexError("disabled");
  if (!eligible(job) || (prior && !liveOffer(job, prior))) throw new ConvexError("access_denied");
  if (!prior) {
    const { _id: jobId, owner, work, language, updated, total } = job;
    await ctx.db.insert("catalogOffers", { jobId, owner, work, language, updated, total, consent });
  }
}

export async function contributionState(
  ctx: QueryCtx, job: Doc<"books">,
): Promise<"eligible" | "pending" | "published" | null> {
  const offer = await offered(ctx, job._id);
  if (!offer) return eligible(job) ? "eligible" : null;
  // Keep the withdrawal control available even while contributions are disabled.
  const grant = await published(ctx, job._id);
  return grant?.offerId === offer._id && await liveGrant(ctx, grant) ? "published" : "pending";
}

const cursor = v.union(v.null(), v.string());

export const submissions = internalQuery({
  args: { cursor },
  returns: v.object({ offers: v.array(v.object({ offerId, jobId: v.id("books"), ...edition })), next: cursor }),
  handler: async (ctx, { cursor }) => {
    if (!acceptingOffers()) throw new ConvexError("disabled");
    const page = await ctx.db.query("catalogOffers").paginate({ cursor, numItems: 32 });
    const offers = [];
    for (const offer of page.page) {
      const { _id: offerId, jobId, work, language } = offer;
      if (liveOffer(await ctx.db.get(jobId), offer)) offers.push({ offerId, jobId, work, language });
    }
    return { offers, next: page.isDone ? null : page.continueCursor };
  },
});

// A private cast can include other chapters. Share only the role IDs and voices
// heard in the offered recording, with no aliases, notes or pronunciation list.
export function catalogRoles(book: Doc<"books">, parts: Doc<"parts">[]) {
  const used = new Set(parts.flatMap(part => part.speakers?.flat() ?? []));
  return (book.cast?.roles ?? []).filter(role => role.roleId === "narrator" || used.has(role.roleId))
    .map(({ roleId, voiceId }) => ({ roleId, voiceId }));
}

export const inspect = internalQuery({
  args: { offerId, cursor },
  returns: v.object({
    parts: v.array(v.object({ first: v.number(), hashes: v.array(v.string()), sha256: v.string() })), next: cursor,
    roles: v.array(v.object({ roleId: v.string(), voiceId: v.string() })),
  }),
  handler: async (ctx, { offerId, cursor }) => {
    const offer = await ctx.db.get(offerId);
    const book = offer && await ctx.db.get(offer.jobId);
    if (!offer || !liveOffer(book, offer)) throw new ConvexError("access_denied");
    const page = await ctx.db.query("parts").withIndex("by_book", q => q.eq("book", offer.jobId))
      .paginate({ cursor, numItems: 16 });
    const parts = page.page.map(({ first, hashes, sha256 }) => ({ first, hashes, sha256 }));
    return { parts, roles: catalogRoles(book, page.page), next: page.isDone ? null : page.continueCursor };
  },
});

// Both paths require operator evidence covering review, worldwide streaming
// and safe edits. A reader's consent alone cannot establish these rights.
async function publish(ctx: MutationCtx, job: Doc<"books">, entry: Infer<typeof publication> & {
  offerId?: Id<"catalogOffers">;
}) {
  if (!validProof(entry)) throw new ConvexError("invalid_publication");
  const current = await published(ctx, entry.jobId);
  if (!current) {
    await ctx.db.insert("publications", { ...entry, work: job.work, language: job.language });
  } else if (current.offerId !== entry.offerId || current.access !== entry.access ||
      current.evidence !== entry.evidence || current.expiresAt !== entry.expiresAt ||
      current.work !== job.work || current.language !== job.language) {
    throw new ConvexError("withdraw_before_replacing");
  }
  await shareEdition(ctx, job._id, true);
}

export const grant = internalMutation({
  args: { editions: v.array(publication) },
  returns: v.null(),
  handler: async (ctx, { editions }) => {
    requireTransfers();
    if (editions.length > 50) throw new ConvexError("batch_too_large");
    for (const entry of editions) {
      const job = await ctx.db.get(entry.jobId);
      if (!finished(job) || job.owner !== process.env.KATARI_CATALOG_OWNER) throw new ConvexError("invalid_publication");
      await publish(ctx, job, entry);
    }
    return null;
  },
});

export const approve = internalMutation({
  args: { editions: v.array(v.object({ offerId, ...rights })) },
  returns: v.null(),
  handler: async (ctx, { editions }) => {
    requireTransfers();
    if (editions.length > 50) throw new ConvexError("batch_too_large");
    for (const entry of editions) {
      const offer = await ctx.db.get(entry.offerId);
      const job = offer && await ctx.db.get(offer.jobId);
      if (!liveOffer(job, offer)) throw new ConvexError("invalid_publication");
      await publish(ctx, job, { ...entry, jobId: job._id });
    }
    return null;
  },
});

export const withdraw = internalMutation({
  args: { jobIds: v.array(v.id("books")) },
  returns: v.null(),
  handler: async (ctx, { jobIds }) => {
    if (jobIds.length > 50) throw new ConvexError("batch_too_large");
    for (const jobId of jobIds) {
      const current = await published(ctx, jobId);
      if (current) await unpublish(ctx, current);
      const offer = await offered(ctx, jobId);
      if (offer) await ctx.db.delete(offer._id);
    }
    return null;
  },
});

export const entitle = internalMutation({
  args: { ...reader, ...proof },
  returns: v.null(),
  handler: async (ctx, entry) => {
    requireTransfers();
    const current = await published(ctx, entry.jobId);
    if (current?.access !== "entitled" || !await liveGrant(ctx, current) || !digest.test(entry.owner) ||
        !validProof(entry) || entry.expiresAt > current.expiresAt) {
      throw new ConvexError("invalid_entitlement");
    }
    const existing = await entitlement(ctx, entry.jobId, entry.owner);
    // A new grant for the same recording must never revive old purchases.
    const row = { ...entry, publicationId: current._id, work: current.work, language: current.language };
    if (existing) await ctx.db.replace(existing._id, row);
    else await ctx.db.insert("entitlements", row);
    return null;
  },
});

export const revoke = internalMutation({
  args: reader,
  returns: v.null(),
  handler: async (ctx, { jobId, owner }) => {
    const existing = await entitlement(ctx, jobId, owner);
    if (existing) await ctx.db.delete(existing._id);
    return null;
  },
});

async function liveGrant(ctx: QueryCtx, grant: Doc<"publications">) {
  if (!catalogTransfersEnabled() || !validProof(grant)) return false;
  const job = await ctx.db.get(grant.jobId);
  if (!finished(job) || job.work !== grant.work || job.language !== grant.language) return false;
  if (grant.offerId) return liveOffer(job, await ctx.db.get(grant.offerId));
  return job.owner === process.env.KATARI_CATALOG_OWNER;
}

async function allowed(ctx: QueryCtx, owner: string, grant: Doc<"publications">) {
  if (!digest.test(owner) || !await liveGrant(ctx, grant)) return false;
  if (grant.access === "global") return true;
  const ticket = await entitlement(ctx, grant.jobId, owner);
  return ticket?.publicationId === grant._id && validProof(ticket);
}

export async function authorizeCatalog(ctx: QueryCtx, owner: string, jobId: Id<"books">): Promise<boolean> {
  const current = await published(ctx, jobId);
  return !!current && allowed(ctx, owner, current);
}

// Page each index separately. Withdrawn tickets and other editions of the
// same title can precede a valid grant, particularly for individual chapters.
export const candidates = internalQuery({
  args: { owner: v.string(), ...edition, access: rights.access, cursor },
  returns: v.object({ ids: v.array(v.id("books")), next: cursor }),
  handler: async (ctx, { owner, work, language, access, cursor }) => {
    if (!catalogTransfersEnabled()) return { ids: [], next: null };
    const options = { cursor, numItems: 32 };
    const ids: Id<"books">[] = [];
    if (access === "global") {
      const page = await ctx.db.query("publications").withIndex("by_edition_access_expiry", q =>
        q.eq("work", work).eq("language", language).eq("access", "global").gt("expiresAt", Date.now()))
        .order("desc").paginate(options);
      for (const grant of page.page) if (await allowed(ctx, owner, grant)) ids.push(grant.jobId);
      return { ids, next: page.isDone ? null : page.continueCursor };
    }
    const page = await ctx.db.query("entitlements").withIndex("by_owner_edition_expiry", q =>
      q.eq("owner", owner).eq("work", work).eq("language", language).gt("expiresAt", Date.now()))
      .order("desc").paginate(options);
    for (const ticket of page.page) {
      const grant = await ctx.db.get(ticket.publicationId);
      if (grant?.jobId === ticket.jobId && grant.work === work && grant.language === language &&
          await allowed(ctx, owner, grant)) ids.push(grant.jobId);
    }
    return { ids, next: page.isDone ? null : page.continueCursor };
  },
});

async function adjust(ctx: MutationCtx, work: string, language: string, voiceId: string, delta: 1 | -1) {
  const current = await ctx.db.query("narratorCounts").withIndex("by_edition_voice", q =>
    q.eq("work", work).eq("language", language).eq("voiceId", voiceId)).unique();
  if (current) {
    const count = current.count + delta;
    if (count === 0) await ctx.db.delete(current._id);
    else await ctx.db.patch(current._id, { count });
  } else if (delta === 1) {
    await ctx.db.insert("narratorCounts", { work, language, voiceId, count: 1 });
  }
}

async function retract(ctx: MutationCtx, row: Doc<"narratorVotes">) {
  await adjust(ctx, row.work, row.language, row.voiceId, -1);
  await ctx.db.delete(row._id);
}

// Caller verifies the narrator is licensed and used in this reader's finished recording.
export async function vote(ctx: MutationCtx, owner: string, work: string, language: string, voiceId: string | null) {
  if (!digest.test(owner) || !validEdition({ work, language }) ||
      (voiceId !== null && !/^[a-zA-Z0-9_-]{1,80}$/.test(voiceId))) throw new ConvexError("invalid_vote");
  const prior = await ctx.db.query("narratorVotes").withIndex("by_owner_edition", q =>
    q.eq("owner", owner).eq("work", work).eq("language", language)).unique();
  if (prior?.voiceId === voiceId) return;
  if (prior) await retract(ctx, prior);
  if (voiceId !== null) {
    await adjust(ctx, work, language, voiceId, 1);
    await ctx.db.insert("narratorVotes", { owner, work, language, voiceId });
  }
}

export async function removeVotes(ctx: MutationCtx, owner: string): Promise<boolean> {
  const rows = await ctx.db.query("narratorVotes").withIndex("by_owner_edition", q =>
    q.eq("owner", owner)).take(50);
  for (const row of rows) await retract(ctx, row);
  return rows.length === 50;
}

export async function popularVoice(ctx: QueryCtx, work: string, language: string): Promise<string | null> {
  const top = await ctx.db.query("narratorCounts").withIndex("by_edition_count", q =>
    q.eq("work", work).eq("language", language).gte("count", 3)).order("desc").first();
  return top?.voiceId ?? null;
}
