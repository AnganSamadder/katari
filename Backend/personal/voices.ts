import { z } from "zod";
import { voicesFor } from "../convex/config";
import { voice, type Voice } from "../convex/director";
import { retirement, knownInfinityVoice } from "./retirements";
import { LocalError } from "./book";

const usage = z.object({
  tier: z.string().regex(/^[\w-]{1,80}$/), character_limit: z.int().nonnegative(), character_count: z.int().nonnegative(),
});
const availability = z.object({ disable_at_unix: z.number() });
const page = z.object({
  voices: z.array(z.object({
    voice_id: voice.shape.voiceId, category: z.string().nullish(), available_for_tiers: z.array(z.string()).nullish(),
    labels: z.record(z.string(), z.unknown()).nullish(), sharing: z.unknown().optional(),
  })), has_more: z.boolean(), next_page_token: z.string().nullish(),
});

async function get<T>(key: string, path: string, permission: "User read" | "Voices read", schema: z.ZodType<T>) {
  try {
    const response = await fetch("https://api.elevenlabs.io" + path, {
      method: "GET", redirect: "error", signal: AbortSignal.timeout(20_000), headers: { "xi-api-key": key },
    });
    if (response.ok) return schema.parse(await response.json());
  } catch { /* Keep provider diagnostics and key material private. */ }
  const hint = permission === "User read" ? " With a Voices read key, use --skip-quota for voices or check only." : "";
  throw new LocalError("Could not check ElevenLabs. Verify the key and " + permission + " permission." + hint);
}

type RosterOptions = { saved?: Voice[]; assigned?: string[]; skipQuota?: boolean; series?: boolean };
export function checkRoster(key: string, language: string, { saved, assigned, skipQuota, series }: RosterOptions = {}) {
  const explicit = process.env.KATARI_VOICES !== undefined;
  return checkVoices(key, language, explicit ? voicesFor(language) : saved, assigned, { automatic: !explicit, skipQuota, series });
}

// Metadata checks cannot prove that a given account can synthesize timed dialogue.
export async function checkVoices(key: string, language: string, selected?: Voice[], assigned?: string[],
  { automatic = !selected, skipQuota = false, series = false } = {}) {
  if (selected && (!selected.length || assigned?.some(id => !selected.some(v => v.voiceId === id))))
    throw new LocalError("A selected voice is missing from the current roster. Check KATARI_VOICES.");
  const quota = skipQuota ? undefined : await get(key, "/v1/user/subscription", "User read", usage);
  const remaining = quota ? Math.max(0, quota.character_limit - quota.character_count) : undefined;
  const balance = quota ? `ElevenLabs · ${quota.tier} · ${remaining} account units remaining.`
    : "ElevenLabs · Check plan eligibility and remaining credits in your dashboard.";
  const options = new Map<string, Voice>();
  const temporary = new Map<string, Voice>();
  let listed = 0;
  const limit = series ? 32 : 8;
  const query = new URLSearchParams({ page_size: "100", include_total_count: "false" });
  if (selected) for (const v of selected) query.append("voice_ids", v.voiceId);
  for (let i = 0; i < 10; i++) {
    const result = await get(key, "/v2/voices?" + query, "Voices read", page);
    listed += result.voices.length;
    for (const entry of result.voices) {
      if (quota && entry.available_for_tiers?.length && !entry.available_for_tiers.includes(quota.tier)) continue;
      const infinity = knownInfinityVoice(entry.voice_id);
      if (infinity && (quota?.tier.toLowerCase() === "free" || (!selected && !quota))) continue;
      const disable = availability.safeParse(entry.sharing);
      if (disable.success && disable.data.disable_at_unix * 1000 <= Date.now()) continue;
      const sunset = automatic && series && !selected && retirement(entry.voice_id);
      if (sunset && new Date().toISOString().slice(0, 10) >= sunset.retires) continue;
      // A known provider replacement can be listed as a shared professional
      // voice. Never extend that exception to arbitrary library voices or clones.
      const eligibleInfinity = infinity && (selected || series) &&
        ["professional", "generated", "premade"].includes(entry.category ?? "");
      if (automatic && !eligibleInfinity && (entry.sharing || !["generated", "premade"].includes(entry.category ?? ""))) continue;
      const saved = selected?.find(v => v.voiceId === entry.voice_id);
      const { language: lang, age, accent, gender, description, use_case } = entry.labels ?? {};
      if (automatic && typeof lang === "string" && lang.split("-")[0].toLowerCase() !== language) continue;
      if (saved) {
        options.set(entry.voice_id, saved);
        continue;
      }
      if (selected) continue;
      const style = [age, accent, gender, description, use_case].filter(x =>
        typeof x === "string" && x.trim() && !/[\p{Cc}\p{Cf}\[\]<>]/u.test(x)).join(", ")
        .slice(0, 200).replace(/[\uD800-\uDBFF]$/, "").trim();
      if (style) (sunset ? temporary : options).set(entry.voice_id, { voiceId: entry.voice_id, language, style });
    }
    if (!result.has_more || !result.next_page_token || options.size >= (selected?.length ?? limit)) break;
    query.set("next_page_token", result.next_page_token);
  }
  if (selected && (assigned ?? selected.map(v => v.voiceId)).some(id => !options.has(id)))
    throw new LocalError(balance + " A selected voice is missing. Check workspace access and plan eligibility." +
      " For a retired voice, try audition --role ID --voice NEW_ID --replacement-only.");
  const voices = selected?.filter(v => options.has(v.voiceId)) ?? [...(options.size ? options : temporary).values()].slice(0, limit);
  if (!voices.length)
    throw new LocalError(balance + ` No suitable voices found among ${listed} checked. Add voices you can use or supply approved IDs in KATARI_VOICES.`);
  return { voices, tier: quota?.tier, remaining, balance };
}
