// A sentinel stays with one workload for as long as the workload exists. A
// reflex agent lives for one incident and knows nothing about yesterday; a
// sentinel learns what normal looks like on its own patch. Every window it
// counts how often the workload's steady log line appeared, keeps the rates
// of recent healthy windows as its baseline, and raises an alarm when that
// line stays far below the baseline for several windows in a row.
//
// That is what a market data feed looks like when it slows down without
// printing a single warning: the pod is Running and Ready, every line in
// its log is an ordinary tick, and the only symptom is that there are ten
// times fewer of them.
//
// Only a line the workload declares steady is watched, through the pod
// annotation oncall.holsti/steady (a substring of the line). Order flow,
// for example, is not steady: it follows the market, and a quiet hour is
// not a fault. A sentinel that guessed which lines are steady would page
// people for lunch breaks.
import { distill } from "../intake/sift.js";

export interface RateAlarm {
  workload: string;
  pod: string;
  /** The steady line with its variable parts masked. */
  template: string;
  sample: string;
  baselinePerSec: number;
  nowPerSec: number;
  quietSec: number;
}

export const SENTINEL = {
  /** Length of one counting window. */
  windowSec: Number(process.env.SENTINEL_WINDOW_SEC ?? 10),
  /** Healthy windows seen before the baseline is trusted. */
  learnWindows: Number(process.env.SENTINEL_LEARN ?? 6),
  /** The baseline is the median of this many recent healthy windows. */
  keepWindows: 12,
  /** A line rarer than this per second is not a steady signal. */
  minPerSec: 0.2,
  /** Alarm when the rate falls under this fraction of the baseline... */
  dropRatio: 0.3,
  /** ...for this many windows in a row. */
  holdWindows: 3,
};

const median = (xs: number[]): number => {
  const s = [...xs].sort((a, b) => a - b);
  const m = Math.floor(s.length / 2);
  return s.length % 2 ? s[m]! : (s[m - 1]! + s[m]!) / 2;
};

export class Sentinel {
  /** Healthy per-pod rates of each steady template, newest last. */
  private rates = new Map<string, number[]>();
  /** Consecutive low windows, per pod and template. */
  private low = new Map<string, number>();
  private samples = new Map<string, string>();

  constructor(
    readonly workload: string,
    readonly steady: string,
  ) {}

  /** True once some steady template has a baseline to compare against. */
  get ready(): boolean {
    return [...this.rates.values()].some(
      (h) => h.length >= SENTINEL.learnWindows,
    );
  }

  baseline(template: string): number {
    return median(this.rates.get(template) ?? [0]);
  }

  /**
   * One window of one pod's log, `seconds` long. Returns an alarm when a
   * steady line has stayed low for holdWindows windows, otherwise null.
   */
  observe(pod: string, log: string, seconds: number): RateAlarm | null {
    const counts = new Map<string, number>();
    for (const t of distill(log, 50).templates) {
      if (!t.sample.includes(this.steady)) continue;
      counts.set(t.pattern, (counts.get(t.pattern) ?? 0) + t.count);
      this.samples.set(t.pattern, t.sample);
    }
    let alarm: RateAlarm | null = null;
    const templates = new Set([...this.rates.keys(), ...counts.keys()]);
    for (const template of templates) {
      const rate = (counts.get(template) ?? 0) / seconds;
      const history = this.rates.get(template) ?? [];
      const base = history.length > 0 ? median(history) : 0;
      const trusted =
        history.length >= SENTINEL.learnWindows &&
        base >= SENTINEL.minPerSec;
      const key = `${pod}\n${template}`;
      if (trusted && rate < SENTINEL.dropRatio * base) {
        // A window that looks like the fault is not learned, or a slow
        // drift would teach the sentinel that slow is normal.
        const n = (this.low.get(key) ?? 0) + 1;
        this.low.set(key, n);
        if (n >= SENTINEL.holdWindows)
          alarm = {
            workload: this.workload,
            pod,
            template,
            sample: this.samples.get(template) ?? template,
            baselinePerSec: Number(base.toFixed(2)),
            nowPerSec: Number(rate.toFixed(2)),
            quietSec: n * seconds,
          };
        continue;
      }
      this.low.delete(key);
      history.push(rate);
      if (history.length > SENTINEL.keepWindows) history.shift();
      this.rates.set(template, history);
    }
    return alarm;
  }
}

/** The sentence the decision model and the person read for a rate alarm. */
export function describeAlarm(a: RateAlarm): string {
  const line = a.sample.replace(/^\d{2}:\d{2}:\d{2}(\.\d+)?\s+/, "");
  return (
    "Steady log line slowed down without any warning: " +
    `"${line.slice(0, 160)}" arrives ${a.nowPerSec} times per second, ` +
    `usually ${a.baselinePerSec}, ` +
    `for ${a.quietSec} seconds`
  );
}
