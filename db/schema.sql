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
