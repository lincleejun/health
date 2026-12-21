import { roPool } from "./db";

// One day's picture, shared by the dashboard and the daily_brief MCP tool so both show the same numbers.
// Everything is computed in the database (app.baseline, app.insights, app.episodes); nothing is derived here.
export const rows = async (sql: string, params: unknown[] = []) => (await roPool.query(sql, params)).rows;
export const NOTES = `SELECT id::int AS id, to_char(at, 'Dy YYYY-MM-DD HH24:MI') AS at, kind, text, data FROM app.note`;

export type Advice = { rule: string; kind: "do" | "keep" | "ask" | "watch"; topic: string; headline: string; action: string; why: string };
export type Habit = { habit: string; verdict: "bad" | "watch" | "good" | "unknown"; title: string; how_often: string; cost: string; change: string };
export type Metric = { metric: string; source: string; value: number; usual: number | null; days: number; z: number | null; flag: string };

// The brief is assembled from database functions; the assistant words it but computes nothing.
export async function brief(date?: string) {
  const [{ d }] = await rows(`SELECT coalesce($1::date, (SELECT max(day) FROM app.metric))::text AS d`, [date ?? null]);
  if (!d) return null; // no device has synced anything yet
  const [metrics, sleep, episodes, notes, facts, insights, history, advice, habits] = await Promise.all([
    rows(`SELECT metric, source, value::float AS value, usual::float AS usual, days, z::float AS z, flag FROM app.baseline($1::date)`, [d]),
    rows(`SELECT to_char(sleep_start, 'HH24:MI') AS asleep, to_char(sleep_end, 'HH24:MI') AS awake, sleep_h::float AS hours, in_bed_h::float AS in_bed_hours, disturbances FROM whoop.day WHERE day = $1::date`, [d]),
    rows(`SELECT to_char(start_time, 'Dy MM-DD HH24:MI') AS start, to_char(end_time, 'HH24:MI') AS "end", source, kind, label, hr_avg::int AS hr_avg, hr_max::int AS hr_max
            FROM app.episodes($1::date - 1, $1::date + 1) WHERE kind <> 'sleep'`, [d]),
    rows(`${NOTES} WHERE at >= ($1::date - 1)::timestamptz AND at < ($1::date + 1)::timestamptz ORDER BY at`, [d]),
    rows(`SELECT key, value FROM app.fact ORDER BY key`),
    rows(`SELECT app.insights($1::date) AS i`, [d]),
    // the last 14 days of the headline WHOOP numbers, for the dashboard's small charts
    rows(`SELECT day::text AS day, metric, value::float AS value FROM app.metric
           WHERE source = 'whoop' AND metric IN ('recovery', 'hrv', 'resting_hr', 'sleep_h', 'strain') AND day > $1::date - 14 AND day <= $1::date ORDER BY day`, [d]),
    // what to do (fixed rules, evaluated for this moment) and the behaviour behind the numbers
    rows(`SELECT rule, kind, topic, headline, action, why FROM app.advice($1::date)`, [d]),
    rows(`SELECT habit, verdict, title, how_often, cost, change FROM app.habits($1::date)`, [d]),
  ]);
  const unusual = (metrics as Metric[]).filter((m) => m.flag === "high" || m.flag === "low");
  const ask: string[] = [];
  for (const e of episodes) if (e.kind === "unrecorded") ask.push(`What were you doing ${e.start}–${e.end}? Heart rate averaged ${e.hr_avg} (${e.label}).`);
  if (!notes.some((n) => n.kind === "meal")) ask.push("No meals logged for yesterday or today: what did you eat, and roughly when?");
  if (!insights[0].i.weight) ask.push("No weight on record: what do you weigh, and do you have a target?");
  if (!facts.length) ask.push("Nothing is remembered about you yet: what are you working toward (weight, strength, running, sleep)?");
  if (unusual.length && !notes.length) ask.push(`${unusual.map((m) => `${m.metric.replace(/_h$/, " hours").replaceAll("_", " ")} is ${m.flag}`).join(", ")}: anything different yesterday (late night, alcohol, illness, stress, hard training)?`);
  return { advice: advice as Advice[], habits: habits as Habit[], day: d, timezone: (await rows("SHOW timezone"))[0].TimeZone, unusual, metrics: metrics as Metric[], sleep: sleep[0] ?? null, insights: insights[0].i, episodes_yesterday_and_today: episodes, notes, facts, ask_the_user: ask, history };
}

