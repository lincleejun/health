"use client";

import { useState } from "react";
import type { Point, Range } from "@/lib/stress";

const W = 720, H = 300, L = 30, R = 10, T = 10, B = 24;
const BIN_S = { day: 180, week: 3600, month: 86400 };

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

export function StressChart({ points, range, start, days, t0, t1 }: { points: Point[]; range: Range; start: string; days: number; t0: number; t1: number }) {
  const [hover, setHover] = useState<Point | null>(null);
  // a bin is drawn at its middle (a day's mean sits over that day, not on its left edge)
  const x = (t: number) => L + ((t + (range === "day" ? 0 : BIN_S[range] / 2) - t0) / (t1 - t0)) * (W - L - R);
  const y = (v: number) => T + (1 - v / 100) * (H - T - B);

  // Split at gaps (watch not worn) so the line never bridges time that was not measured
  const runs: Point[][] = [];
  for (const p of points) {
    const run = runs.at(-1);
    if (run && p.t - run.at(-1)!.t <= BIN_S[range] * 2) run.push(p);
    else runs.push([p]);
  }
  const line = (run: Point[]) => run.map((p, i) => `${i ? "L" : "M"}${x(p.t).toFixed(1)} ${y(p.v).toFixed(1)}`).join("");

  function onMove(e: React.PointerEvent<SVGSVGElement>) {
    const box = e.currentTarget.getBoundingClientRect();
    const px = ((e.clientX - box.left) / box.width) * W;
    let best: Point | null = null;
    for (const p of points) if (!best || Math.abs(x(p.t) - px) < Math.abs(x(best.t) - px)) best = p;
    setHover(best);
  }

  return (
    <div className="chart">
      <svg viewBox={`0 0 ${W} ${H}`} role="img" aria-label="Stress over time" onPointerMove={onMove} onPointerLeave={() => setHover(null)}>
        {[0, 25, 50, 75, 100].map((v) => (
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
        {hover && (
          <>
            <line x1={x(hover.t)} x2={x(hover.t)} y1={T} y2={H - B} className="cross" />
            <circle cx={x(hover.t)} cy={y(hover.v)} r={4.5} className="dot ring" />
          </>
        )}
      </svg>
      {hover && (
        <div className="tooltip" style={{ left: `${(x(hover.t) / W) * 100}%`, transform: `translateX(${x(hover.t) > W / 2 ? "calc(-100% - 10px)" : "10px"})` }}>
          <b>{hover.v}</b> {hover.label}
        </div>
      )}
    </div>
  );
}
