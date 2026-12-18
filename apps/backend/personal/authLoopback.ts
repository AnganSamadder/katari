import { createHash, randomBytes } from "node:crypto";
import { once } from "node:events";
import { createServer } from "node:http";

export class ChatGPTAuthError extends Error {}

export const issuer = "https://auth.openai.com";
export const resource = "https://api.openai.com/v1";
export const permission = "chatgpt.tokens.use.direct";
const dynamicClient = "dynamic_agent_client";
const path = "/auth/callback";
const randomValue = () => randomBytes(32).toString("base64url");

export async function authorize(
  openBrowser: (url: URL) => Promise<void>,
  host: string,
  client?: string,
  hint?: string,
  consent?: boolean,
) {
  const state = randomValue();
  const nonce = randomValue();
  const verifier = randomValue();
  const server = createServer();
  let timer: NodeJS.Timeout | undefined;
  try {
    server.listen(0, "127.0.0.1");
    await once(server, "listening");
    const address = server.address();
    if (!address || typeof address === "string") throw new Error();
    const authority = "127.0.0.1:" + address.port;
    const redirect_uri = "http://" + authority + path;
    const url = new URL("/api/accounts/authorize", issuer);
    url.search = new URLSearchParams({
      client_id: client ?? dynamicClient,
      ...(!client && { agent_name_hint: "Katari" }),
      ...(hint && { id_token_hint: hint }),
      ...(consent && { prompt: "consent" }),
      ext_agent_host_id: host, response_type: "code", redirect_uri, resource, state, nonce,
      scope: "openid profile email offline_access resource.invoke " + permission,
      code_challenge_method: "S256",
      code_challenge: createHash("sha256").update(verifier).digest("base64url"),
    }).toString();

    const callback = new Promise<URLSearchParams>((resolve, reject) => {
      timer = setTimeout(() => reject(new ChatGPTAuthError("ChatGPT sign-in timed out. Try again.")), 300_000);
      server.once("error", reject);
      server.on("request", (req, res) => {
        res.setHeader("Cache-Control", "no-store");
        res.setHeader("Referrer-Policy", "no-referrer");
        res.setHeader("Content-Type", "text/plain; charset=utf-8");
        if (req.method !== "GET" || req.headers.host !== authority || !req.url?.startsWith(path + "?")) {
          res.writeHead(404).end();
          return;
        }
        const params = new URLSearchParams(req.url.slice(path.length + 1));
        if (params.get("state") !== state || params.getAll("state").length !== 1) {
          res.writeHead(400).end("Invalid sign-in attempt.");
          reject(new ChatGPTAuthError("ChatGPT sign-in could not be verified. Try again."));
          return;
        }
        res.end("Return to Katari to check your sign-in. You can close this tab.");
        resolve(params);
      });
    });
    const [params] = await Promise.all([callback, openBrowser(url)]);
    if (params.has("error")) throw new ChatGPTAuthError("ChatGPT sign-in was not authorized.");
    const issued = params.get("client_id") ?? client;
    const code = params.get("code");
    if (!code || params.getAll("code").length !== 1 || params.getAll("client_id").length > 1 ||
        !issued || issued === dynamicClient || (client && issued !== client)) {
      throw new ChatGPTAuthError("ChatGPT registration was incomplete. Try signing in again.");
    }
    return { nonce, grant: { client_id: issued, code, code_verifier: verifier, redirect_uri } };
  } catch (error) {
    if (error instanceof ChatGPTAuthError) throw error;
    throw new ChatGPTAuthError("Could not open ChatGPT sign-in on this Mac.");
  } finally {
    clearTimeout(timer);
    server.close();
    server.closeAllConnections();
  }
}
