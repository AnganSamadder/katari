#!/usr/bin/env node
// Operator-only client. The Convex CLI authorizes the selected deployment. No
// deployment key, private download URL or administrative code ships in the app.
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync, mkdirSync, rmdirSync, unlinkSync, writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { resolve } from "node:path";

const backend = fileURLToPath(new URL("../apps/backend/", import.meta.url));
const cli = [backend, resolve(backend, "../..")]
  .map(dir => resolve(dir, "node_modules/.bin/convex"))
  .find(file => existsSync(file));
const sources = ["managed", "mac", "iphone"];
const help = `Browse the private Katari deployment selected in apps/backend.

  scripts/katari-archive.mjs list [managed|mac|iphone] [cursor]
  scripts/katari-archive.mjs inspect RECORDING_ID [cursor]
  scripts/katari-archive.mjs export RECORDING_ID NEW_PRIVATE_DIRECTORY
  scripts/katari-archive.mjs save PART_ID NEW_FILE

List and inspect return one page. Pass the returned next cursor to continue.
Export saves every available clip in order with a manifest of positions and timing.
Save one private clip as .mp3 for iPhone or .wav for Mac and managed recordings.`;

function run(name, args) {
  if (!cli) throw Error("Run npm ci at the repository root first.");
  const data = execFileSync(cli, ["run", "archive:" + name, JSON.stringify(args)], {
    cwd: backend, encoding: "utf8", stdio: ["ignore", "pipe", "inherit"], maxBuffer: 20 * 1024 * 1024,
  });
  return JSON.parse(data);
}

function readClip(id) {
  return Buffer.from(run("read", { id }).$bytes, "base64");
}

function exportRecording(id, directory) {
  const { recording, parts, next } = run("inspect", { id });
  const unchanged = current => {
    if (current.id !== id || current.updated !== recording.updated || current.saved !== recording.saved ||
        current.state !== recording.state) throw Error("The recording changed during export. Try again when it is stable.");
  };
  const extension = recording.source === "iphone" ? ".mp3" : ".wav";
  const files = [];
  mkdirSync(directory, { mode: 0o700 });
  function write(name, data) {
    const path = resolve(directory, name);
    writeFileSync(path, data, { mode: 0o600, flag: "wx", flush: true });
    files.push(path);
  }
  try {
    let cursor = next;
    while (cursor) {
      const page = run("inspect", { id, cursor });
      unchanged(page.recording);
      parts.push(...page.parts);
      cursor = page.next;
    }
    for (const [position, part] of parts.entries()) {
      const bytes = readClip(part.id);
      if (createHash("sha256").update(bytes).digest("hex") !== part.sha256)
        throw Error("A clip did not match the recording. Export stopped.");
      part.filename = String((part.index ?? position) + 1).padStart(4, "0") + extension;
      write(part.filename, bytes);
    }
    unchanged(run("inspect", { id }).recording);
    write("manifest.json", JSON.stringify({ recording, parts }, null, 2) + "\n");
  } catch (error) {
    for (const file of files) unlinkSync(file);
    rmdirSync(directory);
    throw error;
  }
  console.log("Saved", parts.length, "clips and a private manifest ·", recording.state);
}

function main([command, id, value, ...rest]) {
  if (!command || command === "--help") return console.log(help);
  if (rest.length) throw Error(help);
  if (command === "list" && (!id || sources.includes(id))) {
    for (const source of id ? [id] : sources) {
      const { items, next } = run("list", { source, cursor: value ?? null });
      console.log(source, items.length ? "" : "· no recordings");
      for (const item of items) {
        const title = item.title?.replace(/[\p{Cc}\p{Cf}]/gu, " ") || "Untitled";
        console.log(item.id, new Date(item.created).toISOString(), title, "·", item.language,
          "·", item.state, item.saved + "/" + item.count, item.unit);
      }
      if (next) console.log("Next page · list", source, next);
    }
    return;
  }
  if (!id || !/^[a-z0-9_-]{1,128}$/i.test(id)) throw Error(help);
  if (command === "inspect") return console.log(JSON.stringify(run("inspect", { id, cursor: value ?? null }), null, 2));
  if (command === "export" && value) return exportRecording(id, value);
  if (command !== "save" || !value || !/\.(wav|mp3)$/i.test(value)) throw Error(help);
  const bytes = readClip(id);
  const ext = bytes.toString("ascii", 0, 4) === "RIFF" ? ".wav" : ".mp3";
  if (!value.toLowerCase().endsWith(ext)) throw Error("Use a new " + ext + " filename for this clip.");
  writeFileSync(value, bytes, { mode: 0o600, flag: "wx", flush: true });
  console.log("Saved one private clip.");
}

try { main(process.argv.slice(2)); }
catch (e) {
  console.error(e.code === "EEXIST" ? "Choose a new file or directory. The existing one was left intact."
    : e.status || e.code ? "Check your Convex project access, the ID and the selected output folder." : e.message);
  process.exitCode = 1;
}
