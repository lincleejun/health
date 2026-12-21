import Link from "next/link";
import { TimelineChart } from "@/components/TimelineChart";
import { requireUser } from "@/lib/session";
import { METRICS, RANGES, timeline, type Metric, type Range } from "@/lib/timeline";

// Depends on the session and on live data, so don't prerender
export const instant = false;

const KINDS = { workout: "Recorded workout", unrecorded: "Elevated heart rate, not recorded", sleep: "Sleep" } as const;

export default async function Timeline({ searchParams }: { searchParams: Promise<{ metric?: string; range?: string; date?: string }> }) {
  await requireUser();
  const q = await searchParams;
  const metric: Metric = q.metric && q.metric in METRICS ? (q.metric as Metric) : "hr";
  const range: Range = q.range && q.range in RANGES ? (q.range as Range) : "day";
  const date = q.date && /^\d{4}-\d{2}-\d{2}$/.test(q.date) ? q.date : undefined;
  const s = await timeline(metric, range, date);
  const m = METRICS[metric];
  const last = new Date(Date.parse(s.end) - 86400e3).toISOString().slice(0, 10);
  const href = (mt: Metric, r: Range, d: string) => `/timeline?metric=${mt}&range=${r}&date=${d}`;
  const yMax = metric === "stress" ? 100 : Math.max(120, Math.ceil(Math.max(...s.points.map((p) => p.v), 0) / 40) * 40);
  const kinds = (Object.keys(KINDS) as (keyof typeof KINDS)[]).filter((k) => s.episodes.some((e) => e.kind === k));

  return (
    <main className="wide">
      <p><Link href="/">← Health Data</Link></p>
      <h1>Timeline</h1>
      <div className="filters">
        <div className="chips">
          {(Object.keys(METRICS) as Metric[]).map((mt) => (
            <Link key={mt} href={href(mt, range, s.start)} className={`chip${mt === metric ? " on" : ""}`}>{METRICS[mt].title}</Link>
          ))}
        </div>
        <div className="chips">
          {(Object.keys(RANGES) as Range[]).map((r) => (
            <Link key={r} href={href(metric, r, s.start)} className={`chip${r === range ? " on" : ""}`}>{r[0].toUpperCase() + r.slice(1)}</Link>
          ))}
        </div>
        <Link href={href(metric, range, s.prev)} className="btn sm" aria-label={`Previous ${range}`}>←</Link>
        <Link href={href(metric, range, s.end)} className="btn sm" aria-label={`Next ${range}`}>→</Link>
        <form action="/timeline" className="filters">
          <input type="hidden" name="metric" value={metric} />
          <input type="hidden" name="range" value={range} />
          <input type="date" name="date" defaultValue={date ?? s.start} className="input" aria-label={`Any day in the ${range} to show`} />
          <button className="btn sm">Go</button>
        </form>
      </div>
      <div className="card">
        <div className="sub">
          {m.title}, Garmin · {range === "day" ? s.start : `${s.start} to ${last}`} · {range === "day" ? `${m.sample.replace(" minutes", "-minute")} samples` : `${RANGES[range].replace("1 ", "")}ly means`.replace("dayly", "daily")}
        </div>
        {s.points.length > 0 && (
          <div className="alerts">
            <div className="alert"><div className="num">{s.stats.avg}</div><div className="lab">average</div></div>
            <div className="alert"><div className="num">{metric === "hr" ? s.stats.max : `${s.stats.high_pct}%`}</div><div className="lab">{metric === "hr" ? "highest" : `of measured time at ${m.high}+`}</div></div>
            <div className="alert"><div className="num">{s.stats.hours} h</div><div className="lab">measured</div></div>
          </div>
        )}
        {s.points.length > 0 || s.episodes.length > 0 ? (
          <>
            {s.points.length === 0 && <p className="sub" style={{ margin: "10px 0" }}>No Garmin {m.title.toLowerCase()} samples in this period (watch not worn). WHOOP has no intraday curve, only the episodes below.</p>}
            <TimelineChart points={s.points} episodes={s.episodes} range={range} start={s.start} days={s.days} t0={s.t0} t1={s.t1} binSeconds={s.binSeconds} yMax={yMax} />
            {range !== "month" && kinds.length > 0 && (
              <div className="legend">{kinds.map((k) => <span key={k}><i className={`band ${k}`} />{KINDS[k]}</span>)}</div>
            )}
          </>
        ) : (
          <div className="empty">Nothing recorded in this period: no device was worn, or it has not synced.</div>
        )}
      </div>
      {s.episodes.length > 0 && (
        <>
          <div className="sect">What was happening</div>
          <div className="card" style={{ padding: "2px 14px", marginTop: 6 }}>
            {s.episodes.map((e) => (
              <div className="line" key={`${e.source}${e.t0}`}>
                <div><i className={`band ${e.kind}`} />{e.label}<small>{e.start}–{e.end} · {e.source === "detected" ? "detected from Garmin heart rate" : e.source === "whoop" ? "WHOOP" : "Garmin"}</small></div>
                {e.hr_avg != null && <div className="hr">{e.hr_avg} avg · {e.hr_max} max</div>}
              </div>
            ))}
          </div>
        </>
      )}
      <p className="note">
        {metric === "stress"
          ? "Garmin stress, 0–100, estimated from heart-rate variability: 0–25 rest, 26–50 low, 51–75 medium, 76–100 high. It rises with exercise, meals and caffeine as well as mental strain, and is not measured during workouts. "
          : "Heart rate in beats per minute. "}
        Unrecorded episodes are stretches of at least about 8 minutes at 100+ bpm that no device logged as a workout; they take their name from your routine when the time fits, otherwise they are only marked as elevated. Gaps mean the watch was not worn. Times are in the database timezone.
      </p>
    </main>
  );
}
