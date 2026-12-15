import { encode } from "gpt-tokenizer/encoding/o200k_base";
import { directBook, directScene, type Cast, type DirectorTransport, type Voice } from "../convex/director";
import { characterCount, delivery, dialogueRequest } from "../convex/synthesis";
import type { Production } from "./book";

// Fictional voices and assignments used only to estimate the request and JSON sizes offline.
function sampleVoices(language: string) {
  return [
    "Mature, controlled and perceptive, subtle humor", "Bright young adult, conversational and clear",
    "Soft, warm and composed with a lighter register", "Deep and measured, calm, hints of authority",
    "Rough edged, friendly bass, dry humor", "Fast and crisp, a note of playful energy",
    "Gentle, poised and unhurried, medium pitch", "Cool low voice, reserved but expressive",
  ].map((style, i) => ({ voiceId: "vQxGLcJuZkP5QHkv1FL" + i, style, language }));
}

function sampleCast(voices: Voice[]): Cast {
  return {
    roles: voices.slice(0, 8).map(({ voiceId, style }, i) => ({
      roleId: i ? "speaker" + i : "narrator", voiceId,
      description: style.replace(/[\[\]<>\p{Cc}]/gu, " ").trim() || "Voice", aliases: i ? ["Character " + i] : [],
    })),
    pronunciations: voices.slice(1, 4).map((_, i) => ({ name: "Character " + i, reading: "CARE-ick-ter " + i })),
  };
}

function tokens(text: string) {
  return encode(text, { disallowedSpecial: new Set() }).length;
}

const longestCue = delivery.options.reduce((a, b) => b.length > a.length ? b : a);

// List prices are estimates in USD. Provider usage, tax, voice rates and retries can change the bill.
export async function measure(production: Production, voices = sampleVoices(production.book.language)) {
  const { book, scenes, reused } = production;
  const { language, model, offset, texts } = book;
  const cast = production.cast ?? sampleCast(voices);
  const speaker = cast.roles.find(r => r.roleId !== "narrator")?.roleId;
  let inputTokens = 0, outputTokens = 0, outputLimit = 0, directorCalls = 0, castingCalls = 0;
  const send: DirectorTransport = async request => {
    directorCalls++;
    inputTokens += tokens(request.instructions) + tokens(request.input) + tokens(JSON.stringify(request.text.format));
    outputLimit += request.max_output_tokens;
    const input = JSON.parse(request.input);
    if (!input.spans) castingCalls++;
    const result = input.spans ? {
      roles: [], pronunciations: [],
      spans: input.spans.map(({ id, text }: { id: string; text: string }) => {
        const dialogue = !!speaker && /[“"「『«]/u.test(text);
        return { id, roleId: dialogue ? speaker : "narrator", kind: dialogue ? "dialogue" : "narration",
          delivery: "neutral", pause: "none", uncertain: false, dependsOnContext: dialogue };
      }),
    } : cast;
    const text = JSON.stringify(result);
    outputTokens += tokens(text);
    return { status: "completed", output: [{ type: "message", status: "completed", role: "assistant",
      content: [{ type: "output_text", text }] }] };
  };

  let spoken = 0, tagged = 0, maxTagged = 0, context = 0, rests = 0, speech = 0, spans = 0;
  const config = { send, model, language, voices };
  for (const scene of scenes) {
    if (scene.source) continue;
    if (scene.rest) { rests += scene.count; continue; }
    if (scene.audition) await directBook({ ...config, title: scene.audition.title, passages: scene.audition.samples });
    const directed = scene.cached ? { spans: scene.cached } : await directScene({
      ...config, cast, passages: scene.texts!, previousText: scene.previous, nextText: scene.next,
    });
    speech++;
    spans += directed.spans.length;
    const body = dialogueRequest(directed.spans, language, scene.previous, scene.next);
    spoken += characterCount({ inputs: directed.spans });
    context += [...(body.previous_text ?? "")].length + [...(body.future_text ?? "")].length;
    if (scene.cached) {
      tagged += characterCount(body);
      maxTagged += characterCount(body);
      continue;
    }
    // Moderate scenario uses one warm cue every six spans and a short pause every ten.
    // The director permits at most 12 cues and 12 pauses per scene.
    tagged += characterCount(dialogueRequest(directed.spans.map((s, i) => ({
      ...s, delivery: i % 6 === 2 && i < 72 ? "warm" : "neutral", pause: i % 10 === 6 && i < 120 ? "short" : "none",
    })), language));
    maxTagged += characterCount(dialogueRequest(directed.spans.map((s, i) => ({
      ...s, delivery: i < 12 ? longestCue : "neutral", pause: i < 12 ? "short" : "none",
    })), language));
  }

  const [input, output] = model === "gpt-6.3-astra" ? [8, 40] : [2, 10];
  const price = (reasoning: number) =>
    (inputTokens * input + (outputTokens + reasoning * (directorCalls + 3 * castingCalls)) * output) / 1_000_000;
  const voice = (n: number) => n * 0.08 / 1_000;
  return {
    model, start: offset + 1, end: offset + texts.length, sections: book.chapters.length,
    words: texts.join(" ").match(/[\p{L}\p{N}]+(?:[’'-][\p{L}\p{N}]+)*/gu)?.length ?? 0,
    characters: book.passages.reduce((n, p) => n + p.count, 0), reused, rests,
    parts: scenes.length, scenes: speech, spans, directorCalls, spoken, tagged, maxTagged, context,
    inputTokens, outputTokens, outputLimit,
    api: { low: price(256), typical: price(768), high: price(1536) },
    voice: { plain: voice(spoken), typical: voice(tagged), withMaxCues: voice(maxTagged), includingContext: voice(maxTagged + context) },
  };
}
export type Estimate = Awaited<ReturnType<typeof measure>>;
