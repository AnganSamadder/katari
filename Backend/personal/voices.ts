import { z } from "zod";
import { voicesFor } from "../convex/config";
import { voice, type Voice } from "../convex/director";
import { retirement, infinityVoice } from "../retirements";
import { LocalError } from "./book";

const usage = z.object({
  tier: z.string().regex(/^[\w-]{1,80}$/), character_limit: z.int().nonnegative(), character_count: z.int().nonnegative(),
});
const available = z.object({
  disable_at_unix: z.null().optional(),
  status: z.string().refine(s => !["disabled", "suspended", "blocked"].includes(s)).nullish(),
}).nullish();
const page = z.object({
  voices: z.array(z.object({
    verified_languages: z.array(z.object({ language: z.string().nullish() })).nullish(),
    voice_id: voice.shape.voiceId, category: z.string().nullish(), available_for_tiers: z.array(z.string()).nullish(),
    labels: z.record(z.string(), z.unknown()).nullish(), sharing: z.unknown().optional(), is_legacy: z.boolean().nullish(),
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
  const required = assigned ?? selected?.map(v => v.voiceId) ?? [];
  if (required.some(id => retirement(id)))
    throw new LocalError("A selected voice is retiring. Prepare an Infinity cast or audition a replacement before recording.");
  if (selected && (!selected.length || assigned?.some(id => !selected.some(v => v.voiceId === id))))
    throw new LocalError("A selected voice is missing from the current roster. Check KATARI_VOICES.");
  const quota = skipQuota ? undefined : await get(key, "/v1/user/subscription", "User read", usage);
  const remaining = quota ? Math.max(0, quota.character_limit - quota.character_count) : undefined;
  const balance = quota ? `ElevenLabs · ${quota.tier} · ${remaining} account units remaining.`
    : "ElevenLabs · Check plan eligibility and remaining credits in your dashboard.";
  const options = new Map<string, Voice>();
  let listed = 0;
  const limit = series ? 32 : 8;
  const query = new URLSearchParams({ page_size: "100", include_total_count: "false" });
  if (selected) for (const v of selected) query.append("voice_ids", v.voiceId);
  for (let i = 0; i < 10; i++) {
    const result = await get(key, "/v2/voices?" + query, "Voices read", page);
    listed += result.voices.length;
    for (const entry of result.voices) {
      if (quota && entry.available_for_tiers?.length && !entry.available_for_tiers.includes(quota.tier)) continue;
      const infinity = infinityVoice(entry.voice_id);
      if (infinity && quota?.tier.toLowerCase() === "free") continue;
      if (entry.is_legacy || retirement(entry.voice_id) || !available.safeParse(entry.sharing).success) continue;
      if (series && !selected && !infinity) continue;
      // A known provider replacement can be listed as a shared professional
      // voice. Never extend that exception to arbitrary library voices or clones.
      const category = entry.category ?? "";
      if (infinity && !["professional", "generated", "premade"].includes(category)) continue;
      if (automatic && !infinity && (entry.sharing || !["generated", "premade"].includes(category))) continue;
      const saved = selected?.find(v => v.voiceId === entry.voice_id);
      const { language: lang, age, accent, gender, description, use_case } = entry.labels ?? {};
      if (automatic && typeof lang === "string" && lang.split("-")[0].toLowerCase() !== language &&
          !(infinity && entry.verified_languages?.some(v => v.language?.split("-")[0].toLowerCase() === language))) continue;
      if (saved) {
        options.set(entry.voice_id, saved);
        continue;
      }
      if (selected) continue;
      const style = [age, accent, gender, description, use_case].filter(x =>
        typeof x === "string" && x.trim() && !/[\p{Cc}\p{Cf}\[\]<>]/u.test(x)).join(", ")
        .slice(0, 200).replace(/[\uD800-\uDBFF]$/, "").trim();
      if (style || infinity) options.set(entry.voice_id, { voiceId: entry.voice_id, language, style: style || infinity!.style });
    }
    if (!result.has_more || !result.next_page_token || options.size >= (selected?.length ?? limit)) break;
    query.set("next_page_token", result.next_page_token);
  }
  const missing = required.filter(id => !options.has(id));
  if (missing.length) {
    const names = missing.map(id => infinityVoice(id)?.name).filter(Boolean);
    const hint = names.length
      ? " Add " + names.join(", ") + " from the Infinity library to My Voices on an eligible paid plan."
      : " Check workspace access and plan eligibility.";
    throw new LocalError(balance + " A selected voice is missing." + hint +
      " For a retired voice, try audition --role ID --voice NEW_ID --replacement-only.");
  }
  const voices = selected?.filter(v => options.has(v.voiceId)) ?? [...options.values()].slice(0, limit);
  if (!voices.length)
    throw new LocalError(balance + ` No suitable voices found among ${listed} checked. ` + (series
      ? "Add Infinity voices in My Voices. Library API access requires an eligible paid plan and a quota check."
      : "Add voices you can use or supply approved IDs in KATARI_VOICES."));
  return { voices, tier: quota?.tier, remaining, balance };
}
