import Link from "next/link";
import { StressChart } from "@/components/StressChart";
import { requireUser } from "@/lib/session";
import { RANGES, stressSeries, type Range } from "@/lib/stress";

// Depends on the session and on live data, so don't prerender
export const instant = false;

export default async function Stress({ searchParams }: { searchParams: Promise<{ range?: string; date?: string }> }) {
  await requireUser();
  const q = await searchParams;
  const range: Range = q.range && q.range in RANGES ? (q.range as Range) : "week";
  const date = q.date && /^\d{4}-\d{2}-\d{2}$/.test(q.date) ? q.date : undefined;
  const s = await stressSeries(range, date);
  const last = new Date(Date.parse(s.end) - 86400e3).toISOString().slice(0, 10);
  const href = (r: Range, d: string) => `/stress?range=${r}&date=${d}`;

  return (
    <main className="wide">
      <p><Link href="/">← Health Data</Link></p>
      <h1>Stress</h1>
      <div className="filters">
        <div className="chips">
          {(Object.keys(RANGES) as Range[]).map((r) => (
            <Link key={r} href={href(r, s.start)} className={`chip${r === range ? " on" : ""}`}>{r[0].toUpperCase() + r.slice(1)}</Link>
          ))}
        </div>
        <Link href={href(range, s.prev)} className="btn sm" aria-label={`Previous ${range}`}>←</Link>
        <Link href={href(range, s.end)} className="btn sm" aria-label={`Next ${range}`}>→</Link>
        <form action="/stress" className="filters">
          <input type="hidden" name="range" value={range} />
          <input type="date" name="date" defaultValue={date ?? s.start} className="input" aria-label={`Any day in the ${range} to show`} />
          <button className="btn sm">Go</button>
        </form>
      </div>
      <div className="card">
        <div className="sub">{range === "day" ? s.start : `${s.start} to ${last}`} · {RANGES[range].replace("1 ", "").replace(/s$/, "")} {range === "day" ? "samples" : "means"}</div>
        {s.points.length ? (
          <>
            <div className="alerts">
              <div className="alert"><div className="num">{s.stats.avg}</div><div className="lab">average</div></div>
              <div className="alert"><div className="num">{s.stats.elevated_pct}%</div><div className="lab">of measured time at 51+</div></div>
              <div className="alert"><div className="num">{s.stats.hours} h</div><div className="lab">measured</div></div>
            </div>
            <StressChart points={s.points} range={range} start={s.start} days={s.days} t0={s.t0} t1={s.t1} />
            {s.points.length <= 200 && (
              <details>
                <summary>Table</summary>
                <table><tbody>{s.points.map((p) => <tr key={p.t}><td>{p.label}</td><td>{p.v}</td></tr>)}</tbody></table>
              </details>
            )}
          </>
        ) : (
          <div className="empty">No stress data in this period: the watch was not worn, or has not synced.</div>
        )}
      </div>
      <p className="note">Garmin stress, 0–100, estimated from heart-rate variability: 0–25 rest, 26–50 low, 51–75 medium, 76–100 high. It rises with exercise, meals and caffeine as well as mental strain, and is not measured during workouts. Gaps mean the watch was not worn. Times are in the database timezone.</p>
    </main>
  );
}
