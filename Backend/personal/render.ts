import { lstat, readFile, readdir } from "node:fs/promises";
import { join } from "node:path";
import { z } from "zod";
import type { Id } from "../convex/_generated/dataModel";
import {
  castSchema, directBook, directScene, DirectorError, maxReadingDecisions, readingChoice, recordedReadings, voice, voiceFit,
  type DirectorTransport, type Voice,
} from "../convex/director";
import { plan, type Candidate } from "../convex/planning";
import { dialogueRequest, renderScene, SynthesisError, wav } from "../convex/synthesis";
import { laterReadingCost, LocalError, needsDirector, prepareBook, savedReadingLimits, sceneKey, sceneReadings, sha, type Production, type Transcript } from "./book";
import { checkDestination, clip, exportRecording, privateDirectory, readAudio, save, type Clip } from "./storage";
import { project, type Performance } from "./performance";
import { check, openSeries, type Series } from "./series";
import { fitVoices, type ScenePerformance } from "../listening";
import { draftGuide } from "../pronunciation";
import { wordPattern } from "./readings";
import { clearHeld, held, reviewSession, type ListeningApproval } from "./listening";
import { mixScene, playbackStarts } from "./mix";
import { PlanError } from "./inference";
import { ChatGPTAuthError } from "./chatgpt";
import { deleteBackup, flushBackup, listBackups, matches, openArchive, queueSaved, restoreBackup, startTake, takeSchema } from "./archive";

// Only fingerprints, editorial decisions and verified audio persist. A stopped job
// can resume without repeating its casting or completed speech requests.
const stateSchema = z.strictObject({
  version: z.literal(1),
  series: z.string().regex(/^[a-f0-9]{64}$/).optional(),
  voices: z.array(voice).max(64).optional(),
  cast: castSchema.optional(),
  takes: z.array(takeSchema),
  pending: z.enum(["casting", "direction", "speech", "listening"]).optional(),
  held: held.optional(),
  fits: z.array(voiceFit).max(40).optional(),
  // Automatic draft decisions are private to the exact score revision.
  decisions: z.record(z.union([z.literal("standalone"), clip.shape.sha256]), z.array(readingChoice).max(maxReadingDecisions)).optional(),
  directed: z.object({
    key: z.string(),
    cues: z.array(z.object({
      voiceId: voice.shape.voiceId, roleId: voiceFit.shape.roleId.optional(), delivery: z.string(), pause: z.string(), dependsOnContext: z.boolean(),
    })),
  }).optional(),
});
type State = z.infer<typeof stateSchema>;

async function readState(directory: string) {
  const file = join(directory, "index.json");
  try {
    if (!(await lstat(directory)).isDirectory()) throw new Error();
    const info = await lstat(file);
    if (!info.isFile() || info.size > 64 * 1024 * 1024) throw new Error();
    return stateSchema.parse(JSON.parse(await readFile(file, "utf8")));
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code !== "ENOENT")
      throw new LocalError("Cannot verify the local recording index. Restore it before continuing.");
  }
}

function saveState(directory: string, state: State) {
  return save(join(directory, "index.json"), JSON.stringify(state));
}

// Never infer upload permission from the existence of a recording. Only process
// queue entries committed by an approved render under this exact identity.
export async function updateBackups(profile: string, action: "archive-delete" | "archive-retry" | "archive-restore" | "archive-list", creation?: string) {
  // The server can confirm previously committed clips even with uploads paused.
  const archive = await openArchive(profile, action === "archive-list" ? "list" : "manage");
  const pending = new Map<string, number>();
  const root = join(profile, "recordings");
  await privateDirectory(root);
  const problems = new Set<string>();
  for (const name of await readdir(root)) {
    if (!/^[a-z]{2}-[a-f0-9]{64}$/.test(name)) continue;
    const directory = join(root, name);
    const state = await readState(directory).catch(() => {
      console.log("Skipped unreadable recording index", name);
      problems.add("Check the unreadable recording index before retrying.");
    });
    if (!state) continue;
    const persist = () => saveState(directory, state);
    for (const take of state.takes) {
      if (!take.backup) continue;
      if (!matches(archive, take)) {
        if (take.backup.creation === creation) throw new LocalError("This backup has a different origin or owner. Restore the original URL and profile key.");
        if (take.backup.pending.length) problems.add("Skipped backups for a different origin or owner. Restore the original URL and profile key.");
        continue;
      }
      if (action === "archive-list") {
        if (take.backup.pending.length) pending.set(take.backup.creation, take.backup.pending.length);
      } else if (action === "archive-restore") {
        if (take.backup.creation === creation) return restoreBackup(archive, take, directory);
      } else if (action === "archive-delete") {
        if (take.backup.creation !== creation) continue;
        await deleteBackup(archive, creation, true);
        delete take.backup;
        return persist();
      } else if (take.backup.pending.length) {
        const id = take.backup.creation;
        try {
          if (await flushBackup(archive, take, directory, persist)) continue;
          problems.add("Backups pending. Run archive-retry again when connected.");
        } catch (error) {
          problems.add(error instanceof LocalError ? error.message : "Could not save the local backup index.");
        }
        console.log("Check backup", id);
      }
    }
  }
  if (action === "archive-list") return listBackups(archive, pending);
  if (action === "archive-delete") return deleteBackup(archive, creation, false);
  if (action === "archive-restore") throw new LocalError("No matching index for this profile and private archive.");
  if (action === "archive-retry" && problems.size) throw new LocalError([...problems].join(" "));
}

function availableTakes(state: State, book: Transcript) {
  const indexed = new Map<string, Clip>();
  const narrator = state.cast?.roles.find(r => r.roleId === "narrator")?.voiceId;
  const takes: Candidate[] = [];
  if (narrator && state.cast) {
    for (const [i, take] of state.takes.entries()) {
      takes.push({ narrator, cast: state.cast, id: String(i) as Id<"books">, work: take.work,
        exactOffset: take.editionID === book.editionID ? take.offset - book.offset : undefined,
        parts: take.clips.map((part, j) => {
          const id = (i + "-" + j) as Id<"parts">;
          indexed.set(id, part);
          return { ...part, id, cuts: part.cuts.map(t => t !== null) };
        }),
      });
    }
  }
  return { indexed, takes };
}

// Keep a single local cast, directory and interruption hold across a metadata change.
// Only the shared planner's substantial text overlap rule can link an unfamiliar work.
async function findLibrary(profile: string, book: Transcript, series?: string, performance?: Performance): Promise<{ directory: string; state: State }> {
  const root = join(profile, "recordings");
  const directory = join(root, book.language + "-" + (series ? sha(series + book.work) : book.work));
  const existing = await readState(directory);
  if (existing) {
    check(existing.series === series);
    return { directory, state: existing };
  }
  let best: { directory: string; state: State; count: number } | undefined;
  const names = await readdir(root).catch(error => {
    if (error.code !== "ENOENT") throw error;
    return [] as string[];
  });
  for (const name of names.sort()) {
    if (!/^[a-z]{2}-[a-f0-9]{64}$/.test(name) || !name.startsWith(book.language + "-")) continue;
    const other = join(root, name);
    const state = await readState(other);
    if (!state || state.series !== series) continue;
    if (state.takes.some(t => t.work === book.work)) return { directory: other, state };
    const count = plan({ ...book, performance: performance?.performance }, availableTakes(state, book).takes).reused;
    if (count > (best?.count ?? 0)) best = { directory: other, state, count };
  }
  return best ?? { directory, state: { version: 1, series, takes: [] } };
}

const dividerFrames = 12_000;
function hasRecordedSpeech(state: State) {
  const silence = new Map<number, string>();
  return state.takes.some(t => t.clips.some(clip => {
    if (clip.frames !== clip.hashes.length * dividerFrames) return true;
    // A short reply can have the same duration as a scene break. Consider
    // only the exact pause bytes generated by this companion a divider.
    let digest = silence.get(clip.frames);
    if (!digest) {
      digest = sha(wav(new Uint8Array(clip.frames * 2)));
      silence.set(clip.frames, digest);
    }
    return digest !== clip.sha256;
  }));
}

export async function openLibrary(profile: string, book: Transcript, guide?: Series, reviewAudio = false) {
  guide ??= await openSeries(profile, book);
  const performance = guide.score && project(book, guide.score);
  const hash = guide.hash;
  const draft = reviewAudio && performance && !guide.approved ? hash : undefined;
  if (draft && performance) {
    // Keep the existing interruption hold and archive queue. Never present
    // automatically interpreted takes as a reader-approved performance.
    performance.performance = performance.performance.map(p => sha("checked-draft-v1:" + draft + ":" + p));
  }
  const { directory, state } = await findLibrary(profile, book, performance ? guide.id : undefined, performance);
  if (performance) {
    state.cast = performance.score.cast;
    state.voices = performance.score.voices;
  } else if (!state.fits || !state.decisions?.standalone) {
    // A divider is not anyone's first line. Snapshot only the old cast,
    // before new direction, so even an empty guide survives an interruption.
    // Estimating alone never writes this migration.
    const recorded = state.cast && hasRecordedSpeech(state) ? state.cast : undefined;
    state.fits ??= recorded?.roles.map(r => ({ roleId: r.roleId, preset: "original" as const })) ?? [];
    if (recorded) (state.decisions ??= {}).standalone ??= recordedReadings(recorded);
  }
  const persist = () => saveState(directory, state);
  const { indexed, takes } = availableTakes(state, book);
  const production: Production = prepareBook(book, takes, state.cast, state.directed, performance);
  const decisionKey = draft ?? "standalone";
  if (!performance || draft) production.readingProfile = {
    saved: state.decisions?.[decisionKey],
    guide: performance && draftGuide(performance.score),
  };
  return {
    profile, directory, production, state, persist, indexed, decisionKey, draft,
    assertReady() {
      if (draft && performance) {
        check(!guide.approved && guide.hash === draft && !guide.stale && !guide.identityConflicts(performance.score).length,
          "Refresh this draft against the latest series cast before recording.");
        check(!production.scenes.some(s => !s.source && performance.score.passages
          .slice(book.offset + s.first, book.offset + s.first + s.count).some(p => p.cues.some(c => c.uncertain))),
          "Verify uncertain speakers before recording this selection.");
      }
      else if (performance) check(guide.approved && guide.hash === hash, "Approve this edition’s cast and pronunciations before recording.");
      else check(!guide.revision && !guide.score, "Prepare this volume to use the series cast before recording.");
      savedReadingLimits(production);
    },
    get voices() { return state.cast ? state.voices : undefined; },
    get requiredVoices() {
      return performance ? [...new Set(production.scenes.flatMap(s => s.cached?.map(c => c.voiceId) ?? []))]
        : state.cast?.roles.map(role => role.voiceId);
    },
    get pending() { return state.pending; },
    get heldScene() {
      if (!state.held) return;
      const scene = production.scenes.find(s => s.texts && !s.source && !s.rest);
      if (scene && sceneKey(book, scene) === state.held.key) return scene.first;
    },
    needsSynthesis(retakeCharacters = 0) {
      if (state.held && retakeCharacters && !state.held.retakeDispatched && !state.held.second) return true;
      return production.scenes.some(s => !s.source && !s.rest && s.first !== this.heldScene);
    },
    async reconcile(discard = false) {
      const old = discard ? state.held : undefined;
      if (discard) delete state.held;
      else if (!state.pending) return;
      delete state.pending;
      await persist();
      await clearHeld(directory, old);
    },
  };
}
type Library = Awaited<ReturnType<typeof openLibrary>>;

export function savedSelection({ profile, production: { book }, state, persist, directory }: Library) {
  const takes = state.takes.filter(t => !t.backup && t.editionID === book.editionID && t.clips.length);
  return {
    count: takes.reduce((total, t) => total + t.clips.length, 0),
    async backUp() {
      const archive = await openArchive(profile);
      const voices = state.cast?.roles.map(({ roleId, voiceId }) => ({ roleId, voiceId })) ?? [];
      for (const take of takes) {
        for (const part of take.clips) await readAudio(directory, part);
        queueSaved(archive, take, book, voices);
      }
      await persist();
      for (const take of takes) {
        if (!await flushBackup(archive, take, directory, persist))
          throw new LocalError("Backups pending. Run archive-retry when connected.");
      }
    },
  };
}
type Approved = { voices: Voice[]; send?: DirectorTransport; elevenKey: string; audioReview?: ListeningApproval; onPending?: (id: string) => void };
type Script = Production["scenes"][number];

export async function reuse(library: Library, scene: Script): Promise<Clip> {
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
    contextual: original.contextual.slice(from, end), performance: original.performance?.slice(from, end),
    previousHash: original.hashes[from - 1] ?? original.previousHash, nextHash: original.hashes[end] ?? original.nextHash,
  });
  await save(join(library.directory, part.sha256 + ".wav"), bytes);
  return part;
}

async function createPart(library: Library, scene: Script, approved?: Approved, review?: ReturnType<typeof reviewSession>): Promise<Clip> {
  const { state, persist, production: { book: { model, language } } } = library;
  const { hashes, previousHash, nextHash, previous, next, audition, texts } = scene;
  const adjusted = state.fits?.some(f => f.preset !== "original");
  async function store(pcm: Uint8Array, timings: { startFrame: number; cutBefore: number | null }[], contextual: boolean[], starts?: number[]) {
    const bytes = wav(pcm);
    const part = clip.parse({
      performance: library.production.performance?.performance.slice(scene.first, scene.first + scene.count),
      hashes, previousHash, nextHash, sha256: sha(bytes), frames: pcm.length / 2,
      starts: starts ?? (library.production.performance || review || adjusted ? playbackStarts(pcm, timings) : timings.map((t, i) => i ? t.startFrame : 0)),
      cuts: timings.map(t => t.cutBefore), contextual,
    });
    await save(join(library.directory, part.sha256 + ".wav"), bytes);
    return part;
  }
  if (scene.rest) {
    const silent = Array.from({ length: scene.count }, (_, i) => ({ startFrame: i * dividerFrames, cutBefore: i * dividerFrames }));
    return store(new Uint8Array(scene.count * dividerFrames * 2), silent, silent.map(() => false));
  }
  if (!approved || !texts || !state.voices) throw new LocalError("Review and approve this recording first.");
  const config = { send: approved.send ?? (async () => { throw new LocalError("Check OpenAI access before continuing."); }),
    model, language, voices: state.voices };
  if (audition) {
    state.pending = "casting";
    await persist();
    state.cast = (await directBook({ ...config, title: audition.title, passages: audition.samples })).cast;
    delete state.pending;
    await persist();
  }
  if (!state.cast) throw new LocalError("The saved narrator is missing.");
  let spans = scene.cached;
  if (!spans) {
    state.pending = "direction";
    await persist();
    const result = await directScene({ ...config, cast: state.cast, passages: texts, previousText: previous, nextText: next });
    state.cast = result.cast;
    spans = result.spans;
    state.directed = { key: sceneKey(library.production.book, scene), cues: result.spans.map(({ voiceId, roleId, delivery, pause, dependsOnContext }) =>
      ({ voiceId, roleId, delivery, pause, dependsOnContext })) };
  }
  if (!spans.every(c => state.voices!.some(v => v.voiceId === c.voiceId)))
    throw new LocalError("The saved directions no longer match this scene.");
  const score = library.production.performance?.score;
  const cast = state.cast;
  const profile = library.production.readingProfile;
  const scripted = spans.map(s => {
    // Previous local indexes lacked role IDs. Never guess when two roles
    // share a voice and a listening decision would depend on the answer.
    const matching = cast.roles.filter(r => r.voiceId === s.voiceId);
    const roleId = s.roleId ?? (matching.length === 1 ? matching[0].roleId : undefined);
    if (!matching.some(r => r.roleId === roleId)) {
      const dependsOnSpeaker = profile?.saved?.some(r => r.spoken !== r.name &&
        matching.some(role => role.roleId === r.roleId) && wordPattern(r.name).test(s.text));
      check(!roleId && !review && !adjusted && !dependsOnSpeaker,
        "The saved scene has ambiguous speakers. Review its cast before listening.");
    }
    return { ...s, roleId: roleId ?? "" };
  });
  const readings = sceneReadings(library.production, scene, scripted, cast, !!review);
  const turns = readings?.script() ?? scripted;
  if (readings) dialogueRequest(turns, language, previous, next, true);
  const record = async (input: ScenePerformance["spans"]) => {
    state.pending = "speech";
    await persist();
    const raw = await renderScene(approved.elevenKey, input, language, previous, next, score?.dictionaries);
    // Keep a recoverable original before applying any edits for the panel.
    if (review || !score?.tuning.length) return raw;
    const mix = mixScene(raw.pcm, raw.timings, raw.segments, input, score.tuning);
    return { ...raw, pcm: mix.pcm, timings: mix.timings, frames: mix.frames };
  };
  const active = [...new Set(turns.map(t => t.roleId))];
  const fits = score ? [] : state.fits ?? [];
  const fresh = active.filter(id => id && !fits.some(f => f.roleId === id));
  const checked = review && await review({
    language, spans: turns, texts, previous, next, cast: { ...cast, fits }, score, readings, draft: !!library.draft,
    performance: library.production.performance?.performance.slice(scene.first, scene.first + scene.count),
  }, score ? [] : fresh, {
    key: sceneKey(library.production.book, scene), directory: library.directory,
    prior: state.held, record,
    laterCost: choices => readings ? laterReadingCost(library.production, scene, readings, choices) : 0,
    commit: async entry => {
      state.pending = "listening";
      state.held = entry;
      await persist();
    },
  });
  const { pcm, timings } = checked?.audio ?? fitVoices(await record(turns), turns, fits);
  const accepted = checked?.readings ?? readings?.accept([]);
  if (profile && accepted) {
    profile.saved = accepted;
    (state.decisions ??= {})[library.decisionKey] = accepted;
  }
  if (!score) state.fits = [...fits, ...fresh.map(roleId =>
    checked?.changes.find(c => c.roleId === roleId) ?? { roleId, preset: "original" as const })];
  return store(pcm, timings, texts.map((_, i) => spans.some(s => s.passageIndex === i && s.dependsOnContext)), checked?.starts);
}

export async function render(library: Library, output: string, approved?: Approved, progress?: (n: number) => void) {
  const { directory, state, persist, production: { book, scenes } } = library;
  if (state.pending) throw new LocalError("Check provider usage and reconcile the last attempt before continuing.");
  library.assertReady();
  await checkDestination(output);
  const needsSpeech = scenes.some(s => !s.rest && !s.source);
  const review = approved?.audioReview && reviewSession(approved.audioReview);
  if (needsSpeech && library.draft && !review) throw new LocalError("Automatic draft recording requires audio review.");
  if (needsSpeech && state.held && (!review || library.heldScene === undefined))
    throw new LocalError("Resume the same selection with --review-audio or reconcile the held recording first.");
  if (needsSpeech && (!approved?.voices.length ||
      (library.needsSynthesis(approved.audioReview?.retakeCharacters) && !approved.elevenKey.trim()) ||
      (needsDirector(library.production) && !approved.send)))
    throw new LocalError("Review and approve this recording first.");
  if (approved && library.requiredVoices?.some(id => !approved.voices.some(v => v.voiceId === id)))
    throw new LocalError("An assigned voice is missing from the approved cast.");
  await privateDirectory(directory);
  if (approved && !library.production.performance) state.voices = approved.voices;
  // Check all reused files before spending anything on missing audio.
  const reusable = new Map<number, Clip>();
  for (const s of scenes) if (s.source) reusable.set(s.first, await reuse(library, s));
  const archive = needsSpeech ? await openArchive(library.profile) : undefined;
  const take = archive && startTake(archive, library.production, state.takes);
  const clips = take?.clips ?? [];
  let connected = true;
  for (const scene of scenes.slice(clips.length)) {
    try {
      const part = reusable.get(scene.first) ?? await createPart(library, scene, approved, review);
      clips.push(part);
      if (take?.backup && archive) {
        delete state.pending;
        const finished = !scene.source && !scene.rest ? state.held : undefined;
        if (!scene.source && !scene.rest) { delete state.directed; delete state.held; }
        // Commit the clip and its queue entry together before the first upload attempt.
        const voices = state.cast?.roles.map(({ roleId, voiceId }) => ({ roleId, voiceId })) ?? [];
        take.backup.pending.push({ index: clips.length - 1, first: book.offset + scene.first, voices });
        await persist();
        await clearHeld(directory, finished);
        if (connected && !await flushBackup(archive, take, directory, persist)) {
          connected = false;
          approved?.onPending?.(take.backup.creation);
        }
      }
      progress?.(clips.length);
    } catch (error) {
      if (!state.held && ((error instanceof DirectorError && error.code === "rejected") ||
          error instanceof ChatGPTAuthError || (error instanceof PlanError && error.rejected) ||
          (error instanceof SynthesisError && error.rejected))) {
        delete state.pending;
        await persist();
      }
      throw error;
    }
  }
  if (!state.cast || !state.voices) throw new LocalError("Cannot export without a cast.");
  await exportRecording(directory, output, book, clips, state.cast, state.voices);
}
