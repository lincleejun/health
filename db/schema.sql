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
