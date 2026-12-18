import auditions from "../../../fixtures/narration/expected-roles.json";
import { afterEach, expect, it, vi } from "vitest";
import { directBook, directScene, directorModel, splitPassages } from "../convex/director";

it("keeps exact passage text through inline attribution, apostrophes and split quotation marks", () => {
  const passages = [
    "“Wait,” Mira said, “the boat is coming.”",
    'He replied, "Don’t go."',
    "翌朝、ミラは切符の裏を見た。「",
    "A便」と書いてある。",
    "「待って！」ミラは叫んだ。「私、まだ乗ってない！」",
  ];
  const spans = splitPassages(passages);
  expect(spans.map(span => span.text)).toEqual([
    "“Wait,”", " Mira said, ", "“the boat is coming.”",
    "He replied, ", '"Don’t go."',
    "翌朝、ミラは切符の裏を見た。「", "A便」", "と書いてある。",
    "「待って！」", "ミラは叫んだ。", "「私、まだ乗ってない！」",
  ]);
  expect(spans.map(span => span.id)).toEqual(spans.map((_, i) => "s" + i));
  for (const [i, passage] of passages.entries()) {
    expect(spans.filter(span => span.passageIndex === i).map(span => span.text).join("")).toBe(passage);
  }
});

const voices = [
  { voiceId: "n", language: "*", style: "relaxed" },
  { voiceId: "m", language: "en-US", style: "clear" },
  { voiceId: "m", language: "ja", style: "bright" },
  { voiceId: "f", language: "*", style: "dry" },
];
const input = { apiKey: "test-key", language: "en", voices, passages: ["“Wait!”"] };
const narrator = { roleId: "narrator", voiceId: "n", description: "Conversational", aliases: [] };
const mira = { roleId: "mira", voiceId: "m", description: "Young traveler", aliases: ["Mira"] };
const ferryman = { roleId: "ferryman", voiceId: "f", description: "Kind stranger", aliases: ["Boatman"] };
const cast = { roles: [narrator, mira, ferryman], pronunciations: [{ name: "Mira", reading: "MEER-ah" }] };

function turn(id: string, roleId = "mira", kind = "dialogue") {
  return { id, roleId, kind, delivery: "neutral", pause: "none", uncertain: false, dependsOnContext: false };
}

function completed(payload: unknown) {
  return {
    status: "completed",
    output: [
      { type: "reasoning", summary: [] },
      { type: "message", role: "assistant", status: "completed",
        content: [{ type: "output_text", text: JSON.stringify(payload) }] },
    ],
  };
}

function mockResponse(body: unknown, status = 200) {
  const request = vi.fn<typeof fetch>().mockResolvedValue(Response.json(body, { status }));
  vi.stubGlobal("fetch", request);
  return request;
}
afterEach(() => { vi.unstubAllGlobals(); });

it("directs an approved book sample with the allowed language shortlist and no stored response", async () => {
  const request = mockResponse(completed(cast));
  const result = await directBook({ ...input, title: "The Paper Ferry" });
  expect(result).toEqual({ model: "gpt-6.3-astra", cast });
  const [url, options] = request.mock.calls[0];
  expect(url).toBe("https://api.openai.com/v1/responses");
  expect(options?.method).toBe("POST");
  expect(new Headers(options?.headers).get("Authorization")).toBe("Bearer test-key");
  const body = JSON.parse(String(options?.body));
  expect(body).toMatchObject({
    model: "gpt-6.3-astra", store: false, max_output_tokens: expect.any(Number), reasoning: { effort: "high" },
    text: { format: { type: "json_schema", strict: true, schema: {
      type: "object", additionalProperties: false, required: ["roles", "pronunciations"],
      properties: { roles: { items: { additionalProperties: false, properties: { voiceId: { enum: ["n", "m", "f"] } } } } },
    } } },
  });
  expect(JSON.parse(body.input)).toMatchObject({
    title: "The Paper Ferry", passages: ["“Wait!”"], voices: [voices[0], voices[1], voices[3]],
  });
  expect(body.input).not.toContain("test-key");
  expect(directorModel("gpt-6.2-sol")).toBe("gpt-6.2-sol");
  expect(() => directorModel("unsupported")).toThrow();
});

// The Paper Ferry. Only the spoken paragraphs go to the director. Stub the provider's
// editorial choices separately to test reconstruction without claiming live attribution.
it.each(["en", "ja"] as const)("reconstructs the %s audition by ID with two distinct Wait speakers and a narrated stamp", async language => {
  const passages = auditions[language].base.map(p => p.spans.map(s => s.spoken).join(""));
  const speakers = ["n", "mnm", "fn", "n", "mn", "n", "f", language === "ja" ? "nnn" : "nn", "m", "fnf"];
  const spans = [...speakers.join("")].map((key, i) => {
    if (i === 12) return turn("s12", "mira", "label");
    return turn("s" + i, cast.roles.find(r => r.voiceId === key)!.roleId, key === "n" ? "narration" : "dialogue");
  });
  const request = mockResponse(completed({ ...cast, spans }));
  const result = await directScene({ ...input, passages, language });
  expect(result.cast).toEqual(cast);
  for (const [i, passage] of passages.entries()) {
    const turns = result.spans.filter(s => s.passageIndex === i);
    expect(turns.map(s => s.voiceId).join("")).toEqual(speakers[i]);
    expect(turns.map(s => s.text).join("")).toEqual(passage);
  }
  expect(result.spans[1].text).toBe(result.spans[4].text);
  const body = JSON.parse(String(request.mock.calls[0][1]?.body));
  expect(JSON.parse(body.input).spans).toEqual(splitPassages(passages));
  expect(body.reasoning.effort).toBe("medium");
  expect(body.input).not.toContain("roleId");
});

it("keeps directing long books when the pronunciation guide fills up without replacing any readings", async () => {
  const pronunciations = Array.from({ length: 99 }, (_, i) => ({ name: "Crossing " + i, reading: "Cross-ing " + i }));
  const additions = [{ name: "Mira", reading: "MEER-ah" }, { name: "Faen", reading: "FAY-en" }];
  const prior = { ...cast, pronunciations };
  mockResponse(completed({ roles: [], pronunciations: additions }));
  const result = await directBook({ ...input, cast: prior });
  expect(result.cast.pronunciations).toEqual([...pronunciations, additions[0]]);
  mockResponse(completed({ roles: [], pronunciations: [additions[1], { name: "Mira", reading: "MY-ra" }] }));
  await expect(directBook({ ...input, cast: result.cast })).rejects.toMatchObject({ code: "invalid_output" });
});

it("keeps a supplied cast and readings across revisions and uses restrained narration for uncertainty", async () => {
  const request = mockResponse(completed({
    roles: [{ ...mira, aliases: ["Mira", "Traveler"] }], pronunciations: [],
    spans: [{ ...turn("s0"), delivery: "loud", uncertain: true }],
  }));
  const result = await directScene({ ...input, model: "gpt-6.2-sol", cast, previousText: "He paused.", nextText: "Silence." });
  expect(result.model).toBe("gpt-6.2-sol");
  expect(result.cast.roles[1].aliases).toEqual(["Mira", "Traveler"]);
  expect(result.cast.pronunciations).toEqual(cast.pronunciations);
  expect(result.spans[0]).toMatchObject({
    voiceId: "n", roleId: "narrator", delivery: "neutral", uncertain: true, dependsOnContext: true,
  });
  const body = JSON.parse(String(request.mock.calls[0][1]?.body));
  expect(JSON.parse(body.input)).toMatchObject({ cast, previousText: "He paused.", nextText: "Silence." });
  expect(body.reasoning.effort).toBe("low");
});

it.each([10, 11])("validates %i distinct performers before saving scene directions", async count => {
  const roles = Array.from({ length: count }, (_, i) => ({
    ...narrator, roleId: i ? "actor" + i : "narrator", voiceId: "voice" + i,
  }));
  const options = roles.map(r => ({ ...voices[0], voiceId: r.voiceId }));
  const spans = roles.map(({ roleId }, i) => turn("s" + i, roleId, i ? "dialogue" : "narration"));
  mockResponse(completed({ roles, pronunciations: [], spans }));
  const result = directScene({ ...input, voices: options, passages: roles.map(r => r.roleId) });
  if (count > 10) await expect(result).rejects.toMatchObject({ code: "invalid_output" });
  else expect((await result).spans).toHaveLength(10);
});

it.each([
  ["missing", [turn("s0")]],
  ["duplicate", [turn("s0"), turn("s0")]],
  ["reordered", [turn("s1"), turn("s0")]],
  ["extra", [turn("s0"), turn("s1"), turn("s2")]],
  ["malformed", [turn("s0"), turn("s01")]],
  ["unknown role", [turn("s0"), turn("s1", "unknown")]],
  ["rewritten text", [turn("s0"), { ...turn("s1"), text: "Rewrite" }]],
  ["invalid delivery", [turn("s0"), { ...turn("s1"), delivery: "[shout]" }]],
  ["invalid pause", [turn("s0"), { ...turn("s1"), pause: 500 }]],
] as const)("rejects %s span data", async (_, spans) => {
  mockResponse(completed({ ...cast, spans }));
  await expect(directScene({ ...input, passages: ["“Wait!”", "“Wait!”"] }))
    .rejects.toMatchObject({ code: "invalid_output" });
});

it.each([
  ["changed voice", { roles: [{ ...mira, voiceId: "f" }] }],
  ["unlisted voice", { roles: [{ ...mira, voiceId: "foreign" }] }],
  ["recast by alias", { roles: [{ ...ferryman, roleId: "other", aliases: ["MIRA"] }] }],
  ["repeat role", { roles: [mira, mira] }],
  ["conflicting reading", { pronunciations: [{ name: "Mira", reading: "my-ra" }] }],
  ["injected tag", { pronunciations: [{ name: "Boat", reading: "[laughs]" }] }],
])("rejects %s in a cast update", async (_, changes) => {
  mockResponse(completed({ roles: [], pronunciations: [], ...changes }));
  await expect(directBook({ ...input, cast })).rejects.toMatchObject({ code: "invalid_output" });
});

it("requires a narrator and rejects unavailable voices before dispatching an update", async () => {
  const request = mockResponse(completed({ roles: [mira], pronunciations: [] }));
  await expect(directBook(input)).rejects.toMatchObject({ code: "invalid_output" });
  await expect(directScene({ ...input, cast, voices: [voices[0]] })).rejects.toMatchObject({ code: "invalid_input" });
  expect(request).toHaveBeenCalledTimes(1);
});

it("bounds context and cast size before sending any text", async () => {
  const request = mockResponse({});
  for (const change of [
    { passages: ["🍎".repeat(1601)] }, { passages: Array(33).fill("a") },
    { passages: ["「a」".repeat(129)] }, { passages: [" "] }, { nextText: "b".repeat(401) },
    { cast: { roles: Array(41).fill(narrator), pronunciations: [] } },
    { cast: { roles: [narrator], pronunciations: Array(101).fill(cast.pronunciations[0]) } },
    { voices: [voices[2]] }, { model: "unknown-model" },
  ]) {
    await expect(directScene({ ...input, ...change })).rejects.toMatchObject({ code: "invalid_input" });
  }
  await expect(directBook({ ...input, passages: ["a".repeat(10_001)] })).rejects.toMatchObject({ code: "invalid_input" });
  expect(request).not.toHaveBeenCalled();
});

it.each([
  ["incomplete", { ...completed(cast), status: "incomplete" }],
  ["refusal", { status: "completed", output: [{
    type: "message", role: "assistant", status: "completed", content: [{ type: "refusal", refusal: "private" }],
  }] }],
  ["malformed JSON", { status: "completed", output: [{
    type: "message", role: "assistant", status: "completed", content: [{ type: "output_text", text: "{private" }],
  }] }],
  ["multiple answers", { status: "completed", output: [...completed(cast).output, ...completed(cast).output] }],
])("fails closed on %s without exposing response body", async (_, body) => {
  mockResponse(body);
  await expect(directBook(input)).rejects.toMatchObject({ code: "invalid_output", message: "Director invalid_output" });
});

it.each([[400, "rejected"], [429, "rejected"], [408, "unknown"], [500, "unknown"]] as const)(
  "classifies HTTP %d without retrying", async (status, code) => {
    const request = mockResponse({ error: "private" }, status);
    await expect(directBook(input)).rejects.toMatchObject({ code });
    expect(request).toHaveBeenCalledTimes(1);
  },
);

it("keeps split Japanese labels in the narrator's voice and leaves the following speech distinct", async () => {
  const passages = ["翌朝、ミラは切符の裏を見た。「", "A便」と書いてある。", "「待って！」"];
  const request = mockResponse(completed({
    roles: [], pronunciations: [], spans: [
      turn("s0", "narrator", "narration"), turn("s1", "mira", "label"),
      turn("s2", "narrator", "narration"), { ...turn("s3"), delivery: "urgent", pause: "short" },
    ],
  }));
  const result = await directScene({ ...input, passages, language: "ja-JP", cast });
  expect(result.spans.map(s => s.voiceId)).toEqual(["n", "n", "n", "m"]);
  expect(result.spans.at(-1)).toMatchObject({ delivery: "urgent", pause: "short" });
  const schema = JSON.parse(String(request.mock.calls[0][1]?.body)).text.format.schema;
  expect(schema.properties.spans).toMatchObject({
    minItems: 4, maxItems: 4, items: { additionalProperties: false, properties: { id: { enum: ["s0", "s1", "s2", "s3"] } } },
  });
});

it("rejects invalid Unicode before paying for a scene and counts valid surrogate pairs once", async () => {
  const request = mockResponse(completed({ ...cast, spans: [turn("s0")] }));
  await expect(directScene({ ...input, passages: ["\uD800"] })).rejects.toMatchObject({ code: "invalid_input" });
  const valid = "🍎".repeat(1600);
  const result = await directScene({ ...input, passages: [valid] });
  expect(result.spans[0].text).toBe(valid);
  expect(request).toHaveBeenCalledTimes(1);
});

it("preserves the author’s text when straight single quotes and apostrophes share a passage", () => {
  expect(splitPassages(["'Don't go,' she said, 'it's late.'"]).map(s => s.text)).toEqual([
    "'Don't go,'", " she said, ", "'it's late.'",
  ]);
});

it("carries the selected narrator and book cast into a newly added scene with a new speaker", async () => {
  const approved = { roles: [narrator], pronunciations: [] };
  const request = mockResponse(completed({ roles: [mira], pronunciations: cast.pronunciations }));
  const book = await directBook({ ...input, cast: approved });
  expect(book.cast.roles).toEqual([narrator, mira]);
  request.mockResolvedValueOnce(Response.json(completed({
    roles: [ferryman], pronunciations: [],
    spans: [turn("s0", "narrator", "narration"), turn("s1", "ferryman")],
  })));
  const scene = await directScene({
    ...input, cast: book.cast, passages: ["A bell rang on the far bank.", "“Wait!”"],
  });
  expect(scene.cast).toEqual(cast);
  expect(scene.spans.map(s => s.voiceId)).toEqual(["n", "f"]);
});

it("does not retry or expose transport details when the provider outcome is unknown", async () => {
  const request = mockResponse({});
  request.mockRejectedValueOnce(new Error("private transport details"));
  await expect(directBook(input)).rejects.toMatchObject({ code: "unknown", message: "Director unknown" });
  expect(request).toHaveBeenCalledTimes(1);
});

it("keeps punctuation outside closing quotes attached to the spoken phrase", () => {
  const lines = ["He marked the box “Return”.", "「私」。", "“Yes”, “no”, “maybe”."];
  const spans = splitPassages(lines);
  for (const [i, line] of lines.entries()) {
    expect(spans.filter(s => s.passageIndex === i).map(s => s.text).join("")).toBe(line);
  }
  expect(spans.map(s => s.text)).toEqual(["He marked the box ", "“Return”.", "「私」。", "“Yes”, ", "“no”, ", "“maybe”."]);
});
