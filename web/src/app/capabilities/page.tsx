import Link from "next/link";
import { rows } from "@/lib/brief";
import { requireUser } from "@/lib/session";

// Depends on the session and on live data, so don't prerender
export const instant = false;

// What the system can answer, from which signal, and what is waiting for a sensor or for something to be logged.
export default async function Capabilities() {
  await requireUser();
  const all = (await rows("SELECT capability, signal, source, status FROM app.capability")) as { capability: string; signal: string; source: string; status: string }[];
  const groups = [
    ["Live", all.filter((c) => c.status === "live")],
    ["Learning", all.filter((c) => c.status.startsWith("learning"))],
    ["Waiting", all.filter((c) => c.status.startsWith("waiting"))],
  ] as const;
  return (
    <main className="wide">
      <p><Link href="/">← Today</Link></p>
      <h1>What it can tell</h1>
      {groups.map(([name, list]) => list.length > 0 && (
        <section key={name}>
          <div className="sect">{name}</div>
          <div className="card rows">
            {list.map((c) => (
              <div className="line" key={c.capability}>
                <div>{c.capability}<small>{c.signal}</small><small>{c.source}{c.status !== "live" && ` · ${c.status}`}</small></div>
              </div>
            ))}
          </div>
        </section>
      ))}
      <p className="note">Direct signals are measured by the device. Indirect ones are inferred from several direct signals against your own history, so they need days of data before they mean anything.</p>
    </main>
  );
}
