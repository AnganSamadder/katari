"use node";

import { ConvexError, v } from "convex/values";
import { internal } from "./_generated/api";
import type { Doc, Id } from "./_generated/dataModel";
import { internalAction } from "./_generated/server";
import { digest, enabled, version, voicesFor } from "./config";
import { directBook, directScene, DirectorError, type Cast } from "./director";
import { renderScene, SynthesisError, wav } from "./synthesis";

function pinnedNarrator(voiceId: string): Cast {
  return {
    roles: [{ roleId: "narrator", description: "Selected storyteller", aliases: [], voiceId }],
    pronunciations: [],
  };
}

// One atomic claim, then at most one paid speech request. Each finished take
// becomes independently playable before another scene is dispatched.
export const perform = internalAction({
  args: { id: v.id("books"), attempt: v.number() }, returns: v.null(),
  handler: async (ctx, ticket): Promise<null> => {
    let file: Id<"_storage"> | undefined;
    let committing = false;
    let dispatched = false;
    try {
      const claim = await ctx.runMutation(internal.jobs.claim, ticket);
      if (!claim) return null;
      const { book, scene, endOfPage } = claim;
      const args = { ...ticket, endOfPage };
      let cast = book.cast;
      let cost = 0;
      let bytes: Uint8Array<ArrayBuffer>;
      let clip: {
        sha256: string; frames: number; starts: number[]; cuts: (number | null)[];
        hashes: string[]; contextual: boolean[]; providerId?: string; providerCost?: number; license?: Id<"books">;
        previousHash?: string; nextHash?: string; speakers?: string[][];
        origin: Doc<"parts">["origin"];
      };
      if (scene.rest && scene.hashes) {
        // The importer preserves standalone scene breaks as EPUB anchors.
        // Keep their place with a half-second pause and no provider request.
        const starts = scene.hashes.map((_, i) => i * 12_000);
        const frames = scene.count * 12_000;
        bytes = wav(new Uint8Array(frames * 2));
        clip = { sha256: "", frames, hashes: scene.hashes, contextual: starts.map(() => false), starts, cuts: starts,
          origin: { kind: "pause" } };
      } else if (scene.source) {
        const { id, from } = scene.source;
        const source = await ctx.runQuery(internal.jobs.source, { ...ticket, part: id });
        const { p } = source;
        const end = from + scene.count;
        const startFrame = p.cuts[from], stopFrame = end === p.hashes.length ? p.frames : p.cuts[end];
        if (startFrame == null || stopFrame == null || stopFrame <= startFrame) throw new ConvexError("stale");
        const slice = <T>(xs: T[]) => xs.slice(from, end);
        clip = {
          sha256: p.sha256, frames: stopFrame - startFrame, hashes: slice(p.hashes), contextual: slice(p.contextual),
          previousHash: p.hashes[from - 1] ?? p.previousHash, nextHash: p.hashes[end] ?? p.nextHash,
          speakers: p.speakers?.slice(from, end),
          license: source.license,
          origin: { kind: "slice", part: p._id, sha256: p.sha256, offset: from },
          starts: slice(p.starts).map((x, i) => i ? x - startFrame : 0),
          cuts: slice(p.cuts).map(x => x === null ? null : x - startFrame),
        };
        // Whole takes are attached in claim. Only safe, partial edits need a new file.
        const blob = await ctx.storage.get(source.file);
        if (!blob || blob.size !== 44 + p.frames * 2) throw new ConvexError("stale");
        const original = new Uint8Array(await blob.arrayBuffer());
        if (await digest(original) !== p.sha256) throw new ConvexError("stale");
        bytes = wav(original.subarray(44 + startFrame * 2, 44 + stopFrame * 2));
      } else {
        const { texts, hashes, audition, next, previous } = scene;
        const voices = voicesFor(book.language);
        if (!enabled() || !texts || !hashes || await version(voices) !== book.config) {
          throw new ConvexError("disabled");
        }
        const config = {
          apiKey: process.env.OPENAI_API_KEY!, model: book.model, language: book.language, voices,
        };
        const check = async () => {
          if (!enabled() || !await ctx.runQuery(internal.jobs.current, ticket)) throw new ConvexError("access_denied");
        };
        if (audition) {
          const prior = book.narrator ? pinnedNarrator(book.narrator) : undefined;
          cast = (await directBook({ ...config, title: audition.title, passages: audition.samples, cast: prior })).cast;
          await check();
        }
        if (!cast) throw new ConvexError("stale");
        const directed = await directScene({
          ...config, passages: texts, cast, previousText: previous, nextText: next,
        });
        cast = directed.cast;
        if (!enabled() || !await ctx.runMutation(internal.jobs.dispatchSpeech, ticket)) {
          throw new ConvexError("access_denied");
        }
        dispatched = true;
        const rendered = await renderScene(
          process.env.ELEVENLABS_API_KEY!, directed.spans, book.language, previous, next,
        );
        const { pcm, frames, timings, characterCost, requestId } = rendered;
        if (timings.length !== scene.count || pcm.length + 44 > 10_000_000) throw new SynthesisError(false);
        bytes = wav(pcm);
        clip = {
          sha256: "", frames, hashes, starts: timings.map((t, i) => i ? t.startFrame : 0),
          origin: { kind: "generated" },
          previousHash: scene.previousHash, nextHash: scene.nextHash,
          speakers: texts.map((_, i) => [...new Set(directed.spans.filter(s => s.passageIndex === i).map(s => s.roleId))]),
          cuts: timings.map(t => t.cutBefore),
          contextual: texts.map((_, i) => directed.spans.some(s => s.passageIndex === i && s.dependsOnContext)),
          providerCost: characterCost ?? undefined, providerId: requestId ?? undefined,
        };
        cost = texts.reduce((sum, text) => sum + [...text].length, 0);
      }
      if (!cast && !scene.rest) throw new ConvexError("stale");
      clip.sha256 = await digest(bytes);
      file = await ctx.storage.store(new Blob([bytes], { type: "audio/wav" }));
      committing = true;
      const stored = await ctx.runMutation(internal.jobs.complete, { ...args, cost, clip, cast, file });
      if (!stored) await ctx.storage.delete(file);
    } catch (error) {
      // Never delete an asset when a commit acknowledgement may have been lost.
      if (file && !committing) await ctx.storage.delete(file);
      const uncertain = error instanceof SynthesisError ? !error.rejected :
        dispatched || (error instanceof DirectorError && error.code === "unknown");
      const code = uncertain ? "unknown_outcome" : error instanceof ConvexError &&
        (error.data === "disabled" || error.data === "access_denied") ? error.data : "unavailable";
      await ctx.runMutation(internal.jobs.fail, { ...ticket, error: code, uncertain });
    }
    return null;
  },
});
