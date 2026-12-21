"use client";

import { useState } from "react";
import type { Episode, Point, Range } from "@/lib/timeline";

const W = 720, H = 300, L = 30, R = 10, T = 10, B = 24;

// x-axis ticks as [fraction of the period, label]. Pure calendar math on the start date; the server already
// resolved the timezone. ponytail: on the two DST-change days the hour ticks of the day view are off by one hour.
function ticks(range: Range, start: string, days: number): [number, string][] {
  if (range === "day") return [0, 3, 6, 9, 12, 15, 18, 21, 24].map((h) => [h / 24, `${h}:00`]);
  const day = (i: number) => new Date(Date.parse(start) + i * 86400e3);
  const all = Array.from({ length: days }, (_, i) => i);
  if (range === "week")
    return all.map((i) => [i / days, day(i).toLocaleDateString("en", { weekday: "short", day: "numeric", timeZone: "UTC" })]);
  return all.filter((i) => i % 5 === 0 && i < days - 2).map((i) => [i / days, day(i).toLocaleDateString("en", { month: "short", day: "numeric", timeZone: "UTC" })]);
}

type Props = { points: Point[]; episodes: Episode[]; range: Range; start: string; days: number; t0: number; t1: number; binSeconds: number; yMax: number };

export function TimelineChart({ points, episodes, range, start, days, t0, t1, binSeconds, yMax }: Props) {
  const [hover, setHover] = useState<{ p: Point | null; ep: Episode | null; px: number } | null>(null);
  const px = (t: number) => L + ((t - t0) / (t1 - t0)) * (W - L - R);
  // a bin is drawn at its middle (a day's mean sits over that day, not on its left edge)
  const x = (t: number) => px(t + (range === "day" ? 0 : binSeconds / 2));
  const y = (v: number) => T + (1 - v / yMax) * (H - T - B);

  // Split at gaps (watch not worn) so the line never bridges time that was not measured
  const runs: Point[][] = [];
  for (const p of points) {
    const run = runs.at(-1);
    if (run && p.t - run.at(-1)!.t <= binSeconds * 2) run.push(p);
    else runs.push([p]);
  }
  const line = (run: Point[]) => run.map((p, i) => `${i ? "L" : "M"}${x(p.t).toFixed(1)} ${y(p.v).toFixed(1)}`).join("");
  const bands = range === "month" ? [] : episodes; // a month is too wide for minute-long bands; the list below still has them

  function onMove(e: React.PointerEvent<SVGSVGElement>) {
    const box = e.currentTarget.getBoundingClientRect();
    const at = ((e.clientX - box.left) / box.width) * W;
    let p: Point | null = null;
    for (const q of points) if (!p || Math.abs(x(q.t) - at) < Math.abs(x(p.t) - at)) p = q;
    if (p && Math.abs(x(p.t) - at) > 24) p = null; // nothing measured near the pointer
    const ep = bands.find((b) => at >= px(b.t0) - 2 && at <= px(b.t1) + 2 && b.kind !== "sleep") ?? bands.find((b) => at >= px(b.t0) && at <= px(b.t1)) ?? null;
    setHover(p || ep ? { p, ep, px: p ? x(p.t) : at } : null);
  }

  return (
    <div className="chart">
      <svg viewBox={`0 0 ${W} ${H}`} role="img" aria-label="Chart over time" onPointerMove={onMove} onPointerLeave={() => setHover(null)}>
        {bands.map((b) => (
          <rect key={`${b.source}${b.t0}`} x={Math.max(L, px(b.t0))} width={Math.max(2, Math.min(W - R, px(b.t1)) - Math.max(L, px(b.t0)))} y={T} height={H - T - B} className={`band ${b.kind}`} />
        ))}
        {Array.from({ length: 5 }, (_, i) => (yMax / 4) * i).map((v) => (
          <g key={v}>
            <line x1={L} x2={W - R} y1={y(v)} y2={y(v)} className="grid" />
            <text x={L - 6} y={y(v) + 4} textAnchor="end" className="tick">{v}</text>
          </g>
        ))}
        {ticks(range, start, days).map(([f, label]) => (
          <text key={f} x={L + f * (W - L - R)} y={H - 6} textAnchor={f === 0 ? "start" : f === 1 ? "end" : "middle"} className="tick">{label}</text>
        ))}
        {runs.map((run) => (
          <g key={run[0].t}>
            {run.length > 1 && <path d={`${line(run)}L${x(run.at(-1)!.t).toFixed(1)} ${y(0)}L${x(run[0].t).toFixed(1)} ${y(0)}Z`} className="area" />}
            {run.length > 1 ? <path d={line(run)} className="series" /> : <circle cx={x(run[0].t)} cy={y(run[0].v)} r={3} className="dot" />}
          </g>
        ))}
        {hover && <line x1={hover.px} x2={hover.px} y1={T} y2={H - B} className="cross" />}
        {hover?.p && <circle cx={x(hover.p.t)} cy={y(hover.p.v)} r={4.5} className="dot ring" />}
      </svg>
      {hover && (
        <div className="tooltip" style={{ left: `${(hover.px / W) * 100}%`, transform: `translateX(${hover.px > W / 2 ? "calc(-100% - 10px)" : "10px"})` }}>
          {hover.p && <div><b>{hover.p.v}</b> {hover.p.label}</div>}
          {hover.ep && <div>{hover.ep.label} · {hover.ep.start.slice(-5)}–{hover.ep.end}</div>}
        </div>
      )}
    </div>
  );
}
