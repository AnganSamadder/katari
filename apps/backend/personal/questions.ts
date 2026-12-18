import { z } from "zod";
import { DirectorError, type DirectorRequest } from "../convex/director";

export function question(
  model: DirectorRequest["model"],
  instructions: string,
  data: unknown,
  schema: z.ZodType,
  search = false,
): DirectorRequest {
  const format = z.toJSONSchema(schema);
  delete format.$schema;
  return {
    model,
    store: false,
    instructions,
    input: JSON.stringify(data),
    reasoning: { effort: "medium" },
    max_output_tokens: search ? 2048 : 16384,
    text: { format: { type: "json_schema", name: "direction", strict: true, schema: format } },
    ...(search ? { tools: [{ type: "web_search" }], include: ["web_search_call.action.sources"] } : {}),
  };
}

const envelope = z.object({
  status: z.literal("completed"),
  output: z.array(
    z.discriminatedUnion("type", [
      z.object({ type: z.literal("reasoning") }),
      z.object({
        type: z.literal("web_search_call"),
        action: z.object({
          sources: z.array(z.object({ url: z.string().optional() })).optional(),
        }),
      }),
      z.object({
        type: z.literal("message"),
        role: z.literal("assistant"),
        status: z.literal("completed"),
        content: z.tuple([z.object({ type: z.literal("output_text"), text: z.string() })]),
      }),
    ]),
  ),
});

export function answer<T>(schema: z.ZodType<T>, response: unknown, search = false) {
  try {
    const { output } = envelope.parse(response);
    const messages = output.filter((i) => i.type === "message");
    const searches = output.filter((i) => i.type === "web_search_call");
    if (messages.length !== 1 || (!search && searches.length)) throw Error();
    return {
      value: schema.parse(JSON.parse(messages[0].content[0].text)),
      sources: searches.flatMap((item) => item.action.sources?.map((s) => s.url) ?? []),
    };
  } catch {
    throw new DirectorError("invalid_output");
  }
}
