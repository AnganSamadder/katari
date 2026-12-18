import { randomBytes, randomUUID } from "node:crypto";
import { link, lstat, readFile, rm, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { z } from "zod";
import { castSchema } from "../convex/director";
import { selection } from "../convex/planning";
import { LocalError, sha, type Production } from "./book";
import { clip, privateDirectory, readAudio, save } from "./storage";

const digest = selection.shape.work;
const assignment = castSchema.shape.roles.element.pick({ roleId: true, voiceId: true });
const backup = z.strictObject({
  origin: z.string(), owner: digest, creation: z.uuidv4(), signature: digest,
  count: z.int().min(1).max(3000), language: selection.shape.language,
  model: z.union([selection.shape.model, z.literal("unknown")]),
  title: z.string().max(512),
  // Clip indices preserve gaps. Older queues stored only a contiguous suffix.
  pending: z.array(z.strictObject({
    index: z.int().nonnegative().optional(), first: z.int().nonnegative(), voices: z.array(assignment).max(40),
  })).max(3000),
});
export const takeSchema = z.object({
  work: digest, editionID: digest, offset: z.int().nonnegative(), clips: z.array(clip),
  backup: backup.optional(),
}).refine(t => !t.backup || (t.backup.pending.length <= t.clips.length && t.clips.length <= t.backup.count));
type Take = z.infer<typeof takeSchema>;
type Archive = Awaited<ReturnType<typeof openArchive>>;
const deleted = Symbol("archive_deleted");

export function archiveOrigin() {
  const value = process.env.KATARI_AUDIOBOOK_URL ?? "";
  const url = URL.parse(value);
  if (!url || url.protocol !== "https:" || !/^https:\/\/[^\s@/?#\\]+\/?$/i.test(value))
    throw new LocalError("Set KATARI_AUDIOBOOK_URL to the HTTPS origin of Katari’s private archive.");
  return url.origin;
}

// Called under the CLI's profile lock. Never share an archive identity with another service.
async function accountKey(profile: string, origin: string) {
  await privateDirectory(profile);
  const file = join(profile, "archive-" + sha(origin) + ".key");
  const info = await lstat(file).catch(error => {
    if (error.code !== "ENOENT") throw error;
  });
  if (!info) {
    const key = randomBytes(32).toString("hex");
    await save(file, key);
    return key;
  }
  if (info.isFile() && info.uid === process.getuid!() && !(info.mode & 0o077) && info.size === 64) {
    const key = await readFile(file, "utf8");
    if (/^[0-9a-f]{64}$/.test(key)) return key;
  }
  throw new LocalError("Cannot verify the private archive key. Restore its owner-only file before continuing.");
}

export async function openArchive(profile: string, mode: "write" | "manage" | "list" = "write") {
  const origin = archiveOrigin();
  const key = await accountKey(profile, origin);
  const owner = sha(key);
  async function post(action: string, data: Record<string, unknown> | Buffer<ArrayBuffer>) {
    try {
      const binary = data instanceof Uint8Array;
      const response = await fetch(origin + "/v1/audiobooks/" + action, {
        method: "POST", redirect: "error", signal: AbortSignal.timeout(binary || action === "archiveAudio" ? 90_000 : 15_000),
        headers: { "X-Katari-Key": key, "Content-Type": binary ? "application/octet-stream" : "application/json" },
        body: binary ? data : JSON.stringify(data),
      });
      if (action === "archiveAudio" && (response.status === 403 || response.status === 400)) {
        const { error } = await response.json();
        if (error === "access_denied" || error === "not_ready") return null;
      }
      if (response.status === 200 && action === "archiveAudio") {
        if (!response.body || response.headers.get("content-type")?.split(";")[0] !== "audio/wav" ||
            Number(response.headers.get("content-length")) > 10_000_000) throw new Error();
        const reader = response.body.getReader();
        const chunks: Uint8Array[] = [];
        let size = 0;
        for (;;) {
          const { value, done } = await reader.read();
          if (done) break;
          size += value.length;
          if (size > 10_000_000) { await reader.cancel(); throw new Error(); }
          chunks.push(value);
        }
        return Buffer.concat(chunks);
      }
      if (response.status === 200) return await response.json();
      if (response.status === 409 && (await response.json())?.error === "archive_deleted") return deleted;
    } catch { /* Do not expose response bodies or credentials. */ }
    throw new LocalError("Could not reach Katari’s private archive. Check the deployment and your connection.");
  }
  // Local pending IDs are useful even if the server is currently unreachable.
  if (mode !== "list") {
    const status = await post("archiveStatus", {});
    if (status?.owner !== owner || (mode === "write" && status.enabled !== true))
      throw new LocalError("The private archive is disabled or could not verify this profile. Check the deployment before recording.");
  }
  return { origin, owner, post };
}

const page = z.object({
  items: z.array(z.object({
    creation: z.uuidv4(), source: z.enum(["mac", "iphone"]), title: z.string().max(512),
    saved: z.int().nonnegative(), count: z.int().positive(),
  })),
  next: z.string().min(1).nullable(),
});

async function* remoteBackups(archive: Archive) {
  const seen = new Set<string>();
  let cursor: string | null = null;
  do {
    const { items, next } = page.parse(await archive.post("archiveList", { cursor }));
    yield* items;
    if (next && seen.has(next)) throw new LocalError("Could not finish listing the private archive.");
    if (next) seen.add(next);
    cursor = next;
  } while (cursor);
}

export async function listBackups(archive: Archive, pending: Map<string, number>) {
  let found = false;
  try {
    for await (const { creation, source, title, saved, count } of remoteBackups(archive)) {
      found = true;
      console.log(creation, source, `${saved}/${count}`, title.replace(/[\p{Cc}\p{Cf}]/gu, " "),
        pending.has(creation) ? "· awaiting confirmation" : "");
      pending.delete(creation);
    }
  } finally {
    for (const [id, count] of pending) console.log(id, "mac · pending clips", count);
  }
  if (!found && !pending.size) console.log("No private backups found for this profile at " + archive.origin + ".");
}

export async function deleteBackup(archive: Archive, id: string | undefined, local: boolean) {
  const creation = z.uuidv4().parse(id);
  // Only a verified local queue may need a tombstone before its first upload.
  if (!local) {
    let found = false;
    for await (const item of remoteBackups(archive)) {
      if (item.creation === creation) { found = true; break; }
    }
    if (!found) throw new LocalError("No matching backup in this profile and private archive.");
  }
  const response = await archive.post("archiveDelete", { creation });
  if (!z.strictObject({}).safeParse(response).success) throw new LocalError("Could not confirm backup deletion.");
}

export function matches(archive: Archive, take: Take) {
  return take.backup?.owner === archive.owner && take.backup.origin === archive.origin;
}

// Old indexes contain exact audio and timing but did not identify the director
// model. Don't attribute them to the model currently selected for new work.
export function queueSaved(archive: Archive, take: Take, book: Production["book"], voices: z.infer<typeof assignment>[]) {
  if (take.backup || take.editionID !== book.editionID) throw new LocalError("The saved selection changed.");
  let first = take.offset;
  const pending = take.clips.map((clip, index) => {
    const entry = { index, first, voices };
    first += clip.hashes.length;
    return entry;
  });
  take.backup = backup.parse({
    origin: archive.origin, owner: archive.owner, creation: randomUUID(), signature: sha("saved:" + take.editionID),
    count: pending.length, language: book.language, model: "unknown", title: book.title, pending,
  });
}

// The local index supplies the expected order, lengths and hashes. Never
// overwrite a damaged or unrelated file, even if it appears during the fetch.
export async function restoreBackup(archive: Archive, take: Take, directory: string) {
  if (!take.backup || !matches(archive, take)) throw new LocalError("Restore the original archive and profile.");
  await privateDirectory(directory);
  let damaged = 0, missing = 0;
  for (const [index, part] of take.clips.entries()) {
    try { await readAudio(directory, part); continue; }
    catch (error) {
      if (error instanceof LocalError) { damaged++; continue; }
      if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error;
    }
    const audio = await archive.post("archiveAudio", { creation: take.backup.creation, index });
    if (!Buffer.isBuffer(audio) || audio.length !== 44 + part.frames * 2 || sha(audio) !== part.sha256) {
      missing++;
      continue;
    }
    const file = join(directory, part.sha256 + ".wav");
    const temp = file + "." + randomUUID();
    try {
      await writeFile(temp, audio, { mode: 0o600, flag: "wx", flush: true });
      await link(temp, file);
    } finally { await rm(temp, { force: true }); }
  }
  if (damaged || missing) throw new LocalError(
    `Recovered the verified clips. Skipped ${damaged} damaged local files and ${missing} missing or mismatched backups.`);
}

export function startTake(archive: Archive, { book, scenes, performance }: Production, takes: Take[]): Take {
  const { work, editionID, offset, language, model, title } = book;
  const signature = sha(JSON.stringify([work, editionID, offset, language, model, title, book.edges,
    book.passages, scenes.map(s => s.count), ...(performance ? [performance.performance] : [])]));
  const partial = takes.find(t => matches(archive, t) && t.backup?.signature === signature &&
    t.clips.length < scenes.length && t.clips.every((part, i) => {
      const scene = scenes[i];
      return (scene.source || scene.rest) && part.hashes.length === scene.count && part.hashes.every((h, j) =>
        book.passages[scene.first + j].hash === h && part.performance?.[j] === performance?.performance[scene.first + j]);
    }));
  if (partial) return partial;
  const { origin, owner } = archive;
  const take: Take = { work, editionID, offset, clips: [], backup: {
    origin, owner, signature, creation: randomUUID(), count: scenes.length, language, model, title, pending: [],
  } };
  takes.unshift(take);
  return take;
}

export async function flushBackup(archive: Archive, take: Take, directory: string, persist: () => Promise<void>) {
  const backup = take.backup;
  if (!backup || !matches(archive, take)) throw new LocalError("Restore the original archive and profile to retry.");
  const { pending, creation, count, language, title, model } = backup;
  const offset = take.clips.length - pending.length;
  const queue = pending.map((p, i) => ({ ...p, index: p.index ?? offset + i }));
  if (queue.some(({ index }, i) => index >= take.clips.length || (i && index <= queue[i - 1].index)))
    throw new LocalError("Cannot verify the local backup index.");
  backup.pending = queue;
  let damaged = false;
  for (const { index, first, voices } of queue) {
    const part = take.clips[index];
    let audio;
    try { audio = await readAudio(directory, part); }
    catch { damaged = true; continue; }
    const header = Buffer.from(JSON.stringify({
      consent: "private-archive-v1", source: "mac", creation, index, count, edition: take.editionID,
      work: take.work, language, title, model, first, scalarOffset: 0, hashes: part.hashes,
      starts: part.starts.map(frame => frame / 24000), duration: part.frames / 24000, voices, sha256: part.sha256,
    }));
    const length = Buffer.alloc(4);
    length.writeUInt32LE(header.length);
    const ack = await archive.post("archive", Buffer.concat([length, header, audio])).catch(() => undefined);
    if (ack === deleted) {
      delete take.backup;
      await persist();
      throw new LocalError("This backup was deleted. Katari stopped retrying it and kept your local recording.");
    }
    if (ack?.archived !== true || ack.creation !== creation || ack.index !== index || ack.sha256 !== part.sha256)
      return false;
    backup.pending = backup.pending.filter(p => p.index !== index);
    await persist();
  }
  if (damaged) throw new LocalError("A queued clip is missing or damaged. Restore the local file before retrying.");
  return true;
}
