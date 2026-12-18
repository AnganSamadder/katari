import { parseArgs } from "node:util";
import { z } from "zod";
import { delivery } from "../convex/synthesis";
import { LocalError } from "./book";
import type { Estimate } from "./estimate";
import type { Billing } from "./inference";

export const usage = `Katari personal narration · Mac

  scripts/katari-voices login                   Continue with ChatGPT
  scripts/katari-voices status | models | logout
  scripts/katari-voices voices                  Check ElevenLabs quota and English voices
  scripts/katari-voices prepare BOOK.epub [--seed PRIVATE.json]  Direct a volume or import saved directions
  scripts/katari-voices recast BOOK.epub --series NEW [--from-series OLD]   Draft an Infinity cast offline
  scripts/katari-voices guide BOOK.epub [--json]     Review voices, terms and evidence offline
  scripts/katari-voices research BOOK.epub --limit N [--term WORD]   Check candidate sources
  scripts/katari-voices revise BOOK.epub --edits PRIVATE.json       Apply a local correction
  scripts/katari-voices refresh BOOK.epub             Bring an older draft up to date with the series
  scripts/katari-voices audition BOOK.epub --characters N [--role ID] [--term WORD [--alternative]] [--voice ID [--replacement-only]]
                         [--passage N [--through LAST | --contrast OTHER]] [--occurrence N] [--delivery TAG] [--json | --check-only]
  scripts/katari-voices listen BOOK.epub --passage N   Select a saved scene offline for review
  scripts/katari-voices review BOOK.epub --billing api --limit N [--reference PRIVATE.wav]
  scripts/katari-voices pick BOOK.epub --take A|B [--apply once|book|series]   Save an audition choice
  scripts/katari-voices approve BOOK.epub             Lock a reviewed cast and reading guide
  scripts/katari-voices estimate BOOK.epub      Offline. No provider requests
  scripts/katari-voices check BOOK.epub         Check models, quota and voices only
  scripts/katari-voices render BOOK.epub --output VOICES.katariaudio
  scripts/katari-voices combine BOOK.epub PART1.katariaudio PART2.katariaudio ... --output BOOK.katariaudio
  scripts/katari-voices reconcile BOOK.epub     Review an interrupted request
  scripts/katari-voices archive-list            List this profile’s private backups
  scripts/katari-voices archive-saved BOOK.epub Back up previously saved audio for this edition
  scripts/katari-voices archive-retry           Retry pending backups without generating audio
  scripts/katari-voices archive-restore UUID    Recover missing clips in a local recording
  scripts/katari-voices archive-delete UUID     Delete one backup and keep the local recording

  --series NAME            Set a production name on every command to override automatic matching
  --profile NAME           Separate local account (default is personal)
  --billing chatgpt|api    ChatGPT by default. API is billed separately
  --model gpt-6.3-astra|gpt-6.2-sol    Defaults to Astra
  --scope preview|chapter|book         Defaults to a short preview
  --from N                 One-based passage for a preview or chapter
  --review-audio           Check new audio with three separately billed Astra API listeners
                           Includes prepared drafts without approving them for the series
  --retake-characters N    Extra input for retakes and longer readings later in this run (default 0)
  --skip-quota             Use only Voices read for voices, check or audition --check-only
  --json                   Offline estimate, private guide or dry run of an audition

New recordings require KATARI_AUDIOBOOK_URL and approval for private backup in Convex.
Render asks for separate approval before sending book text. Sign-in never starts a recording.`;

const seriesActions = ["prepare", "recast", "guide", "revise", "refresh", "research", "audition", "listen", "review", "pick", "approve"] as const;
export function isSeriesAction(action: string) {
  return seriesActions.some(a => a === action);
}

const file = z.string().min(1).optional();
const passage = z.string().regex(/^[1-9]\d{0,4}$/).transform(Number).optional();
const command = z.strictObject({
  action: z.enum([...seriesActions, "login", "status", "models", "voices", "logout", "estimate", "check", "render", "combine", "reconcile",
    "archive-list", "archive-saved", "archive-retry", "archive-restore", "archive-delete"]),
  path: z.string().min(1).optional(), output: z.string().endsWith(".katariaudio").optional(),
  billing: z.enum(["chatgpt", "api"]).default("chatgpt"),
  profile: z.string().regex(/^[a-zA-Z0-9_-]{1,40}$/).toLowerCase().default("personal"),
  model: z.enum(["gpt-6.3-astra", "gpt-6.2-sol"]).default("gpt-6.3-astra"),
  scope: z.enum(["preview", "chapter", "book"]).default("preview"),
  from: z.string().regex(/^[1-9]\d{0,7}$/).transform(Number).optional().transform(n => n ?? 0),
  json: z.boolean().default(false),
  skipQuota: z.boolean().default(false),
  reviewAudio: z.boolean().default(false),
  retakeCharacters: z.string().regex(/^(0|[1-9]\d{0,5})$/).transform(Number).pipe(z.int().max(750000)).default(0),
  checkOnly: z.boolean().optional(), replacementOnly: z.boolean().optional(), alternative: z.boolean().optional(),
  series: z.string().trim().min(1).max(160).optional(), fromSeries: z.string().trim().min(1).max(160).optional(),
  seed: file, edits: file, reference: file,
  term: z.string().trim().min(1).max(64).optional(), role: z.string().regex(/^[a-z][a-z0-9_-]{0,39}$/).optional(),
  take: z.enum(["A","B"]).optional(), apply: z.enum(["once","book","series"]).optional(),
  occurrence: z.string().regex(/^[1-9]\d{0,4}$/).transform(Number).optional(),
  delivery: delivery.optional(), passage, through: passage, contrast: passage,
  voice: z.string().regex(/^[a-zA-Z0-9_-]{1,80}$/).optional(),
  limit: z.string().regex(/^[1-9]\d?$/).transform(Number).pipe(z.int().max(20)).optional(),
  characters: z.string().regex(/^[1-9]\d{0,3}$/).transform(Number).pipe(z.int().max(5000)).optional(),
});

export function parseCommand(args: string[]) {
  try {
    const { values, positionals, tokens } = parseArgs({ args, strict: true, allowPositionals: true, tokens: true, options: {
      profile: { type: "string" }, billing: { type: "string" }, model: { type: "string" },
      scope: { type: "string" }, from: { type: "string" }, output: { type: "string" }, json: { type: "boolean" },
      "review-audio": { type: "boolean" }, "retake-characters": { type: "string" },
      "skip-quota": { type: "boolean" }, "check-only": { type: "boolean" }, "replacement-only": { type: "boolean" },
      series: { type: "string" }, "from-series": { type: "string" }, seed: { type: "string" }, edits: { type: "string" },
      limit: { type: "string" }, characters: { type: "string" }, term: { type: "string" }, role: { type: "string" },
      take: { type: "string" }, apply: { type: "string" },
      through: { type: "string" }, contrast: { type: "string" }, alternative: { type: "boolean" },
      occurrence: { type: "string" }, voice: { type: "string" }, delivery: { type: "string" }, passage: { type: "string" }, reference: { type: "string" },
    } });
    const names = tokens.filter(t => t.kind === "option").map(t => t.name);
    if (new Set(names).size !== names.length) throw new Error();
    const [action, path, ...files] = positionals;
    const { "review-audio": reviewAudio, "retake-characters": retakeCharacters, "skip-quota": skipQuota, "check-only": checkOnly, "replacement-only": replacementOnly, "from-series": fromSeries, ...options } = values;
    const result = command.parse({ action, path, reviewAudio, retakeCharacters, skipQuota, checkOnly, replacementOnly, fromSeries, ...options });
    if (action === "combine") {
      if (names.length !== 1 || !result.output || !path || files.length < 2 ||
          files.some(f => !f.endsWith(".katariaudio"))) throw new Error();
      result.scope = "book";
      return { ...result, files };
    }
    const series = isSeriesAction(action);
    if (series) result.scope = "book";
    const book = ["estimate", "check", "render", "reconcile"].includes(action);
    const backup = action === "archive-delete" || action === "archive-restore";
    if (backup) z.uuidv4().lowercase().parse(path);
    if (positionals.length !== (book || series || backup || action === "archive-saved" ? 2 : 1) || !!values.output !== (action === "render") ||
        (!book && (values.scope || values.from || (!series && values.model))) || (result.scope === "book" && result.from) ||
        (reviewAudio && !["estimate","check","render"].includes(action)) || (retakeCharacters !== undefined && !reviewAudio) ||
        (values.series && !book && !series && action !== "archive-saved") ||
        (action === "recast" ? !result.series : !!fromSeries) ||
        (values.seed && (action !== "prepare" || values.billing)) || (!!values.edits !== (action === "revise")) ||
        (!!values.limit !== ["research","review"].includes(action)) ||
        (!!values.take !== (action === "pick")) || (values.apply && action !== "pick") ||
        (!!values.characters !== (action === "audition")) ||
        (values.term && !["guide","research","audition"].includes(action)) ||
        (values.role && !["guide","audition"].includes(action)) || (values.voice && (action !== "audition" || !values.role || values.delivery || values.term)) ||
        (replacementOnly && !values.voice) ||
        (values.alternative && (action !== "audition" || !values.term)) ||
        (values.delivery && (!values.role || values.term || action !== "audition")) ||
        (action !== "audition" && !!values.passage !== (action === "listen")) ||
        (result.through && (action !== "audition" || !result.passage || result.through <= result.passage || values.role || values.term)) ||
        (result.contrast && (action !== "audition" || !result.passage || result.passage === result.contrast || !values.role || values.term)) ||
        (values.occurrence && (!values.term || !values.passage || !values.role)) ||
        (values.reference && (action !== "review" || result.limit !== 1)) ||
        (action === "review" && result.billing !== "api") ||
        (values.json && !["guide","estimate","audition"].includes(action)) ||
        (checkOnly && (action !== "audition" || values.json)) ||
        (skipQuota && !checkOnly && !["voices", "check"].includes(action)) ||
        (values.billing && !["models", "estimate", "check", "render", "prepare", "research", "review"].includes(action))) throw new Error();
    return { ...result, files };
  } catch {
    throw new LocalError(usage);
  }
}

type Route = ReturnType<typeof parseCommand>["billing"];
export async function billingFor(route: Route, plan: NonNullable<Billing["plan"]>, getApiKey: () => Promise<string>): Promise<Billing> {
  return route === "chatgpt" ? { plan } : { apiKey: await getApiKey() };
}

const usd = (value: number) => "$" + value.toFixed(value > 0 && value < 0.10 ? 4 : 2);
export function describe(q: Estimate, route: Route) {
  const price = route === "chatgpt"
    ? "ChatGPT plan · shared allowance and limits. Disable credit spending in ChatGPT for plan-only use."
    : `OpenAI API · about ${usd(q.api.typical)} (scenarios ${usd(q.api.low)}–${usd(q.api.high)}) plus ElevenLabs.`;
  return [
    `Passages ${q.start}–${q.end} · ${q.words.toLocaleString("en-US")} words · ${q.characters.toLocaleString("en-US")} characters`,
    `${q.reused} already recorded · ${q.rests} silent dividers · ${q.scenes} new voice requests`,
    `${q.model} · ${q.directorCalls} direction requests · ${price}`,
    q.directorCalls ? `Eleven v4 · ${q.spoken} spoken characters · ${usd(q.voice.typical)} with moderate cues` :
      `Eleven v4 · ${q.spoken} spoken characters · ${q.tagged} including saved cues · ${usd(q.voice.typical)}`,
    q.directorCalls ? `Plain ${usd(q.voice.plain)} · maximum cues and saved readings ${usd(q.voice.withMaxCues)} · if all context also counts ${usd(q.voice.includingContext)}` :
      `Plain ${usd(q.voice.plain)} · if all ${q.context} context characters also count ${usd(q.voice.includingContext)}`,
    ...(q.audioReview ? [
      `OpenAI API · new audio and text go to three Astra listeners per scene · ${q.audioReview.calls} calls, up to ${q.audioReview.maximumCalls} with comparisons.`,
      ...(q.audioReview.draft ? ["Automatic draft · Check the saved cast and proposed pronunciations by ear. Your series approvals stay unchanged."] : []),
      `Add about ${usd(q.audioReview.usdOnePass)} for a first pass, even with ChatGPT direction. Excludes earlier examples, extra comparisons and cache writes.`,
      `Retake limit for this run · ${q.audioReview.retakeCharacters} extra ElevenLabs input characters, including cues, context and longer readings in later scenes.`,
      ...(q.audioReview.resuming ? ["Includes a held recording. Its initial speech request will not repeat."] : []),
    ] : []),
    "Estimates for one pass. Actual usage, cache writes, voice rates, plan credits and taxes may differ.",
  ].join("\n");
}

export function approvalText(quote: Estimate, route: Route) {
  const check = quote.audioReview ? ` REVIEW API ${quote.audioReview.retakeCharacters}${quote.audioReview.draft ? " DRAFT" : ""}` : "";
  return `RECORD AND BACK UP ${route.toUpperCase()} ${quote.model} ${quote.start}-${quote.end}${check}`;
}

export function requireVoiceBalance(remaining: number | undefined) {
  if (remaining === undefined || !(remaining > 0))
    throw new LocalError("No ElevenLabs balance is available. Check usage before recording.");
}
