import { lstat, readFile } from "node:fs/promises";
import { join } from "node:path";
import { z } from "zod";
import { castSchema, compatibleCast, splitPassages, voice, type Role } from "../convex/director";
import { delivery } from "../convex/synthesis";
import { rest, selection } from "../convex/planning";
import { LocalError, sha, type Transcript } from "./book";
import { form, overlay, phonetic, reading, readingKey, roleId, wordPattern } from "./readings";
import { privateDirectory, save } from "./storage";

function key(value: string) {
  return value.normalize("NFKC").trim().toLowerCase().replace(/\s+/gu, " ");
}

// The profile owns the directory. Explicit productions let the reader resolve a
// translation or a missing creator without weakening automatic matching.
export function seriesKey(book: Transcript, production?: string) {
  if (production && !key(production)) throw new LocalError("Choose a series name.");
  const author = key(book.author ?? "");
  const prefix = key(book.title).match(
    /^(.+?)(?:[,\s–—:-]+(?:vol(?:ume)?[.]?|book|tome|band)\s*\d+(?:\.\d+)?|[,\s]*第?\d+巻)(?:$|[\s:—–-])/u,
  );
  const series = key(book.series ?? "") || prefix?.[1]?.trim();
  const identity = production
    ? ["manual", key(production)]
    : author && series && !["unknown", "anonymous"].includes(author)
      ? ["series", author, series]
      : ["book", book.work];
  return sha(JSON.stringify(["series-v1", book.language, ...identity]));
}

const digest = selection.shape.work;
export const cue = z.strictObject({
  roleId,
  delivery,
  uncertain: z.boolean().optional(),
  pause: z.enum(["none", "short", "long"]),
  dependsOnContext: z.boolean(),
});
const trait = z
  .string()
  .min(1)
  .max(120)
  .regex(/^[^\[\]<>\p{Cc}]+$/u);
export const portrayal = z.strictObject({ roleId, register: trait, pace: trait, phrasing: trait, pressure: trait });
export const regular = z.strictObject({ roleId, names: z.array(form).min(1).max(8) });
export const tuning = z.strictObject({
  roleId,
  pitch: z.number().min(0.8).max(1.25),
  pace: z.number().min(0.8).max(1.25),
  gain: z.number().min(-9).max(9),
});
export const dictionary = z.strictObject({
  pronunciation_dictionary_id: voice.shape.voiceId,
  version_id: voice.shape.voiceId,
});
const example = z.strictObject({ roleId, voiceId: voice.shape.voiceId, editionID: digest, digest });
export const scoreSchema = z.strictObject({
  version: z.literal(1),
  engine: z.literal("eleven_v4"),
  offset: z.literal(0),
  work: digest,
  editionID: digest,
  model: selection.shape.model,
  language: selection.shape.language,
  voices: z.array(voice).min(1).max(64),
  cast: castSchema,
  passages: z
    .array(z.strictObject({ hash: digest, cues: z.array(cue).max(128) }))
    .min(1)
    .max(30_000),
  samples: z.array(example).max(40).default([]),
  rules: z.array(reading).max(4096).default([]),
  portrayals: z.array(portrayal).max(40).default([]),
  regulars: z.array(regular).max(39).default([]),
  tuning: z.array(tuning).max(40).default([]),
  dictionaries: z.array(dictionary).max(3).default([]),
});
export type Score = z.infer<typeof scoreSchema>;

export function check(ok: unknown, message = "Saved directions do not match this book or cast."): asserts ok {
  if (!ok) throw new LocalError(message);
}

function validate(book: Transcript, score: Score) {
  const { voices, cast, passages } = score;
  check(
    book.editionID === score.editionID &&
      book.work === score.work &&
      book.model === score.model &&
      book.language === score.language &&
      book.offset + book.texts.length <= passages.length,
  );
  const ids = new Set(voices.map((v) => v.voiceId));
  check(
    ids.size === voices.length &&
      voices.every((v) => v.language === "*" || v.language.split("-")[0].toLowerCase() === book.language),
  );
  const roles = new Map(cast.roles.map((r) => [r.roleId, r]));
  check(roles.has("narrator") && roles.size === cast.roles.length && cast.roles.every((r) => ids.has(r.voiceId)));
  check(compatibleCast({ roles: [], pronunciations: [] }, cast));
  for (const list of [score.regulars, score.tuning, score.portrayals]) {
    check(new Set(list.map((r) => r.roleId)).size === list.length && list.every((r) => roles.has(r.roleId)));
  }
  for (const s of score.samples) check(roles.get(s.roleId)?.voiceId === s.voiceId);
  for (const r of score.regulars)
    check(r.roleId !== "narrator" && r.names.every((n) => roles.get(r.roleId)?.aliases.includes(n)));
  for (const r of score.rules) {
    check((!r.at || r.at <= passages.length) && (!r.reference || r.reference <= passages.length));
    if (r.roleId) check(roles.has(r.roleId) && (!r.voiceId || roles.get(r.roleId)?.voiceId === r.voiceId));
  }
  for (const [i, text] of book.texts.entries()) {
    const row = passages[i + book.offset];
    check(row.hash === book.passages[i].hash && row.cues.every((c) => roles.has(c.roleId)));
    check(row.cues.length === (rest(text) ? 0 : splitPassages([text]).length));
  }
}

// Import data only. Neither the book nor an imported score controls provider
// addresses, tools, model choice, payment, or the command used to open the book.
export function seedScore(book: Transcript, input: unknown): Score {
  const result = scoreSchema.safeParse(input);
  check(result.success && !book.offset && book.passages.length === result.data.passages.length);
  const score = result.data;
  validate(book, score);
  const names = new Set(score.rules.filter((r) => !r.roleId && !r.at).map((r) => r.form));
  for (const { name, reading: spoken } of score.cast.pronunciations) {
    if (names.has(name) || !form.safeParse(name).success || !phonetic.safeParse(spoken).success) continue;
    names.add(name);
    if (score.rules.length === 4096) break;
    score.rules.push({ form: name, spoken, mode: "suggest", basis: "inferred", scope: "book" });
  }
  return score;
}

const catalogSchema = z.strictObject({
  version: z.literal(1),
  revision: z.int().nonnegative(),
  editions: z.record(digest, z.strictObject({ hash: digest, base: z.int().nonnegative(), approved: z.boolean() })),
  roles: z.array(castSchema.shape.roles.element).max(2048),
  voices: z.array(voice).max(2048),
  samples: z.array(example).max(2048).default([]),
  portrayals: z.array(portrayal).max(2048).default([]),
  rules: z.array(reading).max(16384),
  tuning: z.array(tuning).max(2048),
  dictionaries: z.array(dictionary).max(3),
});
type Catalog = z.infer<typeof catalogSchema>;

export async function privateBytes(path: string, max: number) {
  const entry = await lstat(path);
  check(
    entry.isFile() && entry.uid === process.getuid!() && !(entry.mode & 0o077) && entry.size <= max,
    "Use a private file owned by your account.",
  );
  return readFile(path);
}

export async function privateFile(path: string, max = 32 * 1024 * 1024) {
  return (await privateBytes(path, max)).toString("utf8");
}

function identityConflicts(catalog: Catalog, draft: Score) {
  const roles = new Map(catalog.roles.map((r) => [r.roleId, r]));
  return draft.regulars
    .filter(({ roleId, names }) => {
      const role = roles.get(roleId);
      return role && !names.some((n) => role.aliases.includes(n));
    })
    .map((r) => r.roleId);
}

function relevant(catalog: Catalog, book: Transcript, draft?: Score, only?: ReadonlySet<string>) {
  const text = book.texts.join("\n");
  // Import and refresh must also check a draft’s existing series decisions.
  // They may refer to names or terms that are absent from this volume.
  const regulars = new Set(draft?.regulars.map((r) => r.roleId));
  const saved = new Set(draft?.rules.filter((r) => r.scope === "series").map(readingKey));
  const conflicts = new Set(draft && identityConflicts(catalog, draft));
  const roles = catalog.roles.filter((r) => {
    if (only && !only.has(r.roleId)) return false;
    if (r.roleId === "narrator") return true;
    // A shared ID does not establish identity. Keep the local character
    // editable on refresh. Promotion checks the permanent names again.
    if (conflicts.has(r.roleId)) return false;
    if (regulars.has(r.roleId)) return true;
    const local = draft?.cast.roles.find((actor) => actor.roleId === r.roleId);
    if (local && !local.aliases.some((name) => r.aliases.includes(name))) return false;
    return r.aliases.some((name) => text.includes(name) && wordPattern(name).test(text));
  });
  const active = new Set(roles.map((r) => r.roleId));
  return {
    roles,
    voices: catalog.voices.filter((v) => roles.some((r) => r.voiceId === v.voiceId)),
    rules: catalog.rules
      .filter((r) => (r.roleId ? active.has(r.roleId) : !only) && (text.includes(r.form) || saved.has(readingKey(r))))
      .map(({ reference: _reference, ...r }) => r),
    samples: catalog.samples.filter((t) => active.has(t.roleId)),
    portrayals: catalog.portrayals.filter((t) => active.has(t.roleId)),
    tuning: catalog.tuning.filter((t) => active.has(t.roleId)),
    dictionaries: catalog.dictionaries,
  };
}
export type Prior = ReturnType<typeof relevant>;

function promote(current: Catalog, score: Score): Catalog {
  const roles = new Map(current.roles.map((r) => [r.roleId, r]));
  const additions: Role[] = [];
  for (const r of score.cast.roles) {
    const names = score.regulars.find((it) => it.roleId === r.roleId)?.names;
    if (r.roleId !== "narrator" && !names) continue;
    const existing = roles.get(r.roleId);
    if (existing && names)
      check(
        names.some((n) => existing.aliases.includes(n)),
        "Conflicting character identity. Correct the recurring names or remove this role from regulars with revise.",
      );
    const aliases = [...new Set([...(existing?.aliases ?? []), ...(names ?? [])])];
    check(aliases.length <= 8, "Keep at most eight approved names for a recurring speaker.");
    additions.push({ ...r, aliases });
    roles.set(r.roleId, { ...r, aliases });
  }
  const owners = new Map<string, string>();
  for (const r of roles.values())
    for (const n of [r.roleId, ...r.aliases]) {
      check(!owners.has(key(n)) || owners.get(key(n)) === r.roleId, "Two characters have the same permanent alias.");
      owners.set(key(n), r.roleId);
    }
  const updated = new Set(additions.map((r) => r.roleId));
  const voices = new Map([...current.voices, ...score.voices].map((v) => [v.voiceId, v]));
  const bindings = new Set([...roles.values()].map((r) => r.voiceId));
  return catalogSchema.parse({
    ...current,
    revision: current.revision + 1,
    roles: [...roles.values()],
    voices: [...voices.values()].filter((v) => bindings.has(v.voiceId)),
    samples: [
      ...current.samples.filter((t) => !updated.has(t.roleId)),
      ...score.samples.filter((t) => updated.has(t.roleId)),
    ],
    portrayals: [
      ...current.portrayals.filter((t) => !updated.has(t.roleId)),
      ...score.portrayals.filter((t) => updated.has(t.roleId)),
    ],
    tuning: [
      ...current.tuning.filter((t) => !updated.has(t.roleId)),
      ...score.tuning.filter((t) => updated.has(t.roleId)),
    ],
    rules: overlay(
      current.rules,
      score.rules.filter(
        (r) =>
          r.scope === "series" && (!r.roleId || updated.has(r.roleId)) && (r.mode === "say" || r.mode === "keep"),
      ),
    ).filter((r) => !r.roleId || (roles.has(r.roleId) && (!r.voiceId || roles.get(r.roleId)?.voiceId === r.voiceId))),
    dictionaries: score.dictionaries,
  });
}

// The companion holds its existing profile lock. Write the immutable snapshot
// before atomically moving the pointer, and reject decisions based on stale data.
export async function openSeries(profile: string, book: Transcript, production?: string) {
  const id = seriesKey(book, production);
  const directory = join(profile, "series", id);
  const file = join(directory, "index.json");
  async function read() {
    try {
      return catalogSchema.parse(JSON.parse(await privateFile(file)));
    } catch (err) {
      if ((err as NodeJS.ErrnoException).code === "ENOENT")
        return catalogSchema.parse({
          version: 1,
          revision: 0,
          editions: {},
          roles: [],
          voices: [],
          rules: [],
          tuning: [],
          dictionaries: [],
        });
      throw new LocalError("Cannot verify this series. Restore its private index.");
    }
  }
  let current = await read();
  const entry = () => current.editions[book.editionID];
  let score: Score | undefined;
  if (entry()) {
    const raw = await privateFile(join(directory, entry().hash + ".json"));
    check(sha(raw) === entry().hash);
    score = scoreSchema.parse(JSON.parse(raw));
    validate(book, score);
  }
  async function commit(next: Catalog) {
    check(JSON.stringify(current) === JSON.stringify(await read()), "The series changed. Open the latest version.");
    await save(file, JSON.stringify(next));
    current = next;
  }
  return {
    directory,
    id,
    get stale() {
      return !!entry() && entry().base !== current.revision;
    },
    get score() {
      return score;
    },
    get approved() {
      return !!entry()?.approved;
    },
    get revision() {
      return current.revision;
    },
    get hash() {
      return entry()?.hash;
    },
    prior: relevant(current, book),
    forDraft: (input: Score, only?: ReadonlySet<string>) => relevant(current, book, input, only),
    identityConflicts: (input: Score) => identityConflicts(current, input),
    async save(input: Score, refresh = false) {
      const next = scoreSchema.parse(input);
      check(!book.offset && next.passages.length === book.passages.length);
      validate(book, next);
      const raw = JSON.stringify(next),
        hash = sha(raw);
      if (!refresh && entry()?.hash === hash) return;
      check(
        refresh || !entry() || entry().base === current.revision,
        "The series changed. Refresh this direction before making changes.",
      );
      await privateDirectory(directory);
      await save(join(directory, hash + ".json"), raw);
      const editions = { ...current.editions, [book.editionID]: { hash, base: current.revision, approved: false } };
      await commit({ ...current, editions });
      score = next;
    },
    async approve() {
      check(score && entry() && !book.offset && book.texts.length === score.passages.length);
      if (entry().approved) return;
      check(entry().base === current.revision, "The series changed. Review this draft against the latest cast.");
      const next = promote(current, score);
      next.editions[book.editionID] = { ...entry(), approved: true, base: next.revision };
      await commit(next);
    },
  };
}
export type Series = Awaited<ReturnType<typeof openSeries>>;
