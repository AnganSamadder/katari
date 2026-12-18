import { resolve } from "node:path";
import { review } from "./review";
import { audition, listen, pick } from "./audition";
import { type Transcript } from "./book";
import { type parseCommand } from "./commands";
import { directVolume, directionCalls, investigate, reviewPoints } from "./direction";
import { infinityDraft, inherit, parsePrivate, revise } from "./edit";
import { connectDirector, type Billing } from "./inference";
import { session } from "./progress";
import { overlay, readingKey } from "./readings";
import { infinityVoice, retirement } from "../retirements";
import { check, openSeries, seedScore, type Score, type Series } from "./series";
import { vocabulary } from "./vocabulary";
import { checkRoster } from "./voices";

export type Command = ReturnType<typeof parseCommand>;
export type Access = {
  profile: string;
  key: () => Promise<string>;
  billing: () => Promise<Billing>;
  prompt: (label: string) => Promise<string>;
};

function warnAboutReplacements(source: Score, next: Score) {
  const rules = new Map(next.rules.map((r) => [readingKey(r), r]));
  let changed = false;
  for (const old of source.cast.roles) {
    const updated = next.cast.roles.find((r) => r.roleId === old.roleId);
    if (updated && updated.voiceId !== old.voiceId) {
      console.log("Voice change", old.roleId, old.voiceId, "→", updated.voiceId);
      changed = true;
    }
  }
  for (const r of source.rules) {
    if (r.mode !== "say" && r.mode !== "keep") continue;
    const choice = rules.get(readingKey(r));
    if (choice?.mode === r.mode && r.spoken === choice.spoken) continue;
    changed = true;
    console.log(
      "Reading change",
      r.form,
      r.roleId ?? "all speakers",
      r.mode === "keep" ? r.form : r.spoken,
      "→",
      choice ? (choice.mode === "keep" ? choice.form : choice.spoken) : "removed with previous voice",
    );
  }
  return changed;
}

export function report(book: Transcript, series: Series, cmd: Command) {
  const { score, revision, approved, stale } = series;
  const identityConflicts = score ? series.identityConflicts(score) : [];
  const returning = series.prior.roles.map((r) => r.roleId).filter((id) => !identityConflicts.includes(id));
  const cast =
    score?.cast.roles
      .filter((r) => !cmd.role || r.roleId === cmd.role)
      .map((r) => ({
        ...r,
        ...retirement(r.voiceId),
        infinity: infinityVoice(r.voiceId)?.name,
        returning: returning.includes(r.roleId),
        sample: score.samples.find((t) => t.roleId === r.roleId),
        portrayal: score.portrayals.find((p) => p.roleId === r.roleId),
        tuning: score.tuning.find((t) => t.roleId === r.roleId),
      })) ?? [];
  const words = score
    ? reviewPoints(book, score)
        .filter((r) => (!cmd.term || r.form === cmd.term) && (!cmd.role || r.roleId === cmd.role))
        .map(({ rule, localOccurrence: _, ...point }) => ({
          ...rule,
          ...point,
          alternative:
            rule.alternative === rule.spoken || rule.alternative === rule.form ? undefined : rule.alternative,
        }))
    : [];
  const data = {
    identityConflicts,
    prepared: !!score,
    approved,
    revision,
    stale,
    hash: series.hash,
    passages: book.passages.length,
    similar: score ? vocabulary(book).similar(score.cast.roles.flatMap((r) => r.aliases)) : [],
    returning,
    cast,
    nameCount: score?.regulars.length ?? 0,
    regulars: score?.regulars,
    words,
    uncertain:
      score?.passages.flatMap((p, i) =>
        p.cues.flatMap((cue, n) => (cue.uncertain ? [{ at: i + 1, span: n + 1 }] : [])),
      ) ?? [],
    unresolved: words.filter((w) => w.mode === "suggest" || w.mode === "check").length,
  };
  if (cmd.json) return console.log(JSON.stringify(data));
  console.log(
    "Series revision",
    revision,
    "·",
    score ? (approved ? "Approved" : "Draft") : "Run prepare to direct this edition.",
  );
  if (stale) console.log("Newer series choices are available. Refresh before revising this edition.");
  if (!score)
    return console.log(returning.length, "returning speakers.", directionCalls(book), "planned direction requests.");
  for (const id of identityConflicts)
    console.log(
      "Identity conflict",
      id,
      "· use revise to correct the recurring names or remove this ID from regulars before approval.",
    );
  for (const c of cast) {
    const names = score.regulars.find((p) => p.roleId === c.roleId)?.names;
    console.log(
      c.roleId,
      c.voiceId,
      c.infinity ? "· Infinity " + c.infinity : "",
      c.returning ? "(returning)" : "",
      c.roleId === "narrator" ? "· series narrator" : names ? "· remember " + names.join(", ") : "· this book",
      c.replacement ? "· retires " + c.retires + " · audition " + c.replacement : "",
    );
    if (cmd.role && c.portrayal) {
      const p = c.portrayal;
      console.log(p.register, "·", p.pace, "·", p.phrasing, "· under pressure", p.pressure);
    }
  }
  if (data.uncertain.length && !cmd.term)
    console.log(
      "Uncertain speaker, using narrator (passage/span)",
      data.uncertain.map((p) => p.at + "/" + p.span).join(", "),
    );
  for (const item of data.similar)
    if (!cmd.term && !cmd.role) console.log("Check spelling", item.form, "near", item.similar, "in passage", item.at);
  for (const w of words)
    console.log(
      w.form,
      "·",
      w.roleId,
      "×",
      w.count,
      "· passage",
      w.at,
      w.occurrence ? "occurrence " + w.occurrence : "",
      w.meaning ?? "",
      "·",
      w.mode,
      w.mode === "keep" ? w.form : w.spoken,
      "·",
      w.basis,
      w.alternative && (w.mode === "check" || w.mode === "suggest") ? "· alternative " + w.alternative : "",
    );
  console.log(
    data.unresolved,
    "unconfirmed word and voice combinations. Unconfirmed spellings stay out of recordings.",
  );
}

export async function workshop(cmd: Command, book: Transcript, series: Series, access: Access) {
  const { action, billing, seed, edits } = cmd;
  const run = session(series.directory, book.editionID);
  async function confirm(phrase: string) {
    const ok = (await access.prompt("Type " + phrase + " to proceed or press Return to cancel · ")) === phrase;
    if (!ok) console.log("Cancelled.");
    return ok;
  }
  if (action === "guide") return report(book, series, cmd);
  if (action === "listen") return listen(book, series, access.profile, cmd.passage!);
  check(!(await run.hold()), "Check provider usage, then run reconcile for this edition.");
  if (action === "recast") {
    const source = await openSeries(access.profile, book, cmd.fromSeries);
    check(
      source.id !== series.id && !series.score && !series.revision,
      "Choose a new production name for the Infinity draft.",
    );
    // An approved volume stays playable after a later book updates the series.
    // Fork its snapshot directly. Refreshing it would revoke the old approval.
    check(
      source.score && (source.approved || !source.stale),
      "Open or refresh the source draft for this edition before recasting.",
    );
    check(
      !(await session(source.directory, book.editionID).hold()),
      "Reconcile the original guide before recasting.",
    );
    await series.save(infinityDraft(book, source.score));
    console.log("Created a separate draft. Audition each replacement and recheck its readings before approval.");
    return report(book, series, cmd);
  }
  if (action === "prepare") {
    if (series.score) {
      check(!seed, "An existing draft or approved guide is protected. Use revise or choose another production.");
      return report(book, series, cmd);
    }
    if (seed) {
      const source = seedScore(book, await parsePrivate(resolve(seed)));
      const next = inherit(series, source);
      if (warnAboutReplacements(source, next) && !(await confirm("IMPORT " + series.revision))) return;
      await series.save(next);
      console.log("Verified the saved directions offline. Original files are unchanged.");
    } else {
      console.log("Send the title, cast and full text in sections to OpenAI using", billing, book.model);
      console.log("Up to", directionCalls(book), "requests. Confirm you have permission to send this text.");
      console.log(
        billing === "api"
          ? "Separate API billing applies."
          : "Uses your plan allowance. Check optional credit spending in ChatGPT.",
      );
      if (!(await confirm("DIRECT " + billing.toUpperCase() + " " + book.passages.length))) return;
      const { voices: roster } = await checkRoster(await access.key(), book.language, { series: true });
      const send = await connectDirector(await access.billing(), book.model);
      await directVolume(series, book, roster, send, (n, total) => console.log("Directed section", n, "of", total));
    }
    return report(book, series, cmd);
  }
  const score = series.score;
  check(score, "Run prepare on this edition first.");
  if (action === "refresh") {
    if (!series.stale) return console.log("Already using this revision.");
    const next = inherit(series, score);
    warnAboutReplacements(score, next);
    if (!(await confirm("REFRESH " + series.revision))) return;
    await series.save(next, true);
    return report(book, series, cmd);
  }
  check(
    !series.stale || !["research", "pick", "revise", "audition"].includes(action),
    "The series changed. Refresh this direction before editing or creating comparisons.",
  );
  if (action === "pick") return pick(cmd, book, series, access);
  if (action === "review") return review(cmd, book, series, access);
  if (action === "audition") return audition(cmd, book, series, access);
  if (action === "revise") {
    const { next, affected, linking } = revise(book, score, await parsePrivate(resolve(edits!)), series);
    if (linking && warnAboutReplacements(score, next) && !(await confirm("LINK " + series.revision))) return;
    await series.save(next);
    return console.log(
      affected,
      "passage(s) changed. Run estimate to include any inseparable neighbors. No audio was changed.",
    );
  }
  if (action === "research") {
    const candidates = new Map<string, (typeof score.rules)[number]>();
    for (const { rule } of reviewPoints(book, score)) {
      if ((rule.mode === "suggest" || rule.mode === "check") && !rule.source && (!cmd.term || rule.form === cmd.term))
        candidates.set(rule.form, rule);
      if (candidates.size === cmd.limit) break;
    }
    if (!candidates.size) return console.log("No new terms to research.");
    console.log("OpenAI web search will receive the title, language and these terms.", ...candidates.keys());
    console.log(
      "Search and model usage apply under",
      billing,
      "billing. No book passages or audio will be submitted.",
    );
    if (!(await confirm("RESEARCH " + billing.toUpperCase() + " " + candidates.size))) return;
    const send = await connectDirector(await access.billing(), book.model);
    for (const rule of candidates.values()) {
      await run.perform("research", async () => {
        const examined = await investigate(book, rule, send);
        if (examined !== rule)
          await series.save({ ...series.score!, rules: overlay(series.score!.rules, [examined]) });
        console.log(rule.form, examined === rule ? "No verified search URL." : "Source saved for review.");
      });
    }
    return;
  }
  if (action === "approve") {
    if (series.approved) return console.log("Already approved.");
    report(book, series, cmd);
    check(
      !score.cast.roles.some((r) => retirement(r.voiceId)),
      "Recast retiring voices before approving this draft.",
    );
    const newVoices = score.cast.roles.filter(
      (r) =>
        infinityVoice(r.voiceId) &&
        !score.samples.some((s) => s.roleId === r.roleId && s.voiceId === r.voiceId) &&
        !series.prior.roles.some((p) => p.roleId === r.roleId && p.voiceId === r.voiceId),
    );
    if (newVoices.length)
      console.log(
        "Listen to these Infinity roles before confirming. No selected take is saved for",
        ...newVoices.map((r) => r.roleId),
      );
    console.log("Confirm you reviewed the cast and active readings. Only confirmed series choices carry forward.");
    const heard = newVoices.length ? "HEARD " + newVoices.length + " " : "";
    if (await confirm(heard + "APPROVE " + series.hash!.slice(0, 10))) await series.approve();
    return;
  }
  check(false, "Unknown series action.");
}
