import type { Doc, Id } from "./_generated/dataModel";
import type { MutationCtx, QueryCtx } from "./_generated/server";
import type { Selection } from "./planning";

// Bottom-k sketches over adjacent triples find an edition even when metadata
// differs. These keys only suggest candidates. Full matches still use all 256 bits.
const count = 10;
const published = "catalog";

export function landmarks(passages: Selection["passages"]) {
  const keys = new Set<string>();
  for (let i = 2; i < passages.length; i++) {
    const triple = passages.slice(i - 2, i + 1);
    if (triple.reduce((sum, p) => sum + p.count, 0) < 24) continue;
    keys.add(triple.map(p => p.hash.slice(0, 16)).join(""));
  }
  return [...keys].sort().slice(0, count);
}

export async function related(ctx: QueryCtx, owner: string, language: string, keys: string[]) {
  const hits = new Map<Id<"books">, number>();
  for (const key of new Set(keys.slice(0, count))) {
    for (const scope of [owner, published]) {
      const rows = await ctx.db.query("editionKeys").withIndex("by_key", q =>
        q.eq("scope", scope).eq("language", language).eq("key", key)).order("desc").take(12);
      for (const row of rows) {
        if (row.scope === published && row.owner === owner) continue;
        hits.set(row.book, (hits.get(row.book) ?? 0) + 1);
      }
    }
  }
  return [...hits].filter(([, n]) => n >= 2).sort((a, b) => b[1] - a[1]).slice(0, 8).map(([id]) => id);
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
