# health

Your Garmin and WHOOP data in a Postgres database you own, exposed to AI assistants (ChatGPT, Claude, Claude Code, Codex) through an MCP server. Ask how you are doing and the assistant answers from your own baseline; tell it what you ate or how you feel and it keeps that next to the device data.

```mermaid
flowchart LR
  G[Garmin Connect] -- worker syncs every 6h --> DB[(Postgres)]
  DB -- read-only role --> W[web: /api/mcp]
  W -- OAuth --> C[ChatGPT / Claude.ai]
  W -- access token --> A[Claude Code / Codex / other agents]
```

## What it's for

- "How has my resting heart rate trended over the last 3 months?"
- "Do I sleep worse on days with high stress or late workouts?"
- "Compare my HRV in weeks with 3+ runs vs. weeks with fewer."
- "Give me a weekly recovery report: sleep, body battery, training readiness."
- "Which hours of the day am I most stressed on workdays?"

Everything runs on your machine. The assistant can read all of it. If you allow "Save what you tell it" when connecting, it can also add and delete your own notes and remembered facts; it can never change device data.

## Data

Synced from Garmin Connect each day (11 daily endpoints, plus activities):

| View | Granularity | Contents |
|---|---|---|
| `garmin.day` | daily | steps, distance, calories, resting/min/max HR, stress, body battery, intensity minutes, floors, SpO2, sleep duration/stages/score, HRV, training readiness |
| `garmin.halfday` | AM / PM | heart rate, stress, body battery, steps, respiration |
| `garmin.hourly` | hourly | same as above |
| `garmin.sample` | raw samples | `(ts, metric, value)`: heart rate (~2 min), stress (3 min), body battery, steps (15 min), respiration |
| `garmin.activities` | per workout | type, duration, distance, HR, training effect, load |
| `whoop.day` | daily | recovery score, resting HR, HRV, SpO2, skin temperature, day strain, main sleep duration/stages/performance |
| `whoop.sleeps`, `whoop.workouts` | per sleep / workout | naps included; sport, strain, HR, calories |

- `app.episodes(from, to)` answers "what was I doing?": recorded workouts and sleeps, plus elevated-heart-rate stretches no device recorded, named from your usual week in `app.routine` (fill that table yourself; it starts empty). The web app's Timeline page draws them over the heart-rate or stress curve for a day, week or month.
- Raw API responses are stored unchanged as `jsonb` in `garmin.daily(metric, day, data)` and `garmin.activity(id, start_time, data)`. The views above are projections, so new Garmin fields need no migration.
- Schema: [`db/schema.sql`](db/schema.sql). Agent guide: [`skills/health/SKILL.md`](skills/health/SKILL.md).
- Each sync re-fetches the last 2 days (watches upload late), plus any day in the last 14 that is still missing wellness data. The first sync backfills 30 days; pick an earlier date on the home page to backfill more.
- Times use the database timezone, taken from your browser when you connect Garmin.

**Privacy and safety**
- Your Garmin password is used once to obtain a login token and is never stored. The token lives in the database, in a table the read-only role cannot see.
- AI assistants query as `health_ro`, a role that holds `SELECT` and nothing else: a 30 s statement timeout, and no access to the login, session, or token tables.
- Notes and facts are written only by four fixed tools (`log_note`, `delete_note`, `remember`, `forget`), never by SQL from the assistant. They appear only for an OAuth grant that includes "Save what you tell it", and for access tokens you create on the home page.
- Postgres is not exposed outside Docker, and the web app listens on `127.0.0.1` only. All passwords and secrets are randomly generated on first start.

## Install

### With a coding agent (recommended)

Give your coding agent (Claude Code, Codex, Cursor, …) this prompt:

> Clone https://github.com/lincleejun/health and install it by following INSTALL.md.

[INSTALL.md](INSTALL.md) is written for agents: it checks prerequisites, starts the stack, verifies it, fixes common problems, and tells you what to click.

### By hand

Requires Docker (Docker Desktop, OrbStack, or Docker Engine with Compose v2).

```bash
git clone https://github.com/lincleejun/health.git && cd health
docker compose up -d --wait
```

The first build takes a few minutes; the command returns once everything is up. Then open http://localhost:3000 and:

1. **Sign up.** The first account becomes the owner, and sign-up closes after that.
2. **Connect Garmin** with your Garmin email and password. Two-factor codes are supported.
3. **Create an access token** and connect your AI assistant (see below).

No configuration is needed. Optional settings go in a `.env` file next to `docker-compose.yml`:

| Variable | Default | Purpose |
|---|---|---|
| `HEALTH_PORT` | `3000` | Local port (bound to 127.0.0.1) |
| `PUBLIC_URL` | `http://localhost:3000` | Public HTTPS URL, needed for ChatGPT / Claude.ai |
| `SYNC_INTERVAL_HOURS` | `6` | How often to sync Garmin |

## WHOOP (optional)

WHOOP is command-line only for now: it is not part of the Docker setup (no button on the home page, and the worker does not sync it). It needs a checkout with `uv`, the owner `DATABASE_URL` in `.env`, and a free WHOOP developer app:

1. At https://developer-dashboard.whoop.com create an app with all `read:*` scopes and the redirect URL `http://localhost:8765/callback`.
2. Run `uv run health.py whoop-login`, paste the Client ID and Client Secret, and approve access in the browser.
3. Run `uv run health.py whoop-sync`. The first run fetches your whole history; run it on a schedule to stay current (the GitHub Action in this repo does, once a day).

The WHOOP API provides daily, per-sleep and per-workout summaries, not continuous heart rate.

For near-real-time updates, set the app's Webhook URL (model version v2) to `https://<your public URL>/api/whoop/webhook`. WHOOP then calls the web app whenever a sleep, recovery or workout is scored, and it fetches the last two days at once. Requests are checked against the app's client secret.

## Connect an AI assistant

**Claude Code, Codex, and other local agents.** Create a token on the home page. The page shows a ready-to-paste command:

```bash
claude mcp add --transport http health http://localhost:3000/api/mcp --header "Authorization: Bearer <token>"
```

Or skip tokens and use stdio through Docker:

```bash
claude mcp add health -- docker compose -f /path/to/health/docker-compose.yml exec -T worker entrypoint.sh python health.py mcp
```

**ChatGPT and Claude.ai** connect from the cloud, so they need a public HTTPS URL that forwards to port 3000. A reverse proxy, Cloudflare Tunnel, or Tailscale Funnel all work. Then restart with that URL:

```bash
PUBLIC_URL=https://health.example.com docker compose up -d
```

- **ChatGPT:** Settings → Apps & Connectors → add a custom MCP server. Use URL `https://health.example.com/api/mcp` with OAuth, then sign in and allow "View health data", plus "Save what you tell it" if you want it to log meals, symptoms and the like.
- **Claude.ai:** Settings → Connectors → add a custom connector with the same URL.

The web app's home page is a read-only view of the same numbers: today against your usual, sleep, training, weight, food and what you told the assistant. Nothing is entered there; you tell the assistant instead.

Tools:

| Tool | What it does |
|---|---|
| `daily_brief(date)` | One day against your previous 28 days per device, what you did, what you logged, and questions the assistant should ask you |
| `what_now()` | What to do at this moment, from fixed rules: train or not, tonight's bedtime, caffeine cut-off, alcohol, or "carry on" |
| `capabilities()` | What can be answered today and what waits for a sensor or for you to log something |
| `what_happened(from, to)` | Recorded workouts and sleeps, unrecorded elevated-heart-rate episodes, and your notes, in time order |
| `about_me()` | Remembered facts and your usual week |
| `log_note`, `delete_note` | Save or remove something you said: a meal (with estimated kcal and protein), your weight, a strength workout (exercise, kg, sets, reps), drink, caffeine, alcohol, symptom, mood, medication, what an activity was |
| `remember`, `forget` | Lasting facts: goals, injuries, habits |
| `schema()`, `query(sql)` | Everything else, as read-only SQL |

Three database functions turn numbers into behaviour and action, and both the home page and the assistant read them:

- `app.habits(day)`: the behaviour behind 14 days of data (late nights, moving bedtime, lying awake in bed, days without movement, skipped gym slots, short nights, drinking), each with how often, what it cost in your own next-morning numbers, and one change. A cost is stated only when both groups of days have 4 or more members.
- `app.advice(day, at)`: what to do today. A low recovery with a known cause (hard day, late night, short night, logged drink) says "work as normal, fix it tonight"; with no cause it asks you; with nothing wrong it says "carry on".
- `app.capability`: every question the system can answer, the direct or indirect signal behind it, and whether it is live, learning, or waiting for a sensor (intraday heart rate, glucose, calendar).

Advice that fires is queued once per day and rule in `app.notification`. `uv run health.py notify` (run after each sync) sends unsent items as one plain-text POST to `NOTIFY_URL` if you set it, for example an ntfy topic or a chat webhook relay; without it they only show in the app and the assistant.

The numbers come from the database (`app.metric`, `app.baseline(day)`, `app.insights(day)`, `app.episodes(from, to)`); the assistant only words them. A value is flagged high or low at 1.5 standard deviations from your own mean, and only once 7 earlier days exist.

## Operate

```bash
docker compose logs -f worker                                   # sync logs
docker compose up -d --build                                    # update after git pull
docker compose exec db pg_dump -U health health > backup.sql    # back up
docker compose down                                             # stop (data is kept in the "db" volume)
```

## Alternative deployment: Vercel + Neon + GitHub Actions

This setup needs no always-on machine:

- **Database:** Neon. Put `DATABASE_URL` (owner) and `DATABASE_URL_RO` (`health_ro`) in `.env`, and optionally `HEALTH_TZ`. Run `uv run health.py init-db`, then `cd web && npm run db:init`.
- **Web:** deploy `web/` to Vercel with `DATABASE_URL`, `DATABASE_URL_RO`, and `BETTER_AUTH_SECRET`. Leave `WORKER_URL` unset; the Garmin section on the home page is then hidden.
- **Garmin login:** run `uv run health.py garmin-login` locally. The token is saved to the database. Run it again if the token ever expires.
- **Sync:** [`.github/workflows/garmin-sync.yml`](.github/workflows/garmin-sync.yml) runs daily at 15:00 UTC with one secret, `DATABASE_URL`. To backfill, go to Actions → garmin-sync → Run workflow and enter a `since` date.
- **Local stdio MCP:** `claude mcp add -s user health -- uv --directory /path/to/health run health.py mcp`.

## Notes

- Garmin access uses the unofficial [`python-garminconnect`](https://github.com/cyberjunky/python-garminconnect) library. Garmin may change or rate-limit it.
- Single user per installation.
- Not medical advice. The assistant is told to report numbers and sample sizes, not diagnoses.
- Planned: Oura, nutrition.

## License

[MIT](LICENSE)
