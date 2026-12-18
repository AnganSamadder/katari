import { parseArgs } from "node:util";
import { z } from "zod";
import { LocalError } from "./book";
import type { Estimate } from "./estimate";
import type { Billing } from "./inference";

export const usage = `Katari personal narration · Mac

  scripts/katari-voices login                   Continue with ChatGPT
  scripts/katari-voices status | models | logout
  scripts/katari-voices voices                  Check ElevenLabs quota and English voices
  scripts/katari-voices estimate BOOK.epub      Offline. No provider requests
  scripts/katari-voices check BOOK.epub         Check models, quota and voices only
  scripts/katari-voices render BOOK.epub --output VOICES.katariaudio
  scripts/katari-voices reconcile BOOK.epub     Review an interrupted request
  scripts/katari-voices archive-list            List this profile’s private backups
  scripts/katari-voices archive-saved BOOK.epub Back up previously saved audio for this edition
  scripts/katari-voices archive-retry           Retry pending backups without generating audio
  scripts/katari-voices archive-restore UUID    Recover missing clips in a local recording
  scripts/katari-voices archive-delete UUID     Delete one backup and keep the local recording

  --profile NAME           Separate local account (default is personal)
  --billing chatgpt|api    ChatGPT by default. API is billed separately
  --model gpt-6.3-astra|gpt-6.2-sol    Defaults to Astra
  --scope preview|chapter|book         Defaults to a short preview
  --from N                 One-based passage for a preview or chapter
  --skip-quota             Use only Voices read for voices or check
  --json                   Aggregate counts for an offline estimate

New recordings require KATARI_AUDIOBOOK_URL and approval for private backup in Convex.
Render asks for separate approval before sending book text. Sign-in never starts a recording.`;

const command = z.strictObject({
  action: z.enum(["login", "status", "models", "voices", "logout", "estimate", "check", "render", "reconcile",
    "archive-list", "archive-saved", "archive-retry", "archive-restore", "archive-delete"]),
  path: z.string().min(1).optional(), output: z.string().endsWith(".katariaudio").optional(),
  billing: z.enum(["chatgpt", "api"]).default("chatgpt"),
  profile: z.string().regex(/^[a-zA-Z0-9_-]{1,40}$/).toLowerCase().default("personal"),
  model: z.enum(["gpt-6.3-astra", "gpt-6.2-sol"]).default("gpt-6.3-astra"),
  scope: z.enum(["preview", "chapter", "book"]).default("preview"),
  from: z.string().regex(/^[1-9]\d{0,7}$/).transform(Number).optional().transform(n => n ?? 0),
  json: z.boolean().default(false),
  skipQuota: z.boolean().default(false),
});

export function parseCommand(args: string[]) {
  try {
    const { values, positionals, tokens } = parseArgs({ args, strict: true, allowPositionals: true, tokens: true, options: {
      profile: { type: "string" }, billing: { type: "string" }, model: { type: "string" },
      scope: { type: "string" }, from: { type: "string" }, output: { type: "string" }, json: { type: "boolean" },
      "skip-quota": { type: "boolean" },
    } });
    const names = tokens.filter(t => t.kind === "option").map(t => t.name);
    if (new Set(names).size !== names.length) throw new Error();
    const [action, path] = positionals;
    const { "skip-quota": skipQuota, ...options } = values;
    const result = command.parse({ action, path, skipQuota, ...options });
    const book = ["estimate", "check", "render", "reconcile"].includes(action);
    const backup = action === "archive-delete" || action === "archive-restore";
    if (backup) z.uuidv4().lowercase().parse(path);
    if (positionals.length !== (book || backup || action === "archive-saved" ? 2 : 1) || !!values.output !== (action === "render") ||
        (!book && (values.scope || values.from || values.model)) || (result.scope === "book" && result.from) ||
        (values.json && action !== "estimate") ||
        (skipQuota && !["voices", "check"].includes(action)) ||
        (values.billing && !["models", "estimate", "check", "render"].includes(action))) throw new Error();
    return result;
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
    `Eleven v4 · ${q.spoken} spoken characters · ${usd(q.voice.typical)} with moderate cues`,
    `Plain ${usd(q.voice.plain)} · maximum cues ${usd(q.voice.withMaxCues)} · if all context also counts ${usd(q.voice.includingContext)}`,
    "Estimates for one pass. Actual usage, cache writes, voice rates, plan credits and taxes may differ.",
  ].join("\n");
}

export function approvalText(quote: Estimate, route: Route) {
  return `RECORD AND BACK UP ${route.toUpperCase()} ${quote.model} ${quote.start}-${quote.end}`;
}

export function requireVoiceBalance(remaining: number | undefined) {
  if (remaining === undefined || !(remaining > 0))
    throw new LocalError("No ElevenLabs balance is available. Check usage before recording.");
}
