import { z } from "zod";
import { apiDirector, type DirectorTransport } from "../convex/director";
import { resource } from "./authLoopback";
import type { ChatGPTSession } from "./chatgpt";

export class PlanError extends Error {
  constructor(message: string, readonly rejected = false) { super(message); }
}
export type Billing = { plan: Pick<ChatGPTSession, "accessToken">; apiKey?: never } |
  { apiKey: string; plan?: never };

const model = z.object({
  slug: z.enum(["gpt-6.3-astra", "gpt-6.2-sol"]),
  display_name: z.string().regex(/^[^\p{Cc}\p{Cf}]{1,100}$/u),
});
type Model = z.infer<typeof model>;
const usage = "ChatGPT plan usage is paused. Review limits at https://chatgpt.com/settings/usage.";
const interrupted = "The ChatGPT stream did not finish. Check usage before trying again.";

function failure(code?: string, status?: number): PlanError {
  // An interrupted stream can have consumed tokens, even if its last event was an error.
  const rejected = status !== undefined && status >= 400 && status < 500 && status !== 408;
  if (code === "subscription_sharing_usage_limit_exceeded" || status === 429) return new PlanError(usage, rejected);
  if (code === "subscription_sharing_unsupported_capability")
    return new PlanError("This model or request format is unavailable through your ChatGPT plan.", rejected);
  if (code === "subscription_sharing_user_not_eligible" || status === 403)
    return new PlanError("This account or workspace has not authorized ChatGPT plan usage for Katari.", rejected);
  if (status === 401) return new PlanError("Check the connection and sign in with ChatGPT again.", true);
  if (rejected) return new PlanError("ChatGPT declined the request. Check the selected model and plan.", true);
  if (status && status >= 500) return new PlanError("ChatGPT plan usage is temporarily unavailable. Try later.");
  return new PlanError(interrupted);
}

async function planRequest(plan: NonNullable<Billing["plan"]>, path: string, body?: object) {
  const token = await plan.accessToken();
  const response = await fetch(resource + path, {
    redirect: "error", method: body ? "POST" : "GET", signal: AbortSignal.timeout(body ? 180_000 : 20_000),
    headers: { Authorization: "Bearer " + token, ...(body && { "Content-Type": "application/json", Accept: "text/event-stream" }) },
    body: body ? JSON.stringify(body) : undefined,
  }).catch(() => { throw new PlanError(body ? interrupted : "Could not check ChatGPT models. Try again later."); });
  if (!response.ok) {
    const result = await response.json().catch(() => null);
    throw failure(result?.error?.code, response.status);
  }
  return response;
}

export async function listModels(billing: Billing): Promise<Model[]> {
  if ((billing.plan === undefined) === (billing.apiKey === undefined))
    throw new PlanError("Select one OpenAI billing method.");
  if (billing.plan) {
    const response = await planRequest(billing.plan, "/models");
    const body = await response.json().catch(() => null);
    if (!Array.isArray(body?.models)) throw new PlanError("Could not read ChatGPT model availability.");
    const choices: Model[] = [];
    for (const item of body.models) {
      const parsed = model.safeParse(item);
      if (parsed.success && item.visibility === "list") choices.push(parsed.data);
    }
    return choices;
  }
  if (!billing.apiKey?.trim()) throw new PlanError("Set a personal OpenAI API key first.");
  const response = await fetch(resource + "/models", {
    redirect: "error", signal: AbortSignal.timeout(20_000), headers: { Authorization: "Bearer " + billing.apiKey },
  }).catch(() => null);
  const body = response?.ok ? await response.json().catch(() => null) : null;
  if (!Array.isArray(body?.data)) throw new PlanError("Could not check API models. Check your API key and Models read access.");
  const choices: Model[] = [];
  for (const item of body.data) {
    const parsed = model.safeParse({ slug: item?.id, display_name: item?.id });
    if (parsed.success) choices.push(parsed.data);
  }
  return choices;
}

// Only a completed Responses envelope can supply a cast. Deltas may end mid-JSON.
async function completed(response: Response): Promise<unknown> {
  if (!response.body || response.headers.get("content-type")?.split(";")[0].trim() !== "text/event-stream")
    throw new PlanError(interrupted);
  const reader = response.body.getReader();
  const decoder = new TextDecoder("utf-8", { fatal: true });
  let buffer = "", size = 0;
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done || (size += value.length) > 8 * 1024 * 1024) throw new PlanError(interrupted);
      buffer += decoder.decode(value, { stream: true });
      // Wait for a whole event even when CRLF or a code point spans network chunks.
      for (let blank; (blank = /\r?\n\r?\n/.exec(buffer)); ) {
        const event = buffer.slice(0, blank.index);
        buffer = buffer.slice(blank.index + blank[0].length);
        const data = event.split(/\r?\n/).filter(line => line.startsWith("data:"))
          .map(line => line.slice(5).trimStart()).join("\n");
        if (!data) continue;
        const item = JSON.parse(data);
        if (item?.type === "response.completed" && item.response?.status === "completed") return item.response;
        if (["error", "response.failed", "response.incomplete"].includes(item?.type))
          throw failure(item.response?.error?.code ?? item.error?.code ?? item.code);
      }
    }
  } catch (error) {
    throw error instanceof PlanError ? error : new PlanError(interrupted);
  } finally {
    await reader.cancel().catch(() => {});
  }
}

// Bind a specific account, billing source and model once. A plan failure never reaches apiDirector.
export async function connectDirector(billing: Billing, selected: string): Promise<DirectorTransport> {
  if (!(await listModels(billing)).some(m => m.slug === selected))
    throw new PlanError("The selected director is not listed for this account. Choose an available model explicitly.");
  const send: DirectorTransport = billing.plan
    ? async ({ model, instructions, reasoning, input, text, tools, include }) => completed(await planRequest(billing.plan!, "/responses", {
        model, instructions, reasoning, text, tools, include, input: [{ role: "user", content: input }], stream: true, store: false,
      }))
    : apiDirector(billing.apiKey);
  return request => {
    if (request.model !== selected) return Promise.reject(new PlanError("The selected model changed. Check the estimate again."));
    return send(request);
  };
}
