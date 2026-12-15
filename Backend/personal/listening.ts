import { unlink } from "node:fs/promises";
import { join } from "node:path";
import { z } from "zod";
import { voiceFit } from "../convex/director";
import { examples, speakerMap } from "../continuity";
import { AudioQualityError, auditionScene, type Audio, type ScenePerformance } from "../listening";
import { characterCount, dialogueRequest, voiceSegments, wav } from "../convex/synthesis";
import { LocalError, sha } from "./book";
import { check } from "./series";
import { clip, privateDirectory, readAudio, save } from "./storage";

// A paid, unverified take is neither reusable nor eligible for backup. Persist
// its exact input fingerprint, PCM and timing, never its words or a credential.
const pendingAudio = z.strictObject({
  sha256: clip.shape.sha256,
  frames: clip.shape.frames,
  segments: voiceSegments,
  timings: z
    .array(
      z.strictObject({
        passage: z.int().nonnegative(),
        startFrame: z.int().nonnegative(),
        endFrame: z.int().positive(),
        cutBefore: z.int().nonnegative().nullable(),
      }),
    )
    .min(1)
    .max(32),
});
export const held = z.strictObject({
  key: clip.shape.sha256,
  version: z.literal(2).optional(),
  signature: clip.shape.sha256,
  first: pendingAudio,
  examples: z
    .array(
      z
        .strictObject({
          roleId: voiceFit.shape.roleId,
          sha256: clip.shape.sha256,
          frames: clip.shape.frames,
          start: z.int().nonnegative(),
          end: z.int().positive(),
        })
        .refine((r) => r.end <= r.frames && r.end - r.start >= 19_200 && r.end - r.start <= 120_000),
    )
    .max(2),
  retakeDispatched: z.literal(true).optional(),
  second: pendingAudio.optional(),
  correction: z.strictObject({
    choices: z.array(z.int().min(1).max(24)).max(24),
    signature: clip.shape.sha256,
  }).optional(),
});

type Hold = z.infer<typeof held>;
// Staging files live apart from accepted audio, even when the bytes match.
export async function clearHeld(directory: string, held?: Hold) {
  if (!held) return;
  const folder = join(directory, "listening");
  await privateDirectory(folder);
  for (const sha256 of new Set([held.first.sha256, held.second?.sha256])) {
    if (sha256)
      await unlink(join(folder, sha256 + ".wav")).catch((error) => {
        if (error.code !== "ENOENT") throw new LocalError("Check access to the private listening folder.");
      });
  }
}

type Stage = {
  directory: string;
  key: string;
  prior?: Hold;
  laterCost: (choices: number[]) => number;
  commit: (entry: Hold) => Promise<void>;
  record: (turns: ScenePerformance["spans"]) => Promise<Audio>;
};

export type ListeningApproval = { apiKey: string; retakeCharacters: number };
export function reviewSession({ apiKey, retakeCharacters }: ListeningApproval) {
  check(
    apiKey.trim() && Number.isSafeInteger(retakeCharacters) && retakeCharacters >= 0 && retakeCharacters <= 750000,
    "Check the Astra API key and retake allowance before recording.",
  );
  let remaining = retakeCharacters;
  function reserve(need: number) {
    if (need > remaining)
      throw new LocalError(
        "Retake exceeds this run’s allowance, including later pronunciations. The first take is held privately. Check usage and reconcile before retrying.",
      );
    remaining -= need;
  }
  const memory = new Map<string, Hold["examples"][number]>();

  return async (scene: ScenePerformance & { performance?: string[] }, openRoles: string[], stage: Stage) => {
    const { key, prior } = stage;
    const directory = join(stage.directory, "listening");
    await privateDirectory(directory);
    const { spans, language, previous, next } = scene;
    const roles = [...new Set(spans.map((s) => s.roleId))];
    // A retry cannot silently drop the blind identification task. Keep just
    // the original references' fingerprints and ranges, never a second copy.
    const refs =
      prior?.examples ??
      roles
        .flatMap((id) => memory.get(id) ?? [])
        .sort((a, b) => Number(a.roleId === "narrator") - Number(b.roleId === "narrator"))
        .slice(0, 2);
    const originalInputs = [
      key,
      dialogueRequest(spans, language, previous, next),
      spans.map((s) => s.roleId),
      scene.cast.fits,
      scene.performance,
      refs.map((r) => [r.roleId, r.sha256, r.frames, r.start, r.end]),
    ];
    const signature = sha(JSON.stringify([
      ...originalInputs,
      ...(scene.readings?.options.length ? [scene.readings.options] : []),
      ...(scene.readings?.watchlist.length ? [scene.readings.watchlist] : []),
    ]));
    // Earlier standalone holds could only retry the printed words. Prove
    // the original script, roles, mix and references before upgrading.
    const legacy = prior && !prior.version && !scene.score && !prior.correction && prior.signature !== signature &&
      prior.signature === sha(JSON.stringify(originalInputs));
    const preserve = async ({ pcm, frames, segments, timings }: Audio) => {
      const bytes = wav(pcm),
        sha256 = sha(bytes);
      const entry = pendingAudio.parse({ sha256, frames, segments, timings });
      await save(join(directory, sha256 + ".wav"), bytes);
      return entry;
    };
    const recover = async (entry: Hold["first"]): Promise<Audio> => {
      const bytes = await readAudio(directory, entry);
      return { ...entry, pcm: new Uint8Array(bytes.subarray(44)), requestId: null, characterCost: null };
    };
    check(
      !prior || (prior.key === key && (prior.signature === signature || legacy)),
      "Return to the exact held edition and cast or reconcile the held recording.",
    );
    const samples = await Promise.all(
      refs.map(async (ref) => {
        const bytes = await readAudio(stage.directory, ref);
        return { roleId: ref.roleId, pcm: new Uint8Array(bytes.subarray(44 + 2 * ref.start, 44 + 2 * ref.end)) };
      }),
    );
    const original = prior ? await recover(prior.first) : await stage.record(spans);
    const entry: Hold = prior ? { ...prior, version: 2, signature } :
      { key, version: 2, signature, first: await preserve(original), examples: refs };
    if (legacy && entry.second && scene.readings?.options.length)
      entry.correction = { choices: [], signature: sha(JSON.stringify([signature, entry.second.sha256, []])) };
    // Bind the exact choice set, including an unchanged delivery retake,
    // to its second recording. A truncated receipt cannot lock the wrong form.
    if (entry.second && scene.readings?.options.length)
      check(entry.correction, "Missing pronunciation comparison receipt.");
    if (entry.correction) {
      const { choices } = entry.correction;
      check(entry.second && entry.retakeDispatched && scene.readings?.options.length &&
        choices.every(i => !!scene.readings?.options[i - 1]) &&
        entry.correction.signature === sha(JSON.stringify([signature, entry.second.sha256, choices])),
        "Return to the matching pronunciation comparison before resuming.");
    }
    await stage.commit(entry);
    if (entry.correction?.choices.length) reserve(stage.laterCost(entry.correction.choices));
    const result = await auditionScene({ ...scene, examples: samples }, original, {
      apiKey,
      openRoles,
      comparison: entry.second && (await recover(entry.second)),
      comparisonChoices: entry.correction?.choices.length ? entry.correction.choices : undefined,
      retake: async (turns, choices = []) => {
        const body = dialogueRequest(turns, language, previous, next, true);
        const need =
          characterCount(body) + [...(body.previous_text ?? "")].length + [...(body.future_text ?? "")].length;
        if (entry.retakeDispatched || entry.second) throw new AudioQualityError();
        reserve(need + stage.laterCost(choices));
        // CHECKED can re-examine a saved take, but a lost response is never
        // permission to send a second retake for that same original.
        entry.retakeDispatched = true;
        await stage.commit(entry);
        const candidate = await stage.record(turns);
        entry.second = await preserve(candidate);
        if (scene.readings?.options.length) entry.correction = {
          choices, signature: sha(JSON.stringify([signature, entry.second.sha256, choices])),
        };
        await stage.commit(entry);
        return candidate;
      },
    });
    const { pcm, timings, frames } = result.audio;
    const part = { speakers: speakerMap(spans, timings.length), cuts: timings.map((t) => t.cutBefore), frames };
    const ranges = examples(part, roles);
    if (ranges.length) {
      const sha256 = sha(wav(pcm));
      for (const r of ranges) memory.set(r.roleId, { ...r, sha256, frames });
    }
    return result;
  };
}
