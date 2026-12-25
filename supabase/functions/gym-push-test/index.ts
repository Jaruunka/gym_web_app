import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import webpush from "npm:web-push@3.6.7";
import { timingSafeEqual } from "node:crypto";

// Flask authenticates users. This private service endpoint accepts only Flask's token.
Deno.serve(async (req) => {
  const expected = new TextEncoder().encode(Deno.env.get("GYM_PUSH_TOKEN") ?? "");
  const token = new TextEncoder().encode(req.headers.get("X-Gym-Token") ?? "");
  if (req.method !== "POST" || expected.length < 32 || expected.length !== token.length ||
      !timingSafeEqual(expected, token)) {
    return new Response(null, { status: 403 });
  }
  const subscription = await req.json().catch(() => null);
  const url = URL.parse(subscription?.endpoint);
  if (!url || url.protocol !== "https:" || url.username || url.password ||
      !["web.push.apple.com", "fcm.googleapis.com", "updates.push.services.mozilla.com"].includes(url.host)) {
    return new Response(null, { status: 400 });
  }
  try {
    const request = webpush.generateRequestDetails(subscription, "test", {
      TTL: 60,
      urgency: "high",
      vapidDetails: {
        subject: Deno.env.get("VAPID_SUBJECT"),
        publicKey: Deno.env.get("VAPID_PUBLIC_KEY"),
        privateKey: Deno.env.get("VAPID_PRIVATE_KEY"),
      },
    });
    EdgeRuntime.waitUntil((async () => {
      await new Promise(resolve => setTimeout(resolve, 10000));
      const result = await fetch(url, {
        method: "POST", headers: request.headers, body: request.body,
        redirect: "error", signal: AbortSignal.timeout(10000),
      });
      console.log("Push test HTTP status", result.status);
      await result.body?.cancel();
    })().catch(() => console.error("Push test delivery failed")));
    return new Response(null, { status: 202 });
  } catch {
    return new Response(null, { status: 500 });
  }
});
