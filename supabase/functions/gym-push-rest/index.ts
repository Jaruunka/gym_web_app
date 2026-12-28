import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import webpush from "npm:web-push@3.6.7";

const encoder = new TextEncoder();
const reply = (status: number) => new Response(null, { status });
const hosts = ["web.push.apple.com", "fcm.googleapis.com", "updates.push.services.mozilla.com"];

// The queue contains a one-use ticket and a MAC, never a reusable credential.
async function authorized(ticket: string, signature: string) {
  const secret = Deno.env.get("GYM_SCHEDULER_TOKEN");
  if (!secret || secret.length < 32 || !/^[0-9a-f]{64}$/.test(signature)) return false;
  const key = await crypto.subtle.importKey("raw", encoder.encode(secret),
    { name: "HMAC", hash: "SHA-256" }, false, ["verify"]);
  const bytes = Uint8Array.from(signature.match(/../g)!, pair => parseInt(pair, 16));
  return crypto.subtle.verify("HMAC", key, bytes, encoder.encode(ticket));
}

async function rpc(method: "claim" | "current" | "finish", ticket: string, code?: number) {
  const token = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  const base = Deno.env.get("SUPABASE_URL");
  if (!token || !base) throw new Error("rpc_config");
  const result = await fetch(new URL("/rest/v1/rpc/gym_rest_" + method, base), {
    method: "POST", redirect: "error", signal: AbortSignal.timeout(2500),
    headers: { "Content-Type": "application/json", apikey: token, Authorization: "Bearer " + token },
    body: JSON.stringify({ ticket, result_code: code }),
  });
  if (!result.ok) throw new Error("rpc_failed");
  if (method === "finish") {
    await result.body?.cancel();
    return;
  }
  return result.json();
}

Deno.serve(async (req) => {
  let phase = "auth";
  try {
    const signature = req.headers.get("X-Gym-Signature") ?? "";
    if (req.method !== "POST" || !/^[0-9a-f]{64}$/.test(signature)) return reply(403);
    // Proxies may omit Content-Length. Bound the actual body before parsing.
    const reader = req.body?.getReader();
    if (!reader) return reply(403);
    const bytes = new Uint8Array(256);
    let length = 0;
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      if (length + value.length > bytes.length) {
        await reader.cancel();
        return reply(413);
      }
      bytes.set(value, length);
      length += value.length;
    }
    let body;
    try { body = JSON.parse(new TextDecoder().decode(bytes.subarray(0, length))); }
    catch { return reply(403); }
    const ticket = body?.ticket;
    if (typeof ticket !== "string" ||
        !/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(ticket) ||
        !await authorized(ticket, signature)) return reply(403);

    phase = "claim";
    const sub = await rpc("claim", ticket);
    if (!sub) return reply(204);
    let code = 0;
    try {
      phase = "prepare";
      const url = new URL(sub.endpoint);
      if (url.protocol !== "https:" || url.username || url.password || !hosts.includes(url.host)) {
        throw new Error("endpoint");
      }
      const remaining = sub.deadline - Date.now();
      if (!(remaining > 0 && remaining <= 11000)) {
        code = 408;
        return reply(204);
      }
      const request = webpush.generateRequestDetails(sub, JSON.stringify({ type: "rest" }), {
        TTL: Math.min(10, Math.floor(remaining / 1000)), urgency: "high", topic: "gym-rest",
        vapidDetails: {
          subject: Deno.env.get("VAPID_SUBJECT"),
          publicKey: Deno.env.get("VAPID_PUBLIC_KEY"),
          privateKey: Deno.env.get("VAPID_PRIVATE_KEY"),
        },
      });
      phase = "current";
      if (!await rpc("current", ticket) || Date.now() >= sub.deadline) {
        code = 408;
        return reply(204);
      }
      phase = "delivery";
      request.headers.TTL = Math.max(0, Math.min(10, Math.floor((sub.deadline - Date.now()) / 1000)));
      const result = await fetch(url, {
        method: "POST", headers: request.headers, body: request.body, redirect: "error",
        signal: AbortSignal.timeout(Math.max(1, Math.min(4000, sub.deadline - Date.now()))),
      });
      code = result.status;
      console.log("gym-push-rest delivery_http", code);
      // Do not retry if the provider asks us to wait beyond the short deadline.
      if (code === 503 && result.headers.has("Retry-After")) code = 429;
      await result.body?.cancel();
      return reply(204);
    } finally {
      // If delivery is uncertain never repeat it. Retired tickets are ignored by SQL.
      await rpc("finish", ticket, code).catch(() => console.error("gym-push-rest finish"));
    }
  } catch {
    console.error("gym-push-rest failed", phase);
    return reply(500);
  }
});
