// Only use whole, independently cut passages. A caption timestamp is not
// enough to separate adjacent voices. Keep up to two short examples.
export type Example = { roleId: string; pcm: Uint8Array };
type Part = { speakers?: string[][]; cuts: (number | null)[]; frames: number };

export function examples(part: Part, roles: string[]) {
  const found = new Map<string, { roleId: string; start: number; end: number }>();
  for (const [i, speakers] of (part.speakers ?? []).entries()) {
    const roleId = speakers[0];
    if (speakers.length !== 1 || !roles.includes(roleId)) continue;
    const start = part.cuts[i];
    const end = i + 1 === part.cuts.length ? part.frames : part.cuts[i + 1];
    if (start == null || end == null || start < 0 || end > part.frames || end - start < 19_200 || end - start > 120_000)
      continue;
    found.set(roleId, { roleId, start, end });
  }
  return [...found.values()]
    .sort((a, b) => Number(a.roleId === "narrator") - Number(b.roleId === "narrator"))
    .slice(0, 2);
}

export function speakerMap(spans: readonly { roleId: string; passageIndex: number }[], count: number) {
  return Array.from({ length: count }, (_, i) => [
    ...new Set(spans.filter((s) => s.passageIndex === i).map((s) => s.roleId)),
  ]);
}
