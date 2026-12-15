import { defineSchema, defineTable } from "convex/server";
import { v } from "convex/values";
import { catalogTables } from "./catalog";
import { creditTables } from "./credits";
import { localArchiveTables } from "./localArchive";

export const cast = v.object({
  roles: v.array(v.object({
    roleId: v.string(), description: v.string(), aliases: v.array(v.string()), voiceId: v.string(),
  })),
  pronunciations: v.array(v.object({ name: v.string(), reading: v.string() })),
  readings: v.optional(v.array(v.object({ roleId: v.string(), name: v.string(), spoken: v.string() }))),
  // The model never writes these. A performance is locked on first acceptance.
  fits: v.optional(v.array(v.object({
    roleId: v.string(),
    preset: v.union(v.literal("original"), v.literal("clearer"), v.literal("lighter"),
      v.literal("springier"), v.literal("grounded")),
  }))),
});
export const state = v.union(
  v.literal("queued"), v.literal("running"), v.literal("ready"),
  v.literal("failed"), v.literal("cancelled"), v.literal("uncertain"), v.literal("deleting"),
);
// Reuse retains a durable content reference even after an earlier private
// order is deleted. A reference does not confer access to its source.
export const origin = v.union(
  v.object({ kind: v.literal("generated") }), v.object({ kind: v.literal("pause") }),
  v.object({
    kind: v.union(v.literal("reuse"), v.literal("slice")),
    part: v.id("parts"), sha256: v.string(), offset: v.number(),
  }),
);
export const take = {
  frames: v.number(), sha256: v.string(), starts: v.array(v.number()),
  cuts: v.array(v.union(v.number(), v.null())), contextual: v.array(v.boolean()),
  hashes: v.array(v.string()),
  speakers: v.optional(v.array(v.array(v.string()))),
  origin: v.optional(origin),
  previousHash: v.optional(v.string()), nextHash: v.optional(v.string()),
};
export default defineSchema({
  ...creditTables, ...catalogTables, ...localArchiveTables,
  books: defineTable({
    owner: v.string(), work: v.string(), language: v.string(), state,
    request: v.string(), token: v.string(), model: v.string(), config: v.string(),
    title: v.optional(v.string()), selection: v.optional(v.string()),
    archiveConsent: v.optional(v.literal("private-archive-v1")),
    audioReview: v.optional(v.literal("astra-v1")),
    landmarks: v.optional(v.array(v.string())), related: v.optional(v.array(v.id("books"))),
    parent: v.optional(v.id("books")), cast: v.optional(cast), narrator: v.optional(v.string()),
    total: v.number(), completed: v.number(), credits: v.number(), used: v.number(),
    speech: v.optional(v.union(v.literal("dispatched"), v.literal("retaking"), v.literal("stopping"))),
    attempt: v.number(), updated: v.number(), error: v.optional(v.string()),
  }).index("by_owner_work", ["owner", "work", "language"])
    .index("by_owner_request", ["owner", "request"])
    .index("by_owner_state", ["owner", "state"]),
  closedRequests: defineTable({ owner: v.string(), request: v.string() })
    .index("by_owner_request", ["owner", "request"]),
  // The private, unperformed script is short-lived. Remove pages as production advances.
  scripts: defineTable({
    book: v.id("books"), first: v.number(), json: v.string(),
  }).index("by_book", ["book", "first"]),
  productionDays: defineTable({ day: v.number(), scenes: v.number() }).index("by_day", ["day"]),
  editionKeys: defineTable({
    book: v.id("books"), scope: v.string(), key: v.string(), owner: v.string(), language: v.string(),
  }).index("by_book", ["book", "scope"]).index("by_key", ["scope", "language", "key", "book"]),
  assets: defineTable({
    file: v.id("_storage"), references: v.number(),
  }),
  parts: defineTable({
    book: v.id("books"), asset: v.id("assets"), first: v.number(), ...take,
    // The reader's own additions stay private and playable after a catalog grant ends.
    license: v.optional(v.id("books")),
    checked: v.optional(v.literal("astra-v1")),
    providerId: v.optional(v.string()), providerCost: v.optional(v.number()),
  }).index("by_book", ["book", "first"]),
});
