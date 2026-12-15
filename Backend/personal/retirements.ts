// Published replacement candidates, never automatic substitutions.
// https://elevenlabs.io/docs/help-center/product/voices/my-voices/what-are-default-voices
const defaults = new Map(
  Object.entries({
    CwhRBWXzGAHq8TQ4Fs17: "gOupLcAkjEnguROwi4oS",
    EXAVITQu4vr4xnSDxMaL: "OZ0L6eISlOejga3XjDFt",
    FGY2WhTYpPnrIDTdsKH5: "WQP7cQUF5aAS6Axh5yaa",
    IKne3meq5aSn9XLyUdCD: "jSuBIjxMKhqIfb0wCK1F",
    JBFqnCBsd6RMkjVDRZzb: "6WwXjDDEMyNmFG95zycZ",
    N2lVS1w4EtoT3dr4eOWO: "fs2OqxduwXgp9foh2xjK",
    SAz9YHcvj6GT2YYXdXww: "dvbL7qkNGZY1IqPGZAjM",
    SOYHLrjzK2X1ezoPC6cr: "10NkTYmU7tSz3Kkl3Lex",
    TX3LPaxmHKxFdv7VOQHJ: "ktkP7Nsj67dw2zcplQYt",
    Xb7hH8MSUJpSbSDYk0k2: "BFd5oBc2DDna33pSi4Gf",
    XrExE9yKIg1WjnnlVkGX: "QtY3JBOUKEB5xzrRfOKc",
    bIHbv24MWmeRgasZH58o: "7QN34D2r3hCNwbOYIeK0",
    cgSgspJ2msm6clMCkdW9: "g7LVvkPWALzPxOQbF6OE",
    cjVigY5qzO86Huf0OWal: "l7kNoIfnJKPg7779LI2t",
    iP95p4xoKVk53GoZ742B: "AaOhDHYJ1XLZk74lXhdE",
    nPczCjzI2devNBz1zQrb: "8dEUmyPMdDdK91vboYih",
    onwK4e9ZLuTAKqWW03F9: "fnYMz3F5gMEDGMWcH1ex",
    pFZP5JQG7iQjIQuC4Bku: "22N9cF8z0o7y23njdyaY",
    pqHfZKP75CvOlQylNhV4: "FrS6cKLB1wg4WYgPa9GW",
  }),
);

const infinity = new Set(defaults.values());
export function knownInfinityVoice(id: string) {
  return infinity.has(id);
}

export function retirement(voiceId: string) {
  const replacement = defaults.get(voiceId);
  return replacement ? { replacement, retires: "2026-12-31" } : undefined;
}
