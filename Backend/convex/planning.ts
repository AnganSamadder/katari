import { ConvexError } from "convex/values";
import { z } from "zod";
import type { Id } from "./_generated/dataModel";
import { splitPassages, type Cast } from "./director";
import { matchPassages, reusableRanges } from "./matching";

const digest = z.string().regex(/^[a-f0-9]{64}$/);
const voice = z.string().regex(/^[a-zA-Z0-9_-]{1,80}$/);
export const selection = z.strictObject({
  work: digest, language: z.string().regex(/^[a-z]{2}$/),
  model: z.enum(["gpt-6.3-astra", "gpt-6.2-sol"]), narrator: voice.optional(),
  passages: z.array(z.strictObject({ hash: digest, count: z.int().min(1).max(1600) })).min(1).max(30_000),
  chapters: z.array(z.int().nonnegative()).min(1).max(30_000),
});
export const order = selection.extend({
  request: z.uuid(), token: digest, approved: z.literal(true), maxCredits: z.int().nonnegative(),
  title: z.string().max(512).optional(), texts: z.array(z.string().min(1).max(3200)).max(30_000).optional(),
});
export type Selection = z.infer<typeof selection>;
export type Order = z.infer<typeof order>;

export type Candidate = {
  id: Id<"books">;
  work?: string;
  parent?: Id<"books">;
  narrator: string;
  cast: Cast;
  parts: { id: Id<"parts">; hashes: string[]; cuts: boolean[]; contextual: boolean[]; licensed?: boolean }[];
};
type Source = { id: Id<"parts">; from: number; licensed: boolean };
export type Scene = { first: number; count: number; source?: Source };
export type Script = Scene & {
  rest?: boolean;
  hashes?: string[]; texts?: string[]; previous?: string; next?: string;
  audition?: { title?: string; samples: string[] };
};

export function validateSelection(input: Selection) {
  if (input.chapters[0] !== 0 || input.chapters.some((s,i) =>
    s >= input.passages.length || (i > 0 && s <= input.chapters[i - 1]))) throw new ConvexError("invalid_input");
  if (input.passages.reduce((n, p) => n + p.count, 0) > 750_000) throw new ConvexError("too_large");
}

// Each returned group is independently editable. Never stitch a partial breath from
// one chapter to a different production, even if both neighboring hashes match.
function align(candidate: Candidate, input: Selection) {
  const hashes = candidate.parts.flatMap(p => p.hashes);
  const cuts = candidate.parts.flatMap(p => p.cuts).concat(true);
  const contextual = candidate.parts.flatMap(p => p.contextual);
  const locations = candidate.parts.flatMap(p => p.hashes.map((_, from) => ({
    id: p.id, from, licensed: p.licensed ?? !!candidate.parent,
  })));
  const mapping = matchPassages(hashes, input.passages.map(p => p.hash));
  const boundaries = new Set(input.chapters);
  const safe = reusableRanges(mapping.map((i,j) => {
    if (i !== null && boundaries.has(j) && !cuts[i]) return null;
    if (i === null || !contextual[i]) return i;
    if ((j > 0 && mapping[j - 1] !== i - 1) ||
        (j + 1 < mapping.length && mapping[j + 1] !== i + 1)) return null;
    return i;
  }), cuts);
  const groups: Scene[] = [];
  let score = 0;
  for (let j = 0; j < safe.length; j++) {
    const i = safe[j];
    if (i === null) continue;
    score += input.passages[j].count;
    if (cuts[i]) groups.push({ first: j, count: 1, source: locations[i] });
    else groups[groups.length - 1].count++;
  }
  return { groups, score };
}

function compatible(a: Cast, b: Cast): boolean {
  const aliases = new Map<string, string>();
  const voices = new Map<string, string>();
  for (const role of [...a.roles, ...b.roles]) {
    if (voices.has(role.roleId) && voices.get(role.roleId) !== role.voiceId) return false;
    voices.set(role.roleId, role.voiceId);
    for (const alias of [role.roleId, ...role.aliases]) {
      const key = alias.normalize("NFKC").toLowerCase();
      if (aliases.has(key) && aliases.get(key) !== role.roleId) return false;
      aliases.set(key, role.roleId);
    }
  }
  const names = new Map(a.pronunciations.map(p => [p.name, p.reading]));
  return voices.size <= 40 && b.pronunciations.every(p => !names.has(p.name) || names.get(p.name) === p.reading);
}

// Only the selected take and the candidate currently being compared live in
// memory. A history of many separate chapters must not evict a paid chapter.
export class Planner {
  private sources: (Source | undefined)[];
  private cast?: Cast;
  private parent?: Id<"books">;
  private narrator?: string;
  private covered = 0;
  private score = 0;

  constructor(private input: Selection) {
    this.sources = new Array(input.passages.length);
    this.narrator = input.narrator;
  }

  get full() { return this.covered === this.input.passages.length; }

  include(candidate: Candidate) {
    if (this.full || (this.input.narrator && this.input.narrator !== candidate.narrator)) return;
    const { groups, score } = align(candidate, this.input);
    if (candidate.work && candidate.work !== this.input.work) {
      // A few pieces of boilerplate cannot establish that these are the same book.
      const shorter = Math.min(this.input.passages.length, candidate.parts.reduce((n, p) => n + p.hashes.length, 0));
      const matching = groups.reduce((n, group) => n + group.count, 0);
      if (matching < 4 || matching < shorter * 0.7 || score < 64) return;
    }
    if (!score) {
      if (!this.cast && !candidate.parent) {
        this.cast = candidate.cast;
        this.narrator = candidate.narrator;
      }
      return;
    }
    const conflicting = (this.parent && candidate.parent && this.parent !== candidate.parent) ||
      (this.cast && !compatible(this.cast, candidate.cast));
    if (conflicting && this.score >= score) return;
    if (conflicting) {
      this.sources.fill(undefined);
      this.cast = undefined;
      this.parent = undefined;
      this.score = this.covered = 0;
    }
    const roles = new Map(this.cast?.roles.map(r => [r.roleId, r]));
    const names = new Map(this.cast?.pronunciations.map(p => [p.name, p]));
    for (const role of candidate.cast.roles) {
      const existing = roles.get(role.roleId);
      const aliases = [...new Set([...(existing?.aliases ?? []), ...role.aliases])];
      if (aliases.length > 8) return;
      roles.set(role.roleId, { ...(existing ?? role), aliases });
    }
    for (const p of candidate.cast.pronunciations) names.set(p.name, p);
    if (names.size > 100) return;
    const before = this.covered;
    for (const group of groups) {
      const { first, count } = group;
      const source = group.source!;
      if (this.sources.slice(first, first + count).some(Boolean)) continue;
      if (source.licensed) this.parent = candidate.parent;
      for (let i = 0; i < count; i++) {
        this.sources[first + i] = { ...source, from: source.from + i };
        this.score += this.input.passages[first + i].count;
      }
      this.covered += count;
    }
    if (this.covered > before) {
      this.cast = { roles: [...roles.values()], pronunciations: [...names.values()] };
      this.narrator = candidate.narrator;
    }
  }

  result() {
    const { input, sources, cast, parent, narrator } = this;
    const scenes: Scene[] = [];
    const chapters = new Set(input.chapters);
    let credits = 0, reused = 0, size = 0;
    for (const [first, passage] of input.passages.entries()) {
      const source = sources[first];
      const last = scenes.at(-1);
      if (source) {
        reused++;
        if (!chapters.has(first) && last?.source?.id === source.id && last.source.from + last.count === source.from) last.count++;
        else scenes.push({ first, count: 1, source });
      } else {
        credits += passage.count;
        if (last && !last.source && !chapters.has(first) && size + passage.count <= 900 && last.count < 32) {
          last.count++;
          size += passage.count;
        } else {
          scenes.push({ first, count: 1 });
          size = passage.count;
        }
      }
    }
    if (scenes.length > 3000) throw new ConvexError("too_large");
    return { scenes, credits, reused, cast, parent, narrator };
  }
}

export function plan(input: Selection, candidates: Candidate[]) {
  const planner = new Planner(input);
  for (const candidate of candidates) planner.include(candidate);
  return planner.result();
}

// Reserve room for later speakers even when the first chapter has long paragraphs.
// Short excerpts include a few adjacent turns so a reply has some context.
function castingSamples(texts: string[]) {
  if (texts.length <= 80 && [...texts.join("")].length <= 9600) return texts;
  const windows = Math.min(texts.length, 20);
  const samples: string[] = [];
  for (let i = 0; i < windows; i++) {
    const start = Math.round(i * (texts.length - 1) / (windows - 1));
    const end = Math.min(texts.length, start + 4, Math.round((i + 1) * (texts.length - 1) / (windows - 1)));
    let remaining = 480;
    for (let j = start; j < end && remaining > 0; j++) {
      const excerpt = [...texts[j]].slice(0, remaining);
      const sample = excerpt.join("").trim();
      if (sample) samples.push(sample);
      remaining -= excerpt.length;
    }
  }
  return samples;
}

export function scripts(input: Order, scenes: Scene[], needsCast: boolean): Script[] {
  const { texts = [] } = input;
  const chapters = new Set(input.chapters);
  const rest = (text: string) => /^[\p{P}\s☆★⋆✧✦◇◆]+$/u.test(text);
  if (texts.length && texts.every(rest)) throw new ConvexError("no_speech");
  const chunks: Scene[] = [];
  for (const scene of scenes) {
    if (scene.source) {
      chunks.push(scene);
      continue;
    }
    let chunk: Scene | undefined;
    let spans = 0;
    for (let i = scene.first; i < scene.first + scene.count; i++) {
      const length = splitPassages([texts[i]]).length;
      if (length > 128) throw new ConvexError("too_large");
      if (!chunk || rest(texts[chunk.first]) !== rest(texts[i]) || spans + length > 128) {
        chunk = { first: i, count: 0 };
        chunks.push(chunk);
        spans = 0;
      }
      chunk.count++;
      spans += length;
    }
  }
  if (chunks.length > 3000) throw new ConvexError("too_large");
  return chunks.map(({ first, count, source }) => {
    if (source) return { first, count, source };
    const end = first + count;
    const hashes = input.passages.slice(first, end).map(p => p.hash);
    if (rest(texts[first])) return { first, count, hashes, rest: true };
    const scene: Script = {
      first, count, hashes, texts: texts.slice(first, end),
      previous: !chapters.has(first) ? [...texts[first - 1]].slice(-400).join("") : "",
      next: texts[end] && !chapters.has(end) ? [...texts[end]].slice(0, 400).join("") : "",
    };
    if (needsCast) {
      needsCast = false;
      const samples = castingSamples(texts.filter(text => text && !rest(text)));
      scene.audition = { title: input.title, samples: samples.length ? samples : [texts[first]] };
    }
    return scene;
  });
}
