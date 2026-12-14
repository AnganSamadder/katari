import type { Doc, Id } from "./_generated/dataModel";
import { v, type Infer } from "convex/values";
import { internal } from "./_generated/api";
import { catalogTransfersEnabled } from "./config";
import type { ActionCtx, MutationCtx, QueryCtx } from "./_generated/server";

// Bottom-k sketches over adjacent triples find an edition even when metadata
// differs. These keys only suggest candidates. Full matches still use all 256 bits.
const count = 10;
const published = "catalog";

export function landmarks(passages: { hash: string; count?: number }[]) {
  const keys = new Set<string>();
  for (let i = 2; i < passages.length; i++) {
    const triple = passages.slice(i - 2, i + 1);
    // Partial orders retain only hashes. Candidate alignment still checks the matched length.
    if (triple.every(p => p.count !== undefined) && triple.reduce((sum, p) => sum + p.count!, 0) < 24) continue;
    keys.add(triple.map(p => p.hash.slice(0, 16)).join(""));
  }
  return [...keys].sort().slice(0, count);
}

export const cursor = v.union(v.null(), v.object({ key: v.number(), after: v.id("books") }));
type Page = { hits: Id<"books">[]; next: Infer<typeof cursor> };

// Walk small buckets in one transaction. A popular book can have more editions
// than one query can read, including many for which the reader has no grant.
export async function matches(ctx: QueryCtx, args: {
  owner: string; language: string; keys: string[]; cursor: Infer<typeof cursor>
}, authorized: (id: Id<"books">) => Promise<boolean>): Promise<Page> {
  const { owner, language, cursor } = args;
  const scopes = catalogTransfersEnabled() ? [owner, published] : [owner];
  const keys = [...new Set(args.keys.slice(0, count))].flatMap(key => scopes.map(scope => ({ key, scope })));
  const hits: Id<"books">[] = [];
  const allowed = new Map<Id<"books">, boolean>();
  let remaining = 96;
  for (let i = cursor?.key ?? 0; i < keys.length; i++) {
    const { key, scope } = keys[i];
    const after = cursor?.key === i ? cursor.after : undefined;
    const rows = await ctx.db.query("editionKeys").withIndex("by_key", q => {
      const index = q.eq("scope", scope).eq("language", language).eq("key", key);
      return after ? index.gt("book", after) : index;
    }).take(remaining);
    for (const row of rows) {
      if (scope === published) {
        if (row.owner === owner) continue;
        if (!allowed.has(row.book)) allowed.set(row.book, await authorized(row.book));
        if (!allowed.get(row.book)) continue;
      }
      hits.push(row.book);
    }
    remaining -= rows.length;
    if (!remaining) return { hits, next: { key: i, after: rows.at(-1)!.book } };
  }
  return { hits, next: null };
}

export async function related(ctx: ActionCtx, owner: string, language: string, keys: string[]) {
  const hits = new Map<Id<"books">, number>();
  let next: Infer<typeof cursor> = null;
  do {
    const page: Page = await ctx.runQuery(internal.jobs.matches, { owner, language, keys, cursor: next });
    for (const id of page.hits) hits.set(id, (hits.get(id) ?? 0) + 1);
    next = page.next;
  } while (next);
  return [...hits].filter(([, n]) => n >= 2).sort((a, b) => b[1] - a[1]).map(([id]) => id);
}

export async function indexEdition(ctx: MutationCtx, book: Doc<"books">, scope = book.owner) {
  for (const key of book.landmarks ?? []) {
    await ctx.db.insert("editionKeys", { book: book._id, scope, key, owner: book.owner, language: book.language });
  }
}

export async function forgetEdition(ctx: MutationCtx, id: Id<"books">) {
  const rows = await ctx.db.query("editionKeys").withIndex("by_book", q => q.eq("book", id)).take(count * 2);
  for (const row of rows) await ctx.db.delete(row._id);
}

export async function shareEdition(ctx: MutationCtx, id: Id<"books">, share: boolean) {
  const rows = await ctx.db.query("editionKeys").withIndex("by_book", q =>
    q.eq("book", id).eq("scope", published)).take(count);
  if (!share) {
    for (const row of rows) await ctx.db.delete(row._id);
  } else if (!rows.length) {
    const book = await ctx.db.get(id);
    if (book) await indexEdition(ctx, book, published);
  }
}
