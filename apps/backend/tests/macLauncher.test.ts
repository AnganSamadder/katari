// @vitest-environment node
import { execFileSync } from "node:child_process";
import { copyFileSync, mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { expect, test } from "vitest";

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
