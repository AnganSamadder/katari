import { unlink } from "node:fs/promises";
import { join } from "node:path";
import { z } from "zod";
import { examples, speakerMap, type Example } from "../continuity";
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
  signature: clip.shape.sha256,
  first: pendingAudio,
  second: pendingAudio.optional(),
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
  const memory = new Map<string, Example>();

  return async (scene: ScenePerformance & { performance?: string[] }, openRoles: string[], stage: Stage) => {
    const { key, prior } = stage;
    const directory = join(stage.directory, "listening");
    await privateDirectory(directory);
    const { spans, language, previous, next } = scene;
    const signature = sha(
      JSON.stringify([
        key,
        dialogueRequest(spans, language, previous, next),
        spans.map((s) => s.roleId),
        scene.cast.fits,
        scene.performance,
      ]),
    );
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
      !prior || (prior.key === key && prior.signature === signature),
      "Return to the exact held edition and cast or reconcile the held recording.",
    );
    const original = prior ? await recover(prior.first) : await stage.record(spans);
    const entry: Hold = prior ?? { key, signature, first: await preserve(original) };
    await stage.commit(entry);
    const roles = [...new Set(spans.map((s) => s.roleId))];
    const result = await auditionScene({ ...scene, examples: roles.flatMap((id) => memory.get(id) ?? []) }, original, {
      apiKey,
      openRoles,
      comparison: entry.second && (await recover(entry.second)),
      retake: async (turns) => {
        const body = dialogueRequest(turns, language, previous, next, true);
        const need =
          characterCount(body) + [...(body.previous_text ?? "")].length + [...(body.future_text ?? "")].length;
        if (entry.second) throw new AudioQualityError();
        if (need > remaining)
          throw new LocalError(
            "Retake exceeds this run’s allowance. The first take is held privately. Check usage and reconcile before retrying.",
          );
        remaining -= need;
        const candidate = await stage.record(turns);
        entry.second = await preserve(candidate);
        await stage.commit(entry);
        return candidate;
      },
    });
    const { pcm, timings, frames } = result.audio;
    const part = { speakers: speakerMap(spans, timings.length), cuts: timings.map((t) => t.cutBefore), frames };
    for (const { roleId, start, end } of examples(part, roles)) {
      memory.set(roleId, { roleId, pcm: pcm.slice(start * 2, end * 2) });
    }
    return result;
  };
}
