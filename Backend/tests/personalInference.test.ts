// @vitest-environment node
import { afterEach, expect, it, vi } from "vitest";
import { directBook, directScene, type DirectorRequest } from "../convex/director";
import { connectDirector, listModels, PlanError } from "../personal/inference";

const astra = "gpt-6.3-astra";
const sol = "gpt-6.2-sol";
const account = { accessToken: async () => "chatgpt-test" };
const models = () => Response.json({ models: [
  { slug: sol, display_name: "Sol", visibility: "list" },
  { slug: "unrelated-model", display_name: "Other", visibility: "list" },
  { slug: astra, display_name: "Astra", visibility: "list" },
] });
const input = { language: "en", passages: ["Who goes there?"], voices: [
  { voiceId: "studio", language: "en", style: "Quiet and warm" },
] };
const cast = { roles: [{ roleId: "narrator", voiceId: "studio", description: "Warm", aliases: [] }], pronunciations: [] };
function completed(result: object) {
  return { status: "completed", output: [{ type: "message", role: "assistant", status: "completed",
    content: [{ type: "output_text", text: JSON.stringify(result) }] }] };
}
function sse(...events: object[]) {
  const contents = events.map(e => "event: response\r\ndata: " + JSON.stringify(e) + "\r\n\r\n").join("");
  const buffer = Buffer.from(": test\r\n\r\n" + contents);
  return new Response(new ReadableStream({
    start(controller) {
      for (const byte of buffer) controller.enqueue(new Uint8Array([byte]));
      controller.close();
    },
  }), { headers: { "content-type": "text/event-stream; charset=utf-8" } });
}
afterEach(() => { vi.unstubAllGlobals(); vi.unstubAllEnvs(); });

it("discovers matching ChatGPT models in account order and casts with the selected model and fresh OAuth", async () => {
  const accessToken = vi.fn().mockResolvedValueOnce("catalog").mockResolvedValueOnce("use-plan");
  const fetcher = vi.fn<typeof fetch>().mockResolvedValueOnce(models()).mockResolvedValueOnce(models())
    .mockResolvedValueOnce(sse({ type: "response.output_text.delta", delta: "dön't trust partial text" },
      { type: "response.completed", response: completed(cast) }));
  vi.stubGlobal("fetch", fetcher);
  expect(await listModels({ plan: account })).toEqual([{ slug: sol, display_name: "Sol" }, { slug: astra, display_name: "Astra" }]);
  const send = await connectDirector({ plan: { accessToken } }, astra);
  expect(await directBook({ ...input, send })).toEqual({ model: astra, cast });
  const [url, options] = fetcher.mock.calls[2];
  expect(url).toBe("https://api.openai.com/v1/responses");
  expect(options).toMatchObject({ method: "POST", redirect: "error" });
  expect(new Headers(options?.headers).get("authorization")).toBe("Bearer use-plan");
  const body = JSON.parse(String(options?.body));
  expect(body).toMatchObject({ model: astra, store: false, stream: true, reasoning: { effort: "high" },
    input: [{ role: "user" }], text: { format: { type: "json_schema", strict: true } } });
  expect(JSON.parse(body.input[0].content).passages).toEqual(input.passages);
  expect(body).not.toHaveProperty("max_output_tokens");
  expect(JSON.stringify(body)).not.toContain("use-plan");
  expect(accessToken).toHaveBeenCalledTimes(2);
});

it("keeps explicit API-key usage on normal Responses billing and supports Sol", async () => {
  const fetcher = vi.fn<typeof fetch>().mockResolvedValueOnce(Response.json({ data: [{ id: sol }] }))
    .mockResolvedValueOnce(Response.json(completed(cast)));
  vi.stubGlobal("fetch", fetcher);
  const send = await connectDirector({ apiKey: "local-key" }, sol);
  expect((await directBook({ ...input, model: sol, send })).cast).toEqual(cast);
  expect(new Headers(fetcher.mock.calls[1][1]?.headers).get("authorization")).toBe("Bearer local-key");
  expect(JSON.parse(String(fetcher.mock.calls[1][1]?.body))).toMatchObject({
    model: sol, max_output_tokens: 12288, store: false, input: expect.any(String),
  });
});

it("never substitutes credentials or a hidden model, even when an API key exists", async () => {
  vi.stubEnv("OPENAI_API_KEY", "must-not-be-used");
  const fetcher = vi.fn<typeof fetch>().mockResolvedValueOnce(Response.json({
    models: [{ slug: astra, display_name: "Astra", visibility: "hidden" }, { slug: sol, display_name: "Sol", visibility: "list" }],
  }));
  vi.stubGlobal("fetch", fetcher);
  await expect(connectDirector({ plan: account }, astra)).rejects.toThrow(/not listed/);
  expect(fetcher).toHaveBeenCalledTimes(1);
  expect(new Headers(fetcher.mock.calls[0][1]?.headers).get("authorization")).toBe("Bearer chatgpt-test");
});

it.each([
  () => sse({ type: "response.output_text.delta", delta: JSON.stringify(cast) }),
  () => sse({ type: "response.incomplete" }),
  () => sse({ type: "response.failed", response: { error: { message: "private" } } }),
  () => new Response("data: malformed\n\n", { headers: { "content-type": "text/event-stream" } }),
  () => Response.json(completed(cast)),
])("fails closed on broken or partial streams", async failure => {
  const fetcher = vi.fn<typeof fetch>().mockResolvedValueOnce(models()).mockResolvedValueOnce(failure());
  vi.stubGlobal("fetch", fetcher);
  const send = await connectDirector({ plan: account }, astra);
  await expect(directBook({ ...input, send })).rejects.toBeInstanceOf(PlanError);
  expect(fetcher).toHaveBeenCalledTimes(2);
});

it.each([false, true])("pauses with a safe usage link on a plan limit, even while streaming (%s)", async streaming => {
  const error = { code: "subscription_sharing_usage_limit_exceeded", message: "private" };
  const fetcher = vi.fn<typeof fetch>().mockResolvedValueOnce(models()).mockResolvedValueOnce(
    streaming ? sse({ type: "response.failed", response: { error } }) : Response.json({ error }, { status: 429 }));
  vi.stubGlobal("fetch", fetcher);
  const send = await connectDirector({ plan: account }, astra);
  const failure: Error = await directScene({ ...input, cast, send }).then(() => new Error("unexpected"), e => e);
  expect(failure.message).toContain("https://chatgpt.com/settings/usage");
  expect(failure.message).not.toContain("private");
  expect(fetcher).toHaveBeenCalledTimes(2);
});

it("binds the selected billing method and model before sending text", async () => {
  const fetcher = vi.fn<typeof fetch>().mockResolvedValueOnce(models());
  vi.stubGlobal("fetch", fetcher);
  const send = await connectDirector({ plan: account }, astra);
  await expect(send({ model: sol } as DirectorRequest)).rejects.toThrow();
  // @ts-expect-error protect JS callers passing both routes
  await expect(directBook({ ...input, apiKey: "forbidden", send })).rejects.toMatchObject({ code: "invalid_input" });
  expect(fetcher).toHaveBeenCalledTimes(1);
});
