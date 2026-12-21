"""uv run test_whoop.py — checks the whoop.day projection against sample records, inside a rolled-back transaction."""
import psycopg
from psycopg.types.json import Jsonb

import health

RECORDS = [
    # sleep onset 23:30 the evening before, wake 07:00: everything belongs to the wake-up day
    ("cycle", "1", {"id": 1, "start": "2026-01-01T23:30:00Z", "score": {"strain": 5.29, "kilojoule": 8368, "average_heart_rate": 68, "max_heart_rate": 141}}),
    ("recovery", "1", {"cycle_id": 1, "sleep_id": "s1", "created_at": "2026-01-02T07:05:00Z",
                       "score": {"recovery_score": 44, "resting_heart_rate": 64, "hrv_rmssd_milli": 31.81, "user_calibrating": False}}),
    ("sleep", "s1", {"id": "s1", "start": "2026-01-01T23:30:00Z", "end": "2026-01-02T07:00:00Z", "nap": False, "score": {
        "stage_summary": {"total_in_bed_time_milli": 27000000, "total_awake_time_milli": 1800000, "total_light_sleep_time_milli": 14400000,
                          "total_slow_wave_sleep_time_milli": 5400000, "total_rem_sleep_time_milli": 5400000, "disturbance_count": 12},
        "sleep_performance_percentage": 98}}),
    # band not worn overnight: a cycle with no recovery and no sleep still gets the right date
    ("cycle", "2", {"id": 2, "start": "2026-01-02T23:00:00Z", "score": None}),
]

with psycopg.connect(health.DSN) as conn:
    conn.execute("SET LOCAL timezone = 'UTC'")
    conn.execute("DELETE FROM whoop.record")  # rolled back below
    for kind, id_, data in RECORDS:
        conn.execute("INSERT INTO whoop.record (kind, id, start_time, data) VALUES (%s, %s, %s, %s)",
                     (kind, id_, data.get("start") or data["created_at"], Jsonb(data)))
    rows = conn.execute("SELECT day::text, recovery_score::float, resting_hr::float, hrv_rmssd::float, sleep_h::float, total_kcal::float FROM whoop.day ORDER BY day").fetchall()
    conn.rollback()

assert rows[0] == ("2026-01-02", 44, 64, 31.8, 7, 2000), rows[0]
assert rows[1] == ("2026-01-03", None, None, None, None, None), rows[1]
print("ok")
