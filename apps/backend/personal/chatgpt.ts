import { randomUUID } from "node:crypto";
import { lstat, mkdir, readFile, rename, rm, writeFile } from "node:fs/promises";
import { dirname, join } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { createRemoteJWKSet, jwtVerify } from "jose";
import { z } from "zod";
import { authorize, ChatGPTAuthError, issuer, permission, resource } from "./authLoopback";

export { ChatGPTAuthError };

const jwks = createRemoteJWKSet(new URL("/.well-known/jwks.json", issuer));
const expired = new Set([
  "invalid_grant", "invalid_refresh_token", "token_expired", "refresh_token_expired",
  "refresh_token_invalidated", "refresh_token_reused",
]);
const needConsent = "Sign in again to allow Katari to use your ChatGPT plan.";
const value = z.string().min(1);
const tokens = z.object({
  access_token: value.optional(),
  refresh_token: value.optional(),
  token_type: z.string().regex(/^Bearer$/i).optional(),
  expires_in: z.int().positive().optional(),
  scope: z.string().optional(),
});
const registration = z.object({
  client_id: value,
  subject: value,
  credentials: tokens.extend({
    id_token: value,
    email: z.email().optional(),
    saved: z.number(),
  }).optional(),
});

async function readPrivate<T>(file: string, schema: z.ZodType<T>) {
  try {
    const directory = dirname(file);
    await mkdir(directory, { recursive: true, mode: 0o700 });
    const dir = await lstat(directory);
    if (!dir.isDirectory() || dir.uid !== process.getuid!() || (dir.mode & 0o077)) throw new Error();
    const entry = await lstat(file).catch((error) => {
      if (error.code !== "ENOENT") throw error;
    });
    if (!entry) return;
    if (!entry.isFile() || entry.uid !== dir.uid || (entry.mode & 0o077)) throw new Error();
    return schema.parse(JSON.parse(await readFile(file, "utf8")));
  } catch {
    throw new ChatGPTAuthError("Could not read Katari’s private ChatGPT settings. Check file permissions.");
  }
}

async function savePrivate(file: string, data: unknown) {
  const temp = file + "." + randomUUID();
  try {
    await writeFile(temp, JSON.stringify(data), { mode: 0o600, flag: "wx", flush: true });
    await rename(temp, file);
  } catch {
    await rm(temp, { force: true }).catch(() => {});
    throw new ChatGPTAuthError("Could not save Katari’s private ChatGPT settings.");
  }
}

function hasPlan(data: z.infer<typeof tokens>) {
  return data.scope?.split(" ").includes(permission) ?? false;
}

async function exchange(grant: Record<string, string>) {
  try {
    const response = await fetch(issuer + "/api/accounts/oauth/token", {
      method: "POST", redirect: "error", signal: AbortSignal.timeout(15_000),
      body: new URLSearchParams({ ...grant, resource }),
    });
    const data = await response.json();
    if (response.status !== 200) {
      const code = data?.error?.code ?? data?.error;
      if (response.status >= 400 && response.status < 500 && typeof code === "string") {
        return { error: code };
      }
      throw new Error();
    }
    const result = tokens.extend({ id_token: value.optional() }).parse(data);
    if (hasPlan(result) && !(result.access_token && result.token_type && result.expires_in)) throw new Error();
    return { data: result };
  } catch {
    throw new ChatGPTAuthError("Could not get a ChatGPT session. Try again later.");
  }
}

async function identity(idToken: string | undefined, client: string, nonce: string, subject?: string) {
  try {
    if (!idToken) throw new Error();
    const { payload } = await jwtVerify(idToken, jwks, {
      algorithms: ["RS256"], issuer, audience: client, requiredClaims: ["sub", "exp", "iat"],
    });
    if (payload.nonce !== nonce || typeof payload.sub !== "string" || !payload.sub.trim() ||
        (subject && subject !== payload.sub) || (payload.azp !== undefined && payload.azp !== client)) {
      throw new Error();
    }
    return { subject: payload.sub, email: z.email().safeParse(payload.email).data, id_token: idToken };
  } catch {
    throw new ChatGPTAuthError("Could not verify the selected ChatGPT account. Try signing in again.");
  }
}

async function revoke(client_id: string, token: string) {
  const request = async (url: string, body?: URLSearchParams) => {
    for (let attempt = 0; attempt < 2; attempt++) {
      if (attempt) await delay(250);
      const response = await fetch(url, {
        method: body ? "POST" : "GET", body, redirect: "error", signal: AbortSignal.timeout(5_000),
      }).catch(() => undefined);
      if (response && response.status < 500) return response;
    }
  };
  const discovery = await request(issuer + "/.well-known/openid-configuration");
  if (!discovery?.ok) return false;
  const metadata = await discovery.json();
  const endpoint = new URL(metadata.revocation_endpoint);
  if (metadata.issuer !== issuer || endpoint.origin !== issuer || endpoint.username || endpoint.password) return false;
  const response = await request(endpoint.href, new URLSearchParams({
    token, token_type_hint: "refresh_token", client_id,
  }));
  return response?.status === 200;
}

// The CLI serializes all operations across processes, including refresh-token rotation.
export class ChatGPTSession {
  private file: string;
  private hostFile: string;

  constructor(directory: string, hostDir = directory) {
    this.file = join(directory, "chatgpt.json");
    this.hostFile = join(hostDir, "chatgpt-host.json");
  }

  async info() {
    const saved = (await readPrivate(this.file, registration))?.credentials;
    return { signedIn: !!saved, plan: !!saved && hasPlan(saved), email: saved?.email };
  }

  async signOut() {
    const account = await readPrivate(this.file, registration);
    if (!account?.credentials) return;
    const { client_id, subject, credentials: { refresh_token } } = account;
    const revoked = !refresh_token || await revoke(client_id, refresh_token).catch(() => false);
    await savePrivate(this.file, { client_id, subject });
    if (!revoked) {
      throw new ChatGPTAuthError(
        "Signed out locally. Remote revocation was not confirmed. Disconnect Katari in ChatGPT Settings.",
      );
    }
  }

  async signIn(openBrowser: (url: URL) => Promise<void>) {
    const account = await readPrivate(this.file, registration);
    let host = await readPrivate(this.hostFile, z.templateLiteral(["urn:uuid:", z.uuid()]));
    if (!host) {
      host = `urn:uuid:${randomUUID()}`;
      await savePrivate(this.hostFile, host);
    }
    const saved = account?.credentials;
    let client = account?.client_id;
    for (let attempt = 0; attempt < 2; attempt++) {
      const { grant, nonce } = await authorize(openBrowser, host, client, saved?.id_token, saved && !hasPlan(saved));
      client = grant.client_id;
      const { data, error } = await exchange({ grant_type: "authorization_code", ...grant });
      if (error === "invalid_grant") continue;
      if (!data) break;
      const { subject, email, id_token } = await identity(data.id_token, client, nonce, account?.subject);
      await savePrivate(this.file, {
        client_id: client, subject, credentials: { ...data, id_token, email, saved: Date.now() },
      });
      return;
    }
    throw new ChatGPTAuthError("ChatGPT sign-in failed. Try signing in again.");
  }

  async accessToken() {
    const account = await readPrivate(this.file, registration);
    if (!account?.credentials) throw new ChatGPTAuthError("Sign in with ChatGPT to continue.");
    const { client_id, subject, credentials: saved } = account;
    if (!hasPlan(saved)) throw new ChatGPTAuthError(needConsent);
    if (saved.access_token && saved.expires_in && saved.saved + saved.expires_in * 1000 > Date.now() + 60_000) {
      return saved.access_token;
    }
    if (!saved.refresh_token) throw new ChatGPTAuthError("Sign in with ChatGPT again to continue.");
    const { data, error } = await exchange({
      grant_type: "refresh_token", client_id, refresh_token: saved.refresh_token,
    });
    if (error && expired.has(error)) {
      await savePrivate(this.file, { client_id, subject });
      throw new ChatGPTAuthError("Sign in with ChatGPT again to continue.");
    }
    if (!data?.refresh_token) throw new ChatGPTAuthError("Could not renew ChatGPT access. Sign in again.");
    // Keep the original verified identity as a login hint. Only the rotating grant changes.
    const credentials = { ...data, id_token: saved.id_token, email: saved.email, saved: Date.now() };
    await savePrivate(this.file, { client_id, subject, credentials });
    if (!hasPlan(data) || !data.access_token) throw new ChatGPTAuthError(needConsent);
    return data.access_token;
  }
}
