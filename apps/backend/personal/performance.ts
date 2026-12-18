import { rest, type Scene } from "../convex/planning";
import { splitPassages } from "../convex/director";
import { dialogueRequest, SynthesisError } from "../convex/synthesis";
import { sha, type Transcript } from "./book";
import { compileReadings } from "./readings";
import { check, type Score } from "./series";

export type Part = Score["passages"][number]["cues"][number] & {
  passageIndex: number;
  voiceId: string;
  text: string;
};

// Materialize only the selected range in memory. The work identity, source
// hashes, context, and positions used by the iPhone always refer to the EPUB.
export function project(book: Transcript, score: Score) {
  check(
    book.editionID === score.editionID &&
      book.work === score.work &&
      book.language === score.language &&
      book.model === score.model,
  );
  const voices = new Map(score.cast.roles.map((r) => [r.roleId, r.voiceId]));
  const adjustments = new Map(score.tuning.map((t) => [t.roleId, t]));
  const speak = compileReadings(score.rules);
  const original = book.texts.map((text, i) => {
    const row = score.passages[book.offset + i];
    check(row?.hash === book.passages[i].hash);
    if (!row.cues.length) {
      check(rest(text));
      return [];
    }
    const pieces = splitPassages([text]);
    check(pieces.length === row.cues.length);
    const parts: Part[] = [];
    for (const [n, piece] of pieces.entries()) {
      const cue = row.cues[n],
        voiceId = voices.get(cue.roleId);
      check(voiceId);
      const last = parts.at(-1);
      if (last && last.roleId === cue.roleId && last.pause === "none" && cue.delivery === "neutral") {
        last.text += piece.text;
        last.pause = cue.pause;
        last.dependsOnContext ||= cue.dependsOnContext;
      } else parts.push({ ...cue, voiceId, text: piece.text, passageIndex: i });
    }
    check(parts.map((p) => p.text).join("") === text);
    return parts;
  });
  const rows = original.map((spans) => speak(spans, book.offset));
  const performance = rows.map((spans, i) =>
    sha(
      JSON.stringify([
        "performance-v1",
        score.engine,
        score.model,
        score.language,
        book.passages[i].hash,
        score.dictionaries,
        spans.map((s) => [
          s.voiceId,
          s.roleId,
          s.text,
          s.delivery,
          s.pause,
          s.dependsOnContext,
          adjustments.get(s.roleId),
        ]),
      ]),
    ),
  );
  function scene(first: number, count: number) {
    const parts = rows
      .slice(first, first + count)
      .flat()
      .map((s) => ({ ...s, passageIndex: s.passageIndex - first }));
    if (parts.length) dialogueRequest(parts, book.language, "", "", true);
    return parts;
  }
  function fit(part: Scene): Scene[] {
    if (part.source) return [part];
    try {
      scene(part.first, part.count);
      return [part];
    } catch (err) {
      if (!(err instanceof SynthesisError)) throw err;
      check(part.count > 1, "This passage exceeds the dialogue limit after pronunciation edits. Shorten its cues.");
      const half = Math.floor(part.count / 2);
      return [
        ...fit({ first: part.first, count: half }),
        ...fit({ first: part.first + half, count: part.count - half }),
      ];
    }
  }
  return { score, rows, original, performance, scene, fit };
}
export type Performance = ReturnType<typeof project>;
