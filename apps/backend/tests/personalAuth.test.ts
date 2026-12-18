// @vitest-environment node
import { createHash } from "node:crypto";
import { chmod, mkdtemp, readdir, rm, stat } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { exportJWK, generateKeyPair, SignJWT } from "jose";
import { afterEach, beforeEach, expect, test, vi } from "vitest";
import { ChatGPTAuthError, ChatGPTSession } from "../personal/chatgpt";

const issuer = "https://auth.openai.com";
const resource = "https://api.openai.com/v1";
const client = "oaiapp_example";
const scope = "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct";
const keys = await generateKeyPair("RS256");
const publicKey = { ...await exportJWK(keys.publicKey), kid: "test" };
const browser = fetch;
let directory: string;
let session: ChatGPTSession;
let request: URLSearchParams;
let exchange: URLSearchParams;
let tokenResponse: () => Promise<Response>;

async function tokens(claims = {}, extra = {}) {
  const id_token = await new SignJWT({
    nonce: request.get("nonce"), email: "me@example.com", iss: issuer, sub: "me", aud: client,
    exp: Math.floor(Date.now() / 1000) + 3600, ...claims,
  })
    .setProtectedHeader({ alg: "RS256", kid: "test" })
    .setIssuedAt().sign(keys.privateKey);
  return Response.json({
    id_token, access_token: "access", refresh_token: "renew", token_type: "Bearer",
    expires_in: 3600, scope, ...extra,
  });
}

beforeEach(async () => {
  directory = await mkdtemp(join(tmpdir(), "katari-auth-"));
  session = new ChatGPTSession(directory);
  tokenResponse = tokens;
  vi.stubGlobal("fetch", vi.fn(async (url, options) => {
    switch (String(url)) {
      case issuer + "/.well-known/jwks.json":
        return Response.json({ keys: [publicKey] });
      case issuer + "/api/accounts/oauth/token":
        exchange = options.body;
        return tokenResponse();
      default: throw new Error("Unexpected request");
    }
  }));
});

afterEach(async () => {
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
  await rm(directory, { force: true, recursive: true });
});

function callback(params: Record<string, string> = {}) {
  return async (url: URL) => {
    expect(url.origin + url.pathname).toBe(issuer + "/api/accounts/authorize");
    request = url.searchParams;
    const redirect = new URL(request.get("redirect_uri")!);
    expect(redirect.href).toMatch(/^http:\/\/127\.0\.0\.1:\d+\/auth\/callback$/);
    redirect.search = new URLSearchParams({
      state: request.get("state")!, code: "one-time", scope,
      ...(request.get("client_id") === "dynamic_agent_client" && { client_id: client }),
      ...params,
    }).toString();
    const response = await browser(redirect, { redirect: "error" });
    expect(response.headers.get("cache-control")).toBe("no-store");
    expect(await response.text()).not.toContain("one-time");
  };
}

test("registers the installation with S256 and resumes the verified session after restart", async () => {
  expect(await session.info()).toEqual({ signedIn: false, plan: false });
  await session.signIn(callback());
  expect(Object.fromEntries(request)).toMatchObject({
    client_id: "dynamic_agent_client", agent_name_hint: "Katari", response_type: "code",
    ext_agent_host_id: expect.stringMatching(/^urn:uuid:/), scope, resource,
    code_challenge_method: "S256", state: expect.any(String), nonce: expect.any(String),
    code_challenge: createHash("sha256").update(exchange.get("code_verifier")!).digest("base64url"),
  });
  expect(Object.fromEntries(exchange)).toEqual({
    client_id: client, grant_type: "authorization_code", code: "one-time", resource,
    redirect_uri: request.get("redirect_uri"), code_verifier: expect.any(String),
  });
  const restarted = new ChatGPTSession(directory);
  expect(await restarted.info()).toEqual({ signedIn: true, plan: true, email: "me@example.com" });
  expect(await restarted.accessToken()).toBe("access");
  for (const file of await readdir(directory)) {
    expect((await stat(join(directory, file))).mode & 0o777).toBe(0o600);
  }
});

test("identity alone cannot authorize plan use, even when the callback claims full scope", async () => {
  tokenResponse = () => tokens({}, { scope: "openid email", access_token: undefined });
  await session.signIn(callback());
  const first = request;
  expect(await session.info()).toMatchObject({ signedIn: true, plan: false });
  await expect(session.accessToken()).rejects.toThrow("ChatGPT plan");
  tokenResponse = tokens;
  await session.signIn(callback());
  expect(request.get("client_id")).toBe(client);
  expect(request.get("prompt")).toBe("consent");
  expect(request.has("agent_name_hint")).toBe(false);
  expect(request.has("id_token_hint")).toBe(true);
  expect(request.get("ext_agent_host_id")).toBe(first.get("ext_agent_host_id"));
  for (const key of ["state", "nonce", "code_challenge"]) expect(request.get(key)).not.toBe(first.get(key));
  expect(await session.accessToken()).toBe("access");
});

test.each<Record<string, string>>([
  { state: "unrelated" }, { error: "access_denied" }, { client_id: "" },
  { code: "" }, { client_id: "dynamic_agent_client" },
])("invalid callback %j stops before token exchange", async params => {
  await expect(session.signIn(callback(params))).rejects.toThrow(ChatGPTAuthError);
  expect(fetch).not.toHaveBeenCalled();
  expect((await session.info()).signedIn).toBe(false);
});

test("rejects a substituted client and a signed account change without replacing the saved session", async () => {
  await session.signIn(callback());
  await expect(session.signIn(callback({ client_id: "other" }))).rejects.toThrow("incomplete");
  tokenResponse = () => tokens({ sub: "other" }, { access_token: "wrong" });
  await expect(session.signIn(callback())).rejects.toThrow("verify");
  expect(await session.accessToken()).toBe("access");
});

test.each([
  { nonce: "wrong" }, { aud: "wrong" }, { iss: "wrong" }, { exp: 1 }, { sub: "" }, { azp: "wrong" },
])("rejects an invalid signed ID token %j", async claims => {
  tokenResponse = () => tokens(claims);
  await expect(session.signIn(callback())).rejects.toThrow("verify");
  expect((await session.info()).signedIn).toBe(false);
});

test("rejects an invalid signature", async () => {
  tokenResponse = async () => {
    const data = await (await tokens()).json();
    data.id_token = data.id_token.split(".").slice(0, 2).join(".") + ".AAAA";
    return Response.json(data);
  };
  await expect(session.signIn(callback())).rejects.toThrow("verify");
});

test("an expired code starts fresh authorization with the same issued client", async () => {
  tokenResponse = async () => {
    tokenResponse = tokens;
    return Response.json({ error: "invalid_grant" }, { status: 400 });
  };
  await session.signIn(callback());
  expect(request.get("client_id")).toBe(client);
  expect(await session.accessToken()).toBe("access");
});

test("renews near expiry, saves the replacement and respects a withdrawn grant", async () => {
  tokenResponse = () => tokens({}, { expires_in: 30 });
  await session.signIn(callback());
  tokenResponse = async () => Response.json({
    access_token: "new", refresh_token: "rotated", token_type: "Bearer", expires_in: 3600, scope,
  });
  expect(await session.accessToken()).toBe("new");
  expect(Object.fromEntries(exchange)).toEqual({
    client_id: client, grant_type: "refresh_token", refresh_token: "renew", resource,
  });
  const restarted = new ChatGPTSession(directory);
  expect(await restarted.accessToken()).toBe("new");
  vi.spyOn(Date, "now").mockReturnValue(Date.now() + 3600_000);
  tokenResponse = () => tokens({}, { scope: "openid" });
  await expect(restarted.accessToken()).rejects.toThrow("ChatGPT plan");
  expect(exchange.get("refresh_token")).toBe("rotated");
  expect((await restarted.info()).plan).toBe(false);
});

test("temporary failures keep the session, terminal refresh errors clear only credentials", async () => {
  tokenResponse = () => tokens({}, { expires_in: 30 });
  await session.signIn(callback());
  tokenResponse = async () => Response.json({ error: "invalid_grant" }, { status: 503 });
  await expect(session.accessToken()).rejects.toThrow(ChatGPTAuthError);
  expect((await session.info()).signedIn).toBe(true);
  tokenResponse = async () => Response.json({ error: "refresh_token_reused" }, { status: 400 });
  await expect(session.accessToken()).rejects.toThrow("Sign in");
  expect((await session.info()).signedIn).toBe(false);
  tokenResponse = tokens;
  await session.signIn(callback());
  expect(request.get("client_id")).toBe(client);
  expect(request.has("id_token_hint")).toBe(false);
});

test("sign-out discovers revocation, retries a service failure and keeps only the registration", async () => {
  await session.signIn(callback());
  const host = request.get("ext_agent_host_id");
  const endpoint = issuer + "/example/revoke";
  const mock = vi.mocked(fetch);
  mock.mockResolvedValueOnce(Response.json({ issuer, revocation_endpoint: endpoint }))
    .mockResolvedValueOnce(new Response(null, { status: 503 }))
    .mockResolvedValueOnce(new Response());
  await session.signOut();
  expect(mock).toHaveBeenCalledWith(issuer + "/.well-known/openid-configuration", expect.anything());
  const attempts = mock.mock.calls.filter(([url]) => String(url) === endpoint);
  expect(attempts).toHaveLength(2);
  for (const [, options] of attempts) {
    expect(options).toMatchObject({ method: "POST", redirect: "error" });
    expect(Object.fromEntries(options?.body as URLSearchParams)).toEqual({
      client_id: client, token: "renew", token_type_hint: "refresh_token",
    });
  }
  expect(await session.info()).toEqual({ signedIn: false, plan: false });
  await expect(session.accessToken()).rejects.toThrow("Sign in");
  await session.signIn(callback());
  expect(request.get("client_id")).toBe(client);
  expect(request.get("ext_agent_host_id")).toBe(host);
  expect(request.has("id_token_hint")).toBe(false);
});

test("unsafe revocation metadata never receives credentials and local sign-out still completes", async () => {
  await session.signIn(callback());
  const mock = vi.mocked(fetch).mockClear();
  mock.mockResolvedValueOnce(Response.json({ issuer, revocation_endpoint: "https://invalid.example/revoke" }));
  await expect(session.signOut()).rejects.toThrow("ChatGPT Settings");
  expect(mock).toHaveBeenCalledTimes(1);
  expect((await session.info()).signedIn).toBe(false);
});

test("named account directories share an installation ID and keep distinct registrations", async () => {
  const first = new ChatGPTSession(join(directory, "first"), directory);
  const second = new ChatGPTSession(join(directory, "second"), directory);
  await first.signIn(callback());
  const host = request.get("ext_agent_host_id");
  tokenResponse = () => tokens({ sub: "another", aud: "second" }, { access_token: "second-access" });
  await second.signIn(callback({ client_id: "second" }));
  expect(request.get("ext_agent_host_id")).toBe(host);
  expect(request.get("client_id")).toBe("dynamic_agent_client");
  expect(await first.accessToken()).toBe("access");
  expect(await second.accessToken()).toBe("second-access");
});

test("browser and OAuth failures cannot expose the authorization URL or provider diagnostics", async () => {
  await session.signIn(callback());
  await expect(session.signIn(async url => { throw new Error(url.href); }))
    .rejects.toThrow(/^Could not open ChatGPT sign-in on this Mac\.$/);
  tokenResponse = async () => Response.json({ error: "provider details", error_description: "private" }, { status: 400 });
  await expect(session.signIn(callback())).rejects.toThrow(/^ChatGPT sign-in failed\. Try signing in again\.$/);
  expect(await session.accessToken()).toBe("access");
});

test("refuses to read a session from a shared directory or a public credential file", async () => {
  await session.signIn(callback());
  await chmod(directory, 0o755);
  await expect(session.accessToken()).rejects.toThrow("permissions");
  await chmod(directory, 0o700);
  for (const file of await readdir(directory)) await chmod(join(directory, file), 0o644);
  await expect(session.accessToken()).rejects.toThrow("permissions");
});

test("the browser callback uses a bounded wait", async () => {
  vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
  try {
    const failure = session.signIn(async () => { await vi.advanceTimersByTimeAsync(300_000); });
    await expect(failure).rejects.toThrow("timed out");
    expect(fetch).not.toHaveBeenCalled();
  } finally {
    vi.useRealTimers();
  }
});
