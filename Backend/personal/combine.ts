import { constants } from "node:fs";
import { open, type FileHandle } from "node:fs/promises";
import { z } from "zod";
import { wavHeader } from "../convex/synthesis";
import { LocalError, sha, type Transcript } from "./book";
import { checkDestination, clip, writeRecording, type Recording } from "./storage";

const digest = clip.shape.sha256;
const manifest = z.object({
  editionID: digest,
  offset: z.int().nonnegative(),
  model: z.enum(["gpt-6.3-astra", "gpt-6.2-sol"]),
  passageHashes: z.array(digest).min(1).max(30_000),
  parts: z.array(z.object({
    sha256: digest, frames: clip.shape.frames, first: z.int().nonnegative(),
    starts: z.array(z.int().nonnegative()).min(1).max(30_000),
  })).min(1).max(30_000),
  cast: z.array(z.object({
    id: z.string().regex(/^[a-zA-Z0-9_-]{1,80}$/), name: z.string().min(1).max(64), voice: z.string().min(1).max(200),
    voiceKey: digest.optional(), aliases: z.array(z.string().min(1).max(64)).max(8).optional(),
  })).max(40),
});

const damaged = () => new LocalError("A recording is damaged or incomplete. Choose a complete .katariaudio file.");

async function bytes(file: FileHandle, length: number) {
  const data = Buffer.alloc(length);
  let done = 0;
  while (done < length) {
    const { bytesRead } = await file.read(data, done, length - done);
    if (!bytesRead) throw damaged();
    done += bytesRead;
  }
  return data;
}

async function readHeader(file: FileHandle, book: Transcript): Promise<Recording> {
  const info = await file.stat();
  if (!info.isFile()) throw damaged();
  const preamble = await bytes(file, 17);
  const length = preamble.readUInt32LE(13);
  if (preamble.toString("utf8", 0, 13) !== "KatariAudio1\n" || !length || length > 4 * 1024 * 1024) throw damaged();
  let data: Recording;
  try {
    const json = new TextDecoder("utf-8", { fatal: true }).decode(await bytes(file, length));
    data = manifest.parse(JSON.parse(json));
  } catch { throw damaged(); }
  if (data.editionID !== book.editionID || data.passageHashes.some((h, i) => book.passages[data.offset - book.offset + i]?.hash !== h))
    throw new LocalError("This recording does not match the EPUB and its spoken passages.");
  let count = 0, size = 0;
  for (const part of data.parts) {
    if (part.first !== count || part.starts[0] !== 0 ||
        part.starts.some((x, i) => x >= part.frames || (i > 0 && x <= part.starts[i - 1]))) throw damaged();
    count += part.starts.length;
    size += 44 + part.frames * 2;
  }
  if (count !== data.passageHashes.length || size !== info.size - length - 17 ||
      new Set(data.cast.map(r => r.id)).size !== data.cast.length) throw damaged();
  return data;
}

function addCast(cast: Recording["cast"], incoming: Recording["cast"], owners: Map<string, string>) {
  if (!incoming.some(role => role.id === "narrator"))
    throw new LocalError("A recording has no narrator to match against the other chapters.");
  for (const role of incoming) {
    for (const name of [role.id, role.name, ...(role.aliases ?? [])]) {
      const key = name.normalize("NFKC").toLowerCase();
      if (owners.has(key) && owners.get(key) !== role.id)
        throw new LocalError("The recordings assign the same character to different roles. Choose a matching cast.");
      owners.set(key, role.id);
    }
    const previous = cast.find(r => r.id === role.id);
    if (!previous) cast.push(role);
    // Exports made before voice fingerprints only carry the voice description.
    else if (previous.voiceKey && role.voiceKey ? previous.voiceKey !== role.voiceKey : previous.voice !== role.voice)
      throw new LocalError("The recordings use different voices for the same role. Choose a matching cast.");
    else {
      previous.voiceKey ??= role.voiceKey;
      // Keep display names from the inputs. Joining the output again must
      // enforce the very same character identities as a single combine.
      const names = new Set([...(previous.aliases ?? []), role.name, ...(role.aliases ?? [])]);
      names.delete(previous.name);
      names.delete(previous.id);
      if (names.size > 8) throw new LocalError("A role has too many alternate names for one recording.");
      if (names.size) previous.aliases = [...names];
    }
  }
  if (cast.length > 40) throw new LocalError("The combined cast exceeds the iPhone limit of 40 roles.");
}

type Source = { file: FileHandle; recording: Recording };

// Try the longest take first, but only retire an alternative after checking
// the chapters that follow it. A newer audition may have a different cast.
function wholeFiles(sources: Source[]) {
  if (!sources.length) throw damaged();
  const end = sources.reduce((max, { recording: r }) => Math.max(max, r.offset + r.passageHashes.length), 0);
  const sorted = sources.sort((a, b) => a.recording.offset - b.recording.offset ||
    b.recording.passageHashes.length - a.recording.passageHashes.length);
  const start = sorted[0].recording.offset;
  // Index only exact joins that can reach the last passage without cutting audio.
  const choices = new Map<number, Source[]>();
  for (const source of sorted.reverse()) {
    const { offset, passageHashes } = source.recording;
    const next = offset + passageHashes.length;
    if (next !== end && !choices.has(next)) continue;
    const options = choices.get(offset) ?? [];
    options.push(source);
    choices.set(offset, options);
  }

  type Take = { chain: Source[]; cast: Recording["cast"]; owners: Map<string, string> };
  const pending: { source: Source; prefix?: Take }[] = (choices.get(start) ?? []).map(source => ({ source }));
  const seen = new Map<number, Set<string>>();
  let mismatch: LocalError | undefined;
  // Competing takes across many chapters can multiply exponentially. Allow
  // every input plus bounded backtracking, as on iPhone.
  let remaining = sources.length + 1_024;
  while (pending.length) {
    if (!remaining--) throw new LocalError("Too many competing takes. Choose one recording per chapter.");
    const { source, prefix } = pending.pop()!;
    const { offset, passageHashes, model } = source.recording;
    const next = offset + passageHashes.length;
    const cast = prefix?.cast.map(r => ({ ...r })) ?? [];
    const owners = new Map(prefix?.owners);
    try {
      if (prefix && prefix.chain[0].recording.model !== model)
        throw new LocalError("Choose recordings made with the same director model.");
      addCast(cast, source.recording.cast, owners);
    } catch (error) {
      if (!(error instanceof LocalError)) throw error;
      mismatch ??= error;
      continue;
    }
    const take = { chain: [...(prefix?.chain ?? []), source], cast, owners };
    if (next === end) return take;
    const key = JSON.stringify([model, cast]);
    const explored = seen.get(next) ?? new Set<string>();
    if (explored.has(key)) continue;
    explored.add(key);
    seen.set(next, explored);
    for (const option of choices.get(next) ?? []) pending.push({ source: option, prefix: take });
  }
  throw mismatch ?? new LocalError("Choose consecutive chapters without gaps or partial overlaps. Katari won’t cut through a scene.");
}

// Imported files never become paid render history. In particular, a portable
// manifest cannot establish the pronunciation, retake or backup permissions of a take.
export async function combine(book: Transcript, paths: string[], output: string) {
  await checkDestination(output);
  const sources: Source[] = [];
  const files: FileHandle[] = [];
  try {
    for (const path of paths) {
      const file = await open(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
      files.push(file);
      sources.push({ file, recording: await readHeader(file, book) });
    }
    const { chain, cast } = wholeFiles(sources);
    const first = chain[0].recording;
    const result: Recording = { editionID: book.editionID, offset: first.offset, model: first.model,
      passageHashes: [], parts: [], cast };
    const audio: FileHandle[] = [];
    for (const { file, recording } of chain) {
      const start = result.passageHashes.length;
      result.passageHashes.push(...recording.passageHashes);
      for (const part of recording.parts) {
        result.parts.push({ ...part, first: start + part.first });
        audio.push(file);
      }
    }
    await writeRecording(output, result, async i => {
      const { frames, sha256 } = result.parts[i];
      const data = await bytes(audio[i], 44 + frames * 2);
      if (sha(data) !== sha256 || !data.subarray(0, 44).equals(wavHeader(frames * 2))) throw damaged();
      return data;
    });
    return result;
  } finally {
    await Promise.all(files.map(file => file.close()));
  }
}
