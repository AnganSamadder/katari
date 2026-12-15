import { z } from "zod";
import { infinityVoice, retirement } from "../retirements";
import { voice } from "../convex/director";
import { LocalError, type Transcript } from "./book";
import { project } from "./performance";
import { compileReadings, overlay, reading, roleId } from "./readings";
import {
  check,
  cue,
  dictionary,
  portrayal,
  privateFile,
  regular,
  seedScore,
  tuning,
  type Score,
  type Series,
} from "./series";

const patch = z.strictObject({
  rules: z.array(reading).max(4096).optional(),
  regulars: z.array(regular).max(39).optional(),
  portrayals: z.array(portrayal).max(40).optional(),
  tuning: z.array(tuning).max(40).optional(),
  dictionaries: z.array(dictionary).max(3).optional(),
  recast: z
    .array(z.strictObject({ roleId, voice: voice.strict() }))
    .max(40)
    .optional(),
  cues: z
    .array(z.strictObject({ at: z.int().positive(), span: z.int().positive(), cue }))
    .max(4096)
    .optional(),
});

export async function parsePrivate(path: string) {
  const text = await privateFile(path);
  try {
    return JSON.parse(text) as unknown;
  } catch {
    throw new LocalError("Use a valid private JSON file.");
  }
}

function replaceByRole<T extends { roleId: string }>(base: T[], edits?: T[]) {
  const rows = new Map(base.map((t) => [t.roleId, t]));
  for (const edit of edits ?? []) rows.set(edit.roleId, edit);
  return [...rows.values()];
}

export function replaceVoice(score: Score, id: string, next: Score["voices"][number]) {
  const current = score.cast.roles.find((r) => r.roleId === id);
  check(current, "This speaker is missing from the cast.");
  if (current.voiceId === next.voiceId) return;
  current.voiceId = next.voiceId;
  const profile = score.portrayals.find((p) => p.roleId === id);
  if (profile) current.description = profile.register;
  score.voices = [...score.voices.filter((v) => v.voiceId !== next.voiceId), next];
  if (score.voices.length > 64)
    score.voices = score.voices.filter((v) => score.cast.roles.some((r) => r.voiceId === v.voiceId));
  // Keep the old pronunciation available for comparison, never as a
  // confirmed reading for a different performer. "keep" selected natural
  // spelling, so audition its alternative against the new baseline.
  score.rules = score.rules.map((r) => {
    if (r.roleId !== id || !r.voiceId) return r;
    return {
      ...r,
      voiceId: next.voiceId,
      spoken: r.mode === "keep" && r.alternative ? r.alternative : r.spoken,
      alternative:
        r.mode === "keep" || r.alternative === r.form || r.alternative === r.spoken ? undefined : r.alternative,
      mode: "check",
      basis: r.basis === "audition" ? "recast" : r.basis,
    };
  });
  score.tuning = score.tuning.filter((t) => t.roleId !== id);
  score.samples = score.samples.filter((t) => t.roleId !== id);
}

// This is a separate, unapproved production. Never apply a per-voice fix
// to a different actor until the reader hears the new comparison.
export function infinityDraft(book: Transcript, source: Score) {
  const next = structuredClone(source);
  const voices = new Map<string, Score["voices"][number]>();
  for (const { roleId, voiceId } of source.cast.roles) {
    const id = retirement(voiceId)?.replacement ?? voiceId;
    const candidate = infinityVoice(id);
    check(
      candidate,
      "No verified Infinity replacement for " + roleId + ". Audition a candidate for this role first.",
    );
    const voice = { voiceId: id, language: book.language, style: candidate.style };
    voices.set(id, voice);
    replaceVoice(next, roleId, voice);
  }
  check(
    voices.size === new Set(source.cast.roles.map((r) => r.voiceId)).size,
    "Two distinct speakers would share a voice. Choose a different candidate for one of them first.",
  );
  next.voices = [...voices.values()];
  return seedScore(book, next);
}

// Inherited choices carry no passage reference into the next edition.
export function inherit(
  series: Series,
  input: Score,
  link?: { ids: ReadonlySet<string>; recast: ReadonlyMap<string, string> },
) {
  const score = structuredClone(input),
    prior = series.forDraft(input, link?.ids);
  // Never switch through a series voice on the way to an explicit choice.
  // A temporary recast would discard the local actor's sample and tuning.
  const different = new Set<string>();
  for (const role of prior.roles) {
    const existing = score.cast.roles.find((r) => r.roleId === role.roleId);
    if (!existing) {
      check(
        !score.cast.roles.some((r) => r.aliases.some((name) => role.aliases.includes(name))),
        "A returning speaker has a different role ID. Check the saved cast.",
      );
      score.cast.roles.push(role);
      if (!score.voices.some((v) => v.voiceId === role.voiceId))
        score.voices.push(prior.voices.find((v) => v.voiceId === role.voiceId)!);
    } else {
      existing.aliases = [...new Set([...existing.aliases, ...role.aliases])];
      const final = link?.recast.get(role.roleId);
      if (final && final !== role.voiceId) {
        different.add(role.roleId);
        continue;
      }
      replaceVoice(
        score,
        role.roleId,
        prior.voices.find((v) => v.voiceId === role.voiceId)!,
      );
    }
  }
  if (series.revision) {
    score.tuning = replaceByRole(
      score.tuning,
      prior.tuning.filter((t) => !different.has(t.roleId)),
    );
    score.samples = replaceByRole(
      score.samples,
      prior.samples.filter((t) => !different.has(t.roleId)),
    );
    score.portrayals = replaceByRole(score.portrayals, prior.portrayals);
    score.regulars = replaceByRole(
      score.regulars,
      prior.roles
        .filter((r) => r.roleId !== "narrator")
        .map(({ roleId, aliases }) => {
          const names = score.regulars.find((r) => r.roleId === roleId)?.names ?? [];
          return { roleId, names: [...new Set([...aliases, ...names])] };
        }),
    );
    if (!link) score.dictionaries = prior.dictionaries;
    // A stale draft may have new decisions that have never been promoted.
    // Recasts already deactivated readings tied to a previous voice.
    score.rules = overlay(
      score.rules,
      prior.rules.filter((r) => !r.voiceId || !r.roleId || !different.has(r.roleId)),
    );
  }
  return score;
}

export function revise(book: Transcript, score: Score, edits: unknown, series?: Series) {
  const result = patch.safeParse(edits);
  check(result.success, "Use valid reading, cast and performance edits.");
  const changes = result.data;
  let next = structuredClone(score);
  let linking = false;
  const recast = new Map(changes.recast?.map((item) => [item.roleId, item.voice.voiceId]));
  check(recast.size === (changes.recast?.length ?? 0), "Choose one voice per role in each edit.");
  if (changes.regulars) {
    next.regulars = changes.regulars;
    for (const { roleId, names } of changes.regulars) {
      const role = next.cast.roles.find((r) => r.roleId === roleId);
      check(role);
      role.aliases = [...new Set([...role.aliases, ...names])];
    }

    if (series?.revision) {
      // A newly linked character has not inherited the series choices yet.
      // Replay those first, then apply this edit's explicit overrides.
      const conflicts = new Set(series.identityConflicts(score));
      const linked = new Set(
        changes.regulars
          .map((r) => r.roleId)
          .filter((id) => conflicts.has(id) || !score.regulars.some((r) => r.roleId === id)),
      );
      if (linked.size) {
        next = inherit(series, next, { ids: linked, recast });
        linking = true;
      }
    }
  }
  for (const item of changes.recast ?? []) replaceVoice(next, item.roleId, item.voice);
  for (const item of changes.cues ?? []) {
    const row = next.passages[item.at - 1];
    check(row?.cues[item.span - 1], "Check the passage and span number.");
    row.cues[item.span - 1] = item.cue;
  }
  next.tuning = replaceByRole(next.tuning, changes.tuning);
  next.portrayals = replaceByRole(next.portrayals, changes.portrayals);
  if (changes.dictionaries) next.dictionaries = changes.dictionaries;
  next.rules = overlay(next.rules, changes.rules ?? []);
  const valid = seedScore(book, next);
  const before = project(book, score),
    after = project(book, valid);
  for (const r of changes.rules ?? [])
    if (r.at) {
      const spans = after.original[r.at - 1];
      check(
        spans && compileReadings([r], true)(spans, book.offset).some((s) => s.matches.length),
        "Check the spelling, occurrence and speaker of this passage.",
      );
    }
  const affected = after.performance.filter((h, i) => h !== before.performance[i]).length;
  return { next: valid, affected, linking };
}
