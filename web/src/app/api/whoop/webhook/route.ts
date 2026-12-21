import { createHmac, timingSafeEqual } from "node:crypto";
import { pool } from "@/lib/db";

// WHOOP calls this when a sleep, recovery or workout is created, rescored or deleted (set it as the Webhook URL of
// the WHOOP developer app, model version v2). The event carries only an id, so on each one we re-fetch the last
// two days: the same thing `health.py whoop-sync` does on a schedule, kept in step with it by hand.
const API = "https://api.prod.whoop.com";
const KINDS = { cycle: "/developer/v2/cycle", recovery: "/developer/v2/recovery", sleep: "/developer/v2/activity/sleep", workout: "/developer/v2/activity/workout" };
type Token = { client_id: string; client_secret: string; access_token: string; refresh_token: string; expires_at: number };

// WHOOP rotates the refresh token on every refresh and the old one dies, so the row stays locked while refreshing:
// this handler and the scheduled sync can never both spend the same token.
async function accessToken(): Promise<string> {
  const db = await pool.connect();
  try {
    await db.query("BEGIN");
    let t: Token = (await db.query("SELECT data FROM public.whoop_token WHERE id = 1 FOR UPDATE")).rows[0].data;
    if (t.expires_at < Date.now() / 1000 + 120) {
      const res = await fetch(`${API}/oauth/oauth2/token`, {
        method: "POST",
        body: new URLSearchParams({ grant_type: "refresh_token", refresh_token: t.refresh_token, client_id: t.client_id, client_secret: t.client_secret, scope: "offline" }),
      });
      if (!res.ok) throw new Error(`WHOOP token refresh ${res.status}: ${(await res.text()).slice(0, 300)}`);
      const r = await res.json();
      t = { ...t, access_token: r.access_token, refresh_token: r.refresh_token, expires_at: Date.now() / 1000 + r.expires_in };
      await db.query("UPDATE public.whoop_token SET data = $1, updated_at = now() WHERE id = 1", [JSON.stringify(t)]);
    }
    await db.query("COMMIT");
    return t.access_token;
  } catch (e) {
    await db.query("ROLLBACK");
    throw e;
  } finally {
    db.release();
  }
}

export async function POST(request: Request) {
  const raw = await request.text();
  const row = (await pool.query("SELECT data->>'client_secret' AS secret FROM public.whoop_token WHERE id = 1")).rows[0];
  if (!row) return Response.json({ error: "WHOOP is not connected" }, { status: 404 });

  // Signature = base64(HMAC-SHA256(timestamp header + raw body, client secret)). Replaying an old event only
  // triggers one more sync of the owner's own data, so the timestamp's age is not checked.
  const expected = createHmac("sha256", row.secret).update((request.headers.get("x-whoop-signature-timestamp") ?? "") + raw).digest();
  const given = Buffer.from(request.headers.get("x-whoop-signature") ?? "", "base64");
  if (given.length !== expected.length || !timingSafeEqual(given, expected)) return Response.json({ error: "Bad signature" }, { status: 401 });

  const event = JSON.parse(raw) as { id: string | number; type: string };
  if (event.type.endsWith(".deleted")) {
    // v2 ids: a workout or sleep by its own id; a recovery by the id of its sleep. Deleting a sleep takes its recovery with it.
    const kind = event.type.split(".")[0];
    const r = await pool.query(
      `DELETE FROM whoop.record WHERE (kind = $1 AND id = $2 AND kind <> 'recovery') OR (kind = 'recovery' AND $1 IN ('recovery', 'sleep') AND data->>'sleep_id' = $2)`,
      [kind, String(event.id)],
    );
    return Response.json({ ok: true, deleted: r.rowCount });
  }

  const token = await accessToken();
  const start = new Date(Date.now() - 2 * 86400e3).toISOString();
  let records = 0;
  for (const [kind, path] of Object.entries(KINDS)) {
    // ponytail: one page of 25 per kind, no pagination; two days never hold more. The scheduled sync covers anything older.
    const res = await fetch(`${API}${path}?limit=25&start=${encodeURIComponent(start)}`, { headers: { authorization: `Bearer ${token}` } });
    if (!res.ok) return Response.json({ error: `WHOOP ${res.status} ${path}` }, { status: 502 }); // non-2xx: WHOOP retries later
    for (const rec of (await res.json()).records) {
      await pool.query(
        `INSERT INTO whoop.record (kind, id, start_time, data) VALUES ($1, $2, $3, $4)
         ON CONFLICT (kind, id) DO UPDATE SET start_time = EXCLUDED.start_time, data = EXCLUDED.data, fetched_at = now()`,
        [kind, String(rec.id ?? rec.cycle_id), rec.start ?? rec.created_at, JSON.stringify(rec)],
      );
      records++;
    }
  }
  // new data may change today's advice: queue it now, the scheduled job delivers it
  await pool.query("SELECT app.queue_notifications()");
  return Response.json({ ok: true, records });
}
