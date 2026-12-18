import type { Score } from "./series";
import type { Timing } from "../convex/synthesis";

type Segment = {
  voice_id: string;
  start_time_seconds: number;
  end_time_seconds: number;
  dialogue_input_index: number;
};
type Turn = { id: string; start: number; end: number; cut: number; protect: boolean };
const hz = 24_000;
const frame = (t: number) => Math.round(t * hz);
const requireThat = (ok: boolean) => {
  if (!ok) throw new Error("Invalid cast timing");
};
const clamp = (x: number, lo: number, hi: number) => Math.max(lo, Math.min(hi, x));

// Find 40 ms of quiet around a change of speaker. A reported time may be
// inside the incoming syllable. Keep both voices dry at inseparable joins.
function quiet(x: Int16Array, at: number, lo: number, hi: number) {
  const radius = 480;
  let best = -1,
    dist = Infinity,
    run = 0;
  for (let i = Math.max(lo, at - 6960); i < Math.min(hi, at + 6960); i++) {
    run = Math.abs(x[i]) <= 76 ? run + 1 : 0;
    if (run < radius * 2) continue;
    const d = Math.abs(at - (i + 1 - radius));
    if (d < dist) {
      best = i + 1 - radius;
      dist = d;
    }
  }
  return best;
}

// Windowed sinc polyphase interpolation, with anti-aliasing before up-pitch.
const kernels = new Map<number, Float64Array>();
const half = 32,
  phases = 512;
function kernel(rate: number) {
  const saved = kernels.get(rate);
  if (saved) return saved;
  const scale = 0.975 / Math.max(1, rate);
  const table = new Float64Array((phases + 1) * 2 * half);
  for (let p = 0; p <= phases; p++) {
    let sum = 0;
    const base = p * 2 * half;
    for (let j = 0; j < 2 * half; j++) {
      const z = Math.PI * (j - half + 1 - p / phases);
      const y =
        (z ? Math.sin(z * scale) / z : scale) * (0.42 + 0.5 * Math.cos(z / half) + 0.08 * Math.cos((2 * z) / half));
      table[base + j] = y;
      sum += y;
    }
    for (let j = 0; j < 2 * half; j++) table[base + j] /= sum;
  }
  if (kernels.size >= 40) kernels.clear();
  kernels.set(rate, table);
  return table;
}
function transpose(x: Int16Array, rate: number) {
  const k = kernel(rate),
    result = new Float64Array(Math.round(x.length / rate));
  for (let i = 0; i < result.length; i++) {
    const t = i * rate,
      base = Math.floor(t),
      phase = Math.round((t - base) * phases);
    const start = base - half + 1,
      offset = phase * 2 * half;
    let value = 0;
    for (let j = Math.max(0, -start); j < Math.min(2 * half, x.length - start); j++)
      value += x[start + j] * k[offset + j];
    result[i] = value;
  }
  return result;
}

// Overlap matching keeps a speaker’s register independent of speech rate.
// Protect both ends. Align nearby waveforms before applying a cosine crossfade.
function pace(x: Float64Array, n: number) {
  const hop = 960,
    overlap = 660,
    reach = 225;
  if (x.length === n || Math.min(n, x.length) < hop * 4) return x;
  const y = new Float64Array(n);
  y.set(x.subarray(0, hop + overlap));
  let dest = hop;
  while (dest < n - hop * 2) {
    const expect = Math.round((dest * (x.length - hop)) / (n - hop));
    const hi = Math.min(x.length - hop - overlap, expect + reach),
      lo = Math.min(hi, Math.max(0, expect - reach));
    let best = lo,
      score = -Infinity;
    let ref = 0;
    for (let k = 0; k < overlap; k += 3) ref += y[dest + k] ** 2;
    for (let j = lo; j <= hi; j++) {
      let dot = 0,
        pow = 0;
      for (let k = 0; k < overlap; k += 3) {
        const v = x[j + k];
        dot += v * y[dest + k];
        pow += v * v;
      }
      const a = dot / Math.sqrt((ref + 10000) * (pow + 10000)) - (0.006 * Math.abs(j - expect)) / reach;
      if (a > score) {
        score = a;
        best = j;
      }
    }
    for (let k = 0; k < overlap; k++) {
      const b = (1 - Math.cos((Math.PI * k) / (overlap - 1))) * 0.5;
      y[dest + k] += (x[best + k] - y[dest + k]) * b;
    }
    y.set(x.subarray(best + overlap, best + hop + overlap), dest + overlap);
    dest += hop;
  }
  const last = x.length - (n - dest);
  for (let k = 0; k < overlap; k++) {
    const b = (1 - Math.cos((Math.PI * k) / (overlap - 1))) * 0.5;
    y[dest + k] += (x[last + k] - y[dest + k]) * b;
  }
  y.set(x.subarray(last + overlap), dest + overlap);
  return y;
}

export function mixScene(
  bytes: Uint8Array<ArrayBuffer>,
  timings: Timing[],
  segments: Segment[],
  inputs: readonly { voiceId: string; roleId?: string }[],
  tuning: Score["tuning"],
) {
  const profiles = new Map(tuning.map((t) => [t.roleId, t]));
  const x = new Int16Array(bytes.buffer, bytes.byteOffset, bytes.length / 2);
  const turns: Turn[] = [];
  for (const s of segments) {
    const input = inputs[s.dialogue_input_index];
    requireThat(input.voiceId === s.voice_id && !!input.roleId);
    const id = input.roleId!;
    const prev = turns.at(-1);
    if (prev?.id === id) {
      prev.end = frame(s.end_time_seconds);
      continue;
    }
    turns.push({ id, start: frame(s.start_time_seconds), end: frame(s.end_time_seconds), cut: 0, protect: false });
  }
  requireThat(!!turns.length && !!timings.length);
  const joins = new Map<number, number>();
  for (let i = 1; i < turns.length; i++) {
    const a = turns[i - 1],
      b = turns[i];
    const lo = Math.max(a.cut + 1, a.start + Math.min(1800, Math.floor((a.end - a.start) / 3)));
    const hi = Math.min(x.length, b.end - Math.min(1800, Math.floor((b.end - b.start) / 3)));
    const cut = quiet(x, b.start, lo, hi);
    if (cut < 0 || a.end - b.start > 3600) {
      a.protect = b.protect = true;
      b.cut = b.start;
    } else {
      b.cut = cut;
      joins.set(b.start, cut);
    }
  }
  let frames = 0;
  let skippedTuning = false;
  const pieces = turns.map((turn, i) => {
    const p = profiles.get(turn.id);
    const end = turns[i + 1]?.cut ?? x.length;
    const dry = x.subarray(turn.cut, end);
    const offset = frames;
    requireThat(dry.length > 0);
    let data = dry;
    const needsTuning = p && (p.pitch !== 1 || p.pace !== 1 || p.gain !== 0);
    if (needsTuning && (turn.protect || dry.length < 2400)) {
      skippedTuning = true;
    } else if (needsTuning) {
      const first = transpose(dry, p.pitch);
      const target = Math.round(dry.length / p.pace);
      const y = pace(first, target);
      if (y.length !== target) skippedTuning = true;
      let peak = 1;
      for (const v of y) peak = Math.max(peak, Math.abs(v));
      const gain = Math.min(10 ** (p.gain / 20), 30000 / peak);
      data = Int16Array.from(y, (v) => Math.round(v * gain));
    }
    frames += data.length;
    return { start: turn.cut, end, offset, data, role: turn.id, protected: turn.protect };
  });
  const audio = new Int16Array(frames);
  for (const s of pieces) audio.set(s.data, s.offset);
  function map(input: number) {
    const t = joins.get(input) ?? input;
    const piece = pieces.find((p) => t >= p.start && t <= p.end);
    if (!piece) throw Error("Timestamp outside the scene");
    return piece.offset + Math.round(((t - piece.start) * piece.data.length) / (piece.end - piece.start));
  }
  const moved = timings.map((t, i) => ({
    ...t,
    startFrame: map(t.startFrame),
    endFrame: map(t.endFrame),
    cutBefore: i === 0 ? 0 : t.cutBefore === null ? null : map(t.cutBefore),
  }));
  for (const [i, t] of moved.entries()) {
    const prev = moved[i - 1];
    if (prev && t.cutBefore !== null) {
      t.cutBefore = clamp(t.cutBefore, prev.startFrame + 1, t.startFrame);
      if (
        t.cutBefore < 480 ||
        t.cutBefore + 480 > frames ||
        audio.subarray(t.cutBefore - 480, t.cutBefore + 480).some((v) => Math.abs(v) > 100)
      )
        t.cutBefore = null;
    }
    requireThat(t.startFrame < t.endFrame && t.endFrame <= frames && (!prev || prev.startFrame < t.startFrame));
  }
  return {
    pcm: new Uint8Array(audio.buffer),
    frames,
    timings: moved,
    skippedTuning,
    edits: pieces.map((p) => ({
      role: p.role,
      source: p.start,
      start: p.offset,
      frames: p.data.length,
      protected: p.protected,
    })),
  };
}

// Improve a seek point only. A clean splice needs stronger proof and remains
// controlled by cutBefore. Never move forward into a soft consonant.
export function playbackStarts(pcm: Uint8Array, timings: { startFrame: number; cutBefore: number | null }[]) {
  const samples = new DataView(pcm.buffer, pcm.byteOffset, pcm.byteLength);
  const quiet = (i: number) => Math.abs(samples.getInt16(i * 2, true)) <= 110;
  const pad = frame(0.02),
    travel = frame(0.31);
  return timings.map(({ startFrame: at, cutBefore }, i) => {
    if (!i) return 0;
    const lo = Math.max(timings[i - 1].startFrame + 1, cutBefore ?? 0, at - travel);
    if (at - pad < 0 || at + pad > pcm.length / 2) return at;
    let run = 0;
    for (let n = at + pad - 1; n >= Math.max(0, lo - pad); n--) {
      run = quiet(n) ? run + 1 : 0;
      if (run === 2 * pad) return n + pad;
    }
    return at;
  });
}
