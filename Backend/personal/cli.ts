import { spawn } from "node:child_process";
import { once } from "node:events";
import { readdir } from "node:fs/promises";
import { homedir } from "node:os";
import { join, resolve } from "node:path";
import { createInterface } from "node:readline/promises";
import { Writable } from "node:stream";
import { fileURLToPath } from "node:url";
import { DirectorError } from "../convex/director";
import { SynthesisError } from "../convex/synthesis";
import { archiveOrigin } from "./archive";
import { importBook, LocalError, needsDirector, prepareBook } from "./book";
import { ChatGPTAuthError, ChatGPTSession } from "./chatgpt";
import { approvalText, billingFor, describe, isSeriesAction, parseCommand, requireVoiceBalance, usage } from "./commands";
import { measure } from "./estimate";
import { connectDirector, listModels, PlanError } from "./inference";
import { openLibrary, render, savedSelection, updateBackups } from "./render";
import { exclusive, privateDirectory } from "./storage";
import { openSeries } from "./series";
import { workshop } from "./workshop";
import { session as progress } from "./progress";
import { checkRoster } from "./voices";

const root = join(homedir(), "Library", "Application Support", "Katari Narration");
const manage = "https://chatgpt.com/settings/usage";

async function answer(label: string, hidden = false) {
  if (!process.stdin.isTTY || !process.stdout.isTTY) throw new LocalError("Open this command in Terminal to continue.");
  const output = hidden ? new Writable({ write(_chunk, _encoding, done) { done(); } }) : process.stdout;
  const reader = createInterface({ input: process.stdin, output, terminal: true, historySize: 0 });
  try {
    process.stdout.write(label);
    return (await reader.question("")).trim();
  } finally {
    reader.close();
    if (hidden) process.stdout.write("\n");
  }
}

async function key(name: "ELEVENLABS_API_KEY" | "OPENAI_API_KEY") {
  const value = process.env[name]?.trim() || await answer(name + " (hidden, for this run only) · ", true);
  if (!value || /\s/.test(value)) throw new LocalError("A valid personal key is required for this step.");
  return value;
}

// Launch the system browser without exposing the private callback state or ID-token hint in arguments.
async function openBrowser(url: URL) {
  if (url.origin !== "https://auth.openai.com") throw new ChatGPTAuthError("Unexpected sign-in address.");
  const proc = spawn("/usr/bin/osascript", ["-l", "JavaScript", "-"], {
    env: { HOME: homedir(), PATH: "/usr/bin:/bin" }, stdio: ["pipe", "ignore", "ignore"],
  });
  const result = once(proc, "close");
  proc.stdin.on("error", () => {});
  proc.stdin.end(`ObjC.import('AppKit'); if (!$.NSWorkspace.sharedWorkspace.openURL($.NSURL.URLWithString(${JSON.stringify(url.href)}))) throw Error();`);
  if ((await result)[0] !== 0) throw new ChatGPTAuthError("Could not open ChatGPT in your browser.");
}

export async function run(args: string[], root: string, prompt = answer) {
  if (!args.length || args[0] === "--help") return console.log(usage);
  const cmd = parseCommand(args);
  const directory = join(root, "account-" + cmd.profile);
  if (cmd.action === "archive-list") return updateBackups(directory, cmd.action);
  if (cmd.action === "archive-retry" || cmd.action === "archive-delete" || cmd.action === "archive-restore") {
    await updateBackups(directory, cmd.action, cmd.path);
    if (cmd.action === "archive-restore") return console.log("All completed clips in this local recording are available.");
    return console.log(cmd.action === "archive-delete" ? "Backup deleted. Local audio kept." : "No pending backups remain.");
  }
  const session = new ChatGPTSession(directory, root);
  const billing = () => billingFor(cmd.billing, session, () => key("OPENAI_API_KEY"));
  const models = async () => {
    const choices = await listModels(await billing());
    for (const choice of choices) console.log(`${choice.display_name}  (${choice.slug})`);
    if (!choices.length) console.log("This account lists no supported Katari directors.");
    if (!choices.some(c => c.slug === cmd.model)) console.log("Astra is unavailable. No replacement has been selected.");
  };

  if (cmd.action === "status") {
    const accounts = (await readdir(root)).filter(n => /^account-[a-zA-Z0-9_-]+$/.test(n));
    if (!accounts.length) console.log("Continue with ChatGPT using scripts/katari-voices login.");
    for (const name of accounts) {
      const info = await new ChatGPTSession(join(root, name), root).info();
      console.log(name.slice(8), info.signedIn ? (info.plan ? "· plan authorized" : "· plan permission missing") : "· signed out",
        process.stdout.isTTY && info.email ? info.email : "");
    }
    return;
  }
  if (cmd.action === "login") {
    console.log("Continue with ChatGPT · Choose your account and allow Katari to use your plan. No book is sent.");
    console.log("Review shared limits and disable extra credit spending for plan-only use at " + manage);
    await session.signIn(openBrowser);
    if (!(await session.info()).plan) throw new LocalError("Signed in without plan permission. Run login to enable plan use.");
    console.log("ChatGPT plan authorized for " + cmd.profile + ". Checking available models only.");
    return models();
  }
  if (cmd.action === "logout") {
    await session.signOut();
    return console.log("Signed out on this Mac. Review connections at " + manage);
  }
  if (cmd.action === "models") return models();
  if (cmd.action === "voices") {
    const { balance, voices } = await checkRoster(await key("ELEVENLABS_API_KEY"), "en", { skipQuota: cmd.skipQuota, series: true });
    console.log(`${balance} ${voices.length} English voice candidate${voices.length === 1 ? "" : "s"}.`);
    return;
  }
  const book = await importBook(cmd.path!, cmd);
  const series = await openSeries(directory, book, cmd.series);
  if (isSeriesAction(cmd.action)) return workshop(cmd, book, series, { profile: directory, key: () => key("ELEVENLABS_API_KEY"), billing, prompt });
  const preparation = progress(series.directory, book.editionID);
  const earlier = await preparation.hold();
  if (earlier && cmd.action === "reconcile") {
    console.log("An interrupted", earlier, "request might have counted. Check provider usage before retrying.");
    if (await prompt("Type CHECKED to clear this hold without generating anything · ") === "CHECKED") await preparation.clear();
    return;
  }
  // Never reuse, upload or alter a standalone take for a new named production.
  if (cmd.series && !series.score) {
    if (cmd.action !== "estimate") throw new LocalError("Prepare this volume with the same --series name first.");
    const quote = await measure(prepareBook(book));
    if (cmd.json) return console.log(JSON.stringify({ ...quote, pending: earlier, approved: false }));
    console.log(describe(quote, cmd.billing));
    return console.log("Preliminary estimate. Run prepare with the same --series name for a cast-specific estimate.");
  }
  const library = await openLibrary(directory, book, series);
  if (cmd.action === "archive-saved") {
    const saved = savedSelection(library);
    if (!saved.count) return console.log("No unqueued recordings for this edition. Use archive-retry for pending backups.");
    console.log(`This backs up all ${saved.count} previously saved clips of this EPUB edition without calling the AI providers.`);
    console.log(`You and Katari’s operator can access the audio, title, language, cast IDs, timing and fingerprints at ${archiveOrigin()}.`);
    console.log("Confirm you have permission to store this material. Backup gives no permission to share it with other readers.");
    const phrase = `BACK UP ${saved.count} SAVED ${saved.count === 1 ? "CLIP" : "CLIPS"}`;
    if (await prompt(`Type ${phrase} to proceed or press Return to cancel · `) !== phrase) return console.log("Cancelled.");
    await saved.backUp();
    return console.log("Saved recordings backed up.");
  }
  if (cmd.action === "reconcile") {
    if (!library.pending) return console.log("No interrupted request for this work.");
    console.log(`An earlier ${library.pending} request may have counted. Check OpenAI and ElevenLabs usage before allowing a retry.`);
    if (await prompt("Type CHECKED to clear the hold without generating anything · ") !== "CHECKED") return;
    await library.reconcile();
    return console.log("Hold cleared. Run a new estimate before recording.");
  }
  if (cmd.action === "estimate") {
    const quote = await measure(library.production, library.voices);
    if (cmd.json) return console.log(JSON.stringify({ ...quote, pending: earlier ?? library.pending, approved: series.score && series.approved }));
    console.log(describe(quote, cmd.billing));
    if (series.score && !series.approved) console.log("Draft estimate. Review the cast before recording.");
    if (library.pending) console.log("Check usage before resuming the interrupted " + library.pending + " request.");
    return;
  }
  if (cmd.action === "render") {
    if (earlier) throw new LocalError("Check provider usage, then run reconcile for this book.");
    library.assertReady();
  }
  if (library.pending) throw new LocalError("Check provider usage, then run reconcile for this book.");
  const ready = library.production.scenes.every(s => s.source || s.rest);
  if (ready) {
    if (cmd.action !== "render") return console.log("All audio is saved. You can export without using either provider.");
    await render(library, resolve(cmd.output!));
    return console.log("Saved your recording. No provider requests were needed.");
  }
  const origin = cmd.action === "render" ? archiveOrigin() : undefined;
  const send = needsDirector(library.production) ? await connectDirector(await billing(), book.model) : undefined;
  if (send) console.log(`${book.model} listed for ${cmd.billing === "chatgpt" ? "your ChatGPT plan" : "OpenAI API billing"}.`);
  else console.log("Directions are saved. No OpenAI access is needed.");
  const elevenKey = await key("ELEVENLABS_API_KEY");
  const { voices, remaining, balance } = await checkRoster(elevenKey, book.language, {
    saved: library.voices, assigned: library.requiredVoices, skipQuota: cmd.skipQuota, series: true,
  });
  console.log(`${balance} ${voices.length} voice candidate${voices.length === 1 ? "" : "s"}.`);
  if (voices.length === 1) console.log("Add more eligible voices for a distinct cast.");
  const quote = await measure(library.production, voices);
  console.log(describe(quote, cmd.billing));
  console.log("Confirm voice eligibility, rate multipliers, v4 dialogue access and any overages in ElevenLabs.");
  if (cmd.action === "check") return console.log("Setup check finished. No book text was sent and no recording has started.");

  requireVoiceBalance(remaining);
  console.log("Approval confirms you have rights to use this selection with both services and accept the usage shown above.");
  if (send) console.log("Katari sends the title, excerpts and voice styles to OpenAI.");
  console.log("Katari sends spoken text with context to ElevenLabs.");
  console.log("The cast, audio and progress are saved privately on this Mac. Choose only a private output location.");
  console.log(`Katari backs up this entire selection, including reused clips and partial work, in Convex at ${origin}.`);
  console.log("Katari’s operator can access the audio, title, book and passage hashes, language, timing, model and cast IDs.");
  console.log("Approval includes this private backup. It does not authorize a transfer to another reader.");
  const approval = approvalText(quote, cmd.billing);
  if (await prompt(`Type ${approval} to proceed or press Return to cancel · `) !== approval)
    return console.log("Cancelled before submitting book text.");
  await privateDirectory(directory);
  const onPending = (id: string) => console.log(`Backup ${id} pending. Run scripts/katari-voices archive-retry --profile ${cmd.profile} when connected.`);
  await render(library, resolve(cmd.output!), { send, voices, elevenKey, onPending }, n => console.log(`Saved part ${n} of ${quote.parts}`));
  console.log("Recording saved. In Katari on iPhone, open the same EPUB and choose Premium voice → From Mac → Import recording.");
}

if (process.argv[1] === fileURLToPath(import.meta.url)) exclusive(root, () => run(process.argv.slice(2), root)).catch(error => {
  let message = "Katari stopped. Check disk space, file access and provider usage before trying again.";
  if (error instanceof LocalError || error instanceof ChatGPTAuthError || error instanceof PlanError) message = error.message;
  if (error instanceof DirectorError || error instanceof SynthesisError) {
    const provider = error instanceof DirectorError ? "OpenAI" : "ElevenLabs";
    message = provider + " could not finish the request. Check usage before resuming. Katari did not retry.";
  }
  console.error(message);
  process.exitCode = 1;
});
