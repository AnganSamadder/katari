// @vitest-environment node
import { mkdtemp, readFile, readdir, rm, symlink, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import { wav } from "../convex/synthesis";
import * as books from "../personal/book";
import { run } from "../personal/cli";
import { combine } from "../personal/combine";
import { parseCommand } from "../personal/commands";
import { exportRecording, writeRecording, type Recording } from "../personal/storage";

const { sha } = books;
const texts = ["Boards creaked.", "A bell rang.", "“Ready?”", "Oars dipped.", "“On we go.”", "The fog lifted."];
const book = books.readTranscript({
  editionID: sha("The Ferry"), work: sha("Demo"), language: "en", offset: 0,
  title: "The Ferry", model: "gpt-6.3-astra", texts, chapters: [0, 3],
  passages: texts.map(t => ({ hash: sha(t), count: t.length })),
});
let dir: string, output: string;
beforeEach(async () => {
  dir = await mkdtemp(join(tmpdir(), "combine-"));
  output = join(dir, "book.katariaudio");
});
afterEach(async () => {
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  await rm(dir, { recursive: true });
});

function make(offset: number, count: number, key?: string) {
  const audio = Buffer.from(wav(Buffer.alloc(count * 960, offset + 1)));
  const recording: Recording = {
    editionID: book.editionID, offset, model: book.model,
    passageHashes: book.passages.slice(offset, offset + count).map(p => p.hash),
    parts: [{ sha256: sha(audio), frames: count * 480, first: 0, starts: Array.from({ length: count }, (_, i) => 480 * i) }],
    cast: [{ id: "narrator", name: "Narrator", voice: "Warm", voiceKey: key }],
  };
  return { recording, audio };
}
async function source(name: string, { recording, audio }: ReturnType<typeof make>) {
  const path = join(dir, name + ".katariaudio");
  await writeRecording(path, recording, async () => audio);
  return path;
}

it("combines in book order, skips nested and straddling excerpts and never prompts or contacts providers", async () => {
  const a = make(1, 2);
  const b = make(3, 3, sha("first"));
  b.recording.cast.push({ id: "guide", name: "Guide", voice: "Cheerful" });
  const head = await source("head", a);
  const tail = await source("tail", b);
  const excerpt = await source("excerpt", make(1, 1, sha("old")));
  const across = await source("across", make(2, 2, sha("old")));
  const imported = vi.spyOn(books, "importBook").mockResolvedValue(book);
  const network = vi.fn(() => { throw new Error("offline"); });
  vi.stubGlobal("fetch", network);
  const prompt = vi.fn();
  const message = vi.spyOn(console, "log").mockImplementation(() => {});
  await run(["combine", "example.epub", tail, across, excerpt, head, "--output", output], dir, prompt);
  expect(imported).toHaveBeenCalledWith("example.epub", expect.objectContaining({ scope: "book", from: 0 }));
  expect(network).not.toHaveBeenCalled();
  expect(prompt).not.toHaveBeenCalled();
  expect(message).toHaveBeenCalledWith(expect.stringContaining("2–6"));
  const data = await readFile(output);
  const end = 17 + data.readUInt32LE(13);
  expect(JSON.parse(data.subarray(17, end).toString())).toEqual({
    ...a.recording, cast: b.recording.cast,
    passageHashes: book.passages.slice(1).map(p => p.hash),
    parts: [...a.recording.parts, { ...b.recording.parts[0], first: 2 }],
  });
  expect(data.subarray(end)).toEqual(Buffer.concat([a.audio, b.audio]));
  const again = join(dir, "again.katariaudio");
  await combine(book, [excerpt, output, tail], again);
  expect(await readFile(again)).toEqual(data);
  await expect(combine(book, [head, tail], output)).rejects.toThrow("new output");
  expect(await readFile(output)).toEqual(data);
});

it("uses the shorter opening if only that exact join can complete the volume", async () => {
  const head = make(0, 2), tail = make(2, 4);
  const longer = await source("longer", make(0, 4));
  const paths = [longer, await source("tail", tail), await source("head", head)];
  const result = await combine(book, paths, output);
  expect(result.parts.map(p => p.first)).toEqual([0, 2]);
  const data = await readFile(output);
  expect(data.subarray(17 + data.readUInt32LE(13))).toEqual(Buffer.concat([head.audio, tail.audio]));
  const full = await source("full", make(0, 6));
  const chosen = await combine(book, [...paths, full], join(dir, "copy.katariaudio"));
  expect(chosen.parts).toHaveLength(1);
});

it("keeps alternative casts at the same endpoint until the next chapter can play", async () => {
  const a = sha("A"), b = sha("B");
  const opening = await source("opening", make(0, 2, a));
  const audition = await source("audition", make(0, 2, b));
  const middle = await source("middle", make(2, 2, a));
  const longer = await source("longer", make(0, 4, b));
  const end = await source("end", make(4, 2, a));
  const paths = [longer, audition, opening, middle, end];
  for (const [i, inputs] of [paths, [...paths].reverse(), paths.slice(1)].entries()) {
    const result = await combine(book, inputs, join(dir, i + ".katariaudio"));
    expect(result.cast[0].voiceKey).toBe(a);
    expect(result.parts.map(p => p.first)).toEqual([0, 2, 4]);
  }
});

it("preserves secondary character and narrator names from fresh chapter exports", async () => {
  const paths = [];
  for (const offset of [0, 3]) {
    const { recording, audio } = make(offset, 3);
    const part = recording.parts[0];
    await writeFile(join(dir, part.sha256 + ".wav"), audio);
    const path = join(dir, "chapter-" + offset + ".katariaudio");
    const chapter = { ...book, offset, chapters: [0], passages: book.passages.slice(offset, offset + 3),
      texts: texts.slice(offset, offset + 3) };
    await exportRecording(dir, path, chapter, [{
      ...part, hashes: recording.passageHashes, cuts: part.starts, contextual: [false, false, false],
    }], { roles: [
      { roleId: "narrator", voiceId: "v0", aliases: ["Storyteller"], description: "Warm" },
      offset === 0
        ? { roleId: "guide", voiceId: "v1", aliases: ["Ferrywoman", "Alice"], description: "Quiet" }
        : { roleId: "lead", voiceId: "v2", aliases: ["ＡＬＩＣＥ"], description: "Bright" },
    ], pronunciations: [] }, []);
    paths.push(path);
  }
  const data = await readFile(paths[0]);
  const header = JSON.parse(data.subarray(17, 17 + data.readUInt32LE(13)).toString());
  expect(header.cast).toMatchObject([
    { name: "Narrator", aliases: ["Storyteller"] }, { name: "Ferrywoman", aliases: ["Alice"] },
  ]);
  await expect(combine(book, paths, output)).rejects.toThrow("role");
  expect(await readdir(dir)).not.toContain("book.katariaudio");
});

it("bounds incompatible cast combinations and never publishes a partial book", async () => {
  const paths = [await source("tail", make(5, 1, sha("incompatible")))];
  for (let i = 0; i < 5; i++) {
    for (let take = 0; take < 5; take++) {
      const part = make(i, 1, sha("narrator"));
      part.recording.cast.push({ id: "guest" + i, name: "Guest " + i, voice: "Take " + take });
      paths.push(await source("chapter-" + i + "-" + take, part));
    }
  }
  await expect(combine(book, paths, output)).rejects.toThrow("competing takes");
  expect(await readdir(dir)).not.toContain("book.katariaudio");
});

it("rejects conflicting role IDs for the same normalized name, even after a display name change", async () => {
  const a = make(0, 2), b = make(2, 2), c = make(4, 2);
  a.recording.cast.push({ id: "guide", name: "Ferrywoman", voice: "Quiet" });
  b.recording.cast.push({ id: "guide", name: "Alice", voice: "Quiet" });
  c.recording.cast.push({ id: "lead", name: "ＡＬＩＣＥ", voice: "Bright" });
  const paths = [await source("a", a), await source("b", b), await source("c", c)];
  await expect(combine(book, paths, output)).rejects.toThrow("role");
  await expect(combine(book, paths.slice(1), output)).rejects.toThrow("role");
  const combined = join(dir, "chapters.katariaudio");
  await combine(book, paths.slice(0, 2), combined);
  await expect(combine(book, [combined, paths[2]], output)).rejects.toThrow("role");
  expect(await readdir(dir)).not.toContain("book.katariaudio");
});

it("requires complete coverage, matching text and a consistent cast even across legacy files", async () => {
  const first = await source("head", make(0, 2, sha("first")));
  const next = await source("next", make(2, 1));
  const last = await source("last", make(3, 3, sha("second")));
  const overlap = await source("across", make(1, 2));
  await expect(combine(book, [first, last], output)).rejects.toThrow("gaps");
  await expect(combine(book, [first, overlap], output)).rejects.toThrow("overlap");
  await expect(combine(book, [first, next, last], output)).rejects.toThrow("voices");
  const legacy = make(2, 1);
  legacy.recording.cast[0].voice = "Another";
  await expect(combine(book, [first, await source("legacy", legacy)], output)).rejects.toThrow("voices");
  const changed = make(2, 2);
  changed.recording.passageHashes[1] = sha("Oars slipped.");
  await expect(combine(book, [first, await source("edited", changed)], output)).rejects.toThrow("EPUB");
  await expect(combine({ ...book, editionID: sha("other") }, [first, next], output)).rejects.toThrow("EPUB");
  expect(await readdir(dir)).not.toContain("book.katariaudio");
});

it.each(["checksum", "truncated", "trailing", "timing", "format", "offset", "fingerprint", "alias", "oversized"])(
  "rejects %s damage without publishing a partial file", async kind => {
    const first = await source("first", make(0, 3));
    const last = make(3, 3);
    if (kind === "format") {
      last.audio.writeUInt32LE(44100, 24);
      last.recording.parts[0].sha256 = sha(last.audio);
    }
    if (kind === "fingerprint") last.recording.cast[0].voiceKey = "bad";
    if (kind === "alias") last.recording.cast[0].aliases = ["a".repeat(65)];
    if (kind === "checksum") last.audio[48] ^= 1;
    if (kind === "timing") last.recording.parts[0].starts[1] = 0;
    if (kind === "offset") last.recording.parts[0].first++;
    const second = await source("second", last);
    const data = await readFile(second);
    if (kind === "truncated") await writeFile(second, data.subarray(0, -1));
    if (kind === "trailing") await writeFile(second, Buffer.concat([data, Buffer.from("x")]));
    if (kind === "oversized") { data.writeUInt32LE(0xffffffff, 13); await writeFile(second, data); }
    await expect(combine(book, [first, second], output)).rejects.toThrow("damaged");
    expect((await readdir(dir)).sort()).toEqual(["first.katariaudio", "second.katariaudio"]);
  });

it("rejects source symlinks, missing inputs and billing options", async () => {
  const first = await source("a", make(0, 3));
  const second = join(dir, "b.katariaudio");
  await symlink(first, second);
  await expect(combine(book, [first, second], output)).rejects.toThrow();
  const args = ["combine", "example.epub", first, second, "--output", output];
  expect(() => parseCommand([...args, "--billing", "api"])).toThrow();
  expect(() => parseCommand([...args, "--review-audio"])).toThrow();
  expect(() => parseCommand(args.filter(arg => arg !== second))).toThrow();
  expect(() => parseCommand(args.slice(0, -2))).toThrow();
});
