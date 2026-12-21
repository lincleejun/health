import Link from "next/link";
import { brief, type Metric } from "@/lib/brief";
import { requireUser } from "@/lib/session";

// Depends on the session and on live data, so don't prerender
export const instant = false;

// Read-only on purpose: everything is entered by talking to the assistant, so empty states say what to tell it.
const NAMES: Record<string, string> = {
  recovery: "Recovery", hrv: "HRV", resting_hr: "Resting heart rate", sleep_h: "Sleep", deep_h: "Deep sleep", rem_h: "REM sleep",
  awake_h: "Awake in bed", sleep_efficiency: "Sleep efficiency", respiratory_rate: "Breathing rate", skin_temp_c: "Skin temperature",
  spo2: "Blood oxygen", strain: "Strain", bedtime: "Bedtime", steps: "Steps", stress: "Stress", body_battery_max: "Body battery",
};
const UNITS: Record<string, string> = { recovery: "%", hrv: " ms", resting_hr: " bpm", sleep_h: " h", deep_h: " h", rem_h: " h", awake_h: " h", sleep_efficiency: "%", spo2: "%", skin_temp_c: " °C" };
const HEAD = ["recovery", "hrv", "resting_hr", "sleep_h"];
const KIND = { do: "do", keep: "carry on", ask: "tell me", watch: "watch" } as const;

// bedtime is stored as hours after noon so nights either side of midnight stay in order
const show = (metric: string, v: number | null) =>
  v == null ? "–" : metric === "bedtime" ? `${String(Math.floor(v + 12) % 24).padStart(2, "0")}:${String(Math.round((v % 1) * 60)).padStart(2, "0")}` : `${+v.toFixed(1)}${UNITS[metric] ?? ""}`;

function Spark({ points, today }: { points: { day: string; value: number }[]; today: string }) {
  const max = Math.max(...points.map((p) => p.value), 1);
  // start the scale a little below the lowest day: resting heart rate moves a few beats, invisible on a zero-based bar
  const floor = Math.min(...points.map((p) => p.value), max) * 0.7;
  const w = 100 / 14;
  return (
    <svg viewBox="0 0 100 28" preserveAspectRatio="none" className="spark" role="img" aria-label="Last 14 days">
      {points.map((p) => {
        const i = 13 - Math.round((Date.parse(today) - Date.parse(p.day)) / 86400e3);
        const h = Math.max(1, ((p.value - floor) / (max - floor || 1)) * 26);
        return <rect key={p.day} x={i * w + 0.6} width={w - 1.2} y={28 - h} height={h} rx={1} className={p.day === today ? "now" : ""}><title>{`${p.day}: ${+p.value.toFixed(1)}`}</title></rect>;
      })}
    </svg>
  );
}

function Tile({ m, name, history, today }: { m?: Metric; name: string; history: { day: string; metric: string; value: number }[]; today: string }) {
  const flagged = m && (m.flag === "high" || m.flag === "low");
  return (
    <div className="alert">
      <div className="lab">{NAMES[name]}</div>
      <div className="num">{show(name, m?.value ?? null)}</div>
      <div className="lab">
        {!m ? "no reading" : m.flag === "baseline forming" ? `baseline forming (${m.days} d)` : <>usually {show(name, m.usual)}{flagged && <span className="badge warn" style={{ marginLeft: 6 }}>{m.flag}</span>}</>}
      </div>
      <Spark points={history.filter((h) => h.metric === name)} today={today} />
    </div>
  );
}

const Row = ({ label, value, note }: { label: string; value: React.ReactNode; note?: React.ReactNode }) => (
  <div className="line"><div>{label}{note && <small>{note}</small>}</div><div className="val">{value}</div></div>
);
const Say = ({ children }: { children: React.ReactNode }) => <p className="say">Tell your assistant: <q>{children}</q></p>;

export default async function Today() {
  await requireUser();
  const b = await brief();
  const nav = <p className="nav"><Link href="/timeline">Timeline</Link><Link href="/capabilities">What it can tell</Link><Link href="/settings">Settings</Link></p>;
  if (!b) return <main className="wide"><h1>Today</h1>{nav}<div className="card empty">No device data yet. Connect a device in Settings.</div></main>;

  const { insights: x, metrics, history } = b;
  const whoop = (n: string) => metrics.find((m) => m.metric === n && m.source === "whoop") ?? metrics.find((m) => m.metric === n);
  const meals = b.notes.filter((n) => n.kind === "meal");
  const others = b.notes.filter((n) => n.kind !== "meal");
  const today = x.food?.find((f: { day: string }) => f.day === b.day);
  const guideline = x.training?.guideline_min ?? 0;
  // habits have their own section, so the day's list holds only what applies today
  const today_advice = b.advice.filter((a) => !a.rule.startsWith("habit_"));

  return (
    <main className="wide">
      <h1>Today <span className="sub">{b.day}</span></h1>
      {nav}

      {/* Lead with what to do and the behaviour behind it; the numbers come after as the evidence. */}
      <div className="sect">What to do today</div>
      <div className="stack" style={{ marginTop: 6 }}>
        {today_advice.map((a) => (
          <div className={`card advice ${a.kind}`} key={a.rule}>
            <div className="head"><span className={`badge ${a.kind === "keep" ? "acc" : a.kind === "ask" ? "warn" : "bad"}`}>{KIND[a.kind]}</span>{a.headline}</div>
            <p>{a.action}</p>
            <small>{a.why}</small>
          </div>
        ))}
        {today_advice.length === 0 && <div className="card empty">No recovery reading yet today.</div>}
      </div>

      <div className="sect">Your habits, last 14 days</div>
      <div className="card rows">
        {b.habits.map((h) => (
          <div className="line habit" key={h.habit}>
            <div>
              <span className={`badge ${h.verdict === "bad" ? "bad" : h.verdict === "watch" ? "warn" : h.verdict === "good" ? "acc" : "ok"}`}>{h.verdict === "unknown" ? "not logged" : h.verdict}</span>{h.title}
              <small>{h.how_often}</small>
              <small>{h.cost}</small>
              {h.verdict !== "good" && <small className="change">→ {h.change}</small>}
            </div>
          </div>
        ))}
      </div>

      <div className="sect">The numbers behind it</div>
      <div className="tiles" style={{ marginTop: 6 }}>{HEAD.map((n) => <Tile key={n} name={n} m={whoop(n)} history={history} today={b.day} />)}</div>

      {b.unusual.length > 0 && (
        <>
          <div className="sect">Different from your usual</div>
          <div className="card rows">
            {b.unusual.map((m) => (
              <Row key={m.source + m.metric} label={NAMES[m.metric] ?? m.metric} value={show(m.metric, m.value)}
                note={`usually ${show(m.metric, m.usual)} over your last ${m.days} days · ${Math.abs(m.z ?? 0)} standard deviations ${m.flag === "high" ? "above" : "below"}`} />
            ))}
          </div>
        </>
      )}

      {b.ask_the_user.length > 0 && (
        <>
          <div className="sect">Your assistant wants to know</div>
          <div className="card rows">{b.ask_the_user.map((q) => <div className="line" key={q}><div>{q}</div></div>)}</div>
        </>
      )}

      <div className="cols">
        <section>
          <div className="sect">Sleep, last {x.sleep?.nights ?? 0} nights</div>
          <div className="card rows">
            {x.sleep?.nights ? (
              <>
                <Row label="Average" value={`${x.sleep.avg_hours} h`} note={`you need about ${x.sleep.need_hours} h, by WHOOP's estimate`} />
                <Row label="Sleep debt" value={`${x.sleep.debt_hours} h`} note="shortfall against that need over these nights" />
                <Row label="Usual hours" value={`${x.sleep.avg_bedtime} – ${x.sleep.avg_wake}`} note={`bedtime moves about ${x.sleep.bedtime_spread_min} min night to night, wake time ${x.sleep.wake_spread_min} min`} />
              </>
            ) : <div className="line"><div>No sleep recorded.</div></div>}
          </div>

          <div className="sect">7-day trend</div>
          <div className="card rows">
            {["hrv", "resting_hr", "recovery"].map((n) => {
              const t = x.trend?.[n];
              return t ? <Row key={n} label={NAMES[n]} value={<>{show(n, t.last7)} <span className={`badge ${t.shift === "steady" ? "ok" : "warn"}`}>{t.shift}</span></>} note={`${show(n, t.before)} over the ${t.days_before} days before`} /> : null;
            })}
          </div>
        </section>

        <section>
          <div className="sect">Training, week of {x.training?.week_start}</div>
          <div className="card rows">
            <Row label="Guideline minutes" value={`${guideline} / 150`} note={<>moderate {x.training?.moderate_min} min + 2 × vigorous {x.training?.vigorous_min} min, from heart-rate zones<span className="bar"><span style={{ width: `${Math.min(100, (guideline / 150) * 100)}%` }} /></span></>} />
            <Row label="Sessions WHOOP recorded" value={x.training?.sessions ?? 0} note={`${x.training?.minutes ?? 0} min in total · last week ${x.training?.last_week_sessions} sessions, ${x.training?.last_week_guideline_min} guideline min`} />
            <Row label="Strength sessions logged" value={x.training?.strength_sessions_logged ?? 0} note="lifting barely moves heart rate, so it only counts if you log it" />
          </div>
          {!x.training?.strength_sessions_logged && <Say>Today I did squats 5×5 at 80 kg and bench press 3×8 at 60 kg.</Say>}

          {x.running && (
            <>
              <div className="sect">Running</div>
              <div className="card rows">
                <Row label="VO2max" value={x.running.vo2max} note={`measured ${x.running.measured_on} by Garmin${x.running.vo2max_90_days_earlier ? ` · ${x.running.vo2max_90_days_earlier} ninety days earlier` : ""}`} />
                <Row label="Runs in the last 90 days" value={x.running.runs_last_90_days} note={`last run ${x.running.last_run}`} />
              </div>
            </>
          )}
        </section>
      </div>

      <div className="cols">
        <section>
          <div className="sect">Weight</div>
          {x.weight ? (
            <div className="card rows">
              <Row label="Latest" value={`${x.weight.latest_kg} kg`} note={`${x.weight.latest_on} · ${x.weight.entries} weigh-ins`} />
              <Row label="7-day average" value={x.weight.avg_7d_kg ? `${x.weight.avg_7d_kg} kg` : "–"} note={x.weight.change_kg_per_week != null ? `${x.weight.change_kg_per_week > 0 ? "+" : ""}${x.weight.change_kg_per_week} kg against the week before` : "needs weigh-ins in two different weeks to show a trend"} />
            </div>
          ) : <><div className="card empty">No weight yet.</div><Say>I weighed 72.5 kg this morning.</Say></>}
        </section>

        <section>
          <div className="sect">Food, yesterday and today</div>
          {meals.length ? (
            <div className="card rows">
              {meals.map((n) => <Row key={n.id} label={n.text} value={n.data?.kcal ? `${n.data.kcal} kcal` : ""} note={`${n.at}${n.data?.protein_g ? ` · ${n.data.protein_g} g protein` : ""}`} />)}
              {today && <Row label="Today so far" value={today.kcal ? `${today.kcal} kcal` : "–"} note={`${today.meals} meals${today.protein_g ? ` · ${today.protein_g} g protein` : ""} · estimates, not measurements`} />}
            </div>
          ) : <><div className="card empty">No meals logged.</div><Say>For lunch I had a bowl of beef noodles and an iced tea.</Say></>}
        </section>
      </div>

      {(others.length > 0 || b.facts.length > 0) && (
        <>
          <div className="sect">What you told it</div>
          <div className="card rows">
            {others.map((n) => <Row key={n.id} label={n.text} value={<span className="badge ok">{n.kind}</span>} note={n.at} />)}
            {b.facts.map((f) => <Row key={f.key} label={f.value} value={<span className="badge acc">{f.key}</span>} />)}
          </div>
        </>
      )}

      <p className="note">Flags compare a value with your own previous 28 days from the same device, and appear only once 7 earlier days exist. Sleep belongs to the day you woke up; today&apos;s strain is still accumulating. This page only shows data: to add or correct anything, tell your assistant. Not medical advice.</p>
    </main>
  );
}
