// @vitest-environment node
import { afterEach, expect, it, vi } from "vitest";
import { checkVoices, checkRoster } from "../personal/voices";
import { parseCommand, approvalText, billingFor, describe, requireVoiceBalance } from "../personal/commands";
import { prepareBook, readTranscript, sha } from "../personal/book";
import { measure } from "../personal/estimate";

afterEach(() => { vi.unstubAllGlobals(); vi.unstubAllEnvs(); });
const quota = () => Response.json({ tier: "free", character_limit: 10000, character_count: 700 });
const example = { voice_id: "narrator", category: "generated", name: "Sensitive actor name",
  labels: { language: "en", accent: "British", gender: "female", age: "young" } };

it("checks user and voice metadata only and keeps the director away from cloned or unidentified voices", async () => {
  const requests = vi.fn<typeof fetch>().mockResolvedValueOnce(quota()).mockResolvedValueOnce(Response.json({ voices: [
    example, { voice_id: "unlabeled" }, { ...example, voice_id: "clone", category: "cloned" },
    { ...example, voice_id: "de", labels: { language: "de" } },
    { ...example, voice_id: "high", available_for_tiers: ["business"] },
    { ...example, voice_id: "bad", sharing: { rate: 2 } },
  ], has_more: true, next_page_token: "two" })).mockResolvedValueOnce(Response.json({
    voices: [{ ...example, voice_id: "second", category: "premade" }], has_more: false,
  }));
  vi.stubGlobal("fetch", requests);
  const result = await checkVoices("voice-key", "en");
  expect(result.remaining).toBe(9300);
  expect(result.voices.map(v => v.voiceId)).toEqual(["narrator","second"]);
  expect(result.voices[0].style).toContain("British");
  expect(JSON.stringify(result)).not.toContain("Sensitive");
  expect(requests.mock.calls[2][0].toString()).toContain("next_page_token=two");
  for (const [url, options] of requests.mock.calls) {
    expect(new URL(url.toString()).origin).toBe("https://api.elevenlabs.io");
    expect(options?.method).toBe("GET");
    expect(options?.redirect).toBe("error");
    expect(options?.body).toBeUndefined();
    expect(new Headers(options?.headers).get("xi-api-key")).toBe("voice-key");
  }
});

it("will not substitute a different voice or expose a provider error", async () => {
  const requests = vi.fn<typeof fetch>().mockResolvedValueOnce(quota()).mockResolvedValueOnce(Response.json({
    voices: [example], has_more: false,
  })).mockResolvedValueOnce(Response.json({ message: "Private error" }, { status: 401 }));
  vi.stubGlobal("fetch", requests);
  await expect(checkVoices("key", "en", [{ voiceId: "lost", style: "voice", language: "en" }])).rejects.toThrow(/voice/i);
  await expect(checkVoices("key", "en")).rejects.toThrow(/User read.*--skip-quota.*voices.*check/);
});

it("defaults to ChatGPT and an Astra preview, and requires an explicit API choice", async () => {
  const defaults = parseCommand(["estimate", "file.epub"]);
  expect(defaults).toMatchObject({ action: "estimate", scope: "preview", model: "gpt-6.3-astra", billing: "chatgpt", from: 0 });
  const session = { accessToken: vi.fn() };
  const key = vi.fn().mockResolvedValue("api-test");
  expect(await billingFor(defaults.billing, session, key)).toEqual({ plan: session });
  expect(key).not.toHaveBeenCalled();
  expect(await billingFor(parseCommand(["check", "file.epub", "--billing", "api"]).billing, session, key))
    .toEqual({ apiKey: "api-test" });
  expect(session.accessToken).not.toHaveBeenCalled();
  for (const args of [["check"], ["render", "file.epub"], ["login", "--billing", "api"],
    ["render","file.epub","--output","book.wav"], ["check", "file.epub", "--profile", "../other"],
    ["check", "file.epub", "--billing", "auto"], ["estimate", "file.epub", "--approve"],
    ["check", "file.epub", "--scope", "book", "--from", "9"], ["check", "file.epub", "--from", "0"]])
    expect(() => parseCommand(args)).toThrow();
});

it("binds explicit approval to model, billing and selected range, with no prose in estimates", async () => {
  const text = "This paragraph stays private.";
  const book = readTranscript({ work: sha("work"), language: "en", editionID: sha("edition"), title: "Private",
    model: "gpt-6.3-astra", passages: [{ hash: sha(text), count: [...text].length }], texts: [text], offset: 5, chapters: [0] });
  const quote = await measure(prepareBook(book));
  const plan = approvalText(quote, "chatgpt");
  expect(plan).toContain("CHATGPT");
  expect(plan).not.toBe(approvalText(quote, "api"));
  expect(plan).not.toBe(approvalText({ ...quote, model: "gpt-6.2-sol" }, "chatgpt"));
  expect(plan).not.toBe(approvalText({ ...quote, start: 4 }, "chatgpt"));
  expect(describe(quote,"chatgpt")).toContain("6");
  expect(describe(quote,"chatgpt")).not.toContain(text);
});

it("can check voice availability alone without choosing a book or starting a generation", () => {
  expect(parseCommand(["voices"])).toMatchObject({ action: "voices", billing: "chatgpt" });
  expect(() => parseCommand(["voices", "file.epub"])).toThrow();
});

it("checks voices without User access and never treats an unknown balance as permission to record", async () => {
  vi.stubEnv("KATARI_VOICES", undefined);
  expect(parseCommand(["check", "file.epub", "--skip-quota"]).skipQuota).toBe(true);
  expect(parseCommand(["voices", "--skip-quota"]).skipQuota).toBe(true);
  for (const args of [["render", "file.epub", "--output", "test.katariaudio"], ["estimate", "file.epub"], ["login"]])
    expect(() => parseCommand([...args, "--skip-quota"])).toThrow();
  const fetcher = vi.fn<typeof fetch>().mockResolvedValueOnce(Response.json({ voices: [example], has_more: false }));
  vi.stubGlobal("fetch", fetcher);
  const check = await checkRoster("key", "en", { skipQuota: true });
  expect(check.tier).toBeUndefined();
  expect(check.balance).toContain("dashboard");
  expect(check.voices.length).toBe(1);
  expect(() => requireVoiceBalance(check.remaining)).toThrow(/balance/);
  expect(fetcher).toHaveBeenCalledTimes(1);
  expect(String(fetcher.mock.calls[0][0])).toContain("/v2/voices?");
  expect(fetcher.mock.calls[0][1]?.method).toBe("GET");
});

it("reports remaining quota even for a new account with no automatic voice choices", async () => {
  const fetcher = vi.fn<typeof fetch>().mockResolvedValueOnce(quota()).mockResolvedValueOnce(Response.json({
    voices: [], has_more: false,
  }));
  vi.stubGlobal("fetch", fetcher);
  await expect(checkVoices("key", "en")).rejects.toThrow(/free.*9300.*No suitable voices/);
  expect(fetcher).toHaveBeenCalledTimes(2);
});

it("stops an unfunded render before calling either paid service", () => {
  expect(() => requireVoiceBalance(0)).toThrow(/balance/);
  expect(() => requireVoiceBalance(500)).not.toThrow();
});

it("can drop an unavailable unused candidate but keeps every assigned voice pinned", async () => {
  const fetcher = vi.fn<typeof fetch>(async url => String(url).includes("subscription")
    ? quota() : Response.json({ voices: [example], has_more: false }));
  vi.stubGlobal("fetch", fetcher);
  const selected = ["narrator", "missing"].map(voiceId => ({ voiceId, language: "en", style: "Warm" }));
  expect((await checkVoices("key", "en", selected, ["narrator"])).voices).toEqual(selected.slice(0, 1));
  await expect(checkVoices("key", "en", selected, ["missing"])).rejects.toThrow(/missing/);
});

it("keeps voice labels decodable when a non-BMP character would cross the iPhone length limit", async () => {
  vi.stubGlobal("fetch", vi.fn<typeof fetch>().mockResolvedValueOnce(quota()).mockResolvedValueOnce(Response.json({
    voices: [{ ...example, labels: { description: "x".repeat(199) + "🛶" } }], has_more: false,
  })));
  expect((await checkVoices("key", "en")).voices[0].style).toBe("x".repeat(199));
});

it("applies a narrowed roster before reusing saved choices and refuses to cast around a removed actor", async () => {
  const selected = ["narrator", "guest"].map(voiceId => ({ voiceId, language: "en", style: "Warm" }));
  const fetcher = vi.fn<typeof fetch>(async url => String(url).includes("subscription")
    ? quota() : Response.json({ voices: [example, { ...example, voice_id: "guest" }], has_more: false }));
  vi.stubGlobal("fetch", fetcher);
  vi.stubEnv("KATARI_VOICES", JSON.stringify(selected.slice(0, 1)));
  const options = { saved: selected, assigned: ["narrator"] };
  expect((await checkRoster("key", "en", options)).voices).toEqual(selected.slice(0, 1));
  await expect(checkRoster("key", "en", { ...options, assigned: ["guest"] })).rejects.toThrow(/missing/);
  vi.stubEnv("KATARI_VOICES", "");
  await expect(checkRoster("key", "en", options)).rejects.toThrow();
});

it("revalidates automatic voice sources when reopening a cast", async () => {
  vi.stubEnv("KATARI_VOICES", undefined);
  const saved = [{ voiceId: "narrator", language: "en", style: "Warm" }];
  vi.stubGlobal("fetch", vi.fn<typeof fetch>().mockResolvedValueOnce(quota()).mockResolvedValueOnce(Response.json({
    voices: [{ ...example, sharing: { rate: 3 } }], has_more: false,
  })));
  await expect(checkRoster("key", "en", { saved, assigned: ["narrator"] })).rejects.toThrow(/missing/);
});

it("normalizes local profile names on a case-insensitive Mac and refuses contradictory billing flags", () => {
  expect(parseCommand(["status", "--profile", "My-Name"]).profile).toBe("my-name");
  expect(() => parseCommand(["check", "file.epub", "--billing", "chatgpt", "--billing", "api"])).toThrow();
});

it("accepts only scoped archive commands with a single creation UUID for deletion", () => {
  const id = "635c53f4-bd15-45ea-93c3-a7badc4afc70";
  expect(parseCommand(["archive-delete", id, "--profile", "Work"])).toMatchObject({ path: id, profile: "work" });
  for (const action of ["archive-retry", "archive-list"]) {
    expect(parseCommand([action]).action).toBe(action);
    expect(() => parseCommand([action, id])).toThrow();
  }
  for (const args of [["archive-delete"], ["archive-delete", "all"], ["archive-transfer", id],
    ["archive-list", "--billing", "api"], ["archive-retry", "--scope", "book"]])
    expect(() => parseCommand(args)).toThrow();
});

it("can check an explicitly auditioned Infinity voice on a paid plan while excluding arbitrary shared voices", async () => {
  const infinity = "6WwXjDDEMyNmFG95zycZ";
  const roster = [{ voiceId: infinity, language: "en", style: "Audition" }];
  let tier = "starter",
    category = "professional",
    legacy = false,
    status = "enabled",
    available: number | null = null;
  vi.stubEnv("KATARI_VOICES", undefined);
  vi.stubGlobal(
    "fetch",
    vi.fn<typeof fetch>(async (url) =>
      String(url).includes("subscription")
        ? Response.json({ tier, character_limit: 10000, character_count: 15 })
        : Response.json({
            has_more: false,
            voices: [infinity, "other"].map((voice_id) => ({
              ...example,
              voice_id,
              category,
              is_legacy: legacy,
              sharing: { status, disable_at_unix: available },
            })),
          }),
    ),
  );
  const check = () => checkRoster("key", "en", { saved: roster, assigned: [infinity] });
  expect((await check()).voices).toEqual(roster);
  expect((await checkRoster("key", "en")).voices.map((v) => v.voiceId)).toEqual([infinity]);
  const preview = await checkRoster("key", "en", { series: true, skipQuota: true });
  expect(preview.voices.map((v) => v.voiceId)).toEqual([infinity]);
  expect(() => requireVoiceBalance(preview.remaining)).toThrow(/balance/);
  expect((await checkRoster("key", "en", { series: true })).voices.map((v) => v.voiceId)).toEqual([infinity]);
  tier = "free";
  await expect(check()).rejects.toThrow(/paid|free/i);
  tier = "starter";
  legacy = true;
  await expect(check()).rejects.toThrow(/missing.*Eldrin/);
  legacy = false;
  category = "cloned";
  await expect(checkVoices("key", "en", roster)).rejects.toThrow(/missing.*Eldrin/);
  category = "professional";
  status = "disabled";
  await expect(check()).rejects.toThrow(/missing.*Eldrin/);
  status = "enabled";
  available = 1000;
  await expect(check()).rejects.toThrow(/missing|unavailable/i);
});

it("stops a pinned retiring ID before contacting ElevenLabs and refuses scheduled removals", async () => {
  const expiring = "JBFqnCBsd6RMkjVDRZzb";
  const current = "6WwXjDDEMyNmFG95zycZ";
  const call = vi.fn<typeof fetch>(async (url) =>
    String(url).includes("subscription")
      ? Response.json({ tier: "starter", character_limit: 1, character_count: 0 })
      : Response.json({
          has_more: false,
          voices: [expiring, current].map((voice_id) => ({
            ...example,
            voice_id,
            sharing: { disable_at_unix: 4102444800 },
          })),
        }),
  );
  vi.stubGlobal("fetch", call);
  const check = (voiceId: string) => checkVoices("key", "en", [{ voiceId, language: "en", style: "Low" }]);
  await expect(check(expiring)).rejects.toThrow(/retir.*Infinity/i);
  expect(call).not.toHaveBeenCalled();
  await expect(check(current)).rejects.toThrow(/missing|unavailable/);
});

it("keeps old requests readable offline but never submits an expiring voice for new speech", async () => {
  const { voicesFor } = await import("../convex/config");
  const { dialogueRequest, renderScene } = await import("../convex/synthesis");
  const old = "TX3LPaxmHKxFdv7VOQHJ",
    keep = "ktkP7Nsj67dw2zcplQYt";
  const span = { text: "The tide is turning.", passageIndex: 0, voiceId: old };
  const call = vi.fn();
  vi.stubGlobal("fetch", call);
  vi.stubEnv(
    "KATARI_VOICES",
    JSON.stringify([old, keep].map((voiceId) => ({ voiceId, language: "en", style: "Bright" }))),
  );
  expect(voicesFor("en").map((v) => v.voiceId)).toEqual([keep]);
  expect(dialogueRequest([span], "en").inputs[0].voice_id).toBe(old);
  await expect(renderScene("key", [span], "en")).rejects.toMatchObject({ rejected: true });
  expect(call).not.toHaveBeenCalled();
});

it("allows verified additional languages for known Infinity voices without widening the automatic roster", async () => {
  vi.stubEnv("KATARI_VOICES", undefined);
  const known = "6WwXjDDEMyNmFG95zycZ";
  const voices = [known, "new", "unknown"].map((voice_id) => ({
    ...example,
    voice_id,
    verified_languages: [{ language: "ja", locale: "ja-JP" }],
  }));
  vi.stubGlobal(
    "fetch",
    vi.fn(async () => Response.json({ voices, has_more: false })),
  );
  const search = (lang: string) => checkRoster("key", lang, { series: true, skipQuota: true });
  expect((await search("ja")).voices.map((v) => v.voiceId)).toEqual([known]);
  await expect(search("it")).rejects.toThrow(/suitable/);
});

it("requires explicit audio review and a bounded extra character allowance for a retake", () => {
  for (const action of ["estimate", "check", "render"]) {
    const args = [action, "test.epub", ...(action === "render" ? ["--output", "a.katariaudio"] : [])];
    expect(parseCommand([...args, "--review-audio"])).toMatchObject({ reviewAudio: true, retakeCharacters: 0 });
    expect(parseCommand([...args, "--review-audio", "--retake-characters", "750000"])).toMatchObject({
      retakeCharacters: 750000,
    });
    for (const value of ["-1", "1.1", "NaN", "750001"]) {
      expect(() => parseCommand([...args, "--review-audio", "--retake-characters", value])).toThrow();
    }
    expect(() => parseCommand([...args, "--retake-characters", "5"])).toThrow();
  }
  for (const action of ["approve", "prepare", "guide", "reconcile"]) {
    expect(() => parseCommand([action, "test.epub", "--review-audio"])).toThrow();
  }
});
