// What does a resident sentinel cost? A reflex agent's memory is freed when
// its incident ends; a sentinel's is held for as long as its workload runs.
// Create N sentinels, feed each a full baseline of windows of a realistic
// log, and measure the heap they keep and the time one window takes.
//   node --expose-gc bench-sentinel-mem.mjs 1 100 1000 10000
import { Sentinel, SENTINEL } from "../swarm/sentinel.js";

const sizes = process.argv
  .slice(2)
  .map(Number)
  .filter((n) => n > 0);
const gc = (): void => {
  (globalThis as { gc?: () => void }).gc?.();
};
// One window of a feed handler: twenty ticks and two ordinary lines.
const window = (from: number): string =>
  [
    ...Array.from(
      { length: 2 * SENTINEL.windowSec },
      (_, i) =>
        `09:00:${String(i % 60).padStart(2, "0")} md tick seq=${from + i} sym=TXF px=${17250 + (i % 7)}`,
    ),
    "09:00:05 INFO metrics exported to /metrics",
    "09:00:07 INFO session heartbeat ok",
  ].join("\n");

const rows = [];
for (const n of sizes.length > 0 ? sizes : [1, 100, 1000, 10000]) {
  gc();
  const before = process.memoryUsage().heapUsed;
  const sentinels = Array.from(
    { length: n },
    (_, i) => new Sentinel(`w${i}`, "md tick"),
  );
  let observed = 0;
  const t0 = performance.now();
  for (let k = 0; k < SENTINEL.keepWindows; k++)
    for (const s of sentinels) {
      s.observe("pod", window(k * 100), SENTINEL.windowSec);
      observed += 1;
    }
  const ms = performance.now() - t0;
  gc();
  const kept = process.memoryUsage().heapUsed - before;
  rows.push({
    sentinels: n,
    windows_each: SENTINEL.keepWindows,
    heap_kept_kb: Math.round(kept / 1024),
    kb_per_sentinel: Number((kept / 1024 / n).toFixed(2)),
    us_per_window: Number(((ms * 1000) / observed).toFixed(1)),
    all_ready: sentinels.every((s) => s.ready),
  });
  console.error(JSON.stringify(rows.at(-1)));
  sentinels.length = 0;
}
console.log(
  JSON.stringify(
    {
      node: process.version,
      window_sec: SENTINEL.windowSec,
      lines_per_window: 2 * SENTINEL.windowSec + 2,
      rows,
    },
    null,
    1,
  ),
);
