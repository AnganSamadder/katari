import { execFile } from "node:child_process";
import { createHash } from "node:crypto";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";
import { z } from "zod";
import { plan, scripts, selection, validateSelection, type Candidate, type Script } from "../convex/planning";
import { splitPassages, type Cast, type ReadingChoice } from "../convex/director";
import { characterCount, dialogueRequest, maxCharacters, maximumCues, type Span } from "../convex/synthesis";
import type { Performance } from "./performance";
import { planReadings, type draftGuide, type ReadingPlan, type Turn } from "../pronunciation";
import { wordPattern } from "./readings";

export class LocalError extends Error {}
export function sha(content: string | Uint8Array) {
  return createHash("sha256").update(content).digest("hex");
}

// A preview knows the adjacent fingerprints but does not send that prose.
// Distinguish an unseen neighbor from the same line read in a wider selection.
const outside = selection.shape.work.transform(hash => sha("katari-unseen-v1\n" + hash));
const transcript = selection.omit({ narrator: true }).extend({
  editionID: selection.shape.work,
  offset: z.int().nonnegative(),
  edges: z.object({ previous: outside.optional(), next: outside.optional() }).default({}),
  title: z.string().max(512),
  author: z.string().max(2048).optional(),
  series: z.string().max(512).optional(),
  printed: z.record(z.string().regex(/^[1-9]\d{0,4}$/), z.string().max(3200)).optional(),
  texts: z.array(z.string().min(1).max(3200)).min(1).max(30_000),
});
export type Transcript = z.infer<typeof transcript>;
export type Range = { scope: "preview" | "chapter" | "book"; from: number; model: Transcript["model"] };

export function readTranscript(data: unknown): Transcript {
  const result = transcript.safeParse(data);
  if (result.success) {
    const book = result.data;
    validateSelection(book);
    if (book.passages.length === book.texts.length && book.texts.every((text, i) =>
      text.trim() && [...text].length === book.passages[i].count && sha(text) === book.passages[i].hash)) return book;
  }
  throw new LocalError("The imported passages could not be verified.");
}

export async function importBook(path: string, range: Range) {
  const script = fileURLToPath(new URL("extract.sh", import.meta.url));
  const { ELEVENLABS_API_KEY, OPENAI_API_KEY, KATARI_VOICES, ...env } = process.env;
  try {
    const { stdout } = await promisify(execFile)(script, [
      resolve(path), range.scope, String(range.from), range.model,
    ], { maxBuffer: 12 * 1024 * 1024, env, encoding: "utf8" });
    return readTranscript(JSON.parse(stdout));
  } catch (error) {
    if ((error as { code?: unknown })?.code === 66)
      throw new LocalError("Open the Katari project in Xcode and resolve Swift packages once to cache Readium ZIPFoundation.");
    throw new LocalError("Could not import this EPUB. Check your passage number, file access and the Swift package cache.");
  }
}

export function sceneKey(book: Transcript, scene: Script) {
  return sha(JSON.stringify([book.editionID, book.offset + scene.first, book.model, scene.hashes, scene.previousHash, scene.nextHash]));
}
type SavedCues = { key: string; cues: (Required<Pick<Span, "voiceId" | "delivery" | "pause">> & { dependsOnContext: boolean; roleId?: string })[] };
export function prepareBook(book: Transcript, takes: Candidate[] = [], saved?: Cast, directed?: SavedCues, performance?: Performance) {
  const selection = plan({ ...book, performance: performance?.performance }, takes);
  const cast = performance?.score.cast ?? selection.cast ?? saved;
  const parts = performance ? selection.scenes.flatMap(performance.fit) : selection.scenes;
  const scenes = scripts(book, parts, !cast).map(scene => {
    if (scene.first === 0) scene.previousHash = book.edges.previous;
    if (scene.first + scene.count === book.passages.length) scene.nextHash = book.edges.next;
    const cached = scene.texts && performance ? performance.scene(scene.first, scene.count)
      : scene.texts && cast && directed?.key === sceneKey(book, scene)
      ? splitPassages(scene.texts).map((span, i) => ({ ...span, ...directed.cues[i] })) : undefined;
    if (!performance && cached && cached.length !== directed!.cues.length) throw new LocalError("Saved direction does not match the scene.");
    return { ...scene, cached };
  });
  return { book, scenes, cast, reused: selection.reused, performance };
}
export type Production = ReturnType<typeof prepareBook> & {
  readingProfile?: { saved?: Cast["readings"]; guide?: ReturnType<typeof draftGuide> };
};
// Estimation and synthesis must resolve the same pronunciation and speaker.
export function sceneReadings(production: Production, scene: Script, turns: Turn[], cast: Cast, review: boolean) {
  const profile = production.readingProfile;
  if (!profile || (!review && !profile.saved)) return;
  const draft = profile.guide && production.performance && {
    guide: profile.guide,
    printed: production.performance.original.slice(scene.first, scene.first + scene.count).flat(),
    offset: production.book.offset,
  };
  return planReadings(turns, { pronunciations: cast.pronunciations, readings: profile.saved }, draft);
}

const increase = (r: ReadingChoice) => Math.max(0, [...r.spoken].length - [...r.name].length);

// Before direction, count each printed occurrence once even if several
// characters can speak it. Ignore matches inside another word.
function potentialGrowth(readings: readonly ReadingChoice[]) {
  const lengths = new Map<string, number>();
  for (const r of readings) if (increase(r) > (lengths.get(r.name) ?? 0)) lengths.set(r.name, increase(r));
  const terms = [...lengths].map(([name, added]) => ({ pattern: wordPattern(name), added }));
  return (turns: readonly Span[]) => terms.reduce((n, r) =>
    n + r.added * turns.reduce((count, t) => count + (t.text.match(r.pattern)?.length ?? 0), 0), 0);
}

function unassigned(texts: string[]) {
  return splitPassages(texts).map(s => ({ ...s, voiceId: "pending" }));
}

// The typical estimate guesses a speaker. Both the ceiling and the
// before-spending check must cover a longer reading by any saved speaker.
export function savedReadingLimits({ readingProfile, scenes, performance, book }: Production) {
  const limits = new Map<number, number>();
  if (performance || !readingProfile?.saved?.some(increase)) return limits;
  const growth = potentialGrowth(readingProfile.saved);
  for (const s of scenes) {
    if (s.cached || s.source || s.rest || !s.texts) continue;
    const turns = unassigned(s.texts);
    const extra = growth(turns);
    if (!extra) continue;
    const size = characterCount(dialogueRequest(maximumCues(turns), book.language, "", "", true)) + extra;
    if (size > maxCharacters)
      throw new LocalError("A saved pronunciation could exceed the speech limit. Shorten the selection or revise the reading.");
    limits.set(s.first, size);
  }
  return limits;
}

// A winning pronunciation can lengthen later first takes. Reserve those
// characters before buying a retry, including when resuming a comparison.
export function laterReadingCost(production: Production, current: Script, plan: ReadingPlan, choices: number[]) {
  const { readingProfile: profile, book, performance } = production;
  if (!profile || !choices.length) return 0;
  const changed = choices.map(i => plan.options[i - 1]).filter(r => increase(r) > 0);
  if (!changed.length) return 0;
  const saved = plan.accept(choices);
  const next = { ...production, readingProfile: { ...profile, saved } };
  const all = potentialGrowth(saved);
  const added = potentialGrowth(changed);
  let reserve = 0;
  for (const scene of production.scenes) {
    if (scene.first <= current.first || scene.source || scene.rest ||
        !scene.texts?.some(t => changed.some(r => t.includes(r.name)))) continue;
    let size: number;
    if (performance) {
      const turns = performance.scene(scene.first, scene.count);
      const script = (p: Production) => sceneReadings(p, scene, turns, performance.score.cast, true)!.script();
      const length = characterCount({ inputs: script(next) });
      const cues = characterCount(dialogueRequest(turns, book.language, "", "", true)) - characterCount({ inputs: turns });
      size = length + cues;
      reserve += Math.max(0, length - characterCount({ inputs: script(production) }));
    } else {
      // Future spans have no speaker yet. Allow for every occurrence and
      // the director's longest cues. Never rely on a shorter reading.
      const turns = unassigned(scene.texts);
      const extra = added(turns);
      if (!extra) continue;
      size = characterCount(dialogueRequest(maximumCues(turns), book.language, "", "", true)) + all(turns);
      reserve += extra;
    }
    if (size > maxCharacters)
      throw new LocalError("This pronunciation would exceed the speech limit in a later scene. The first take is held.");
  }
  return reserve;
}
export function needsDirector(production: Production) {
  return production.scenes.some(scene => !scene.source && !scene.rest && !scene.cached);
}
