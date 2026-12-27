import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import webpush from "npm:web-push@3.6.7";
import { timingSafeEqual } from "node:crypto";

// Production check 2026-12-27: correcting VAPID_SUBJECT resolved invalid_subject.
// HTTP 202, delivery_http 201, and receipt confirmed on a locked iPhone.

// Never log exception messages, stacks or arbitrary error properties: they can
// contain the subject, the push endpoint or key material.
function errorKind(error: unknown) {
  const code = error instanceof Error && "code" in error ? error.code : null;
  switch (code) {
    case "ERR_NOT_IMPLEMENTED": return "not_implemented";
    case "ERR_OSSL_UNSUPPORTED": return "unsupported_crypto";
    case "ERR_CRYPTO_ECDH_INVALID_PUBLIC_KEY": return "invalid_ecdh_key";
    case "ERR_INVALID_ARG_TYPE": return "invalid_argument_type";
  }
  if (error instanceof Error && /not implemented|unsupported|not supported/i.test(error.message)) {
    return "unsupported";
  }
  if (error instanceof TypeError) return "type";
  if (error instanceof RangeError) return "range";
  if (error instanceof SyntaxError) return "syntax";
  if (error instanceof DOMException) {
    if (error.name === "TimeoutError") return "timeout";
    if (error.name === "DataError") return "invalid_data";
    return "runtime";
  }
  return "other";
}

function decode(value: unknown, size: number) {
  if (typeof value !== "string" || value.length !== Math.ceil(size * 4 / 3) ||
      !/^[A-Za-z0-9_-]+$/.test(value)) return null;
  const raw = atob(value.replaceAll("-", "+").replaceAll("_", "/"));
  const bytes = Uint8Array.from(raw, c => c.charCodeAt(0));
  return bytes.length === size && (size !== 65 || bytes[0] === 4) ? bytes : null;
}

function parseUrl(value: unknown) {
  if (typeof value !== "string" || /\s/.test(value)) return null;
  try { return new URL(value); } catch { return null; }
}

Deno.serve(async (req) => {
  let step = "authentication";
  const fail = (status: number, reason: string) => {
    console.error("gym-push-test", step, reason);
    return new Response(null, { status });
  };
  try {
    const expected = new TextEncoder().encode(Deno.env.get("GYM_PUSH_TOKEN") ?? "");
    const token = new TextEncoder().encode(req.headers.get("X-Gym-Token") ?? "");
    if (req.method !== "POST" || expected.length < 32 || expected.length !== token.length ||
        !timingSafeEqual(expected, token)) {
      return new Response(null, { status: 403 });
    }
    console.log("gym-push-test authenticated");

    step = "subscription_json";
    const subscription = await req.json().catch(() => null);
    if (!subscription || typeof subscription !== "object" || Array.isArray(subscription)) {
      return fail(400, "invalid_body");
    }
    step = "subscription_endpoint";
    const url = parseUrl(subscription.endpoint);
    if (!url || url.protocol !== "https:" || url.username || url.password ||
        !["web.push.apple.com", "fcm.googleapis.com", "updates.push.services.mozilla.com"].includes(url.host)) {
      return fail(400, "invalid_endpoint");
    }
    step = "subscription_keys";
    const device = decode(subscription.keys?.p256dh, 65);
    if (!device) return fail(400, "invalid_p256dh");
    if (!decode(subscription.keys?.auth, 16)) return fail(400, "invalid_auth");
    const curve = { name: "ECDH", namedCurve: "P-256" };
    step = "subscription_point";
    await crypto.subtle.importKey("raw", device, curve, false, []);
    console.log("gym-push-test subscription_valid");

    step = "vapid_config";
    const subject = Deno.env.get("VAPID_SUBJECT");
    const publicKey = Deno.env.get("VAPID_PUBLIC_KEY");
    const privateKey = Deno.env.get("VAPID_PRIVATE_KEY");
    const contact = parseUrl(subject);
    if (!subject || !contact || !(contact.protocol === "https:" ||
        (contact.protocol === "mailto:" && /^[^@]+@[^@]+$/.test(contact.pathname)))) {
      return fail(500, "invalid_subject");
    }
    const publicBytes = decode(publicKey, 65);
    if (!publicBytes) return fail(500, "invalid_public_key");
    if (!decode(privateKey, 32)) return fail(500, "invalid_private_key");
    step = "vapid_point";
    const verifier = await crypto.subtle.importKey("raw", publicBytes,
      { name: "ECDSA", namedCurve: "P-256" }, false, ["verify"]);
    console.log("gym-push-test vapid_format_valid");

    step = "web_push_api";
    if (typeof webpush?.generateRequestDetails !== "function") return fail(500, "missing_method");
    const options = { TTL: 60, urgency: "high", vapidDetails: { subject, publicKey, privateKey } };
    step = "generate_request";
    let request;
    try {
      request = webpush.generateRequestDetails(subscription, "test", options);
    } catch (error) {
      console.error("gym-push-test generate_request", errorKind(error));
      // Same signing path without payload encryption. Never send this probe.
      step = "sign_only_probe";
      webpush.generateRequestDetails(subscription, null, options);
      return fail(500, "signing_ok_payload_path_failed");
    }

    // Verify the actual ES256 signature locally without printing the JWT.
    step = "vapid_signature";
    const match = /^vapid t=([\w-]+\.[\w-]+)\.([\w-]+), k=/.exec(request.headers.Authorization);
    const signature = match && decode(match[2], 64);
    if (!match || !signature) return fail(500, "invalid_authorization_format");
    if (!await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" },
        verifier, signature, new TextEncoder().encode(match[1]))) {
      return fail(500, "signature_mismatch");
    }
    console.log("gym-push-test request_signed");

    step = "wait_until";
    let accepted = false;
    EdgeRuntime.waitUntil((async () => {
      await new Promise(resolve => setTimeout(resolve, 10000));
      if (!accepted) return;
      const result = await fetch(url, {
        method: "POST", headers: request.headers, body: request.body,
        redirect: "error", signal: AbortSignal.timeout(10000),
      });
      console.log("gym-push-test delivery_http", result.status);
      await result.body?.cancel();
    })().catch(error => console.error("gym-push-test delivery", errorKind(error))));
    accepted = true;
    console.log("gym-push-test accepted");
    return new Response(null, { status: 202 });
  } catch (error) {
    return fail(step === "subscription_point" && error instanceof DOMException &&
      error.name === "DataError" ? 400 : 500, errorKind(error));
  }
});
