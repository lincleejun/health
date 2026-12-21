import { roPool } from "./db";

// One Garmin metric over a day, ISO week or calendar month, plus what was happening (app.episodes).
// Bin size per range: a day shows the raw samples, a week hourly means, a month daily means.
export const RANGES = { day: "raw", week: "1 hour", month: "1 day" } as const;
export type Range = keyof typeof RANGES;
export const METRICS = {
  // Garmin's own stress bands: 0-25 rest, 26-50 low, 51-75 medium, 76-100 high
  stress: { title: "Stress", daily: "stress_data", array: "stressValuesArray", valid: "(e->>1)::numeric >= 0", sample: "3 minutes", high: 51 },
  hr: { title: "Heart rate", daily: "heart_rates", array: "heartRateValues", valid: "e->>1 IS NOT NULL", sample: "2 minutes", high: 100 },
} as const;
export type Metric = keyof typeof METRICS;
const LABEL = { day: "HH24:MI", week: "Dy Mon DD HH24:00", month: "Dy Mon DD" } as const;

export type Point = { t: number; v: number; label: string };
export type Episode = { t0: number; t1: number; start: string; end: string; source: string; kind: "workout" | "sleep" | "unrecorded"; label: string; hr_avg: number | null; hr_max: number | null };

export async function timeline(metric: Metric, range: Range, date?: string) {
  const m = METRICS[metric];
  // Valid samples of the days in [$1, $2). Reads garmin.daily directly: garmin.sample would unpack every day ever synced.
  const samples = `
    SELECT to_timestamp((e->>0)::bigint / 1000.0) AS ts, (e->>1)::numeric AS v
      FROM garmin.daily d, jsonb_array_elements(d.data->'${m.array}') e
     WHERE d.metric = '${m.daily}' AND d.day >= $1::date AND d.day < $2::date
       AND jsonb_typeof(d.data->'${m.array}') = 'array' AND ${m.valid}`;
  const bin = range === "day" ? m.sample : RANGES[range];

  // No date given: the latest day with any data from either device. All dates and times are in the database timezone.
  const { rows: [p] } = await roPool.query(
    `WITH r AS (SELECT date_trunc($1, coalesce($2::date,
                  greatest((SELECT max(day) FROM garmin.day WHERE stress_avg > 0), (SELECT max(day) FROM whoop.day)), current_date))::date AS s)
     SELECT s::text AS start,
            (s + ('1 ' || $1)::interval)::date::text AS "end",
            (s + ('1 ' || $1)::interval)::date - s AS days,
            (s - ('1 ' || $1)::interval)::date::text AS prev,
            extract(epoch FROM s::timestamptz)::int AS t0,
            extract(epoch FROM (s + ('1 ' || $1)::interval)::date::timestamptz)::int AS t1
       FROM r`,
    [range, date ?? null],
  );
  const [points, stats, episodes] = await Promise.all([
    roPool.query(
      `SELECT extract(epoch FROM b)::int AS t, round(avg(v))::int AS v, to_char(b, $4) AS label
         FROM (SELECT date_bin($3::interval, ts, $1::date::timestamptz) AS b, v FROM (${samples}) s) x
        GROUP BY b ORDER BY b`,
      [p.start, p.end, bin, LABEL[range]],
    ),
    roPool.query(
      `SELECT round(avg(v))::int AS avg, max(v)::int AS max,
              round((count(*) * extract(epoch FROM $3::interval) / 3600)::numeric, 1)::float AS hours,
              round(100.0 * count(*) FILTER (WHERE v >= $4) / nullif(count(*), 0))::int AS high_pct
         FROM (${samples}) s`,
      [p.start, p.end, m.sample, m.high],
    ),
    roPool.query(
      `SELECT extract(epoch FROM start_time)::int AS t0, extract(epoch FROM end_time)::int AS t1,
              to_char(start_time, 'Dy Mon DD HH24:MI') AS start, to_char(end_time, 'HH24:MI') AS "end",
              source, kind, label, hr_avg::int AS hr_avg, hr_max::int AS hr_max
         FROM app.episodes($1::date, $2::date)`,
      [p.start, p.end],
    ),
  ]);
  return { ...(p as { start: string; end: string; days: number; prev: string; t0: number; t1: number }),
           binSeconds: range === "day" ? parseInt(m.sample) * 60 : range === "week" ? 3600 : 86400,
           points: points.rows as Point[], episodes: episodes.rows as Episode[],
           stats: stats.rows[0] as { avg: number | null; max: number | null; hours: number; high_pct: number | null } };
}
