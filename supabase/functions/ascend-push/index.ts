// Ascend reminders: sends the daily web push notifications.
// The schedule in online-reminders.sql calls this every hour.
// Setup: Supabase > Edge Functions > Deploy a new function > Via Editor, name it ascend-push,
// paste this whole file, deploy, then turn off JWT verification for it.
import webpush from "npm:web-push@3.6.7";

const BASE = Deno.env.get("SUPABASE_URL") ?? "https://mvnsmossxxlngrjdkyvh.supabase.co";
const KEY = "sb_publishable_huHH8NK-_PcFYOEVzLwb2w_m2zXTYQf"; // public key, same one the app uses

async function rpc(fn: string, args: Record<string, unknown>) {
  const r = await fetch(`${BASE}/rest/v1/rpc/${fn}`, {
    method: "POST",
    headers: { "Content-Type": "application/json", apikey: KEY },
    body: JSON.stringify(args),
  });
  if (!r.ok) throw new Error(`${fn}: ${r.status} ${await r.text()}`);
  return await r.json();
}

Deno.serve(async (req) => {
  const cron = req.headers.get("x-cron-secret") ?? "";
  try {
    let keys = await rpc("asc_push_vapid", { p_cron: cron, p_pub: null, p_priv: null });
    if (!keys.priv) {
      const k = webpush.generateVAPIDKeys();
      keys = await rpc("asc_push_vapid", { p_cron: cron, p_pub: k.publicKey, p_priv: k.privateKey });
    }
    webpush.setVapidDetails("https://ghengis-gort.github.io/Ascend/", keys.pub, keys.priv);
    const due: { endpoint: string; sub: webpush.PushSubscription; title: string; body: string }[] = await rpc("asc_push_due", { p_cron: cron });
    let sent = 0, gone = 0, failed = 0;
    await Promise.all(due.map(async (d) => {
      try {
        await webpush.sendNotification(d.sub, JSON.stringify({ title: d.title, body: d.body }), { TTL: 4 * 3600 });
        sent++;
      } catch (e) {
        const code = (e as { statusCode?: number }).statusCode;
        if (code === 404 || code === 410) { gone++; await rpc("asc_push_gone", { p_cron: cron, p_endpoint: d.endpoint }); }
        else failed++;
      }
    }));
    return Response.json({ ok: true, sent, gone, failed });
  } catch (e) {
    return new Response(String(e), { status: 500 });
  }
});
