import { roPool } from "./db";

// Garmin stress (0-100, derived from heart-rate variability) over one day, ISO week or calendar month.
// Bin size per range: a day shows the raw 3-minute samples, a week hourly means, a month daily means.
export const RANGES = { day: "3 minutes", week: "1 hour", month: "1 day" } as const;
export type Range = keyof typeof RANGES;
const LABEL = { day: "HH24:MI", week: "Dy Mon DD HH24:00", month: "Dy Mon DD" } as const;

// Valid samples of the days in [$1, $2). Reads garmin.daily directly: garmin.sample would unpack every day ever synced.
const SAMPLES = `
  SELECT to_timestamp((e->>0)::bigint / 1000.0) AS ts, (e->>1)::numeric AS v
    FROM garmin.daily d, jsonb_array_elements(d.data->'stressValuesArray') e
   WHERE d.metric = 'stress_data' AND d.day >= $1::date AND d.day < $2::date
     AND jsonb_typeof(d.data->'stressValuesArray') = 'array' AND (e->>1)::numeric >= 0`;

export type Point = { t: number; v: number; label: string };

export async function stressSeries(range: Range, date?: string) {
  // No date given: the latest day that has stress data. All dates and times are in the database timezone.
  const { rows: [p] } = await roPool.query(
    `WITH r AS (SELECT date_trunc($1, coalesce($2::date, (SELECT max(day) FROM garmin.day WHERE stress_avg > 0), current_date))::date AS s)
     SELECT s::text AS start,
            (s + ('1 ' || $1)::interval)::date::text AS "end",
            (s + ('1 ' || $1)::interval)::date - s AS days,
            (s - ('1 ' || $1)::interval)::date::text AS prev,
            extract(epoch FROM s::timestamptz)::int AS t0,
            extract(epoch FROM (s + ('1 ' || $1)::interval)::date::timestamptz)::int AS t1
       FROM r`,
    [range, date ?? null],
  );
  const [points, stats] = await Promise.all([
    roPool.query(
      `SELECT extract(epoch FROM b)::int AS t, round(avg(v))::int AS v, to_char(b, $4) AS label
         FROM (SELECT date_bin($3::interval, ts, $1::date::timestamptz) AS b, v FROM (${SAMPLES}) s) x
        GROUP BY b ORDER BY b`,
      [p.start, p.end, RANGES[range], LABEL[range]],
    ),
    roPool.query(
      // Garmin's own bands: 0-25 rest, 26-50 low, 51-75 medium, 76-100 high. One sample = 3 minutes.
      `SELECT round(avg(v))::int AS avg, max(v)::int AS max, round(count(*) * 3 / 60.0, 1)::float AS hours,
              round(100.0 * count(*) FILTER (WHERE v >= 51) / nullif(count(*), 0))::int AS elevated_pct
         FROM (${SAMPLES}) s`,
      [p.start, p.end],
    ),
  ]);
  return { ...(p as { start: string; end: string; days: number; prev: string; t0: number; t1: number }),
           points: points.rows as Point[],
           stats: stats.rows[0] as { avg: number | null; max: number | null; hours: number; elevated_pct: number | null } };
}
