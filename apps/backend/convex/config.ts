import { z } from "zod";
import type { Voice } from "./director";
import { retirement } from "../retirements";

export const providerTimeoutMs = 180_000;

// Changing who can receive a recording requires a reviewed release. A deployment
// setting, old offer or existing entitlement must never enable it on its own.
export function catalogTransfersEnabled(): boolean {
  return false;
}

const catalog = z.array(z.object({
  voiceId: z.string().regex(/^[a-zA-Z0-9_-]{1,80}$/),
  language: z.string().regex(/^(\*|[a-zA-Z]{2}(-[a-zA-Z0-9]{1,8})*)$/),
  style: z.string().trim().min(1).max(200),
})).max(64);

export function voicesFor(language?: string): Voice[] {
  try {
    const voices = catalog.parse(JSON.parse(process.env.KATARI_VOICES ?? "[]")).filter(v =>
      !language || v.language === "*" || v.language.split("-")[0].toLowerCase() === language);
    if (language && new Set(voices.map(v => v.voiceId)).size !== voices.length) return [];
    return voices.filter(v => !retirement(v.voiceId));
  } catch {
    return [];
  }
}

export function audioReview() {
  return process.env.KATARI_AUDIO_REVIEW === "true" ? "astra-v1" as const : undefined;
}

export function enabled() {
  const review = process.env.KATARI_AUDIO_REVIEW;
  if (review !== undefined && review !== "true" && review !== "false") return false;
  const cap = Number(process.env.KATARI_DAILY_SCENES);
  if (audioReview() && (!Number.isSafeInteger(cap) || cap < 1)) return false;
  return process.env.KATARI_GENERATION_ENABLED === "true" &&
    !!process.env.OPENAI_API_KEY?.trim() && !!process.env.ELEVENLABS_API_KEY?.trim();
}

export async function digest(value: string | Uint8Array<ArrayBuffer>): Promise<string> {
  const bytes = typeof value === "string" ? new TextEncoder().encode(value) : value;
  return [...new Uint8Array(await crypto.subtle.digest("SHA-256", bytes))]
    .map(byte => byte.toString(16).padStart(2, "0")).join("");
}

export function version(voices: Voice[]) {
  return digest(JSON.stringify([audioReview() ? "astra-v1-readings" : "katari-1", "eleven_v4", "pcm_24000", voices]));
}
