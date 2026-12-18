import { randomUUID } from "node:crypto";
import { closeSync, constants, openSync } from "node:fs";
import { copyFile, lstat, mkdir, open, readFile, rename, rm, writeFile } from "node:fs/promises";
import { spawnSync } from "node:child_process";
import { join } from "node:path";
import { z } from "zod";
import { LocalError, sha, type Transcript } from "./book";
import type { Cast, Voice } from "../convex/director";

export async function privateDirectory(directory: string) {
  await mkdir(directory, { mode: 0o700, recursive: true });
  const entry = await lstat(directory);
  if (!entry.isDirectory() || entry.uid !== process.getuid!() || entry.mode & 0o077)
    throw new LocalError("Katari needs a private folder owned by the current user.");
}

// macOS lockf can lock an inherited descriptor. The lock goes away even on process termination.
export async function exclusive<T>(root: string, run: () => Promise<T>) {
  await privateDirectory(root);
  const fd = openSync(join(root, ".lock"), constants.O_CREAT | constants.O_RDWR | constants.O_NOFOLLOW, 0o600);
  try {
    const lock = spawnSync("/usr/bin/lockf", ["-s", "-t", "0", "3"], { stdio: ["ignore", "ignore", "ignore", fd] });
    if (lock.status !== 0) throw new LocalError("Katari is already working on this Mac. Wait for it to finish.");
    return await run();
  } finally {
    closeSync(fd);
  }
}

export async function save(file: string, contents: string | Uint8Array) {
  const temp = file + "." + randomUUID();
  try {
    await writeFile(temp, contents, { mode: 0o600, flag: "wx", flush: true });
    await rename(temp, file);
  } finally {
    await rm(temp, { force: true });
  }
}

const digest = z.string().regex(/^[a-f0-9]{64}$/);
export const clip = z.strictObject({
  sha256: digest, frames: z.int().min(1).max(4_999_978), starts: z.array(z.int().nonnegative()).min(1).max(32),
  hashes: z.array(digest), performance: z.array(digest).optional(), cuts: z.array(z.int().nonnegative().nullable()), contextual: z.array(z.boolean()),
  previousHash: digest.optional(), nextHash: digest.optional(),
}).refine(c => c.starts[0] === 0 && c.cuts[0] === 0 && c.hashes.length === c.starts.length && (!c.performance || c.performance.length === c.starts.length) &&
  c.contextual.length === c.starts.length && c.cuts.length === c.starts.length &&
  c.starts.every((x, i) => x < c.frames && (!i || x > c.starts[i-1])) &&
  c.cuts.every((x, i) => x === null || (x <= c.starts[i] && (!i || x > c.starts[i-1]))));
export type Clip = z.infer<typeof clip>;

export async function readAudio(directory: string, part: Pick<Clip, "sha256" | "frames">) {
  const path = join(directory, part.sha256 + ".wav");
  const info = await lstat(path);
  if (info.isFile() && info.size === 44 + 2 * part.frames) {
    const data = await readFile(path);
    if (sha(data) === part.sha256) return data;
  }
  throw new LocalError("A saved recording is damaged. Restore its local copy before continuing.");
}

export async function checkDestination(output: string) {
  if (!output.endsWith(".katariaudio")) throw new LocalError("Choose a .katariaudio output file.");
  const exists = await lstat(output).catch(error => { if (error.code !== "ENOENT") throw error; });
  if (exists) throw new LocalError("Choose a new output filename. Katari keeps existing recordings.");
  const probe = output + "." + randomUUID() + ".tmp";
  const file = await open(probe, "wx", 0o600).catch(() => {
    throw new LocalError("Choose an existing, writable folder for the output file.");
  });
  try { await file.close(); } finally { await rm(probe, { force: true }); }
}

export async function exportRecording(directory: string, output: string, book: Transcript, clips: Clip[], cast: Cast, voices: Voice[]) {
  let first = 0;
  const parts = clips.map(({ sha256, frames, starts, hashes }) => {
    if (!hashes.every((hash, i) => book.passages[first + i]?.hash === hash))
      throw new LocalError("The recording does not match the book.");
    const part = { sha256, frames, first, starts };
    first += starts.length;
    return part;
  });
  if (first !== book.passages.length) throw new LocalError("The recording does not match the book.");
  await writeRecording(output, {
    editionID: book.editionID, offset: book.offset, model: book.model, passageHashes: book.passages.map(p => p.hash), parts,
    cast: cast.roles.map(role => {
      const name = role.roleId === "narrator" ? "Narrator" : role.aliases[0] ?? role.roleId;
      const aliases = [...new Set(role.aliases)].filter(alias => alias !== name && alias !== role.roleId);
      return {
        id: role.roleId, name,
        voice: voices.find(v => v.voiceId === role.voiceId)?.style ?? role.voiceId,
        voiceKey: sha("katari-voice-v1\n" + role.voiceId),
        aliases: aliases.length ? aliases : undefined,
      };
    }),
  }, i => readAudio(directory, clips[i]));
}

export interface Recording {
  editionID: string;
  offset: number;
  model: Transcript["model"];
  passageHashes: string[];
  parts: (Pick<Clip, "sha256" | "frames" | "starts"> & { first: number })[];
  cast: { id: string; name: string; voice: string; voiceKey?: string; aliases?: string[] }[];
}

export async function writeRecording(output: string, recording: Recording, read: (i: number) => Promise<Buffer>) {
  const size = recording.parts.reduce((sum, part) => sum + 44 + 2 * part.frames, 0);
  if (size > 3_000_000_000) throw new LocalError("Export a shorter selection. The iPhone accepts up to 3 GB of offline audio.");
  const header = Buffer.from(JSON.stringify(recording));
  if (header.length > 4 * 1024 * 1024) throw new LocalError("Export a shorter selection.");
  const length = Buffer.alloc(4);
  length.writeUInt32LE(header.length);
  const temporary = output + "." + randomUUID() + ".tmp";
  const file = await open(temporary, "wx", 0o600);
  try {
    await file.writeFile(Buffer.concat([Buffer.from("KatariAudio1\n"), length, header]));
    for (let i = 0; i < recording.parts.length; i++) await file.writeFile(await read(i));
    await file.sync();
    await copyFile(temporary, output, constants.COPYFILE_EXCL | constants.COPYFILE_FICLONE);
  } finally {
    await file.close();
    await rm(temporary, { force: true });
  }
}
