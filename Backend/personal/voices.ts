import { z } from "zod";
import { voicesFor } from "../convex/config";
import { voice, type Voice } from "../convex/director";
import { LocalError } from "./book";

const usage = z.object({
  tier: z.string().regex(/^[\w-]{1,80}$/), character_limit: z.int().nonnegative(), character_count: z.int().nonnegative(),
});
const page = z.object({
  voices: z.array(z.object({
    voice_id: voice.shape.voiceId, category: z.string().nullish(), available_for_tiers: z.array(z.string()).nullish(),
    labels: z.record(z.string(), z.unknown()).nullish(), sharing: z.unknown().optional(),
  })), has_more: z.boolean(), next_page_token: z.string().nullish(),
});

async function get<T>(key: string, path: string, permission: string, schema: z.ZodType<T>) {
  try {
    const response = await fetch("https://api.elevenlabs.io" + path, {
      method: "GET", redirect: "error", signal: AbortSignal.timeout(20_000), headers: { "xi-api-key": key },
    });
    if (response.ok) return schema.parse(await response.json());
  } catch { /* Keep provider diagnostics and key material private. */ }
  throw new LocalError("Could not check ElevenLabs. Verify the key and " + permission + " permission.");
}

export function checkRoster(key: string, language: string, saved?: Voice[], assigned?: string[]) {
  const explicit = process.env.KATARI_VOICES !== undefined;
  return checkVoices(key, language, explicit ? voicesFor(language) : saved, assigned, !explicit);
}

// Metadata checks cannot prove that a given account can synthesize timed dialogue.
export async function checkVoices(key: string, language: string, selected?: Voice[], assigned?: string[], automatic = !selected) {
  if (selected && (!selected.length || assigned?.some(id => !selected.some(v => v.voiceId === id))))
    throw new LocalError("A selected voice is missing from the current roster. Check KATARI_VOICES.");
  const quota = await get(key, "/v1/user/subscription", "User read", usage);
  const remaining = Math.max(0, quota.character_limit - quota.character_count);
  const balance = `ElevenLabs · ${quota.tier} · ${remaining} account units remaining. `;
  const options = new Map<string, Voice>();
  const query = new URLSearchParams({ page_size: "100", include_total_count: "false" });
  if (selected) for (const v of selected) query.append("voice_ids", v.voiceId);
  for (let i = 0; i < 10; i++) {
    const result = await get(key, "/v2/voices?" + query, "Voices read", page);
    for (const entry of result.voices) {
      if (entry.available_for_tiers?.length && !entry.available_for_tiers.includes(quota.tier)) continue;
      if (automatic && (entry.sharing || !["generated", "premade"].includes(entry.category ?? ""))) continue;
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
      if (style) options.set(entry.voice_id, { voiceId: entry.voice_id, language, style });
    }
    if (!result.has_more || !result.next_page_token || options.size >= (selected?.length ?? 8)) break;
    query.set("next_page_token", result.next_page_token);
  }
  if (selected && (assigned ?? selected.map(v => v.voiceId)).some(id => !options.has(id)))
    throw new LocalError(balance + "A selected voice is missing. Check the ElevenLabs workspace and existing cast.");
  const voices = selected?.filter(v => options.has(v.voiceId)) ?? [...options.values()].slice(0, 8);
  if (!voices.length)
    throw new LocalError(balance + "No suitable voices found. Add voices you can use or supply approved IDs in KATARI_VOICES.");
  return { voices, tier: quota.tier, remaining };
}
