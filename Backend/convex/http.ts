import { httpRouter } from "convex/server";
import { ConvexError } from "convex/values";
import { z } from "zod";
import { internal } from "./_generated/api";
import type { Id } from "./_generated/dataModel";
import { httpAction, type ActionCtx } from "./_generated/server";
import { audioReview, catalogTransfersEnabled, digest, enabled, version, voicesFor } from "./config";
import { landmarks, related } from "./editions";
import { uploadLimit } from "./localArchive";
import { order, Planner, scripts, selection, validateSelection, type Order, type Selection } from "./planning";

const http = httpRouter();
const prefix = "/v1/audiobooks/";
const limit = 4 * 1024 * 1024;
const objectID = z.string().regex(/^[0-9a-zA-Z_-]{1,128}$/);
const job = z.strictObject({ id: objectID });
const backup = z.strictObject({ creation: z.uuidv4().lowercase() });
const headers = { "Cache-Control": "private, no-store" };

function parse<T>(schema: z.ZodType<T>, body: unknown): T {
  const result = schema.safeParse(body);
  if (!result.success) throw new ConvexError("invalid_input");
  return result.data;
}

async function estimate(ctx: ActionCtx, owner: string, input: Selection) {
  validateSelection(input);
  const { work, language, model, narrator } = input;
  const voices = voicesFor(language);
  const approved = new Set(voices.map(v => v.voiceId));
  const config = await version(voices);
  const keys = landmarks(input.passages);
  const { latest, balance, popular } = await ctx.runQuery(internal.jobs.options, {
    owner, work, language,
  });
  const planner = new Planner(input);
  const compared = new Set<Id<"books">>();
  async function compare(id: Id<"books">) {
    if (compared.has(id)) return;
    compared.add(id);
    const value = await ctx.runQuery(internal.jobs.candidate, { owner, id });
    if (value) planner.include(value);
  }
  for (const access of ["personal", "global", "entitled"] as const) {
    if (access !== "personal" && !catalogTransfersEnabled()) break;
    let cursor: string | null = null;
    while (!planner.full) {
      const args = { owner, work, language, cursor };
      const page: { ids: Id<"books">[]; next: string | null } = access === "personal"
        ? await ctx.runQuery(internal.jobs.history, args)
        : await ctx.runQuery(internal.catalog.candidates, { ...args, access });
      for (const id of page.ids) {
        await compare(id);
        if (planner.full) break;
      }
      if (!page.next) break;
      cursor = page.next;
    }
  }
  if (!planner.full && keys.length >= 2) {
    for (const id of await related(ctx, owner, language, keys)) {
      await compare(id);
      if (planner.full) break;
    }
  }
  const result = planner.result();
  const chapters = new Set(input.chapters);
  const uploads = new Set<number>();
  for (const scene of result.scenes) {
    if (scene.source) continue;
    const end = scene.first + scene.count;
    if (!chapters.has(scene.first)) uploads.add(scene.first - 1);
    for (let i = scene.first; i < end; i++) uploads.add(i);
    if (!chapters.has(end) && end < input.passages.length) uploads.add(end);
  }
  const available = !result.credits || (enabled() && approved.size > 0 && (!narrator || approved.has(narrator)) &&
    (!result.cast || result.cast.roles.every(role => approved.has(role.voiceId))));
  const token = await digest(JSON.stringify([
    owner, config, work, language, model, narrator, input.chapters, input.passages, result,
  ]));
  const quote = {
    token, credits: result.credits, balance, reused: result.reused, total: input.passages.length,
    audioReview: result.credits ? audioReview() : undefined,
    narrator: result.narrator ?? null, shared: !!result.parent, available, uploads: [...uploads].sort((a,b) => a - b),
    popular: popular && approved.has(popular) ? popular : null,
    voices: voices.map(({ voiceId, style }) => ({ voiceId, style })),
  };
  const alternatives = [...new Set(result.scenes.flatMap(scene => scene.source?.alternative ?? []))];
  return { quote, result, config, latest, keys, alternatives };
}

async function verifyText(input: Order, uploads: number[]): Promise<Order> {
  const { passages, texts, title } = input;
  if (!input.maxCredits) {
    if (texts || title !== undefined) throw new ConvexError("invalid_input");
    return input;
  }
  if (texts?.length !== uploads.length || title === undefined) throw new ConvexError("invalid_input");
  const ordered = new Array<string>(passages.length).fill("");
  for (let i = 0; i < texts.length; i += 128) {
    await Promise.all(texts.slice(i, i + 128).map(async (text, j) => {
      const index = uploads[i + j], p = passages[index];
      if (!text.trim() || /[\uD800-\uDFFF]/u.test(text) || [...text].length !== p.count ||
          await digest(text) !== p.hash) throw new ConvexError("invalid_input");
      ordered[index] = text;
    }));
  }
  return { ...input, texts: ordered };
}

async function start(ctx: ActionCtx, owner: string, input: Order) {
  const { request, token, language, work, model } = input;
  const previous = await ctx.runQuery(internal.jobs.existing, { owner, request, token });
  if (previous) return previous;
  const { quote, result, latest, config, keys, alternatives } = await estimate(ctx, owner, input);
  if (quote.token !== token || quote.credits !== input.maxCredits || quote.audioReview !== input.audioReview)
    throw new ConvexError("stale");
  if (!quote.available) throw new ConvexError("disabled");
  if (quote.balance < quote.credits) throw new ConvexError("insufficient_credits");
  const verified = await verifyText(input, quote.uploads);
  const scenes = scripts(verified, result.scenes, !result.cast);
  const credits = scenes.reduce((n, s) => n + (s.texts?.reduce((sum, text) => sum + [...text].length, 0) ?? 0), 0);
  if (credits > quote.credits) throw new ConvexError("stale");
  const pages = [];
  let size = 0;
  for (let i = 0; i < scenes.length; i += 24) {
    const json = JSON.stringify(scenes.slice(i, i + 24));
    const length = new TextEncoder().encode(json).length;
    size += length;
    if (length > 900_000 || size > 7_000_000) throw new ConvexError("too_large");
    pages.push({ first: scenes[i].first, json });
  }
  return await ctx.runMutation(internal.jobs.enqueue, {
    owner, request, token, work, language, model, total: quote.total, credits, latest, config,
    audioReview: verified.audioReview,
    // Earlier clients approved casting with a title but did not disclose keeping it.
    title: verified.archiveConsent ? verified.title : undefined, archiveConsent: verified.archiveConsent,
    selection: await digest(JSON.stringify(["katari-selection-v1", language, input.chapters, input.passages.map(p => p.hash)])),
    narrator: result.narrator, parent: result.parent, cast: result.cast, pages, landmarks: keys, related: alternatives,
  });
}

async function handle(ctx: ActionCtx, route: string, owner: string, body: unknown) {
  switch (route) {
    case "archiveStatus":
      parse(z.strictObject({}), body);
      return await ctx.runQuery(internal.localArchive.status, { owner });
    case "archiveList": {
      const { cursor } = parse(z.strictObject({ cursor: z.string().max(4096).nullable() }), body);
      return await ctx.runQuery(internal.localArchive.mine, { owner, cursor });
    }
    case "archiveHistory": {
      const chapter = parse(z.strictObject({
        edition: selection.shape.work, model: z.enum(["eleven_flash_v2_5", "eleven_multilingual_v2"]),
        voice: z.string().regex(/^[a-zA-Z0-9]{1,64}$/), first: z.int().nonnegative(), end: z.int().positive(),
      }).refine(x => x.end > x.first && x.end - x.first <= 14_400), body);
      return await ctx.runQuery(internal.localArchive.history, { owner, ...chapter });
    }
    case "archiveMatch": {
      const { requests } = parse(z.strictObject({ requests: z.array(selection.shape.work).min(1).max(12) }), body);
      return await ctx.runQuery(internal.localArchive.match, { owner, requests });
    }
    case "archiveAudio": {
      const input = parse(backup.extend({ index: z.int().min(0).max(2999) }), body);
      const { file, source } = await ctx.runQuery(internal.localArchive.audio, { owner, ...input });
      const blob = await ctx.storage.get(file);
      if (!blob) throw new ConvexError("not_ready");
      return new Response(blob, { headers: {
        ...headers, "Content-Type": source === "mac" ? "audio/wav" : "audio/mpeg", "X-Content-Type-Options": "nosniff",
      } });
    }
    case "archiveDelete": {
      const { creation } = parse(backup, body);
      await ctx.runMutation(internal.localArchive.remove, { owner, creation });
      return {};
    }
    case "account":
      parse(z.strictObject({}), body);
      return await ctx.runQuery(internal.credits.account, { owner });
    case "redeem": {
      const { signedTransaction } = parse(z.strictObject({ signedTransaction: z.string().min(1).max(100_000) }), body);
      return await ctx.runAction(internal.apple.redeem, { owner, signedTransaction });
    }
    case "notifications": {
      const { signedPayload } = parse(z.strictObject({ signedPayload: z.string().min(1).max(200_000) }), body);
      await ctx.runAction(internal.apple.notification, { signedPayload });
      return {};
    }
    case "quote":
      return (await estimate(ctx, owner, parse(selection, body))).quote;
    case "start": {
      const id = await start(ctx, owner, parse(order, body));
      return await ctx.runQuery(internal.jobs.status, { owner, id });
    }
    case "receipt": {
      const key = parse(z.strictObject({ request: z.uuid(), token: z.string().regex(/^[a-f0-9]{64}$/) }), body);
      const id = await ctx.runMutation(internal.jobs.receipt, { owner, ...key });
      return { status: id ? await ctx.runQuery(internal.jobs.status, { owner, id }) : null };
    }
    case "authorize": case "audio": {
      const id = parse(job, body).id as Id<"parts">;
      const file = await ctx.runQuery(internal.jobs.audio, { owner, id });
      if (route === "authorize") return {};
      const blob = await ctx.storage.get(file);
      if (!blob) throw new ConvexError("not_ready");
      return new Response(blob, { headers: { ...headers, "Content-Type": "audio/wav" } });
    }
    case "vote": {
      const { id, recommend } = parse(job.extend({ recommend: z.boolean() }), body);
      await ctx.runMutation(internal.jobs.recommend, {
        owner, id: id as Id<"books">, recommend, approvedVoices: voicesFor().map(v => v.voiceId),
      });
      return {};
    }
    case "contribute": {
      const consent = parse(z.strictObject({
        id: objectID, enabled: z.boolean(), consent: z.literal("reader-stream-v1"),
      }), body);
      const id = consent.id as Id<"books">;
      await ctx.runMutation(internal.jobs.offer, { owner, id, enabled: consent.enabled });
      return await ctx.runQuery(internal.jobs.status, { owner, id });
    }
    case "delete": case "cancel": case "status": {
      const id = parse(job, body).id as Id<"books">;
      if (route === "delete") {
        await ctx.runMutation(internal.jobs.remove, { owner, id });
        return {};
      }
      if (route === "cancel") await ctx.runMutation(internal.jobs.cancel, { owner, id });
      return await ctx.runQuery(internal.jobs.status, { owner, id });
    }
    default: throw new ConvexError("invalid_input");
  }
}

const codes = new Set([
  "archive_conflict", "archive_deleted",
  "access_denied", "insufficient_credits", "invalid_input", "stale", "not_ready", "busy", "too_large",
  "disabled", "invalid_transaction", "wrong_account", "store_unavailable", "invalid_vote", "rate_limited", "no_speech",
]);
http.route({
  pathPrefix: prefix, method: "POST",
  handler: httpAction(async (ctx, request) => {
    try {
      const route = new URL(request.url).pathname.slice(prefix.length);
      const key = request.headers.get("X-Katari-Key");
      if (route !== "notifications" && !/^[a-f0-9]{64}$/.test(key ?? "")) throw new ConvexError("access_denied");
      const uploading = route === "archive";
      const type = uploading ? "application/octet-stream" : "application/json";
      if (request.headers.get("Content-Type")?.split(";")[0].trim() !== type) {
        throw new ConvexError("invalid_input");
      }
      const maximum = uploading ? uploadLimit : limit;
      if (Number(request.headers.get("Content-Length")) > maximum) throw new ConvexError("too_large");
      const bytes = await request.arrayBuffer();
      if (bytes.byteLength > maximum) throw new ConvexError("too_large");
      const owner = await digest(key ?? "");
      if (uploading) {
        const receipt = await ctx.runMutation(internal.localArchive.store, { owner, packet: bytes });
        return Response.json(receipt, { headers });
      }
      let body;
      try { body = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(bytes)); }
      catch { throw new ConvexError("invalid_input"); }
      const result = await handle(ctx, route, owner, body);
      return result instanceof Response ? result : Response.json(result, { headers });
    } catch (error) {
      const code = error instanceof ConvexError && codes.has(error.data) ? error.data : "unavailable";
      const status = code === "access_denied" ? 403 : code === "too_large" ? 413 :
        code === "archive_conflict" || code === "archive_deleted" ? 409 :
        code === "unavailable" || code === "store_unavailable" ? 503 : 400;
      return Response.json({ error: code }, { status, headers });
    }
  }),
});
export default http;
