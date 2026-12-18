// @vitest-environment node
import { execFileSync } from "node:child_process";
import { copyFileSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { expect, test } from "vitest";
import { importBook, sha } from "../personal/book";
import { seriesKey } from "../personal/series";

test.runIf(process.env.KATARI_TEST_MAC_IMPORT === "1")("EPUB metadata upgrades preserve series-v1 and keep filenames local", async () => {
  const cwd = mkdtempSync(join(tmpdir(), "katari metadata "));
  try {
    const fixture = fileURLToPath(new URL("../../../fixtures/narration/PaperFerry-en.epub", import.meta.url));
    execFileSync("unzip", ["-q", fixture], { cwd });
    const opf = join(cwd, "EPUB/content.opf");
    const original = readFileSync(opf, "utf8");
    const variant = async (name: string, titles: string) => {
      writeFileSync(opf, original.replace("<dc:title>The Paper Ferry</dc:title>", titles)
        .replace("<dc:creator>Katari</dc:creator>", '<dc:creator>Katari</dc:creator>' +
          '<dc:creator id="art">River Lee</dc:creator><meta refines="#art" property="role">ill</meta>'));
      execFileSync("zip", ["-q0", name, "mimetype"], { cwd });
      execFileSync("zip", ["-qr", name, "META-INF", "EPUB"], { cwd });
      return importBook(join(cwd, name), { scope: "book", from: 0, model: "gpt-6.3-astra" });
    };
    const book = await variant("numbered.epub", '<dc:title>Crossings, Vol. 2</dc:title>' +
      '<dc:title id="main">The Ferry, Vol. 1</dc:title><meta refines="#main" property="title-type">main</meta>');
    expect(seriesKey(book)).toBe(sha(JSON.stringify(["series-v1", "en", "series", "katari, river lee", "crossings"])));
    const unnamed = await variant("Private_Notes_Vol._1.epub", "");
    expect(unnamed.title).toBe("Untitled");
    expect(unnamed.series).toBeUndefined();
    expect(seriesKey(unnamed)).toBe(sha(JSON.stringify(["series-v1", "en", "book", unnamed.work])));
  } finally {
    rmSync(cwd, { recursive: true, force: true });
  }
}, 120_000);

test("the Mac launcher uses the selected iOS archive origin without executing local settings", () => {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "katari launcher ")));
  try {
    for (const dir of ["scripts", "Config", "apps/ios/Config", "node_modules/.bin"]) {
      mkdirSync(join(root, dir), { recursive: true });
    }
    const launcher = join(root, "scripts/katari-voices");
    const local = join(root, "apps/ios/Config/Local.xcconfig");
    copyFileSync(new URL("../../../scripts/katari-voices", import.meta.url), launcher);
    writeFileSync(join(root, "node_modules/.bin/tsx"), `#!/bin/sh
test "$1" = --tsconfig && test "$2" = "$PWD/apps/backend/tsconfig.json" &&
  test "$3" = "$PWD/apps/backend/personal/cli.ts" && test "$4" = "archive-list" || exit 1
printf %s "$KATARI_AUDIOBOOK_URL"
`, { mode: 0o700 });
    const read = (env: NodeJS.ProcessEnv = {}) => execFileSync(launcher, ["archive-list"], {
      cwd: root, env: { PATH: process.env.PATH, ...env }, encoding: "utf8",
    });
    writeFileSync(join(root, "Config/Local.xcconfig"), "KATARI_AUDIOBOOK_URL = https:/$()/old.example\n");
    writeFileSync(local, "exit 1\nDEVELOPMENT_TEAM = sample\n");
    expect(read()).toBe("https://old.example");
    writeFileSync(local, "exit 1\nKATARI_AUDIOBOOK_URL = https:/$()/current.example/\n");
    expect(read()).toBe("https://current.example");
    expect(read({ KATARI_AUDIOBOOK_URL: "https://override.example" })).toBe("https://override.example");
    expect(read({ KATARI_AUDIOBOOK_URL: "" })).toBe("");
    writeFileSync(local, "KATARI_AUDIOBOOK_URL =\n");
    expect(read()).toBe("");
    writeFileSync(local, "KATARI_AUDIOBOOK_URL = https:/$()/first.example\nKATARI_AUDIOBOOK_URL =\n");
    expect(read()).toBe("");
    writeFileSync(local, "KATARI_AUDIOBOOK_URL = https:/$()/first.example\nKATARI_AUDIOBOOK_URL = https:/$()/last.example\n");
    expect(read()).toBe("https://last.example");
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});
