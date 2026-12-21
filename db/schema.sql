-- Idempotent: uv run health.py init-db
-- Principle: store raw JSON as-is (data jsonb) and project analysis columns in views, so new API fields need no migration.

CREATE SCHEMA IF NOT EXISTS garmin;

-- Garmin login token (incl. refresh token). Lives in public because the read-only role health_ro has no access to public
CREATE TABLE IF NOT EXISTS public.garmin_token (
  id         int         PRIMARY KEY DEFAULT 1 CHECK (id = 1),
  data       text        NOT NULL,
  updated_at timestamptz NOT NULL DEFAULT now()
);

-- One raw response per metric per day; metric = garminconnect method name without the get_ prefix
CREATE TABLE IF NOT EXISTS garmin.daily (
  metric     text        NOT NULL,
  day        date        NOT NULL,
  data       jsonb       NOT NULL,
  fetched_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (metric, day)
);

CREATE TABLE IF NOT EXISTS garmin.activity (
  id         bigint      PRIMARY KEY,
  start_time timestamptz,
  data       jsonb       NOT NULL,
  fetched_at timestamptz NOT NULL DEFAULT now()
);

-- Intraday samples normalized to (ts, metric, value). Garmin uses -1/-2 for unmeasured stress; filter those out.
CREATE OR REPLACE VIEW garmin.sample AS
SELECT to_timestamp((v->>0)::bigint / 1000.0) AS ts, 'hr' AS metric, (v->>1)::numeric AS value
  FROM garmin.daily d, jsonb_array_elements(d.data->'heartRateValues') v
 WHERE d.metric = 'heart_rates' AND jsonb_typeof(d.data->'heartRateValues') = 'array' AND v->>1 IS NOT NULL
UNION ALL
SELECT to_timestamp((v->>0)::bigint / 1000.0), 'stress', (v->>1)::numeric
  FROM garmin.daily d, jsonb_array_elements(d.data->'stressValuesArray') v
 WHERE d.metric = 'stress_data' AND jsonb_typeof(d.data->'stressValuesArray') = 'array' AND (v->>1)::numeric >= 0
UNION ALL
SELECT to_timestamp((v->>0)::bigint / 1000.0), 'body_battery', (v->>2)::numeric
  FROM garmin.daily d, jsonb_array_elements(d.data->'bodyBatteryValuesArray') v
 WHERE d.metric = 'stress_data' AND jsonb_typeof(d.data->'bodyBatteryValuesArray') = 'array' AND v->>2 IS NOT NULL
UNION ALL
SELECT (e->>'startGMT')::timestamp AT TIME ZONE 'UTC', 'steps', (e->>'steps')::numeric
  FROM garmin.daily d, jsonb_array_elements(d.data) e
 WHERE d.metric = 'steps_data' AND jsonb_typeof(d.data) = 'array'
UNION ALL
SELECT to_timestamp((v->>0)::bigint / 1000.0), 'respiration', (v->>1)::numeric
  FROM garmin.daily d, jsonb_array_elements(d.data->'respirationValuesArray') v
 WHERE d.metric = 'respiration_data' AND jsonb_typeof(d.data->'respirationValuesArray') = 'array' AND (v->>1)::numeric > 0;
COMMENT ON VIEW garmin.sample IS 'Raw intraday samples: hr (~2 min) / stress (3 min) / body_battery / steps (15 min) / respiration. ts is timestamptz.';

CREATE OR REPLACE VIEW garmin.hourly AS
SELECT date_trunc('hour', ts) AS hour,
       round(avg(value) FILTER (WHERE metric = 'hr'))           AS hr_avg,
       min(value)       FILTER (WHERE metric = 'hr')            AS hr_min,
       max(value)       FILTER (WHERE metric = 'hr')            AS hr_max,
       round(avg(value) FILTER (WHERE metric = 'stress'))       AS stress_avg,
       min(value)       FILTER (WHERE metric = 'body_battery')  AS body_battery_min,
       max(value)       FILTER (WHERE metric = 'body_battery')  AS body_battery_max,
       sum(value)       FILTER (WHERE metric = 'steps')         AS steps,
       round(avg(value) FILTER (WHERE metric = 'respiration'), 1) AS respiration_avg
  FROM garmin.sample GROUP BY 1;
COMMENT ON VIEW garmin.hourly IS 'Hourly aggregates (database timezone).';

CREATE OR REPLACE VIEW garmin.halfday AS
SELECT ts::date AS day,
       CASE WHEN extract(hour FROM ts) < 12 THEN 'AM' ELSE 'PM' END AS half,
       round(avg(value) FILTER (WHERE metric = 'hr'))           AS hr_avg,
       min(value)       FILTER (WHERE metric = 'hr')            AS hr_min,
       max(value)       FILTER (WHERE metric = 'hr')            AS hr_max,
       round(avg(value) FILTER (WHERE metric = 'stress'))       AS stress_avg,
       min(value)       FILTER (WHERE metric = 'body_battery')  AS body_battery_min,
       max(value)       FILTER (WHERE metric = 'body_battery')  AS body_battery_max,
       sum(value)       FILTER (WHERE metric = 'steps')         AS steps,
       round(avg(value) FILTER (WHERE metric = 'respiration'), 1) AS respiration_avg
  FROM garmin.sample GROUP BY 1, 2;
COMMENT ON VIEW garmin.halfday IS 'Aggregates by morning (AM, 00-12h) / afternoon (PM, 12-24h), database timezone.';

CREATE OR REPLACE VIEW garmin.day AS
SELECT s.day,
       (s.data->>'totalSteps')::int                 AS steps,
       (s.data->>'totalDistanceMeters')::numeric    AS distance_m,
       (s.data->>'activeKilocalories')::numeric     AS active_kcal,
       (s.data->>'totalKilocalories')::numeric      AS total_kcal,
       (s.data->>'restingHeartRate')::int           AS resting_hr,
       (s.data->>'minHeartRate')::int               AS min_hr,
       (s.data->>'maxHeartRate')::int               AS max_hr,
       (s.data->>'averageStressLevel')::int         AS stress_avg,
       (s.data->>'bodyBatteryHighestValue')::int    AS body_battery_max,
       (s.data->>'bodyBatteryLowestValue')::int     AS body_battery_min,
       (s.data->>'moderateIntensityMinutes')::int   AS moderate_min,
       (s.data->>'vigorousIntensityMinutes')::int   AS vigorous_min,
       (s.data->>'floorsAscended')::numeric         AS floors,
       (s.data->>'averageSpo2')::numeric            AS spo2_avg,
       (sl.data->'dailySleepDTO'->>'sleepTimeSeconds')::int / 3600.0  AS sleep_h,
       (sl.data->'dailySleepDTO'->>'deepSleepSeconds')::int / 3600.0  AS deep_h,
       (sl.data->'dailySleepDTO'->>'remSleepSeconds')::int / 3600.0   AS rem_h,
       (sl.data->'dailySleepDTO'->>'awakeSleepSeconds')::int / 3600.0 AS awake_h,
       (sl.data->'dailySleepDTO'->'sleepScores'->'overall'->>'value')::int AS sleep_score,
       (h.data->'hrvSummary'->>'lastNightAvg')::int AS hrv_last_night,
       (h.data->'hrvSummary'->>'weeklyAvg')::int    AS hrv_weekly,
       h.data->'hrvSummary'->>'status'              AS hrv_status,
       (r.data->0->>'score')::int                   AS training_readiness
  FROM garmin.daily s
  LEFT JOIN garmin.daily sl ON sl.metric = 'sleep_data'         AND sl.day = s.day
  LEFT JOIN garmin.daily h  ON h.metric  = 'hrv_data'           AND h.day  = s.day
  LEFT JOIN garmin.daily r  ON r.metric  = 'training_readiness' AND r.day  = s.day
 WHERE s.metric = 'user_summary';
COMMENT ON VIEW garmin.day IS 'Daily summary: activity, resting HR, stress, body battery, sleep (attributed to the wake-up day), HRV, training readiness.';

CREATE OR REPLACE VIEW garmin.activities AS
SELECT id, start_time,
       data->>'activityName'                  AS name,
       data->'activityType'->>'typeKey'       AS type,
       (data->>'duration')::numeric / 60      AS duration_min,
       (data->>'distance')::numeric / 1000    AS distance_km,
       (data->>'averageHR')::numeric          AS hr_avg,
       (data->>'maxHR')::numeric              AS hr_max,
       (data->>'calories')::numeric           AS kcal,
       (data->>'aerobicTrainingEffect')::numeric AS aerobic_te,
       (data->>'activityTrainingLoad')::numeric  AS training_load
  FROM garmin.activity;
COMMENT ON VIEW garmin.activities IS 'Workouts (running, cycling, strength, etc.).';


-- ---- WHOOP ----
CREATE SCHEMA IF NOT EXISTS whoop;

-- OAuth client id/secret plus the rotating access/refresh token. In public: the read-only role cannot see it
CREATE TABLE IF NOT EXISTS public.whoop_token (
  id         int         PRIMARY KEY DEFAULT 1 CHECK (id = 1),
  data       jsonb       NOT NULL,
  updated_at timestamptz NOT NULL DEFAULT now()
);

-- One raw API record per row. kind = cycle / recovery / sleep / workout; a recovery's id is its cycle id
CREATE TABLE IF NOT EXISTS whoop.record (
  kind       text        NOT NULL,
  id         text        NOT NULL,
  start_time timestamptz,
  data       jsonb       NOT NULL,
  fetched_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (kind, id)
);

-- One row per WHOOP cycle (sleep onset to next sleep onset). day = wake-up date in the database timezone, so it
-- joins to garmin.day. A cycle whose sleep is missing has no wake-up time: its start + 12h lands on the same date.
CREATE OR REPLACE VIEW whoop.day AS
SELECT coalesce((s.data->>'end')::timestamptz, c.start_time + interval '12 hours')::date AS day,
       (r.data->'score'->>'recovery_score')::numeric        AS recovery_score,
       (r.data->'score'->>'resting_heart_rate')::numeric    AS resting_hr,
       round((r.data->'score'->>'hrv_rmssd_milli')::numeric, 1) AS hrv_rmssd,
       round((r.data->'score'->>'spo2_percentage')::numeric, 1) AS spo2,
       (r.data->'score'->>'skin_temp_celsius')::numeric     AS skin_temp_c,
       (r.data->'score'->>'user_calibrating')::boolean      AS calibrating,
       round((c.data->'score'->>'strain')::numeric, 1)      AS strain,
       round((c.data->'score'->>'kilojoule')::numeric / 4.184) AS total_kcal,
       (c.data->'score'->>'average_heart_rate')::numeric    AS hr_avg,
       (c.data->'score'->>'max_heart_rate')::numeric        AS hr_max,
       (s.data->>'start')::timestamptz                      AS sleep_start,
       (s.data->>'end')::timestamptz                        AS sleep_end,
       round(((st->>'total_light_sleep_time_milli')::numeric + (st->>'total_slow_wave_sleep_time_milli')::numeric
              + (st->>'total_rem_sleep_time_milli')::numeric) / 3600000, 2) AS sleep_h,
       round((st->>'total_slow_wave_sleep_time_milli')::numeric / 3600000, 2) AS deep_h,
       round((st->>'total_rem_sleep_time_milli')::numeric / 3600000, 2)       AS rem_h,
       round((st->>'total_awake_time_milli')::numeric / 3600000, 2)           AS awake_h,
       round((st->>'total_in_bed_time_milli')::numeric / 3600000, 2)          AS in_bed_h,
       (st->>'disturbance_count')::int                      AS disturbances,
       (s.data->'score'->>'sleep_performance_percentage')::numeric AS sleep_performance,
       round((s.data->'score'->>'sleep_efficiency_percentage')::numeric, 1) AS sleep_efficiency,
       (s.data->'score'->>'sleep_consistency_percentage')::numeric AS sleep_consistency,
       round((s.data->'score'->>'respiratory_rate')::numeric, 1) AS respiratory_rate,
       c.id AS cycle_id
  FROM whoop.record c
  LEFT JOIN whoop.record r ON r.kind = 'recovery' AND r.id = c.id
  LEFT JOIN whoop.record s ON s.kind = 'sleep'    AND s.id = r.data->>'sleep_id'
  LEFT JOIN LATERAL (SELECT s.data->'score'->'stage_summary' AS st) x ON true
 WHERE c.kind = 'cycle';
COMMENT ON VIEW whoop.day IS 'WHOOP daily summary, one row per cycle: recovery score, resting HR, HRV (RMSSD ms), SpO2, skin temp, day strain, main sleep. day = wake-up date, joins to garmin.day.';

CREATE OR REPLACE VIEW whoop.sleeps AS
SELECT id, (data->>'start')::timestamptz AS start_time, (data->>'end')::timestamptz AS end_time,
       (data->>'nap')::boolean AS nap,
       round(((data->'score'->'stage_summary'->>'total_in_bed_time_milli')::numeric
              - (data->'score'->'stage_summary'->>'total_awake_time_milli')::numeric) / 3600000, 2) AS sleep_h,
       (data->'score'->>'sleep_performance_percentage')::numeric AS sleep_performance,
       data->>'score_state' AS score_state
  FROM whoop.record WHERE kind = 'sleep';
COMMENT ON VIEW whoop.sleeps IS 'Every WHOOP sleep including naps (whoop.day only has the main sleep).';

CREATE OR REPLACE VIEW whoop.workouts AS
SELECT id, start_time,
       data->>'sport_name' AS sport,
       round(extract(epoch FROM (data->>'end')::timestamptz - start_time) / 60, 1) AS duration_min,
       round((data->'score'->>'strain')::numeric, 1)          AS strain,
       (data->'score'->>'average_heart_rate')::numeric        AS hr_avg,
       (data->'score'->>'max_heart_rate')::numeric            AS hr_max,
       round((data->'score'->>'kilojoule')::numeric / 4.184)  AS kcal,
       round((data->'score'->>'distance_meter')::numeric / 1000, 2) AS distance_km,
       (data->'score'->>'percent_recorded')::numeric          AS percent_recorded
  FROM whoop.record WHERE kind = 'workout';
COMMENT ON VIEW whoop.workouts IS 'WHOOP workouts. Compare hr_avg/hr_max with the garmin.activities row that overlaps in time.';


-- ---- What was I doing? ----
CREATE SCHEMA IF NOT EXISTS app;

-- The owner's usual week, used only to name an elevated-heart-rate episode no device recorded as a workout
-- (e.g. a gym session). dow: ISO weekdays, 1 = Monday .. 7 = Sunday. Times are in the database timezone.
CREATE TABLE IF NOT EXISTS app.routine (
  label      text  NOT NULL,
  dow        int[] NOT NULL,
  start_time time  NOT NULL,
  end_time   time  NOT NULL,
  PRIMARY KEY (label, start_time)
);
COMMENT ON TABLE app.routine IS 'The owner''s usual week (label, ISO weekdays, time range). Names unrecorded episodes in app.episodes.';

-- Everything known about what happened in [from_day, to_day): workouts and sleeps the devices recorded, plus
-- episodes detected from Garmin heart rate that no device recorded.
-- ponytail: detection is a fixed threshold (min_hr, default 100 bpm; samples within 15 min merge; at least ~8 min).
-- Make it relative to resting HR if 100 is wrong for you; it cannot tell a brisk walk from lifting.
CREATE OR REPLACE FUNCTION app.episodes(from_day date, to_day date, min_hr int DEFAULT 100)
RETURNS TABLE (start_time timestamptz, end_time timestamptz, source text, kind text, label text, hr_avg numeric, hr_max numeric)
LANGUAGE sql STABLE AS $$
  WITH recorded AS (
    SELECT a.start_time, a.start_time + (a.data->>'duration')::numeric * interval '1 second' AS end_time,
           'garmin' AS source, 'workout' AS kind, replace(a.data->'activityType'->>'typeKey', '_', ' ') AS label,
           round((a.data->>'averageHR')::numeric) AS hr_avg, (a.data->>'maxHR')::numeric AS hr_max
      FROM garmin.activity a
     WHERE a.start_time >= from_day::timestamptz AND a.start_time < to_day::timestamptz
    UNION ALL
    SELECT w.start_time, (w.data->>'end')::timestamptz, 'whoop',
           CASE w.kind WHEN 'sleep' THEN 'sleep' ELSE 'workout' END,
           CASE WHEN w.kind = 'workout' THEN w.data->>'sport_name' WHEN (w.data->>'nap')::boolean THEN 'nap' ELSE 'sleep' END,
           (w.data->'score'->>'average_heart_rate')::numeric, (w.data->'score'->>'max_heart_rate')::numeric
      FROM whoop.record w
     WHERE w.kind IN ('workout', 'sleep') AND (w.data->>'end')::timestamptz > from_day::timestamptz AND w.start_time < to_day::timestamptz
  ), hr AS (
    SELECT to_timestamp((e->>0)::bigint / 1000.0) AS ts, (e->>1)::numeric AS v
      FROM garmin.daily d, jsonb_array_elements(d.data->'heartRateValues') e
     WHERE d.metric = 'heart_rates' AND d.day >= from_day AND d.day < to_day
       AND jsonb_typeof(d.data->'heartRateValues') = 'array' AND e->>1 IS NOT NULL
  ), high AS (
    SELECT ts, CASE WHEN ts - lag(ts) OVER (ORDER BY ts) <= interval '15 minutes' THEN 0 ELSE 1 END AS brk
      FROM hr WHERE v >= min_hr
  ), grouped AS (
    SELECT ts, sum(brk) OVER (ORDER BY ts) AS grp FROM high
  ), detected AS (
    SELECT min(ts) AS s, max(ts) AS e FROM grouped GROUP BY grp HAVING count(*) >= 4
  )
  SELECT * FROM recorded
  UNION ALL
  SELECT d.s, d.e, 'detected', 'unrecorded',
         coalesce((SELECT r.label FROM app.routine r
                    WHERE extract(isodow FROM d.s)::int = ANY (r.dow)
                      AND (d.s + (d.e - d.s) / 2)::time BETWEEN r.start_time AND r.end_time
                    ORDER BY r.end_time - r.start_time LIMIT 1) || ' (from your routine)', 'elevated heart rate'),
         (SELECT round(avg(v)) FROM hr WHERE ts BETWEEN d.s AND d.e), (SELECT max(v) FROM hr WHERE ts BETWEEN d.s AND d.e)
    FROM detected d
   WHERE NOT EXISTS (SELECT 1 FROM recorded r WHERE r.kind = 'workout' AND r.start_time < d.e AND r.end_time > d.s)
   ORDER BY 1
$$;
COMMENT ON FUNCTION app.episodes IS 'What happened between two dates: recorded workouts and sleeps (Garmin, WHOOP) plus elevated-heart-rate episodes no device recorded, named from app.routine when they fit it. SELECT * FROM app.episodes(''2026-11-09'', ''2026-11-16'').';


-- ---- What the owner tells the assistant ----
-- Written only by the web app's fixed log/remember tools (owner connection); health_ro can read, never write.
CREATE TABLE IF NOT EXISTS app.note (
  id         bigint      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  at         timestamptz NOT NULL DEFAULT now(),   -- when it happened, not when it was logged
  kind       text        NOT NULL,                  -- meal / drink / caffeine / alcohol / weight / workout / symptom / mood / activity / medication / note
  text       text        NOT NULL,
  data       jsonb,                                 -- fixed keys so it can be computed on: meal {kcal, protein_g}, weight {kg},
                                                    -- workout {exercises: [{name, kg, sets, reps}]}, mood {score 1-5}, caffeine {mg}, alcohol {drinks}
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS note_at ON app.note (at);
COMMENT ON TABLE app.note IS 'Things the owner said: meals, drinks, caffeine, alcohol, symptoms, mood, what an activity was. at = when it happened.';

CREATE TABLE IF NOT EXISTS app.fact (
  key        text        PRIMARY KEY,
  value      text        NOT NULL,
  updated_at timestamptz NOT NULL DEFAULT now()
);
COMMENT ON TABLE app.fact IS 'Long-lived facts about the owner: goals, injuries, habits, which wrist the band is on.';

-- ---- One vocabulary across devices ----
-- Every daily number as (day, metric, source, value). Sources are kept apart on purpose: WHOOP measures resting HR
-- and HRV during sleep, Garmin over the whole day, so the same metric from two devices is not one series.
CREATE OR REPLACE VIEW app.metric AS
SELECT w.day, m.metric, 'whoop' AS source, m.value
  FROM whoop.day w, LATERAL (VALUES
    ('recovery', w.recovery_score), ('resting_hr', w.resting_hr), ('hrv', w.hrv_rmssd), ('sleep_h', w.sleep_h),
    ('deep_h', w.deep_h), ('rem_h', w.rem_h), ('awake_h', w.awake_h), ('sleep_efficiency', w.sleep_efficiency),
    ('respiratory_rate', w.respiratory_rate), ('skin_temp_c', w.skin_temp_c), ('spo2', w.spo2), ('strain', w.strain),
    -- hours after noon, so 00:30 is 12.5 and bedtimes either side of midnight stay in order
    ('bedtime', round((extract(epoch FROM w.sleep_start - (date_trunc('day', w.sleep_start - interval '12 hours') + interval '12 hours')) / 3600)::numeric, 2))
  ) AS m(metric, value)
 WHERE m.value IS NOT NULL
UNION ALL
SELECT g.day, m.metric, 'garmin', m.value
  FROM garmin.day g, LATERAL (VALUES
    ('resting_hr', g.resting_hr::numeric), ('hrv', g.hrv_last_night::numeric), ('sleep_h', round(g.sleep_h::numeric, 2)),
    ('steps', nullif(g.steps, 0)::numeric), ('stress', g.stress_avg::numeric), ('body_battery_max', g.body_battery_max::numeric)
  ) AS m(metric, value)
 WHERE m.value IS NOT NULL;
COMMENT ON VIEW app.metric IS 'All daily numbers from all devices as (day, metric, source, value). Never mix sources for one metric: the devices define them differently. bedtime = hours after noon.';

-- A day against the owner's own recent normal: each metric with the mean of the same source over the previous
-- 28 days (the day itself excluded). z = how many standard deviations away; null until 7 earlier days exist.
CREATE OR REPLACE FUNCTION app.baseline(for_day date)
RETURNS TABLE (metric text, source text, value numeric, usual numeric, days int, z numeric, flag text)
LANGUAGE sql STABLE AS $$
  SELECT t.metric, t.source, t.value, round(b.mean, 1), b.n::int,
         CASE WHEN b.n >= 7 AND b.sd > 0 THEN round((t.value - b.mean) / b.sd, 1) END,
         CASE WHEN b.n < 7 THEN 'baseline forming'
              WHEN b.sd > 0 AND (t.value - b.mean) / b.sd >= 1.5 THEN 'high'
              WHEN b.sd > 0 AND (t.value - b.mean) / b.sd <= -1.5 THEN 'low'
              ELSE 'usual' END
    FROM app.metric t
    CROSS JOIN LATERAL (
      SELECT avg(p.value) AS mean, stddev_samp(p.value) AS sd, count(*) AS n
        FROM app.metric p
       WHERE p.metric = t.metric AND p.source = t.source AND p.day < for_day AND p.day >= for_day - 28
    ) b
   WHERE t.day = for_day
   ORDER BY t.source, t.metric
$$;
COMMENT ON FUNCTION app.baseline IS 'One day compared with the owner''s previous 28 days, per metric and device: value, usual (mean), days in the baseline, z-score, flag (high / low / usual / baseline forming). SELECT * FROM app.baseline(''2026-12-20'').';


-- ---- Analysis ----
-- Everything the dashboard and the assistant show beyond single-day values, computed here so both show the same
-- numbers. Each block carries its own sample size; a block with no input is null or has zero counts.
CREATE OR REPLACE FUNCTION app.insights(for_day date)
RETURNS jsonb LANGUAGE sql STABLE AS $$
  WITH nights AS (  -- main sleeps of the 7 days ending on for_day, with WHOOP's own estimate of sleep need
    SELECT d.day, d.sleep_h, d.sleep_start, d.sleep_end,
           (s.data->'score'->'sleep_needed'->>'baseline_milli')::numeric / 3600000 AS need_h
      FROM whoop.day d
      JOIN whoop.record r ON r.kind = 'recovery' AND r.id = d.cycle_id
      JOIN whoop.record s ON s.kind = 'sleep' AND s.id = r.data->>'sleep_id'
     WHERE d.day > for_day - 7 AND d.day <= for_day AND d.sleep_h IS NOT NULL
  ), clock AS (  -- minutes after noon, so times either side of midnight average correctly
    SELECT extract(epoch FROM sleep_start - (date_trunc('day', sleep_start - interval '12 hours') + interval '12 hours')) / 60 AS bed,
           extract(epoch FROM sleep_end   - (date_trunc('day', sleep_end   - interval '12 hours') + interval '12 hours')) / 60 AS wake
      FROM nights
  ), wk AS (SELECT date_trunc('week', for_day)::date AS mon
  ), workouts AS (  -- WHOOP workouts of the ISO week holding for_day and of the week before
    SELECT (w.start_time::date >= wk.mon) AS this_week,
           extract(epoch FROM (w.data->>'end')::timestamptz - w.start_time) / 60 AS minutes,
           ((w.data->'score'->'zone_durations'->>'zone_two_milli')::numeric + (w.data->'score'->'zone_durations'->>'zone_three_milli')::numeric) / 60000 AS moderate,
           ((w.data->'score'->'zone_durations'->>'zone_four_milli')::numeric + (w.data->'score'->'zone_durations'->>'zone_five_milli')::numeric) / 60000 AS vigorous
      FROM whoop.record w, wk
     WHERE w.kind = 'workout' AND w.start_time >= (wk.mon - 7)::timestamptz AND w.start_time < (wk.mon + 7)::timestamptz
  ), trend AS (  -- 7-day mean against the 28 days before it, per metric, WHOOP only
    SELECT m.metric,
           round(avg(m.value) FILTER (WHERE m.day > for_day - 7), 1) AS last7, count(*) FILTER (WHERE m.day > for_day - 7) AS n7,
           round(avg(m.value) FILTER (WHERE m.day <= for_day - 7), 1) AS before, count(*) FILTER (WHERE m.day <= for_day - 7) AS n_before,
           round(stddev_samp(m.value) FILTER (WHERE m.day <= for_day - 7), 1) AS before_sd
      FROM app.metric m
     WHERE m.source = 'whoop' AND m.metric IN ('hrv', 'resting_hr', 'recovery') AND m.day <= for_day AND m.day > for_day - 35
     GROUP BY m.metric
  ), weights AS (
    SELECT at, (data->>'kg')::numeric AS kg FROM app.note WHERE kind = 'weight' AND data->>'kg' IS NOT NULL AND at < (for_day + 1)::timestamptz
  ), meals AS (
    SELECT at::date AS day, count(*) AS meals, sum((data->>'kcal')::numeric) AS kcal, sum((data->>'protein_g')::numeric) AS protein_g,
           count(*) FILTER (WHERE data->>'kcal' IS NULL) AS meals_without_kcal
      FROM app.note WHERE kind = 'meal' AND at >= (for_day - 6)::timestamptz AND at < (for_day + 1)::timestamptz GROUP BY 1
  ), vo2 AS (
    SELECT day, (data->0->'generic'->>'vo2MaxPreciseValue')::numeric AS v FROM garmin.daily
     WHERE metric = 'max_metrics' AND data->0->'generic'->>'vo2MaxPreciseValue' IS NOT NULL AND day <= for_day
  )
  SELECT jsonb_build_object(
    'sleep', (SELECT jsonb_build_object(
        'nights', count(*),
        'avg_hours', round(avg(sleep_h), 2),
        'need_hours', round(avg(need_h), 2),
        -- net shortfall against WHOOP's baseline need over those nights, never below zero
        'debt_hours', round(greatest(sum(need_h - sleep_h), 0), 1),
        'avg_bedtime', (SELECT to_char(time '12:00' + avg(bed) * interval '1 minute', 'HH24:MI') FROM clock),
        'avg_wake', (SELECT to_char(time '12:00' + avg(wake) * interval '1 minute', 'HH24:MI') FROM clock),
        -- regularity: how many minutes bedtime and wake time typically move from night to night
        'bedtime_spread_min', (SELECT round(stddev_samp(bed)) FROM clock),
        'wake_spread_min', (SELECT round(stddev_samp(wake)) FROM clock)) FROM nights),
    'trend', (SELECT jsonb_object_agg(metric, jsonb_build_object('last7', last7, 'days', n7, 'before', before, 'days_before', n_before,
        -- only called a shift when both windows are filled and the 7-day mean left the earlier spread
        'shift', CASE WHEN n7 < 5 OR n_before < 7 OR before_sd IS NULL THEN 'not enough days'
                      WHEN last7 > before + before_sd THEN 'up' WHEN last7 < before - before_sd THEN 'down' ELSE 'steady' END)) FROM trend),
    'training', (SELECT jsonb_build_object(
        'week_start', (SELECT mon FROM wk),
        'sessions', count(*) FILTER (WHERE this_week), 'minutes', round(coalesce(sum(minutes) FILTER (WHERE this_week), 0)),
        -- WHOOP zones 2-3 counted as moderate, 4-5 as vigorous; guideline minutes = moderate + 2 x vigorous, target 150 a week
        'moderate_min', round(coalesce(sum(moderate) FILTER (WHERE this_week), 0)), 'vigorous_min', round(coalesce(sum(vigorous) FILTER (WHERE this_week), 0)),
        'guideline_min', round(coalesce(sum(moderate + 2 * vigorous) FILTER (WHERE this_week), 0)),
        'last_week_sessions', count(*) FILTER (WHERE NOT this_week),
        'last_week_guideline_min', round(coalesce(sum(moderate + 2 * vigorous) FILTER (WHERE NOT this_week), 0)),
        'strength_sessions_logged', (SELECT count(*) FROM app.note n, wk WHERE n.kind = 'workout' AND n.at >= wk.mon::timestamptz AND n.at < (wk.mon + 7)::timestamptz)) FROM workouts),
    'weight', (SELECT CASE WHEN count(*) = 0 THEN NULL ELSE jsonb_build_object(
        'entries', count(*),
        'latest_kg', (SELECT kg FROM weights ORDER BY at DESC LIMIT 1), 'latest_on', (SELECT at::date FROM weights ORDER BY at DESC LIMIT 1),
        'avg_7d_kg', round(avg(kg) FILTER (WHERE at >= (for_day - 6)::timestamptz), 1),
        'avg_prev_7d_kg', round(avg(kg) FILTER (WHERE at >= (for_day - 13)::timestamptz AND at < (for_day - 6)::timestamptz), 1),
        -- change between the two weekly means; null until both weeks have a weigh-in
        'change_kg_per_week', round(avg(kg) FILTER (WHERE at >= (for_day - 6)::timestamptz) - avg(kg) FILTER (WHERE at >= (for_day - 13)::timestamptz AND at < (for_day - 6)::timestamptz), 1)) END FROM weights),
    'food', (SELECT jsonb_agg(jsonb_build_object('day', day, 'meals', meals, 'kcal', kcal, 'protein_g', protein_g, 'meals_without_kcal', meals_without_kcal) ORDER BY day) FROM meals),
    'running', (SELECT CASE WHEN count(*) = 0 THEN NULL ELSE jsonb_build_object(
        'vo2max', (SELECT v FROM vo2 ORDER BY day DESC LIMIT 1), 'measured_on', max(day),
        'vo2max_90_days_earlier', (SELECT v FROM vo2 WHERE day <= (SELECT max(day) FROM vo2) - 90 ORDER BY day DESC LIMIT 1),
        'runs_last_90_days', (SELECT count(*) FROM garmin.activities a WHERE a.type LIKE '%running' AND a.start_time >= (for_day - 90)::timestamptz AND a.start_time < (for_day + 1)::timestamptz),
        'last_run', (SELECT max(a.start_time)::date FROM garmin.activities a WHERE a.type LIKE '%running')) END FROM vo2)
  )
$$;
COMMENT ON FUNCTION app.insights IS 'Analysis for one day as JSON: sleep (7 nights: average, need, debt, regularity), trend (7-day HRV / resting HR / recovery against the weeks before), training (this ISO week: sessions, heart-rate-zone minutes against the 150-minute guideline), weight and food (from the owner''s notes), running (Garmin VO2max). SELECT app.insights(''2026-12-20'').';


-- ---- Behaviour: what the numbers say the owner has been doing ----
-- One row per habit over the 14 days ending on for_day: how often it happened, what it cost in the owner's own
-- next-morning numbers, and the one change to make. A cost is stated only when both groups of days have at least
-- 4 members; otherwise the row says the data cannot show it yet. verdict: bad / watch / good / unknown.
CREATE OR REPLACE FUNCTION app.habits(for_day date)
RETURNS TABLE (habit text, verdict text, title text, how_often text, cost text, change text)
LANGUAGE sql STABLE AS $$
  WITH n AS (  -- nights: the main sleep that ended on each day, with the day before it
    SELECT d.day, d.sleep_h, d.in_bed_h, d.hrv_rmssd AS hrv, d.recovery_score AS rec, d.resting_hr AS rhr,
           extract(isodow FROM d.day) IN (6, 7) AS weekend,
           extract(epoch FROM d.sleep_start - (date_trunc('day', d.sleep_start - interval '12 hours') + interval '12 hours')) / 60 AS bed,
           extract(epoch FROM d.sleep_end - (date_trunc('day', d.sleep_end - interval '12 hours') + interval '12 hours')) / 60 AS wake,
           (s.data->'score'->'sleep_needed'->>'baseline_milli')::numeric / 3600000 AS need,
           p.strain AS prev_strain
      FROM whoop.day d
      JOIN whoop.record r ON r.kind = 'recovery' AND r.id = d.cycle_id
      JOIN whoop.record s ON s.kind = 'sleep' AND s.id = r.data->>'sleep_id'
      LEFT JOIN whoop.day p ON p.day = d.day - 1
     WHERE d.day > for_day - 14 AND d.day <= for_day AND d.sleep_h IS NOT NULL
  ), days AS (  -- finished days only: for_day itself is still running
    SELECT c.day, c.strain,
           coalesce((SELECT sum(((w.data->'score'->'zone_durations'->>'zone_two_milli')::numeric + (w.data->'score'->'zone_durations'->>'zone_three_milli')::numeric
                               + (w.data->'score'->'zone_durations'->>'zone_four_milli')::numeric + (w.data->'score'->'zone_durations'->>'zone_five_milli')::numeric) / 60000)
                       FROM whoop.record w WHERE w.kind = 'workout' AND w.start_time::date = c.day), 0) AS zone_min
      FROM whoop.day c WHERE c.day >= for_day - 14 AND c.day < for_day AND c.strain IS NOT NULL
  ), gym AS (  -- planned gym slots from the routine in those days, and whether anything was recorded or logged in them
    SELECT g.day,
           EXISTS (SELECT 1 FROM whoop.record w WHERE w.kind = 'workout' AND w.start_time::date = g.day
                      AND w.start_time::time BETWEEN r.start_time - interval '45 minutes' AND r.end_time)
           OR EXISTS (SELECT 1 FROM app.note t WHERE t.kind = 'workout' AND t.at::date = g.day) AS done
      FROM app.routine r, generate_series(for_day - 14, for_day - 1, interval '1 day') AS gs(ts), LATERAL (SELECT gs.ts::date AS day) g
     WHERE r.label = 'gym' AND extract(isodow FROM g.day)::int = ANY (r.dow)
  ), sd AS (SELECT stddev_samp(hrv) AS hrv_sd, avg(hrv) AS hrv_mean, avg(prev_strain) AS strain_mean, stddev_samp(prev_strain) AS strain_sd FROM n
  ), drinks AS (SELECT (at + interval '12 hours')::date AS morning FROM app.note WHERE kind = 'alcohol' AND at >= (for_day - 14)::timestamptz)
  -- 1. late nights
  SELECT 'late_nights', CASE WHEN count(*) FILTER (WHERE bed >= 780) * 3 >= count(*) THEN 'bad' WHEN count(*) FILTER (WHERE bed >= 780) > 0 THEN 'watch' ELSE 'good' END,
         'Going to sleep after 1 am',
         format('%s of the last %s nights; earliest bedtime in that time %s', count(*) FILTER (WHERE bed >= 780), count(*), to_char(time '12:00' + min(bed) * interval '1 minute', 'HH24:MI')),
         CASE WHEN count(*) FILTER (WHERE bed >= 780) < 4 OR count(*) FILTER (WHERE bed < 780) < 4 THEN 'too few nights of each kind to compare yet'
              WHEN abs(avg(hrv) FILTER (WHERE bed >= 780) - avg(hrv) FILTER (WHERE bed < 780)) < (SELECT hrv_sd FROM sd) / 2
                THEN format('no cost visible in next-morning HRV yet (%s vs %s ms); the cost is the morning: you only reach %s h by waking at %s',
                            round(avg(hrv) FILTER (WHERE bed >= 780), 1), round(avg(hrv) FILTER (WHERE bed < 780), 1), round(avg(sleep_h), 1), to_char(time '12:00' + avg(wake) * interval '1 minute', 'HH24:MI'))
              ELSE format('next-morning HRV %s ms after late nights, %s ms otherwise', round(avg(hrv) FILTER (WHERE bed >= 780), 1), round(avg(hrv) FILTER (WHERE bed < 780), 1)) END,
         'Lights out by 00:30 on work nights'
    FROM n HAVING count(*) > 0
  UNION ALL  -- 2. irregular hours
  SELECT 'irregular_hours', CASE WHEN stddev_samp(bed) >= 60 THEN 'bad' WHEN stddev_samp(bed) >= 40 THEN 'watch' ELSE 'good' END,
         'Bedtime that moves around',
         format('bedtime shifts about %s min from night to night, between %s and %s', round(stddev_samp(bed)), to_char(time '12:00' + min(bed) * interval '1 minute', 'HH24:MI'), to_char(time '12:00' + max(bed) * interval '1 minute', 'HH24:MI')),
         format('weekend wake-up is %s min %s than on work days', abs(round(avg(wake) FILTER (WHERE weekend) - avg(wake) FILTER (WHERE NOT weekend))),
                CASE WHEN avg(wake) FILTER (WHERE weekend) < avg(wake) FILTER (WHERE NOT weekend) THEN 'earlier' ELSE 'later' END),
         'Keep bedtime inside one 30-minute window all week'
    FROM n HAVING count(*) >= 5
  UNION ALL  -- 3. lying awake in bed
  SELECT 'lying_awake', CASE WHEN count(*) FILTER (WHERE in_bed_h - sleep_h >= 1.4) >= 3 THEN 'bad' WHEN count(*) FILTER (WHERE in_bed_h - sleep_h >= 1.4) > 0 THEN 'watch' ELSE 'good' END,
         'Long stretches awake in bed',
         format('%s of the last %s nights had 1.4 h or more awake in bed (longest %s h in bed for %s h asleep)', count(*) FILTER (WHERE in_bed_h - sleep_h >= 1.4), count(*),
                (SELECT in_bed_h FROM n ORDER BY in_bed_h - sleep_h DESC LIMIT 1), (SELECT sleep_h FROM n ORDER BY in_bed_h - sleep_h DESC LIMIT 1)),
         'phone or lying in after waking counts as time in bed and drags sleep efficiency down',
         'Get out of bed when you wake up; no phone in bed'
    FROM n HAVING count(*) > 0
  UNION ALL  -- 4. days with no real movement
  SELECT 'sedentary_days', CASE WHEN count(*) FILTER (WHERE zone_min < 10) * 3 >= count(*) * 2 THEN 'bad' WHEN count(*) FILTER (WHERE zone_min < 10) * 3 >= count(*) THEN 'watch' ELSE 'good' END,
         'Days without getting your heart rate up',
         format('%s of the last %s days had under 10 minutes above an easy heart rate; %s min in total', count(*) FILTER (WHERE zone_min < 10), count(*), round(sum(zone_min))),
         (SELECT CASE WHEN count(*) FILTER (WHERE prev_strain >= strain_mean + strain_sd) = 0 THEN 'no hard day in this period to measure against'
                      ELSE format('the %s time(s) you did push, next-morning recovery was %s%% against %s%% otherwise: a low base makes effort expensive',
                                  count(*) FILTER (WHERE prev_strain >= strain_mean + strain_sd), round(avg(rec) FILTER (WHERE prev_strain >= strain_mean + strain_sd)), round(avg(rec) FILTER (WHERE prev_strain < strain_mean + strain_sd))) END
            FROM n, sd GROUP BY strain_mean, strain_sd),
         '20 minutes a day with heart rate clearly up (brisk walk uphill, bike, easy run)'
    FROM days HAVING count(*) > 0
  UNION ALL  -- 5. skipped gym slots
  SELECT 'skipped_gym', CASE WHEN count(*) FILTER (WHERE done) = 0 THEN 'bad' WHEN count(*) FILTER (WHERE done) * 2 < count(*) THEN 'watch' ELSE 'good' END,
         'Gym slot in your routine',
         format('%s of %s planned sessions show up in the data', count(*) FILTER (WHERE done), count(*)),
         'lifting barely raises heart rate, so WHOOP misses it unless you start an activity or tell the assistant',
         'After each session, tell the assistant the exercises, weight, sets and reps'
    FROM gym HAVING count(*) > 0
  UNION ALL  -- 6. short nights
  SELECT 'short_nights', CASE WHEN count(*) FILTER (WHERE sleep_h < need - 1) >= 3 THEN 'bad' WHEN count(*) FILTER (WHERE sleep_h < need - 1) > 0 THEN 'watch' ELSE 'good' END,
         'Nights more than an hour short of your sleep need',
         format('%s of the last %s nights; average %s h against a need of %s h', count(*) FILTER (WHERE sleep_h < need - 1), count(*), round(avg(sleep_h), 1), round(avg(need), 1)),
         CASE WHEN count(*) FILTER (WHERE sleep_h < need - 1) = 0 THEN 'none: your total sleep is fine, the timing is the issue' ELSE 'each one adds to sleep debt for the following days' END,
         CASE WHEN count(*) FILTER (WHERE sleep_h < need - 1) = 0 THEN 'Nothing to change' ELSE 'On a short night, make the next one early instead of sleeping in' END
    FROM n HAVING count(*) > 0
  UNION ALL  -- 7. alcohol, only knowable from what the owner logs
  SELECT 'alcohol', CASE WHEN (SELECT count(*) FROM drinks) = 0 THEN 'unknown' WHEN (SELECT count(DISTINCT morning) FROM drinks) >= 4 THEN 'bad' ELSE 'watch' END,
         'Drinking',
         CASE WHEN (SELECT count(*) FROM drinks) = 0 THEN 'nothing logged, so the data cannot tell a drink from a late night' ELSE format('%s evenings in the last 14 days', (SELECT count(DISTINCT morning) FROM drinks)) END,
         CASE WHEN count(*) FILTER (WHERE day IN (SELECT morning FROM drinks)) < 4 OR count(*) FILTER (WHERE day NOT IN (SELECT morning FROM drinks)) < 4 THEN 'needs 4 logged evenings before a cost can be measured'
              ELSE format('next-morning HRV %s ms after drinking, %s ms otherwise', round(avg(hrv) FILTER (WHERE day IN (SELECT morning FROM drinks)), 1), round(avg(hrv) FILTER (WHERE day NOT IN (SELECT morning FROM drinks)), 1)) END,
         'Tell the assistant every time you drink, even one glass'
    FROM n HAVING count(*) > 0
$$;
COMMENT ON FUNCTION app.habits IS 'Behaviour behind the numbers over the 14 days ending on a date: late nights, irregular hours, lying awake in bed, days without movement, skipped gym slots, short nights, alcohol. Each row: verdict (bad / watch / good / unknown), how often, what it cost in the owner''s own next-morning data (stated only with 4+ days in each group), and one change. SELECT * FROM app.habits(''2026-12-20'').';


-- ---- Judgement: what to do today ----
-- Fixed rules over the signals above; the assistant words them but adds none. kind: do (change something today),
-- keep (carry on), ask (the data cannot explain itself), watch (not today's problem, but building). A rule never
-- says "work less": it names the one thing to protect (tonight's sleep, alcohol, caffeine, training load).
-- at = the moment being asked about, for the time-of-day rules.
CREATE OR REPLACE FUNCTION app.advice(for_day date, at timestamptz DEFAULT now())
RETURNS TABLE (rule text, kind text, topic text, priority int, headline text, action text, why text)
LANGUAGE sql STABLE AS $$
  WITH t AS (SELECT jsonb_object_agg(metric, jsonb_build_object('v', value, 'u', usual, 'z', z)) AS j FROM app.baseline(for_day) WHERE source = 'whoop'
  ), y AS (SELECT jsonb_object_agg(metric, jsonb_build_object('v', value, 'u', usual, 'z', z)) AS j FROM app.baseline(for_day - 1) WHERE source = 'whoop'
  ), i AS (SELECT app.insights(for_day) AS j
  ), f AS (  -- the facts every rule reads
    SELECT (t.j->'recovery'->>'v')::numeric AS rec, (t.j->'recovery'->>'u')::numeric AS rec_u, (t.j->'recovery'->>'z')::numeric AS rec_z,
           (t.j->'hrv'->>'v')::numeric AS hrv, (t.j->'hrv'->>'u')::numeric AS hrv_u, (t.j->'hrv'->>'z')::numeric AS hrv_z,
           (t.j->'resting_hr'->>'v')::numeric AS rhr, (t.j->'resting_hr'->>'u')::numeric AS rhr_u, (t.j->'resting_hr'->>'z')::numeric AS rhr_z,
           (t.j->'respiratory_rate'->>'z')::numeric AS resp_z, (t.j->'skin_temp_c'->>'z')::numeric AS temp_z,
           (t.j->'sleep_h'->>'v')::numeric AS sleep_h, (t.j->'bedtime'->>'v')::numeric AS bed, (t.j->'bedtime'->>'u')::numeric AS bed_u,
           (y.j->'strain'->>'v')::numeric AS y_strain, (y.j->'strain'->>'z')::numeric AS y_strain_z,
           (i.j->'sleep'->>'need_hours')::numeric AS need, (i.j->'sleep'->>'debt_hours')::numeric AS debt,
           i.j->'trend'->'hrv'->>'shift' AS hrv_shift, i.j->'trend'->'resting_hr'->>'shift' AS rhr_shift,
           -- usual bedtime as a clock time, from the 7-night average
           (i.j->'sleep'->>'avg_bedtime')::time AS usual_bed,
           EXISTS (SELECT 1 FROM app.note n WHERE n.kind = 'alcohol' AND n.at >= (for_day - 1)::timestamptz + interval '12 hours' AND n.at < for_day::timestamptz + interval '8 hours') AS drank,
           EXISTS (SELECT 1 FROM app.note n WHERE n.kind = 'caffeine' AND n.at >= (for_day - 1)::timestamptz + interval '15 hours' AND n.at < for_day::timestamptz + interval '4 hours') AS late_coffee,
           EXISTS (SELECT 1 FROM app.note n WHERE n.at >= (for_day - 1)::timestamptz AND n.at < (for_day + 1)::timestamptz) AS any_note
      FROM t, y, i
  ), s AS (  -- signals
    SELECT f.*,
           (rec < 34 OR rec_z <= -1.5 OR hrv_z <= -1.5 OR rhr_z >= 1.5) AS dipped,
           (resp_z >= 1.5 AND (rhr_z >= 1.5 OR temp_z >= 1.5)) AS maybe_ill,
           (y_strain_z >= 1.5) AS hard_yesterday,
           (bed IS NOT NULL AND bed_u IS NOT NULL AND bed >= bed_u + 1) AS late_last_night,
           (sleep_h IS NOT NULL AND need IS NOT NULL AND sleep_h < need - 1) AS short_night,
           -- tonight's target: 45 minutes before the usual bedtime when something needs repaying, never later than the usual
           usual_bed - CASE WHEN rec < 34 OR rec_z <= -1.5 OR hrv_z <= -1.5 OR rhr_z >= 1.5 OR debt >= 2 OR (sleep_h < need - 1) THEN interval '45 minutes' ELSE interval '0' END AS target_bed
      FROM f
  ), h AS (SELECT * FROM app.habits(for_day))
  -- 1. possible illness outranks everything
  SELECT 'possible_illness', 'do', 'health', 1, 'Your body may be fighting something',
         'No hard training today, drink more water, early night. If it lasts three days or you feel unwell, see a doctor.',
         'Breathing rate is up together with resting heart rate or skin temperature: the pattern that usually comes before feeling ill.'
    FROM s WHERE maybe_ill
  UNION ALL  -- 2. dipped, and the cause is known: a normal response, so work as usual and protect tonight
  SELECT 'expected_dip', 'do', 'training', 2, 'Low recovery today, and it is the expected price of yesterday',
         'Work as normal. Keep exercise easy (a walk, nothing heavy). The fix is tonight, not today.',
         format('Recovery %s%% (usually %s%%), HRV %s ms (usually %s), resting heart rate %s (usually %s). %s', rec, rec_u, hrv, hrv_u, rhr, rhr_u,
                concat_ws(' ', CASE WHEN hard_yesterday THEN format('Yesterday''s strain was %s, well above your usual.', y_strain) END,
                               CASE WHEN drank THEN 'You logged alcohol last night.' END,
                               CASE WHEN late_last_night THEN 'You went to sleep over an hour later than usual.' END,
                               CASE WHEN short_night THEN format('You slept %s h against a need of %s h.', sleep_h, need) END))
    FROM s WHERE dipped AND NOT maybe_ill AND (hard_yesterday OR drank OR late_last_night OR short_night)
  UNION ALL  -- 3. dipped with no recorded cause: ask, do not guess
  SELECT 'unexplained_dip', 'ask', 'health', 2, 'Your numbers dipped and nothing on record explains it',
         'Tell the assistant what last night was like: alcohol, a late or heavy meal, a stressful day, feeling unwell. Keep exercise easy meanwhile.',
         format('Recovery %s%% (usually %s%%), HRV %s ms (usually %s), resting heart rate %s (usually %s). No hard day, late night, short night or logged drink before it.', rec, rec_u, hrv, hrv_u, rhr, rhr_u)
    FROM s WHERE dipped AND NOT maybe_ill AND NOT (hard_yesterday OR drank OR late_last_night OR short_night)
  UNION ALL  -- 4. tonight's sleep, whenever something needs repaying
  SELECT 'protect_sleep', 'do', 'sleep', 3, format('Be asleep by %s tonight', to_char(target_bed, 'HH24:MI')),
         format('Lights out by %s, 45 minutes before your usual %s. Last caffeine before %s. No alcohol tonight.', to_char(target_bed, 'HH24:MI'), to_char(usual_bed, 'HH24:MI'), to_char(target_bed - interval '10 hours', 'HH24:MI')),
         CASE WHEN dipped THEN 'One early night does more for tomorrow''s recovery than anything you do during the day.'
              WHEN debt >= 2 THEN format('You are %s h short over the last week.', debt) ELSE format('Last night was %s h against a need of %s h.', sleep_h, need) END
    FROM s WHERE usual_bed IS NOT NULL AND (dipped OR debt >= 2 OR short_night)
  UNION ALL  -- 5. a week-long slide is a different message from one bad morning
  SELECT 'sliding', 'watch', 'recovery', 4, 'Recovery has been sliding for a week',
         'Hold training where it is and get two early nights before adding anything.',
         format('7-day HRV %s, 7-day resting heart rate %s, against the weeks before.', hrv_shift, rhr_shift)
    FROM s WHERE hrv_shift = 'down' OR rhr_shift = 'up'
  UNION ALL  -- 6. recovered but not moving: the day to train
  SELECT 'train_today', 'do', 'training', 3, 'You are recovered and have barely moved: train today',
         coalesce((SELECT format('Use your %s slot: 20 minutes or more with your heart rate clearly up, then tell the assistant what you did.', to_char(r.start_time, 'HH24:MI'))
                     FROM app.routine r WHERE r.label = 'gym' AND extract(isodow FROM for_day)::int = ANY (r.dow) LIMIT 1),
                  'Get 20 minutes or more with your heart rate clearly up: a brisk uphill walk, a bike, an easy run.'),
         (SELECT h.how_often FROM h WHERE h.habit = 'sedentary_days')
    FROM s WHERE NOT dipped AND NOT maybe_ill AND rec >= 67 AND (SELECT h.verdict FROM h WHERE h.habit = 'sedentary_days') = 'bad'
  UNION ALL  -- 7. nothing wrong: say so
  SELECT 'all_clear', 'keep', 'recovery', 5, 'Nothing to fix today',
         'Carry on. Put your hardest work or your hardest workout today.',
         format('Recovery %s%%, HRV %s ms, resting heart rate %s: all inside your usual range.', rec, hrv, rhr)
    FROM s WHERE rec IS NOT NULL AND NOT dipped AND NOT maybe_ill AND debt < 2 AND NOT short_night
  UNION ALL  -- 8. the habit that is costing the most, once a day
  SELECT 'habit_' || h.habit, 'watch', 'habit', 6, h.title, h.change, h.how_often || '. ' || h.cost
    FROM h WHERE h.verdict = 'bad'
  UNION ALL  -- 9. time of day: past the caffeine line
  SELECT 'caffeine_cutoff', 'do', 'caffeine', 3, 'No more caffeine today',
         format('It is past %s, ten hours before tonight''s bedtime.', to_char(target_bed - interval '10 hours', 'HH24:MI')),
         'Caffeine taken later than this is still active when you try to sleep.'
    FROM s WHERE target_bed IS NOT NULL AND for_day = at::date AND at::time >= target_bed - interval '10 hours' AND at::time < time '23:59' AND at::time > time '12:00'
  UNION ALL  -- 10. time of day: wind-down
  SELECT 'wind_down', 'do', 'sleep', 2, 'Start winding down now',
         format('Screens off and lights low: your target tonight is %s.', to_char(target_bed, 'HH24:MI')),
         'The last hour before bed decides how fast you fall asleep.'
    FROM s WHERE target_bed IS NOT NULL
      -- within the hour before the target, which may sit on either side of midnight
      AND (at - (at::date + target_bed) BETWEEN interval '-1 hour' AND interval '0'
        OR at - (at::date + target_bed + interval '1 day') BETWEEN interval '-1 hour' AND interval '0')
  ORDER BY 4, 1
$$;
COMMENT ON FUNCTION app.advice IS 'What to do today, from fixed rules: kind (do / keep / ask / watch), topic, headline, action, why. Second argument is the moment asked about, for the caffeine and wind-down rules. SELECT * FROM app.advice(''2026-12-20'').';

-- ---- Notifications ----
-- An outbox: rules that fired, once per day and rule. Delivery is a separate step (health.py notify), so a
-- channel can be added or changed without touching the rules. Only the owner connection writes here.
CREATE TABLE IF NOT EXISTS app.notification (
  id           bigint      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  day          date        NOT NULL,
  rule         text        NOT NULL,
  kind         text        NOT NULL,
  topic        text        NOT NULL,
  headline     text        NOT NULL,
  action       text        NOT NULL,
  why          text        NOT NULL,
  created_at   timestamptz NOT NULL DEFAULT now(),
  delivered_at timestamptz,
  UNIQUE (day, rule)
);
COMMENT ON TABLE app.notification IS 'Advice that fired, once per day and rule; delivered_at is null until a channel has sent it.';

-- Queue today's advice. Called after every sync; safe to call again, a rule is queued once per day.
CREATE OR REPLACE FUNCTION app.queue_notifications() RETURNS int LANGUAGE sql AS $$
  WITH d AS (SELECT max(day) AS day FROM whoop.day WHERE recovery_score IS NOT NULL),
       ins AS (
    INSERT INTO app.notification (day, rule, kind, topic, headline, action, why)
    SELECT d.day, a.rule, a.kind, a.topic, a.headline, a.action, a.why
      FROM d, app.advice(d.day) a
     WHERE d.day >= current_date - 1   -- never notify about an old day after a long gap in syncing
       AND (a.rule NOT LIKE 'habit_%' OR extract(isodow FROM current_date) = 1)   -- habits once a week, on Monday, not every day
    ON CONFLICT (day, rule) DO NOTHING RETURNING 1)
  SELECT count(*)::int FROM ins
$$;

-- ---- Capabilities ----
-- What the system can tell, from which signal, and what is waiting for a sensor. status is computed from the data.
CREATE OR REPLACE VIEW app.capability AS
WITH have AS (
  SELECT (SELECT count(*) FROM whoop.day WHERE recovery_score IS NOT NULL) AS whoop_days,
         (SELECT max(day) FROM garmin.day WHERE stress_avg > 0) AS garmin_last,
         (SELECT count(*) FROM app.note WHERE kind = 'meal') AS meals, (SELECT count(*) FROM app.note WHERE kind = 'weight') AS weights,
         (SELECT count(*) FROM app.note WHERE kind = 'alcohol') AS drinks, (SELECT count(*) FROM app.note WHERE kind = 'workout') AS lifts,
         (SELECT count(*) FROM app.note WHERE kind = 'caffeine') AS coffees, (SELECT count(*) FROM app.routine) AS routine)
SELECT c.capability, c.signal, c.source,
       CASE c.gate WHEN 'whoop' THEN CASE WHEN whoop_days >= 7 THEN 'live' WHEN whoop_days > 0 THEN format('learning: %s of 7 days', whoop_days) ELSE 'waiting for WHOOP' END
                   WHEN 'whoop14' THEN CASE WHEN whoop_days >= 14 THEN 'live' ELSE format('learning: %s of 14 days', whoop_days) END
                   WHEN 'garmin' THEN CASE WHEN garmin_last >= current_date - 2 THEN 'live' ELSE format('waiting: Garmin last worn %s', coalesce(garmin_last::text, 'never')) END
                   WHEN 'meal' THEN CASE WHEN meals > 0 THEN 'live' ELSE 'waiting for you to log meals' END
                   WHEN 'weight' THEN CASE WHEN weights >= 2 THEN 'live' ELSE 'waiting for weigh-ins' END
                   WHEN 'alcohol' THEN CASE WHEN drinks >= 4 THEN 'live' ELSE format('learning: %s of 4 logged evenings', drinks) END
                   WHEN 'caffeine' THEN CASE WHEN coffees > 0 THEN 'live' ELSE 'waiting for you to log caffeine' END
                   WHEN 'lift' THEN CASE WHEN lifts > 0 THEN 'live' ELSE 'waiting for you to log lifts' END
                   WHEN 'routine' THEN CASE WHEN routine > 0 THEN 'live' ELSE 'waiting for your usual week' END
                   ELSE c.gate END AS status
  FROM have, (VALUES
    -- direct: WHOOP measures it
    ('Did I recover overnight?', 'direct: recovery, HRV, resting heart rate against your own 28 days', 'WHOOP', 'whoop'),
    ('Did I sleep enough, and when?', 'direct: sleep stages, time in bed, bedtime, wake time, sleep need', 'WHOOP', 'whoop'),
    ('How hard was the day?', 'direct: day strain, average and peak heart rate, heart-rate-zone minutes', 'WHOOP', 'whoop'),
    -- indirect: inferred from several direct signals
    ('Am I coming down with something?', 'indirect: breathing rate up with resting heart rate or skin temperature up', 'WHOOP', 'whoop'),
    ('Why is recovery low today?', 'indirect: yesterday''s strain, last night''s bedtime and length, logged alcohol', 'WHOOP + what you log', 'whoop'),
    ('What are my bad habits?', 'indirect: late nights, moving bedtime, lying awake, days without movement, skipped gym slots', 'WHOOP + your routine', 'whoop14'),
    ('What does each habit cost me?', 'indirect: next-morning HRV and recovery on days with and without the habit', 'WHOOP', 'whoop14'),
    ('Was a day stressful without exercise?', 'indirect: day average heart rate and strain high with no workout', 'WHOOP', 'whoop14'),
    ('What should I do today?', 'rules over all of the above: train or not, tonight''s bedtime, caffeine cut-off, alcohol', 'WHOOP + your routine', 'whoop'),
    -- what the owner tells the assistant
    ('What does drinking cost me?', 'next-morning HRV after logged drinks against other nights', 'you tell the assistant', 'alcohol'),
    ('Does late caffeine hurt my sleep?', 'time to fall asleep and sleep efficiency after logged late caffeine', 'you tell the assistant', 'caffeine'),
    ('Am I losing or gaining weight?', 'weekly mean of weigh-ins', 'you tell the assistant, or a scale', 'weight'),
    ('How much am I really burning?', 'weight change against logged intake', 'meals + weigh-ins', 'meal'),
    ('Am I getting stronger?', 'weight x reps per exercise over time', 'you tell the assistant', 'lift'),
    ('What was I doing when my heart rate rose?', 'unrecorded episodes named from your usual week', 'your routine', 'routine'),
    -- waiting for a sensor
    ('Am I stressed right now?', 'intraday heart rate and stress while sitting still', 'Garmin worn in the day, or Apple Watch', 'garmin'),
    ('Is this focus, anxiety or a meeting?', 'intraday heart rate against what the calendar says you were doing', 'intraday heart rate + calendar', 'waiting for a calendar connection'),
    ('How did that meal hit me?', 'glucose rise and fall after eating', 'continuous glucose monitor', 'waiting for a glucose sensor'),
    ('Should I eat now?', 'glucose trend with time since the last meal', 'continuous glucose monitor', 'waiting for a glucose sensor')
  ) AS c(capability, signal, source, gate);
COMMENT ON VIEW app.capability IS 'What the system can tell the owner, from which direct or indirect signal, and whether it is live, still learning, or waiting for a sensor or for something to be logged.';
