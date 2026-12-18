import { join } from "node:path";
import { infinityVoice } from "../retirements";
import { z } from "zod";
import { characterCount, delivery, dialogueRequest, renderScene, SynthesisError, wav } from "../convex/synthesis";
import { sha, type Transcript } from "./book";
import { requireVoiceBalance } from "./commands";
import { reviewPoints } from "./direction";
import { replaceVoice, revise } from "./edit";
import { mixScene, playbackStarts } from "./mix";
import { project, type Part } from "./performance";
import { openLibrary, reuse } from "./render";
import { loadData, session } from "./progress";
import { compileReadings, overlay, phonetic, reading, roleId, type Reading } from "./readings";
import { check, type Score, type Series } from "./series";
import { clip, privateDirectory, readAudio, save } from "./storage";
import { checkRoster } from "./voices";
import type { Access, Command } from "./workshop";

const digest = clip.shape.sha256;
export const auditionIndex = z.strictObject({
  hash: digest,
  flipped: z.boolean(),
  replacementOnly: z.boolean().optional(),
  role: roleId.optional(),
  voice: z
    .string()
    .regex(/^[a-zA-Z0-9_-]{1,80}$/)
    .optional(),
  delivery: delivery.optional(),
  rule: reading.optional(),
  scenes: z
    .array(
      z.strictObject({
        passage: z.int().positive(),
        count: z.int().positive().max(32),
        roles: z.array(roleId),
        term: z.string().optional(),
        samples: z.array(digest).min(1).max(2),
      }),
    )
    .min(1)
    .max(2),
});
export const sampleIndex = z.strictObject({
  clip,
  characters: z.int().positive(),
  billed: z.number().nonnegative().nullable(),
});

function sample(parts: Part[], score: Score, solo?: string) {
  if (solo) parts = parts.filter((p) => p.roleId === solo);
  const tuning = score.tuning.filter((t) => parts.some((s) => s.roleId === t.roleId));
  let request;
  try {
    request = dialogueRequest(parts, score.language, "", "", true);
  } catch (err) {
    if (!(err instanceof SynthesisError)) throw err;
    check(false, "Choose a shorter exchange, up to 2,000 characters including cues and at most ten voices.");
  }
  const hash = sha(JSON.stringify(["audition-v1", request, parts.map((p) => p.roleId), tuning, score.dictionaries]));
  return { hash, parts, tuning, characters: characterCount(request) };
}

export function auditionVoice(book: Transcript, score: Score, { voice, role }: { voice?: string; role?: string }) {
  if (!voice) return;
  check(role);
  const candidate = structuredClone(score);
  replaceVoice(
    candidate,
    role,
    score.voices.find((v) => v.voiceId === voice) ?? {
      voiceId: voice,
      language: book.language,
      style: infinityVoice(voice)?.style ?? "Auditioned voice",
    },
  );
  return project(book, candidate);
}

type Window = { first: number; count: number; rule?: Reading; role?: string };
function windows(book: Transcript, score: Score, cmd: Command) {
  const points = reviewPoints(book, score, cmd.passage);
  const { original, rows } = project(book, score);
  const choices: Window[] = [];
  if (cmd.term) {
    const matches = points.filter((r) => r.form === cmd.term && (!cmd.role || r.roleId === cmd.role));
    const word = matches.find((r) => !cmd.occurrence || cmd.occurrence === r.occurrence);
    check(word, "No matching term in this voice. Check the spelling and passage.");
    check(
      cmd.occurrence ||
        !matches.some((r) => r !== word && r.at === word.at && r.roleId === word.roleId && r.occurrence),
      "This line has multiple meanings. Choose --role, --passage and --occurrence from the guide.",
    );
    const rule = { ...word.rule, occurrence: word.localOccurrence };
    if (cmd.alternative) {
      check(
        (rule.mode === "suggest" || rule.mode === "check") &&
          rule.alternative &&
          rule.alternative !== rule.form &&
          rule.alternative !== rule.spoken,
        "This word has no second unconfirmed reading in that voice.",
      );
      rule.spoken = rule.alternative;
      delete rule.alternative;
    }
    choices.push({
      first: (cmd.passage ?? word.at) - 1,
      count: 1,
      rule,
      role: word.roleId,
    });
  } else if (cmd.passage) {
    if (cmd.through) {
      const count = cmd.through - cmd.passage + 1;
      const first = cmd.passage - 1;
      check(cmd.through <= rows.length && count <= 32, "Choose a range of up to 32 passages in this book.");
      check(!book.chapters.some((c) => c > first && c < first + count), "Keep the exchange inside one chapter.");
      const turns = rows.slice(first, first + count);
      check(
        turns.every((row) => row.length),
        "Keep the exchange on one side of a silent break.",
      );
      choices.push({ first, count });
    } else {
      for (const at of cmd.contrast ? [cmd.passage, cmd.contrast] : [cmd.passage]) {
        check(
          original[at - 1]?.some((s) => !cmd.role || s.roleId === cmd.role),
          "No such speaking turn.",
        );
        choices.push({ first: at - 1, count: 1 });
      }
    }
  } else if (cmd.role) {
    const options = original
      .flatMap((spans, first) => {
        const turn = spans.find((p) => p.roleId === cmd.role && p.delivery !== cmd.delivery);
        if (!turn) return [];
        const emphasis =
          !["quiet", "warm", "neutral", "calm", "restrained", "thoughtful", "dry"].includes(turn.delivery) ||
          /[!！]/u.test(turn.text);
        const weight =
          Math.abs([...turn.text].length - 55) + (spans.length - 1) * 55 + (turn.text.length < 9 ? 120 : 0);
        return [{ first, count: 1, emphasis, weight }];
      })
      .sort((a, b) => a.weight - b.weight);
    for (const energy of [false, true]) {
      const best = options.find((p) => p.emphasis === energy);
      if (best) choices.push(best);
    }
    check(choices.length, "No matching line with different delivery. Check the speaker ID.");
  } else {
    // Look for an exchange, a narrator and a difficult word together. A
    // contiguous window cannot cross a chapter boundary or a silent break.
    const chapters = new Set(book.chapters);
    const priority = new Set(
      points.filter((w) => w.rule.mode === "suggest" || w.rule.mode === "check").map((w) => w.at - 1),
    );
    const candidates = [];
    for (let i = 0; i < rows.length; i++) {
      let size = 0,
        term = false;
      const speakers = new Set<string>();
      for (let j = i; j < Math.min(i + 3, rows.length); j++) {
        if (!rows[j].length || (j > i && chapters.has(j))) break;
        for (const part of rows[j]) {
          speakers.add(part.roleId);
          size += characterCount(dialogueRequest([part], book.language));
        }
        if (size > Math.min(2000, cmd.characters!) || speakers.size > 10) break;
        term ||= priority.has(j);
        const weight =
          120 * speakers.size + (speakers.has("narrator") ? 60 : 0) + (term ? 130 : 0) - Math.abs(size - 220) / 3;
        candidates.push({ first: i, count: j - i + 1, weight });
      }
    }
    candidates.sort((a, b) => b.weight - a.weight);
    check(candidates[0], "No complete line fits this cap.");
    choices.push(candidates[0]);
  }
  const replacement = auditionVoice(book, score, cmd);
  return choices.map(({ first, count, rule, role }) => {
    const parts = rows
      .slice(first, first + count)
      .flat()
      .map((s) => ({ ...s, passageIndex: s.passageIndex - first }));
    const samples = cmd.replacementOnly ? [] : [sample(parts, score)];
    let auditioned: Reading | undefined;
    if (replacement) {
      check(
        parts.some((p) => p.roleId === cmd.role && p.voiceId !== cmd.voice),
        "Choose a different voice.",
      );
      samples.push(
        sample(replacement.scene(first, count), replacement.score, cmd.replacementOnly ? cmd.role : undefined),
      );
    } else if (cmd.delivery) {
      check(
        parts.some((p) => p.roleId === cmd.role && p.delivery !== cmd.delivery),
        "Choose a different delivery for each selected passage.",
      );
      samples.push(
        sample(
          parts.map((p) => (p.roleId === cmd.role ? { ...p, delivery: cmd.delivery! } : p)),
          score,
        ),
      );
    } else if (rule) {
      const turn = parts.find((p) => p.roleId === role)!;
      const natural =
        rule.mode === "say" &&
        (!rule.alternative || rule.alternative === rule.spoken || rule.alternative === rule.form);
      const edit: Reading = {
        ...rule,
        roleId: role,
        voiceId: turn.voiceId,
        scope: "once",
        at: first + 1,
        spoken:
          natural || rule.mode === "suggest" || rule.mode === "check"
            ? rule.spoken
            : (rule.alternative ?? rule.spoken),
        mode: natural ? "keep" : "say",
      };
      auditioned = edit;
      const change = compileReadings(overlay(score.rules, [edit]));
      const next = change(original[first], book.offset).map((p) => ({ ...p, passageIndex: 0 }));
      samples.push(sample(next, score));
    }
    const distinct = [...new Map(samples.map((s) => [s.hash, s])).values()];
    return {
      auditioned,
      passage: first + 1,
      count,
      roles: [...new Set(samples[0].parts.map((p) => p.roleId))],
      term: cmd.term,
      samples: distinct,
    };
  });
}

export async function savedSample(folder: string, hash: string) {
  const info = await loadData(join(folder, hash + ".json"), sampleIndex);
  if (info) return { ...info, audio: await readAudio(folder, info.clip) };
}

// Reuse the planner's verified scene including inseparable neighbors. This
// copy can be heard and reviewed without paying for a second performance.
export async function listen(book: Transcript, series: Series, profile: string, at: number) {
  check(series.score, "Prepare this book first.");
  const library = await openLibrary(profile, book, series);
  const scene = library.production.scenes.find((s) => s.source && s.first < at && at <= s.first + s.count);
  check(scene, "No verified recording for this passage and draft.");
  const { first, count } = scene;
  const roles = [
    ...new Set(series.score.passages.slice(first, first + count).flatMap((row) => row.cues.map((c) => c.roleId))),
  ];
  check(roles.length, "Choose a spoken passage.");
  const part = await reuse(library, scene);
  const audio = await readAudio(library.directory, part);
  const id = sha(JSON.stringify(["production-v1", series.hash, first, part]));
  const data = sampleIndex.parse({
    clip: part,
    characters: book.passages.slice(first, first + count).reduce((n, p) => n + p.count, 0),
    billed: 0,
  });
  const current = auditionIndex.parse({
    hash: series.hash,
    flipped: false,
    scenes: [{ passage: first + 1, count, roles, samples: [id] }],
  });
  const run = session(series.directory, book.editionID);
  const folder = join(run.dir, "samples");
  await privateDirectory(folder);
  const path = join(folder, part.sha256 + ".wav");
  await save(path, audio);
  await save(join(folder, id + ".json"), JSON.stringify(data));
  await save(join(run.dir, "audition.json"), JSON.stringify(current));
  console.log("Saved passages", first + 1, "through", first + count, "· no provider requests ·", path);
}

export async function audition(cmd: Command, book: Transcript, series: Series, access: Access) {
  const score = series.score!;
  const run = session(series.directory, book.editionID);
  const folder = join(run.dir, "samples");
  const selections = windows(book, score, cmd);
  const samples = new Map(selections.flatMap((s) => s.samples).map((t) => [t.hash, t]));
  const ready = new Map<string, string>();
  for (const [hash] of samples) {
    const saved = await savedSample(folder, hash);
    if (saved) ready.set(hash, saved.clip.sha256);
  }
  const todo = [...samples.values()].filter((t) => !ready.has(t.hash));
  const characters = todo.reduce((n, t) => n + t.characters, 0);
  const scenes = selections.map(({ samples, auditioned: _, ...s }) => ({
    ...s,
    samples: samples.map((t) => t.hash),
  }));
  const flipped = scenes.every((s) => s.samples.length === 2) && scenes[0].samples[1] < scenes[0].samples[0];
  const manifest = auditionIndex.parse({
    hash: series.hash,
    flipped,
    scenes,
    role: cmd.role,
    voice: cmd.voice,
    replacementOnly: cmd.replacementOnly,
    delivery: cmd.delivery,
    rule: selections[0].auditioned,
  });
  const required = [...new Set(todo.flatMap((t) => t.parts.map((p) => p.voiceId)))];
  const cap = cmd.characters!;
  check(
    characters <= cap,
    "This comparison needs " + characters + " input characters. It exceeds your cap. No request sent.",
  );
  if (cmd.json)
    return console.log(
      JSON.stringify({
        characters,
        replacementOnly: cmd.replacementOnly,
        cap,
        requests: todo.length,
        required,
        scenes: selections.map(({ samples, auditioned: _, ...s }) => ({
          ...s,
          variants: samples.map((t) => ({
            saved: ready.has(t.hash),
            characters: t.characters,
            voices: t.parts.map((p) => p.voiceId),
          })),
        })),
      }),
    );
  if (cmd.replacementOnly) console.log("Replacement only. A is the proposed voice. No current-voice comparison.");
  if (todo.length) {
    const key = await access.key();
    const target = required.map(
      (id) =>
        score.voices.find((v) => v.voiceId === id) ?? { voiceId: id, language: book.language, style: "Candidate" },
    );
    const { remaining, balance } = await checkRoster(key, book.language, {
      saved: target,
      assigned: required,
      skipQuota: cmd.skipQuota,
    });
    console.log(balance);
    console.log(
      "Passages",
      scenes
        .filter((s) => s.samples.some((id) => !ready.has(id)))
        .map(({ passage, count }) => (count === 1 ? passage : `${passage}–${passage + count - 1}`))
        .join(", "),
      "·",
      todo.length,
      "v4 requests ·",
      characters,
      "of",
      cap,
      "input characters.",
    );
    console.log("Voice IDs", ...required);
    if (cmd.checkOnly)
      return console.log("Metadata check only. No book text or audio sent. Timed dialogue access is unverified.");
    requireVoiceBalance(remaining);
    console.log("Only these lines go to ElevenLabs. Voice rates may vary. This input limit is not a currency limit.");
    console.log("Confirm the rights and plan terms for this sample. Auditions are kept privately on this Mac.");
    const phrase = "AUDITION " + characters;
    if ((await access.prompt("Type " + phrase + " to proceed or press Return to cancel · ")) !== phrase)
      return console.log("Cancelled.");
    await privateDirectory(folder);
    let billed = 0;
    for (const take of todo) {
      check(
        billed + take.characters <= cap,
        "Reported usage reached the cap. Check the saved samples before continuing.",
      );
      await run.perform("audition", async () => {
        const raw = await renderScene(key, take.parts, book.language, "", "", score.dictionaries);
        const { pcm, timings, frames } = take.tuning.length
          ? mixScene(raw.pcm, raw.timings, raw.segments, take.parts, take.tuning)
          : raw;
        const audio = wav(pcm),
          sha256 = sha(audio);
        const index = sampleIndex.parse({
          characters: take.characters,
          billed: raw.characterCost,
          clip: {
            sha256,
            frames,
            starts: playbackStarts(pcm, timings),
            cuts: timings.map((t) => t.cutBefore),
            hashes: timings.map((t) =>
              sha(
                take.parts
                  .filter((p) => p.passageIndex === t.passage)
                  .map((p) => p.text)
                  .join(""),
              ),
            ),
            contextual: timings.map(() => false),
          },
        });
        await save(join(folder, sha256 + ".wav"), audio);
        await save(join(folder, take.hash + ".json"), JSON.stringify(index));
        ready.set(take.hash, sha256);
        billed += raw.characterCost ?? take.characters;
      });
    }
    console.log("Reported or estimated units for new samples", billed);
  }
  if (cmd.checkOnly) return console.log("All samples are saved. No provider access needed.");
  await save(join(run.dir, "audition.json"), JSON.stringify(manifest));
  for (const s of scenes)
    for (const [i, hash] of (flipped ? [...s.samples].reverse() : s.samples).entries())
      console.log("Passage", s.passage, ["A", "B"][i], join(folder, ready.get(hash) + ".wav"));
  console.log("No choices applied. Listen locally or use review with explicit API billing.");
}

export async function pick(cmd: Command, book: Transcript, series: Series, access: Access) {
  const score = series.score!;
  const run = session(series.directory, book.editionID);
  const manifest = await loadData(join(run.dir, "audition.json"), auditionIndex);
  check(manifest && manifest.hash === series.hash, "Listen to a current audition for this draft before choosing.");
  const selected = Number((cmd.take === "B") !== manifest.flipped);
  const { role, voice, rule, scenes } = manifest;
  check(!cmd.apply || rule, "Choose a scope only for pronunciation auditions.");
  const actor = role ?? rule?.roleId;
  const current = score.cast.roles.find((r) => r.roleId === actor);
  check(actor && current, "Audition a speaker or a term before saving a choice.");
  for (const s of scenes) {
    const digest = s.samples[selected];
    check(digest && (await savedSample(join(run.dir, "samples"), digest)), "Choose an available sample.");
  }
  const edits: Record<string, unknown> = {};
  if (rule) {
    const scope = cmd.apply ?? "once";
    const at = scenes[0].passage;
    if (scope === "series" && actor !== "narrator" && !score.regulars.some((r) => r.roleId === actor))
      console.log(
        "This speaker is local to the book. Add a recurring name before approval to carry the reading forward.",
      );
    // The baseline can already include an accepted phonetic correction.
    check(
      !rule.occurrence || scope === "once",
      "Keep a single occurrence local. A wider rule needs a separate review.",
    );
    const applicable = reviewPoints(
      book,
      { ...score, rules: score.rules.filter((r) => r.mode === "say" || r.mode === "keep") },
      at,
    ).filter((p) => p.form === rule.form && p.roleId === actor);
    const existing =
      applicable.find((p) => p.localOccurrence === rule.occurrence)?.rule ??
      applicable.find((p) => !p.localOccurrence)?.rule;
    const baseline = existing?.mode === "say" ? existing : { ...rule, mode: "keep" };
    const [chosen, other] = selected ? [rule, baseline] : [baseline, rule];
    edits.rules = [
      {
        ...chosen,
        // A/B remains reversible. An absent alternative to a spoken
        // correction is the natural spelling, including numeric forms.
        spoken: chosen.mode === "keep" && phonetic.safeParse(rule.form).success ? rule.form : chosen.spoken,
        alternative: other.mode === "say" ? other.spoken : undefined,
        scope,
        at: scope === "once" ? at : undefined,
        occurrence: scope === "once" ? rule.occurrence : undefined,
        roleId: actor,
        voiceId: current.voiceId,
        basis: "audition",
      },
    ];
  } else if (voice && (selected || manifest.replacementOnly)) {
    const replacement = score.voices.find((v) => v.voiceId === voice) ?? {
      voiceId: voice,
      language: book.language,
      style: infinityVoice(voice)?.style ?? "Auditioned voice",
    };
    edits.recast = [{ roleId: actor, voice: replacement }];
  } else if (manifest.delivery && selected) {
    const changes = [];
    for (const { passage } of scenes) {
      const markers = score.passages[passage - 1].cues;
      for (const [i, cue] of markers.entries()) {
        if (
          cue.roleId !== actor ||
          (i && markers[i - 1].roleId === actor && markers[i - 1].pause === "none" && cue.delivery === "neutral")
        )
          continue;
        changes.push({ at: passage, span: i + 1, cue: { ...cue, delivery: manifest.delivery } });
      }
    }
    edits.cues = changes;
  }
  const { next, affected } = revise(book, score, edits);
  const after = project(book, next);
  for (const scene of scenes) {
    const expected = sample(
      after.scene(scene.passage - 1, scene.count),
      next,
      manifest.replacementOnly ? actor : undefined,
    );
    check(
      expected.hash === scene.samples[selected],
      "A narrower rule or another cue would change this take. Revise the affected line or choose a narrower scope.",
    );
  }
  const chosen = next.cast.roles.find((r) => r.roleId === actor)!;
  const solo = scenes.find((s) => s.roles.length === 1 && s.roles[0] === actor);
  if (solo && !rule) {
    next.samples = next.samples.filter((s) => s.roleId !== actor);
    next.samples.push({
      roleId: actor,
      voiceId: chosen.voiceId,
      editionID: book.editionID,
      digest: solo.samples[selected],
    });
  }
  console.log(
    "Choice",
    cmd.take,
    "·",
    actor,
    chosen.voiceId,
    "·",
    affected,
    "passage(s) would change. No audio will be generated.",
  );
  const phrase = "KEEP " + cmd.take;
  if ((await access.prompt("Type " + phrase + " to save this choice or press Return to cancel · ")) !== phrase)
    return console.log("Cancelled.");
  await series.save(next);
  console.log("Choice saved. Review the guide before approving the recording.");
}
