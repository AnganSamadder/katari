import { z } from "zod";

export type Span = {
  passageIndex: number;
  text: string;
  voiceId: string;
  delivery?: string;
  pause?: string;
};

export type Timing = {
  passage: number;
  startFrame: number;
  endFrame: number;
  // A null cut binds this passage to its predecessor for editing.
  cutBefore: number | null;
};

const sampleRate = 24_000;
const endpoint = "https://api.elevenlabs.io/v1/text-to-dialogue/with-timestamps?output_format=pcm_24000";
const maxResponseBytes = 12 * 1024 * 1024;
const maxCharacters = 2_000;

export class SynthesisError extends Error {
  constructor(
    readonly rejected: boolean,
    readonly requestId: string | null = null,
  ) {
    super(rejected ? "Dialogue request rejected" : "Dialogue outcome needs review");
  }
}

// Square brackets in a book must never become ElevenLabs performance instructions.
// Fullwidth punctuation keeps a one-to-one mapping to the original characters.
function literal(text: string) {
  return text.replaceAll("[", "［").replaceAll("]", "］");
}

const deliveries = ["neutral", "calm", "warm", "urgent", "quiet", "loud"];
const pauses = ["none", "short", "long"];

export function characterCount(request: { inputs: { text: string }[] }) {
  return request.inputs.reduce((n, input) => n + [...input.text].length, 0);
}

export function dialogueRequest(
  spans: readonly Span[],
  language: string,
  previousText = "",
  futureText = "",
) {
  const language_code = language.split("-")[0].toLowerCase();
  if (!/^[a-z]{2}$/.test(language_code) || !spans.length ||
      new Set(spans.map((s) => s.voiceId)).size > 10) {
    throw new SynthesisError(true);
  }
  const inputs = spans.map(({ passageIndex, text, voiceId, delivery = "neutral", pause = "none" }, i) => {
    if (!Number.isSafeInteger(passageIndex) || passageIndex < 0 ||
        (i > 0 && passageIndex < spans[i - 1].passageIndex) ||
        !text.trim() || /[\uD800-\uDFFF]/u.test(text) || !voiceId.trim() ||
        !deliveries.includes(delivery) || !pauses.includes(pause)) {
      throw new SynthesisError(true);
    }
    const prefix = delivery === "neutral" ? "" : `[${delivery}] `;
    const suffix = pause === "none" ? "" : ` [${pause} pause]`;
    return { voice_id: voiceId, text: prefix + literal(text) + suffix };
  });
  if (characterCount({ inputs }) > maxCharacters) {
    inputs.forEach((input, i) => { input.text = literal(spans[i].text); });
    if (characterCount({ inputs }) > maxCharacters) throw new SynthesisError(true);
  }
  return {
    model_id: "eleven_v4",
    language_code,
    apply_text_normalization: "off",
    inputs,
    ...(previousText && { previous_text: literal([...previousText].slice(-100).join("")) }),
    ...(futureText && { future_text: literal([...futureText].slice(0, 100).join("")) }),
  };
}

const seconds = z.number().nonnegative();
const alignmentSchema = z.object({
  characters: z.array(z.string().regex(/^.$/su)).min(1).max(maxCharacters),
  character_start_times_seconds: z.array(seconds).max(maxCharacters),
  character_end_times_seconds: z.array(seconds).max(maxCharacters),
});
const responseSchema = z.object({
  audio_base64: z.string().min(1),
  alignment: alignmentSchema,
  normalized_alignment: alignmentSchema.nullish(),
  voice_segments: z.array(z.object({
    voice_id: z.string(),
    start_time_seconds: seconds,
    end_time_seconds: seconds,
    dialogue_input_index: z.int().nonnegative(),
    character_start_index: z.int().nonnegative(),
    character_end_index: z.int().positive(),
  })).min(1).max(maxCharacters),
});

function verify(condition: boolean) {
  if (!condition) throw new SynthesisError(false);
}

async function readResponse(response: Response) {
  verify(Number(response.headers.get("content-length")) <= maxResponseBytes);
  if (!response.body) throw new SynthesisError(false);
  const reader = response.body.getReader();
  const decoder = new TextDecoder("utf-8", { fatal: true });
  let json = "";
  let total = 0;
  for (;;) {
    const { value, done } = await reader.read();
    if (done) break;
    total += value.byteLength;
    if (total > maxResponseBytes) {
      await reader.cancel();
      throw new SynthesisError(false);
    }
    json += decoder.decode(value, { stream: true });
  }
  return responseSchema.parse(JSON.parse(json + decoder.decode()));
}

const frame = (time: number) => Math.round(time * sampleRate);

function checkAlignment(alignment: z.infer<typeof alignmentSchema>, frames: number) {
  const { characters, character_start_times_seconds: starts, character_end_times_seconds: ends } = alignment;
  verify(characters.length === starts.length && starts.length === ends.length);
  for (let i = 0; i < starts.length; i++) {
    verify(starts[i] <= ends[i] && frame(ends[i]) <= frames &&
      (i === 0 || (starts[i - 1] <= starts[i] && ends[i - 1] <= ends[i])));
  }
  return { characters, starts, ends };
}

function audible(pcm: DataView, start: number, end: number) {
  for (let i = start; i < end; i++) {
    if (Math.abs(pcm.getInt16(i * 2, true)) > 100) return true; // about −50 dBFS
  }
  return false;
}

function cutBefore(pcm: DataView, previous: Timing, next: Timing) {
  if (previous.endFrame > next.startFrame) return null;
  // Reject breaths anywhere in a claimed gap. When turns touch, the provider
  // may have assigned the entire pause to just one of them.
  let left = previous.endFrame, right = next.startFrame;
  if (audible(pcm, left, right)) return null;
  const quiet = sampleRate / 20; // 50 ms, leaving at least 25 ms either side.
  while (left > previous.startFrame && previous.endFrame - left < quiet &&
         !audible(pcm, left - 1, left)) left--;
  while (right < next.endFrame && right - next.startFrame < quiet &&
         !audible(pcm, right, right + 1)) right++;
  return right - left >= quiet ? Math.floor((left + right) / 2) : null;
}

function verifyScene(
  data: z.infer<typeof responseSchema>,
  spans: readonly Span[],
  request: ReturnType<typeof dialogueRequest>,
) {
  const binary = atob(data.audio_base64);
  verify(binary.length > 0 && binary.length % 2 === 0 && !/^(RIFF|OggS|ID3|fLaC)/.test(binary));
  const pcm = new Uint8Array(binary.length);
  for (let i = 0; i < pcm.length; i++) pcm[i] = binary.charCodeAt(i);
  const samples = new DataView(pcm.buffer);
  const frames = pcm.length / 2;
  const { characters, starts, ends } = checkAlignment(data.alignment, frames);
  const normalized = data.normalized_alignment && checkAlignment(data.normalized_alignment, frames);
  const withTags = normalized?.characters.length === characters.length;
  let normalizedCursor = 0;

  // Indices refer to entries in the provider's character array, not UTF-16
  // offsets. Associate each contiguous range by input index, never by searching
  // for its text (neighboring lines can be identical).
  const timings: Timing[] = [];
  let cursor = 0;
  let segment = 0;
  const segments = data.voice_segments;
  for (const [index, input] of request.inputs.entries()) {
    const first = cursor;
    verify(segments[segment]?.dialogue_input_index === index);
    const startFrame = frame(segments[segment].start_time_seconds);
    if (segment > 0) verify(startFrame > frame(segments[segment - 1].start_time_seconds));
    while (segments[segment]?.dialogue_input_index === index) {
      const part = segments[segment];
      const prior = segments[segment - 1];
      const end = part.character_end_index;
      verify(part.voice_id === input.voice_id && part.character_start_index === cursor &&
        cursor < end && end <= characters.length &&
        part.start_time_seconds < part.end_time_seconds && frame(part.end_time_seconds) <= frames &&
        (!prior || (prior.start_time_seconds <= part.start_time_seconds &&
                    prior.end_time_seconds <= part.end_time_seconds)) &&
        frame(part.start_time_seconds) <= frame(starts[cursor]) &&
        frame(part.end_time_seconds) >= frame(ends[end - 1]));
      cursor = end;
      segment++;
    }
    verify(cursor > first && characters.slice(first, cursor).join("") === input.text);
    const endFrame = frame(segments[segment - 1].end_time_seconds);
    // Do not count audio aligned only to a delivery or pause tag as speech.
    const spoken = first + (input.text.startsWith("[") ? input.text.indexOf("] ") + 2 : 0);
    const last = spoken + [...spans[index].text].length - 1;
    verify(audible(samples, frame(starts[spoken]), frame(ends[last])));
    if (normalized) {
      // Accept only the explicit removal of direction tags. No inferred
      // correspondence between, for example, digits and expanded numbers.
      for (let i = withTags ? first : spoken; i < (withTags ? cursor : last + 1); i++) {
        const j = normalizedCursor++;
        verify(characters[i] === normalized.characters[j] &&
          frame(starts[i]) === frame(normalized.starts[j]) && frame(ends[i]) === frame(normalized.ends[j]));
      }
    }
    const passage = spans[index].passageIndex;
    const previous = timings.at(-1);
    if (previous?.passage === passage) {
      previous.endFrame = endFrame;
    } else {
      const timing: Timing = { passage, startFrame, endFrame, cutBefore: 0 };
      if (previous) {
        timing.cutBefore = cutBefore(samples, previous, timing);
        // A provider can attribute silence entirely to one side. Keep both
        // reported ranges inside their playable pieces after a split.
        if (timing.cutBefore !== null) {
          previous.endFrame = Math.min(previous.endFrame, timing.cutBefore);
          timing.startFrame = Math.max(timing.startFrame, timing.cutBefore);
        }
      }
      timings.push(timing);
    }
  }
  verify(cursor === characters.length && segment === segments.length);
  if (normalized) verify(normalizedCursor === normalized.characters.length);
  // Tolerate encoder padding, but reject an unaligned introduction, tail or
  // a duration inconsistent with 24 kHz mono PCM.
  const head = timings[0].startFrame;
  const tail = timings[timings.length - 1].endFrame;
  verify(head <= sampleRate && frames - tail <= sampleRate &&
    !audible(samples, 0, head - sampleRate / 10) && !audible(samples, tail + sampleRate / 10, frames));
  return { pcm, frames, timings };
}

export async function renderScene(
  apiKey: string,
  spans: readonly Span[],
  language: string,
  previousText?: string,
  futureText?: string,
) {
  if (!apiKey.trim()) throw new SynthesisError(true);
  const request = dialogueRequest(spans, language, previousText, futureText);
  let requestId: string | null = null;
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), 180_000);
  try {
    const response = await fetch(endpoint, {
      method: "POST",
      redirect: "error",
      signal: controller.signal,
      headers: { "xi-api-key": apiKey, "Content-Type": "application/json" },
      body: JSON.stringify(request),
    });
    requestId = response.headers.get("request-id");
    if (!response.ok) {
      throw new SynthesisError([400, 401, 402, 403, 404, 413, 422, 429].includes(response.status), requestId);
    }
    const cost = response.headers.get("character-cost");
    const characterCost = cost && Number.isFinite(Number(cost)) && Number(cost) >= 0 ? Number(cost) : null;
    const scene = verifyScene(await readResponse(response), spans, request);
    return { ...scene, requestId, characterCost };
  } catch (error) {
    // A timeout or malformed success can still be billable. Never replay a POST,
    // or surface private text from provider errors or validation diagnostics.
    if (error instanceof SynthesisError && error.rejected) throw error;
    throw new SynthesisError(false, requestId);
  } finally {
    clearTimeout(timer);
  }
}

export function wavHeader(length: number) {
  if (length <= 0 || length % 2 || length > 0xffffffff - 36) throw new Error("Invalid PCM length");
  const bytes = new Uint8Array(44);
  const header = new DataView(bytes.buffer);
  const encoder = new TextEncoder();
  bytes.set(encoder.encode("RIFF"));
  header.setUint32(4, 36 + length, true);
  bytes.set(encoder.encode("WAVEfmt "), 8);
  header.setUint32(16, 16, true);
  header.setUint16(20, 1, true); // linear PCM
  header.setUint16(22, 1, true); // mono
  header.setUint32(24, sampleRate, true);
  header.setUint32(28, sampleRate * 2, true);
  header.setUint16(32, 2, true);
  header.setUint16(34, 16, true);
  bytes.set(encoder.encode("data"), 36);
  header.setUint32(40, length, true);
  return bytes;
}

export function wav(pcm: Uint8Array) {
  const header = wavHeader(pcm.length);
  const bytes = new Uint8Array(44 + pcm.length);
  bytes.set(header);
  bytes.set(pcm, 44);
  return bytes;
}
