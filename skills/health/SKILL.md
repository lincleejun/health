---
name: health
description: Query and analyze the user's own wearable health data (Garmin: heart rate, resting HR, sleep, HRV, stress, body battery, steps, activities/workouts; WHOOP: recovery, HRV, resting HR, strain, sleep, workouts). Use when the user asks about sleep, recovery, exercise, heart rate, stress, trends, or correlations.
---

# Personal health database

Postgres; times are in the database timezone (check with `SHOW timezone`). The read-only connection string is `DATABASE_URL_RO` in the project's `.env`.

## How to query

- With the `health` MCP: call `schema()` to see the tables, then `query(sql)`. Read-only.
- Without MCP (shell): from this project's directory run
  `uv run python -c "import health,psycopg;print(psycopg.connect(health.RO_DSN).execute('<SQL>').fetchall())"`

## Start with these views

| View | Granularity | Contents |
|---|---|---|
| `garmin.day` | Daily | Steps, calories, resting HR, average stress, body battery high/low, sleep duration/stages/score, HRV, training readiness |
| `garmin.halfday` | Daily AM/PM | Heart rate, stress, body battery, steps, respiration |
| `garmin.hourly` | Hourly | Same as above |
| `garmin.sample` | Raw samples | `(ts, metric, value)`, metric ∈ hr / stress / body_battery / steps / respiration |
| `garmin.activities` | Per workout | Type, duration, distance, heart rate, training effect, load |
| `whoop.day` | Daily (one WHOOP cycle) | Recovery score, resting HR, HRV (RMSSD ms), SpO2, skin temp, day strain, calories, main sleep duration/stages/performance |
| `whoop.sleeps` | Per sleep | Every sleep including naps |
| `whoop.workouts` | Per workout | Sport, duration, strain, heart rate, calories, distance |

For fields not in the views, use the raw tables: `garmin.daily(metric, day, data jsonb)`, where metric is
user_summary / sleep_data / heart_rates / stress_data / steps_data / hrv_data / respiration_data /
spo2_data / training_readiness / training_status / max_metrics; and `garmin.activity(id, start_time, data jsonb)`.
Explore the structure with `jsonb_object_keys(data)`.

## How am I doing?

- `app.metric(day, metric, source, value)`: every daily number from every device in one shape. Never mix sources for one metric: WHOOP measures resting HR and HRV during sleep, Garmin across the day.
- `SELECT * FROM app.baseline('2026-12-20')`: that day against the previous 28 days of the same device, per metric: value, usual (mean), days in the baseline, z, flag (high / low / usual / baseline forming). "baseline forming" means fewer than 7 earlier days; do not call such a value unusual.
- `SELECT app.insights('2026-12-20')`: analysis as JSON, each block with its own sample size: sleep (7 nights: average, need, debt, regularity), trend (7-day HRV / resting HR / recovery against the weeks before), training (this ISO week's heart-rate-zone minutes against the 150-minute guideline; strength only counts if logged), weight and food (from notes), running (Garmin VO2max).
- Note data uses fixed keys: meal `{kcal, protein_g}` (estimates), weight `{kg}`, workout `{exercises: [{name, kg, sets, reps}]}`, mood `{score}`, caffeine `{mg}`, alcohol `{drinks}`.
- `app.note(at, kind, text, data)` holds what the owner said (meals, caffeine, alcohol, symptoms, mood, what an activity was); `app.fact(key, value)` holds lasting facts. Use them to explain the numbers. This stdio MCP is read-only; notes are written through the web app's MCP tools.

## Behaviour and what to do

- `SELECT * FROM app.habits('2026-12-20')`: habits over the 14 days before: verdict (bad / watch / good / unknown), how often, measured cost, one change. Lead with these when asked "what am I doing wrong".
- `SELECT * FROM app.advice('2026-12-20')`: today's actions from fixed rules, kind do / keep / ask / watch. Relay them; do not invent advice. "keep" means nothing is wrong.
- `SELECT * FROM app.capability`: what can be answered and what is waiting for a sensor or for something to be logged.

## What was I doing?

`SELECT * FROM app.episodes('2026-11-09', '2026-11-16')` lists what happened between two dates (end exclusive): workouts and sleeps the devices recorded, plus stretches of elevated Garmin heart rate (100+ bpm for about 8 minutes or more) that no device recorded. Unrecorded ones are named from `app.routine` (the owner's usual week: label, ISO weekdays, time range) when the time fits, e.g. "gym (from your routine)"; that name is a guess from the schedule, not a measurement. A third argument changes the 100 bpm threshold.


- WHOOP raw records are in `whoop.record(kind, id, start_time, data jsonb)`, kind ∈ cycle / recovery / sleep / workout. The WHOOP API has no intraday heart rate, only per-day, per-sleep and per-workout aggregates.
- Comparing devices: join `whoop.day` and `garmin.day` on `day`, and only use days where both have a value (check the overlap first; the devices are often not worn at the same time). The numbers are defined differently and do not have to match: WHOOP resting HR and HRV are measured during sleep (HRV as RMSSD), Garmin resting HR is a whole-day value. The cleanest check is the same workout on both: `whoop.workouts` vs `garmin.activities` with overlapping times, comparing `hr_avg` / `hr_max`.

- Sleep is attributed to the wake-up day (`garmin.day.day` = the date you got up).
- Today's data is incomplete (synced on a schedule, not real-time); exclude today when looking at trends.
- When analyzing, give the numbers and the number of days in the sample; don't make medical diagnoses.
