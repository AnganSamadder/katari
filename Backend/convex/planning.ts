import { ConvexError } from "convex/values";
import { z } from "zod";
import type { Id } from "./_generated/dataModel";
import { compatibleCast, splitPassages, type Cast } from "./director";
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
  archiveConsent: z.literal("private-archive-v1").optional(),
  audioReview: z.literal("astra-v1").optional(),
  title: z.string().max(512).optional(), texts: z.array(z.string().min(1).max(3200)).max(30_000).optional(),
});
export type Selection = z.infer<typeof selection>;
export type Order = z.infer<typeof order>;

export type Candidate = {
  id: Id<"books">;
  work?: string;
  // A local take from this exact EPUB can anchor repeated text by position.
  // Offset of its first passage relative to the start of the requested range.
  exactOffset?: number;
  parent?: Id<"books">;
  narrator: string;
  cast: Cast;
  parts: { id: Id<"parts">; hashes: string[]; performance?: string[]; cuts: boolean[]; contextual: boolean[]; licensed?: boolean;
    previousHash?: string; nextHash?: string }[];
};
type Source = { id: Id<"parts">; from: number; licensed: boolean; alternative?: Id<"books"> };
export type Scene = { first: number; count: number; source?: Source };
export type Script = Scene & {
  rest?: boolean;
  hashes?: string[]; texts?: string[]; previous?: string; next?: string;
  previousHash?: string; nextHash?: string;
  audition?: { title?: string; samples: string[] };
};

export function validateSelection(input: Selection) {
  if (input.chapters[0] !== 0 || input.chapters.some((s,i) =>
    s >= input.passages.length || (i > 0 && s <= input.chapters[i - 1]))) throw new ConvexError("invalid_input");
  if (input.passages.reduce((n, p) => n + p.count, 0) > 750_000) throw new ConvexError("too_large");
}

// Each returned group is independently editable. Never stitch a partial breath from
// one chapter to a different production, even if both neighboring hashes match.
type PlanSelection = Selection & { performance?: string[]; edges?: { previous?: string; next?: string } };

function align(candidate: Candidate, input: PlanSelection) {
  const hashes = candidate.parts.flatMap(p => p.hashes);
  const performance = candidate.parts.flatMap(p => p.hashes.map((_, i) => p.performance?.[i]));
  const cuts = candidate.parts.flatMap(p => p.cuts).concat(true);
  const contextual = candidate.parts.flatMap(p => p.contextual);
  const locations = candidate.parts.flatMap(p => p.hashes.map((_, from) => ({
    id: p.id, from, licensed: p.licensed ?? !!candidate.parent,
    alternative: candidate.work && candidate.work !== input.work ? candidate.id : undefined,
  })));
  // Direction may have seen a neighbor whose audio later failed or expired.
  // Its digest confirms the context without granting access to the neighbor.
  const previous = candidate.parts.flatMap(p => p.hashes.map((_, i) => p.hashes[i - 1] ?? p.previousHash));
  const next = candidate.parts.flatMap(p => p.hashes.map((_, i) => p.hashes[i + 1] ?? p.nextHash));
  const offset = candidate.exactOffset;
  const mapping = offset === undefined ? matchPassages(hashes, input.passages.map(p => p.hash))
    : input.passages.map((p, j) => hashes[j - offset] === p.hash ? j - offset : null);
  const boundaries = new Set(input.chapters);
  const safe = reusableRanges(mapping.map((i,j) => {
    // A recast or a pronunciation correction invalidates only the containing
    // edit group. Never substitute an unverified old take for a directed one.
    if (i !== null && performance[i] !== input.performance?.[j]) return null;
    if (i !== null && boundaries.has(j) && !cuts[i]) return null;
    if (i === null || !contextual[i]) return i;
    if (input.edges && boundaries.has(j) && previous[i] !== (j === 0 ? input.edges.previous : undefined)) return null;
    if (input.edges && (j + 1 === mapping.length || boundaries.has(j + 1)) &&
        next[i] !== (j + 1 === mapping.length ? input.edges.next : undefined)) return null;
    if (!boundaries.has(j) && input.passages[j - 1].hash !== previous[i]) return null;
    if (j + 1 < mapping.length && !boundaries.has(j + 1) && input.passages[j + 1].hash !== next[i]) return null;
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

// Keep one source for each safely editable interval. Even a take tied with
// today's best edit can complete a later chapter without paying for it twice.
type Takes = {
  narrator: string;
  parent?: Id<"books">;
  cast: Cast;
  ranges: Map<number, Map<number, Scene>>;
};

function choose(costs: Float64Array, first: Takes, second?: Takes) {
  const length = costs.length - 1;
  const scores = new Float64Array(length + 1);
  const choices = new Array<Scene | undefined>(length);
  const pools = second ? [first, second] : [first];
  for (let i = length - 1; i >= 0; i--) {
    scores[i] = scores[i + 1];
    for (const pool of pools) {
      const options = pool.ranges.get(i);
      if (!options) continue;
      for (const group of options.values()) {
        const end = i + group.count;
        const score = costs[end] - costs[i] + scores[end];
        if (score > scores[i]) {
          scores[i] = score;
          choices[i] = group;
        }
      }
    }
  }
  const groups: Scene[] = [];
  for (let i = 0; i < length;) {
    const group = choices[i];
    if (group) groups.push(group);
    i += group?.count ?? 1;
  }
  return { groups, score: scores[0] };
}

export class Planner {
  private takes: Takes[] = [];
  private groups: Scene[] = [];
  private costs: Float64Array;
  private cast?: Cast;
  private parent?: Id<"books">;
  private narrator?: string;
  private score = 0;

  constructor(private input: PlanSelection) {
    this.costs = new Float64Array(input.passages.length + 1);
    input.passages.forEach((p, i) => { this.costs[i + 1] = this.costs[i] + p.count; });
    this.narrator = input.narrator;
  }

  get full() { return this.score === this.costs[this.costs.length - 1]; }

  include(candidate: Candidate) {
    if (this.full || (this.input.narrator && this.input.narrator !== candidate.narrator)) return;
    const { groups, score } = align(candidate, this.input);
    if (candidate.work && candidate.work !== this.input.work) {
      // A few pieces of boilerplate cannot establish that these are the same book.
      const shorter = Math.min(this.input.passages.length, candidate.parts.reduce((n, p) => n + p.hashes.length, 0));
      const matching = groups.reduce((n, group) => n + group.count, 0);
      if (matching < 4 || matching < shorter * 0.7 || score < 64) return;
    }
    const hasPersonalTake = !candidate.parent || candidate.parts.some(part => part.licensed === false);
    if (!score && !hasPersonalTake) return;
    const personal = groups.filter(g => !g.source?.licensed);
    if (hasPersonalTake) this.add(candidate, personal);
    const shared = groups.filter(g => g.source?.licensed);
    if (shared.length && candidate.parent) this.add(candidate, shared, candidate.parent);
  }

  private add({ narrator, cast }: Candidate, groups: Scene[], parent?: Id<"books">) {
    let pool: Takes | undefined;
    for (const take of this.takes) {
      if (take.parent !== parent || take.narrator !== narrator) continue;
      const merged = compatibleCast(take.cast, cast);
      if (!merged) continue;
      take.cast = merged;
      pool = take;
      break;
    }
    if (!pool) {
      pool = { narrator, cast, parent, ranges: new Map() };
      this.takes.push(pool);
    }
    // Earlier or later chapters can teach the director a new character or reading.
    if (!parent && (!this.cast || this.narrator === narrator)) {
      this.cast = this.cast ? compatibleCast(this.cast, cast) ?? this.cast : cast;
      this.narrator = narrator;
    }
    let changed = false;
    for (const group of groups) {
      const lengths = pool.ranges.get(group.first) ?? new Map<number, Scene>();
      if (lengths.has(group.count)) continue;
      lengths.set(group.count, group);
      pool.ranges.set(group.first, lengths);
      changed = true;
    }
    if (!changed) return;
    // Prefer a compatible personal cast on equal coverage, including when
    // only the licensed take provides audio for this particular chapter.
    if (!parent) this.consider(pool, pool.cast);
    // A recording may depend on at most one revocable grant. Don't copy
    // unrelated production notes from an unselected catalog master.
    for (const other of this.takes) {
      if (other.narrator !== narrator || !!other.parent === !!parent) continue;
      const [personal, shared] = parent ? [other, pool] : [pool, other];
      const mixed = compatibleCast(personal.cast, shared.cast);
      if (mixed) this.consider(personal, mixed, shared);
    }
    if (parent) this.consider(pool, pool.cast);
  }

  private consider(first: Takes, cast: Cast, second?: Takes) {
    const { groups, score } = choose(this.costs, first, second);
    if (score <= this.score) return;
    this.groups = groups;
    this.score = score;
    this.cast = cast;
    this.narrator = first.narrator;
    this.parent = groups.some(group => group.source?.licensed) ? first.parent ?? second?.parent : undefined;
  }

  result() {
    const { input, cast, parent, narrator } = this;
    const sources = new Array<Source | undefined>(input.passages.length);
    for (const { first, count, source } of this.groups) {
      for (let i = 0; i < count; i++) sources[first + i] = { ...source!, from: source!.from + i };
    }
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

export function plan(input: PlanSelection, candidates: Candidate[]) {
  const planner = new Planner(input);
  for (const candidate of candidates) planner.include(candidate);
  return planner.result();
}

// Reserve room for later speakers even when the first chapter has long paragraphs.
// Short excerpts include a few adjacent turns so a reply has some context.
export function castingSamples(texts: string[]) {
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

export const rest = (text: string) => /^[\p{P}\s☆★⋆✧✦◇◆]+$/u.test(text);

export function scripts(input: Pick<Order, "chapters" | "texts" | "passages" | "title">, scenes: Scene[], needsCast: boolean): Script[] {
  const { texts = [] } = input;
  const chapters = new Set(input.chapters);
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
      previousHash: chapters.has(first) ? undefined : input.passages[first - 1].hash,
      nextHash: chapters.has(end) ? undefined : input.passages[end]?.hash,
    };
    if (needsCast) {
      needsCast = false;
      const samples = castingSamples(texts.filter(text => text && !rest(text)));
      scene.audition = { title: input.title, samples: samples.length ? samples : [texts[first]] };
    }
    return scene;
  });
}
