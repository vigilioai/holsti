// Keeps one sentinel per workload that declares a steady log line, feeds
// each one window of log every SENTINEL.windowSec seconds, and holds the
// alarms until the next sweep takes them.
import { tool } from "../mcp/client.js";
import type { Target } from "../reflex/agent.js";
import { Sentinel, SENTINEL } from "./sentinel.js";

export class SentinelWatch {
  private sentinels = new Map<string, Sentinel>();
  private alarms = new Map<string, Target>();
  /** Every alarm ever raised, for the evaluation's false-alarm count. */
  readonly raised: Target[] = [];

  constructor(readonly namespace: string) {}

  /** Whether the sentinel of `workload` has learned a baseline yet. */
  ready(workload: string): boolean {
    return this.sentinels.get(workload)?.ready ?? false;
  }

  async tick(): Promise<void> {
    const healthy = await tool<Target[]>("list_healthy", {
      namespace: this.namespace,
    });
    await Promise.all(
      healthy
        // A window that includes the container's start says nothing about
        // its rate.
        .filter(
          (h) => h.steady && (h.ageSec ?? 0) >= SENTINEL.windowSec + 2,
        )
        .map(async (h) => {
          let s = this.sentinels.get(h.workload);
          if (!s || s.steady !== h.steady) {
            s = new Sentinel(h.workload, h.steady!);
            this.sentinels.set(h.workload, s);
          }
          const { log } = await tool<{ log: string }>("pod_logs", {
            namespace: this.namespace,
            pod: h.pod,
            tail: 500,
            since_sec: SENTINEL.windowSec,
          });
          const alarm = s.observe(h.pod, log, SENTINEL.windowSec);
          if (alarm) {
            const target = { ...h, reason: "RateDrop", alarm };
            this.alarms.set(h.workload, target);
            this.raised.push(target);
          }
        }),
    );
  }

  /** The alarms waiting for the next sweep, without taking them. */
  peek(): Target[] {
    return [...this.alarms.values()];
  }

  /** The alarms raised since the last call, one per workload. */
  take(): Target[] {
    const out = [...this.alarms.values()];
    this.alarms.clear();
    return out;
  }

  /** Tick every window until the returned function is called. */
  start(): () => void {
    let busy = false;
    const timer = setInterval(async () => {
      if (busy) return;
      busy = true;
      try {
        await this.tick();
      } catch (err) {
        console.error(
          `sentinels: ${err instanceof Error ? err.message : String(err)}`,
        );
      } finally {
        busy = false;
      }
    }, SENTINEL.windowSec * 1000);
    return () => clearInterval(timer);
  }
}
