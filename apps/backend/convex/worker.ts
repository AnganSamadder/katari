"use node";

import { ConvexError, v } from "convex/values";
import { internal } from "./_generated/api";
import type { Doc, Id } from "./_generated/dataModel";
import { internalAction } from "./_generated/server";
import { audioReview, digest, enabled, providerTimeoutMs, version, voicesFor } from "./config";
import { directBook, directScene, DirectorError, recordedReadings, type Cast, type VoiceFit } from "./director";
import { dialogueRequest, renderScene, SynthesisError, wav } from "./synthesis";
import { AudioQualityError, auditionScene, fitVoices } from "../listening";
import { speakerMap, type Example } from "../continuity";
import { planReadings } from "../pronunciation";

function pinnedNarrator(voiceId: string): Cast {
  return {
    roles: [{ roleId: "narrator", description: "Selected storyteller", aliases: [], voiceId }],
    pronunciations: [],
  };
}

// One claim per scene. A reader who agreed to audio review can receive one
// replacement performance within the same price. Never publish a failed take.
export const perform = internalAction({
  args: { id: v.id("books"), attempt: v.number() }, returns: v.null(),
  handler: async (ctx, ticket): Promise<null> => {
    // Convex Node actions have ten minutes. Leave time to settle the job
    // and budget each group of parallel listeners as a single timeout.
    const deadline = Date.now() + 10 * 60_000 - 30_000;
    const requireTime = (stages: number) => {
      if (Date.now() + stages * providerTimeoutMs > deadline) throw new AudioQualityError();
    };
    let file: Id<"_storage"> | undefined;
    let committing = false;
    let dispatched = false;
    let heard: string | undefined;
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
        if (!enabled() || !texts || !hashes || await version(voices) !== book.config || book.audioReview !== audioReview()) {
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
          ...config, passages: texts, cast: { roles: cast.roles, pronunciations: cast.pronunciations },
          previousText: previous, nextText: next,
        });
        const priorReadings = book.cast && (book.audioReview || book.cast.readings)
          ? recordedReadings(book.cast) : undefined;
        cast = directed.cast;
        if (priorReadings) cast.readings = priorReadings;
        const readings = book.audioReview || priorReadings ? planReadings(directed.spans, cast) : undefined;
        const turns = readings?.script() ?? directed.spans;
        if (readings) {
          // Check every carried pronunciation with its cues before dispatch.
          try { dialogueRequest(turns, book.language, previous, next, true); }
          catch { throw new AudioQualityError(); }
        }
        const active = [...new Set(directed.spans.map(s => s.roleId))];
        let examples: Example[] = [];
        if (book.audioReview && book.completed) {
          const ref = await ctx.runQuery(internal.jobs.reference, { ...ticket, roles: active });
          if (ref) {
            const blob = await ctx.storage.get(ref.file);
            if (!blob || blob.size !== 44 + ref.frames * 2) throw new ConvexError("stale");
            const sample = new Uint8Array(await blob.arrayBuffer());
            if (await digest(sample) !== ref.sha256) throw new ConvexError("stale");
            examples = ref.ranges.map(({ roleId, start, end }) =>
              ({ roleId, pcm: sample.slice(44 + start * 2, 44 + end * 2) }));
          }
        }
        if (book.audioReview) requireTime(2);
        if (!enabled() || !await ctx.runMutation(internal.jobs.dispatchSpeech, ticket)) {
          throw new ConvexError("access_denied");
        }
        dispatched = true;
        const raw = await renderScene(
          process.env.ELEVENLABS_API_KEY!, turns, book.language, previous, next,
        );
        const fits = book.cast?.fits ?? book.cast?.roles.map(({ roleId }) => ({ roleId, preset: "original" as const })) ?? [];
        const fresh = active.filter(id => !fits.some(f => f.roleId === id));
        let rendered = raw;
        let starts: number[] | undefined;
        let changes: VoiceFit[] = [];
        if (book.audioReview) {
          const checked = await auditionScene({
            language: book.language, spans: turns, texts, previous, next, examples, cast: { ...cast, fits }, readings,
          }, raw, {
            apiKey: config.apiKey,
            openRoles: fresh.filter(id => id !== "narrator"),
            beforePanel: async () => {
              requireTime(1);
              if (book.audioReview !== audioReview()) throw new ConvexError("disabled");
              await check();
            },
            retake: async turns => {
              requireTime(2);
              if (!await ctx.runMutation(internal.jobs.dispatchRetake, ticket)) throw new ConvexError("access_denied");
              return renderScene(process.env.ELEVENLABS_API_KEY!, turns, book.language, previous, next);
            },
          });
          await check();
          rendered = checked.audio;
          starts = checked.starts;
          if (checked.readings) cast.readings = checked.readings;
          heard = await digest(wav(rendered.pcm));
          changes = checked.changes;
        } else if (book.cast?.fits) {
          rendered = fitVoices(raw, turns, fits);
        }
        // Lock each role the first time the reader hears it, including new
        // characters introduced while listening is temporarily disabled.
        if (!book.audioReview && readings) cast.readings = readings.accept([]);
        if (book.audioReview || book.cast?.fits) {
          cast.fits = [...fits, ...fresh.map(roleId =>
            changes.find(c => c.roleId === roleId) ?? { roleId, preset: "original" as const })];
        }
        const { pcm, frames, timings, characterCost, requestId } = rendered;
        if (timings.length !== scene.count || pcm.length + 44 > 10_000_000) throw new SynthesisError(false);
        bytes = wav(pcm);
        clip = {
          sha256: "", frames, hashes, starts: starts ?? timings.map((t, i) => i ? t.startFrame : 0),
          origin: { kind: "generated" },
          previousHash: scene.previousHash, nextHash: scene.nextHash,
          speakers: speakerMap(directed.spans, scene.count),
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
      const stored = await ctx.runMutation(internal.jobs.complete, { ...args, cost, clip, cast, file, heard });
      if (!stored) await ctx.storage.delete(file);
    } catch (error) {
      // Never delete an asset when a commit acknowledgement may have been lost.
      if (file && !committing) await ctx.storage.delete(file);
      if (error instanceof AudioQualityError || (dispatched && error instanceof ConvexError &&
          (error.data === "access_denied" || error.data === "disabled"))) {
        await ctx.runMutation(internal.jobs.fail, { ...ticket, uncertain: false,
          error: error instanceof AudioQualityError ? "quality_hold" : error.data });
        return null;
      }
      const uncertain = error instanceof SynthesisError ? !error.rejected :
        dispatched || (error instanceof DirectorError && error.code === "unknown");
      const code = uncertain ? "unknown_outcome" : error instanceof ConvexError &&
        (error.data === "disabled" || error.data === "access_denied") ? error.data : "unavailable";
      await ctx.runMutation(internal.jobs.fail, { ...ticket, error: code, uncertain });
    }
    return null;
  },
});
