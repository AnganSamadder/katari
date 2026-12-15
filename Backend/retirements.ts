// Published Infinity candidates. Match IDs only. Names can overlap with the retiring defaults.
// https://elevenlabs.io/docs/help-center/product/voices/my-voices/what-are-default-voices
const candidates = [
  { old: "CwhRBWXzGAHq8TQ4Fs17", id: "gOupLcAkjEnguROwi4oS", name: "Darian", style: "Warm, grounded American baritone. Storytelling." },
  { old: "EXAVITQu4vr4xnSDxMaL", id: "OZ0L6eISlOejga3XjDFt", name: "Talia", style: "Gentle American alto. Calm and supportive." },
  { old: "FGY2WhTYpPnrIDTdsKH5", id: "WQP7cQUF5aAS6Axh5yaa", name: "Elara", style: "Bright, precise American diction. Clear and deliberate." },
  { old: "IKne3meq5aSn9XLyUdCD", id: "jSuBIjxMKhqIfb0wCK1F", name: "Baxter", style: "Steady, dry, low male voice. Australian accent." },
  { old: "JBFqnCBsd6RMkjVDRZzb", id: "6WwXjDDEMyNmFG95zycZ", name: "Eldrin", style: "Measured British baritone with a textured edge." },
  { old: "N2lVS1w4EtoT3dr4eOWO", id: "fs2OqxduwXgp9foh2xjK", name: "Callum", style: "Husky male character voice. Wry, mischievous delivery." },
  { old: "SAz9YHcvj6GT2YYXdXww", id: "dvbL7qkNGZY1IqPGZAjM", name: "Elowen", style: "Lively American female voice. Clear and quick." },
  { old: "SOYHLrjzK2X1ezoPC6cr", id: "10NkTYmU7tSz3Kkl3Lex", name: "Kaelen", style: "Male, resonant and dramatic." },
  { old: "TX3LPaxmHKxFdv7VOQHJ", id: "ktkP7Nsj67dw2zcplQYt", name: "Lawrence", style: "Young American male. Bright, energetic, clear attack." },
  { old: "Xb7hH8MSUJpSbSDYk0k2", id: "BFd5oBc2DDna33pSi4Gf", name: "Alicia", style: "Polished British female voice. Composed and precise." },
  { old: "XrExE9yKIg1WjnnlVkGX", id: "QtY3JBOUKEB5xzrRfOKc", name: "Maisie", style: "Smooth, conversational American female voice." },
  { old: "bIHbv24MWmeRgasZH58o", id: "7QN34D2r3hCNwbOYIeK0", name: "Warren", style: "Relaxed young American baritone. Unhurried, conversational." },
  { old: "cgSgspJ2msm6clMCkdW9", id: "g7LVvkPWALzPxOQbF6OE", name: "Jade", style: "Quick, playful young American female voice." },
  { old: "cjVigY5qzO86Huf0OWal", id: "l7kNoIfnJKPg7779LI2t", name: "Eddie", style: "Patient American tenor. Open and friendly." },
  { old: "iP95p4xoKVk53GoZ742B", id: "AaOhDHYJ1XLZk74lXhdE", name: "Caleb", style: "Conversational young American male. Warm middle register." },
  { old: "nPczCjzI2devNBz1zQrb", id: "8dEUmyPMdDdK91vboYih", name: "Sawyer", style: "Low, grainy American baritone. Dramatic emphasis." },
  { old: "onwK4e9ZLuTAKqWW03F9", id: "fnYMz3F5gMEDGMWcH1ex", name: "Finley", style: "Older, articulate British male voice." },
  { old: "pFZP5JQG7iQjIQuC4Bku", id: "22N9cF8z0o7y23njdyaY", name: "Florence", style: "Expressive British female narrator. Measured and lyrical." },
  { old: "pqHfZKP75CvOlQylNhV4", id: "FrS6cKLB1wg4WYgPa9GW", name: "Wyatt", style: "Mature American male. Reflective, steady cadence." },
];
const defaults = new Map(candidates.map(c => [c.old, c.id]));
const infinity = new Map(candidates.map(c => [c.id, c]));

export function infinityVoice(id: string) {
  return infinity.get(id);
}

export function retirement(voiceId: string) {
  const replacement = defaults.get(voiceId);
  return replacement ? { replacement, retires: "2026-12-31" } : undefined;
}
