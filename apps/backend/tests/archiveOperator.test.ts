// @vitest-environment node
import { execFileSync } from "node:child_process";
import { copyFileSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { expect, test } from "vitest";

test.each([".", "apps/backend"])("the %s CLI exports all pages and rejects damaged or changing recordings", (location) => {
  const root = mkdtempSync(join(tmpdir(), "katari-operator-"));
  const operator = join(root, "scripts/katari-archive.mjs");
  const commands = join(root, location, "node_modules/.bin");
  const destination = join(root, "book");
  try {
    mkdirSync(join(root, "scripts"));
    mkdirSync(join(root, "apps/backend"), { recursive: true });
    mkdirSync(commands, { recursive: true });
    copyFileSync(new URL("../../../scripts/katari-archive.mjs", import.meta.url), operator);
    // Simulate authenticated CLI output only. No Convex project or login is required.
    writeFileSync(join(commands, "convex"), `#!/usr/bin/env node
const { createHash } = require("node:crypto");
const [command, name, body] = process.argv.slice(2);
const { id, cursor } = JSON.parse(body);
const clip = part => Buffer.from("RIFF" + part);
if (command !== "run" || !process.cwd().endsWith("/apps/backend")) process.exit(1);
if (name === "archive:inspect") {
  const index = cursor === "second" ? 2 : 0;
  const part = id + index;
  console.log(JSON.stringify({
    recording: { id, source: "mac", state: "partial", saved: 2, count: 3, updated: id === "changed" ? index : 5 },
    parts: [{ id: part, index, sha256: createHash("sha256").update(clip(part)).digest("hex") }],
    next: index === 0 ? "second" : null
  }));
} else if (name === "archive:read") {
  console.log(JSON.stringify({ $bytes: clip(id === "damaged2" ? "other" : id).toString("base64") }));
} else process.exit(1);
`, { mode: 0o700 });
    const run = (id: string, folder: string) => execFileSync(process.execPath, [operator, "export", id, folder],
      { cwd: root, stdio: "pipe", timeout: 15_000 });
    run("selected", destination);
    expect(statSync(destination).mode & 0o777).toBe(0o700);
    expect(readdirSync(destination).sort()).toEqual(["0001.wav", "0003.wav", "manifest.json"]);
    const manifest = JSON.parse(readFileSync(join(destination, "manifest.json"), "utf8"));
    expect(manifest.recording).toMatchObject({ state: "partial", saved: 2, count: 3 });
    expect(manifest.parts.map((p: { filename: string }) => p.filename)).toEqual(["0001.wav", "0003.wav"]);
    expect(readFileSync(join(destination, "0003.wav"), "utf8")).toBe("RIFFselected2");
    expect(statSync(join(destination, "0003.wav")).mode & 0o777).toBe(0o600);
    expect(() => run("selected", destination)).toThrow();
    for (const id of ["damaged", "changed"]) {
      const folder = join(root, id);
      expect(() => run(id, folder)).toThrow();
      expect(readdirSync(root)).not.toContain(id);
    }
  } finally { rmSync(root, { recursive: true, force: true }); }
}, 30_000);
