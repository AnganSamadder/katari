import { lstat, readFile } from "node:fs/promises";
import { join } from "node:path";
import { z } from "zod";
import type { Id } from "../convex/_generated/dataModel";
import {
  castSchema, directBook, directScene, DirectorError, splitPassages, voice,
  type DirectorTransport, type Voice,
} from "../convex/director";
import type { Candidate, Script } from "../convex/planning";
import { renderScene, SynthesisError, wav } from "../convex/synthesis";
import { LocalError, prepareBook, sha, type Transcript } from "./book";
import { checkDestination, clip, exportRecording, privateDirectory, readAudio, save, type Clip } from "./storage";
import { PlanError } from "./inference";
import { ChatGPTAuthError } from "./chatgpt";

// Only fingerprints, editorial decisions and verified audio persist. A stopped job
// can resume without repeating its casting or completed speech requests.
const stateSchema = z.strictObject({
  version: z.literal(1),
  voices: z.array(voice).max(64).optional(),
  cast: castSchema.optional(),
  takes: z.array(z.array(clip)),
  pending: z.enum(["casting", "direction", "speech"]).optional(),
  directed: z.object({
    key: z.string(),
    cues: z.array(z.object({
      voiceId: voice.shape.voiceId, delivery: z.string(), pause: z.string(), dependsOnContext: z.boolean(),
    })),
  }).optional(),
});
type State = z.infer<typeof stateSchema>;

export async function openLibrary(profile: string, book: Transcript) {
  const directory = join(profile, "recordings", book.language + "-" + book.work);
  const file = join(directory, "index.json");
  let state: State = { version: 1, takes: [] };
  try {
    const info = await lstat(file);
    if (!info.isFile() || info.size > 64 * 1024 * 1024) throw new Error();
    state = stateSchema.parse(JSON.parse(await readFile(file, "utf8")));
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code !== "ENOENT")
      throw new LocalError("Cannot verify the local recording index. Restore it before continuing.");
  }
  const persist = () => save(file, JSON.stringify(state));
  const indexed = new Map<string, Clip>();
  const narrator = state.cast?.roles.find(r => r.roleId === "narrator")?.voiceId;
  const takes: Candidate[] = [];
  if (narrator && state.cast) {
    for (const [i, take] of state.takes.entries()) {
      takes.push({ narrator, cast: state.cast, id: String(i) as Id<"books">,
        parts: take.map((part, j) => {
          const id = (i + "-" + j) as Id<"parts">;
          indexed.set(id, part);
          return { ...part, id, cuts: part.cuts.map(t => t !== null) };
        }),
      });
    }
  }
  const production = prepareBook(book, takes, state.cast);
  return {
    directory, production, state, persist, indexed,
    get voices() { return state.voices; },
    get pending() { return state.pending; },
    async reconcile() {
      if (!state.pending) return;
      delete state.pending;
      await persist();
    },
  };
}
type Library = Awaited<ReturnType<typeof openLibrary>>;
type Approved = { voices: Voice[]; send: DirectorTransport; elevenKey: string };

async function reuse(library: Library, scene: Script): Promise<Clip> {
  const { id, from } = scene.source!;
  const original = library.indexed.get(id);
  if (!original) throw new LocalError("Missing source audio.");
  const data = await readAudio(library.directory, original);
  const end = from + scene.count;
  if (!from && end === original.hashes.length) return original;
  const start = original.cuts[from];
  const stop = end === original.hashes.length ? original.frames : original.cuts[end];
  if (start === null || stop === null || start >= stop) throw new LocalError("Unsafe edit in this recording.");
  const bytes = wav(data.subarray(44 + start * 2, 44 + stop * 2));
  const part = clip.parse({
    sha256: sha(bytes), frames: stop - start, hashes: original.hashes.slice(from, end),
    starts: original.starts.slice(from, end).map((x, i) => i ? x - start : 0),
    cuts: original.cuts.slice(from, end).map(x => x === null ? null : x - start),
    contextual: original.contextual.slice(from, end),
    previousHash: original.hashes[from - 1] ?? original.previousHash, nextHash: original.hashes[end] ?? original.nextHash,
  });
  await save(join(library.directory, part.sha256 + ".wav"), bytes);
  return part;
}

async function createPart(library: Library, scene: Script, approved?: Approved): Promise<Clip> {
  const { state, persist, production: { book: { model, language } } } = library;
  const { hashes, previousHash, nextHash, previous, next, audition, texts } = scene;
  async function store(pcm: Uint8Array, timings: { startFrame: number; cutBefore: number | null }[], contextual: boolean[]) {
    const bytes = wav(pcm);
    const part = clip.parse({
      hashes, previousHash, nextHash, sha256: sha(bytes), frames: pcm.length / 2,
      starts: timings.map((t, i) => i ? t.startFrame : 0), cuts: timings.map(t => t.cutBefore), contextual,
    });
    await save(join(library.directory, part.sha256 + ".wav"), bytes);
    return part;
  }
  if (scene.rest) {
    const silent = Array.from({ length: scene.count }, (_, i) => ({ startFrame: i * 12000, cutBefore: i * 12000 }));
    return store(new Uint8Array(scene.count * 24000), silent, silent.map(() => false));
  }
  if (!approved || !texts || !state.voices) throw new LocalError("Review and approve this recording first.");
  const config = { send: approved.send, model, language, voices: state.voices };
  if (audition) {
    state.pending = "casting";
    await persist();
    state.cast = (await directBook({ ...config, title: audition.title, passages: audition.samples })).cast;
    delete state.pending;
    await persist();
  }
  if (!state.cast) throw new LocalError("The saved narrator is missing.");
  const key = sha(JSON.stringify([model, hashes, previousHash, nextHash]));
  if (state.directed?.key !== key) {
    state.pending = "direction";
    await persist();
    const result = await directScene({ ...config, cast: state.cast, passages: texts, previousText: previous, nextText: next });
    state.cast = result.cast;
    state.directed = { key, cues: result.spans.map(({ voiceId, delivery, pause, dependsOnContext }) =>
      ({ voiceId, delivery, pause, dependsOnContext })) };
  }
  const cues = state.directed.cues;
  const source = splitPassages(texts);
  if (cues.length !== source.length || !cues.every(c => state.voices!.some(v => v.voiceId === c.voiceId)))
    throw new LocalError("The saved directions no longer match this scene.");
  const spans = source.map((span, i) => ({ ...span, ...cues[i] }));
  state.pending = "speech";
  await persist();
  const { pcm, timings } = await renderScene(approved.elevenKey, spans, language, previous, next);
  return store(pcm, timings, texts.map((_, i) => spans.some(s => s.passageIndex === i && s.dependsOnContext)));
}

export async function render(library: Library, output: string, approved?: Approved, progress?: (n: number) => void) {
  const { directory, state, persist, production: { book, scenes } } = library;
  if (state.pending) throw new LocalError("Check provider usage and reconcile the last attempt before continuing.");
  await checkDestination(output);
  const needsSpeech = scenes.some(s => !s.rest && !s.source);
  if (needsSpeech && (!approved?.elevenKey.trim() || !approved.voices.length))
    throw new LocalError("Review and approve this recording first.");
  await privateDirectory(directory);
  if (approved && !state.voices) state.voices = approved.voices;
  const take: Clip[] = [];
  // Check all reused files before spending anything on missing audio.
  const reusable = new Map<number, Clip>();
  for (const s of scenes) if (s.source) reusable.set(s.first, await reuse(library, s));
  if (needsSpeech) state.takes.unshift(take);
  for (const scene of scenes) {
    try {
      const part = reusable.get(scene.first) ?? await createPart(library, scene, approved);
      take.push(part);
      if (needsSpeech) {
        delete state.pending;
        if (!scene.source && !scene.rest) delete state.directed;
        await persist();
      }
      progress?.(take.length);
    } catch (error) {
      if ((error instanceof DirectorError && error.code === "rejected") ||
          error instanceof ChatGPTAuthError || (error instanceof PlanError && error.rejected) ||
          (error instanceof SynthesisError && error.rejected)) {
        delete state.pending;
        await persist();
      }
      throw error;
    }
  }
  if (!state.cast || !state.voices) throw new LocalError("Cannot export without a cast.");
  await exportRecording(directory, output, book, take, state.cast, state.voices);
}
