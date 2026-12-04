// The swarm: find every sick workload, give each one its own reflex agent,
// run them in parallel, and make sure no workload has two agents.
//
//   node swarm.mjs --once      one sweep, print a JSON line per incident
//   node swarm.mjs --watch     sweep every SWEEP_SEC seconds until stopped
import { hostname } from "node:os";
import { config } from "../config.js";
import { intake } from "../intake/sift.js";
import type { Board } from "../kube/ops.js";
import { closeMcp, tool } from "../mcp/client.js";
import {
  handleIncident,
  logLooksSick,
  message,
  type Observed,
  type Target,
} from "../reflex/agent.js";
import { renderState, symptomKey } from "../reflex/state.js";
import type { Evidence, IncidentRecord } from "../types.js";
import { evidenceKey } from "./breaker.js";
import { SentinelWatch } from "./sentinel-watch.js";

export const HOLDER = `${hostname()}-${process.pid}`;
const DEDUP_SEC = Number(process.env.DEDUP_SEC ?? 300);
const settled = new Map<string, number>();
/**
 * Forget which incidents were escalated; used between evaluation scenarios.
 */
export const forget = (): void => settled.clear();

/**
 * Failing pods, healthy-looking pods whose log is mostly warnings, and the
 * alarms of the resident sentinels, one target per workload.
 */
export async function detect(
  namespace: string,
  alarms: Target[] = [],
): Promise<Target[]> {
  const [sick, healthy] = await Promise.all([
    tool<Target[]>("list_unhealthy", { namespace }),
    tool<Target[]>("list_healthy", { namespace }),
  ]);
  const taken = new Set(sick.map((s) => s.workload));
  const quiet = healthy.filter((h) => !taken.has(h.workload));
  const logs = await Promise.all(
    quiet.map((h) =>
      tool<{ log: string }>("pod_logs", {
        namespace,
        pod: h.pod,
        tail: 40,
      }).catch((err) => {
        // One unreadable log must not blind the sweep to every other pod.
        console.error(`detect: no log for ${h.pod}: ${message(err)}`);
        return { log: "" };
      }),
    ),
  );
  const anomalies = quiet.filter(
    (h, i) =>
      logLooksSick(logs[i]?.log ?? "") &&
      !taken.has(h.workload) &&
      taken.add(h.workload),
  );
  const raised = alarms.filter(
    (a) => !taken.has(a.workload) && taken.add(a.workload),
  );
  return [...sick, ...anomalies, ...raised];
}

/** Run `task` over `items` with at most `limit` in flight. */
export async function pool<T, R>(
  items: T[],
  limit: number,
  task: (item: T) => Promise<R>,
): Promise<R[]> {
  const out: R[] = new Array(items.length);
  let next = 0;
  const worker = async (): Promise<void> => {
    while (next < items.length) {
      const i = next++;
      out[i] = await task(items[i] as T);
    }
  };
  await Promise.all(
    Array.from({ length: Math.min(limit, items.length) }, worker),
  );
  return out;
}

/** A record for an incident whose agent failed before it could act. */
function failed(t: Target, err: unknown): IncidentRecord {
  return {
    fingerprint: "",
    workload: t.workload,
    reason: t.reason,
    faultClass: "unknown",
    classProbability: 0,
    injectionProbability: 0,
    runbook: null,
    runbookProbability: 0,
    action: "escalate",
    executed: false,
    recovered: null,
    escalatedTo: "human",
    why:
      `reflex agent failed before acting (${message(err)}); ` +
      "nothing changed",
    state: "",
    reasonAnswer: "",
    ms: { total: 0 },
    decisionCalls: 0,
  };
}

interface Seen {
  t: Target;
  e?: Evidence;
  key?: string;
  board?: Board;
  err?: unknown;
}

/**
 * The incidents of one common cause become one page: the first workload is
 * the lead and pages a person, the rest are recorded as part of its group.
 * No decision model is asked and nothing is changed.
 */
async function grouped(key: string, group: Seen[], board: Board) {
  const lead = group[0]!;
  const page = await tool<Board>("post_evidence", {
    key,
    workload: lead.t.workload,
    holder: HOLDER,
    claim: true,
  });
  return group.map((s, i): IncidentRecord => {
    const e = s.e!;
    const d = intake({
      namespace: e.namespace,
      workload: e.workload,
      reason: symptomKey(e),
      log: e.log,
    });
    const acted = page.acted.length
      ? `; already changed automatically: ${page.acted.join(", ")}`
      : "";
    return {
      fingerprint: d.fingerprint,
      workload: e.workload,
      reason: symptomKey(e),
      faultClass: "unknown",
      classProbability: 0,
      injectionProbability: 0,
      runbook: null,
      runbookProbability: 0,
      action: "escalate",
      executed: false,
      recovered: null,
      escalatedTo: i === 0 && page.claimed ? "human" : "group",
      why:
        `common cause: the same evidence on ${page.workloads.join(", ")} ` +
        `within ${config.breakerWindowSec}s; no automatic action${acted}`,
      state: renderState(e, d),
      reasonAnswer: "",
      ms: { total: 0 },
      decisionCalls: 0,
      group: {
        key,
        workloads: page.workloads,
        acted: page.acted,
        lead: page.claimed ? lead.t.workload : page.pagedBy,
      },
    };
  });
}

export async function sweep(
  namespace: string = config.watchNamespace,
  watch?: SentinelWatch,
): Promise<IncidentRecord[]> {
  const now = Date.now();
  const targets = (await detect(namespace, watch?.take() ?? [])).filter(
    (t) => {
      // An incident that was escalated stays escalated; do not page twice.
      const at = settled.get(`${t.workload}/${t.reason}`);
      return !at || now - at > DEDUP_SEC * 1000;
    },
  );

  // Look at every incident before anyone acts, and post what was seen on
  // the common-cause board, where agents in other processes see it too.
  const seen: Seen[] = await pool(
    targets,
    config.swarmConcurrency,
    async (t): Promise<Seen> => {
      try {
        const e = await tool<Evidence>("describe_incident", {
          namespace: t.namespace,
          pod: t.pod,
          reason_hint: t.reason,
        });
        const d = intake({
          namespace: e.namespace,
          workload: e.workload,
          reason: symptomKey(e),
          log: e.log,
        });
        const key = evidenceKey(e, d);
        const board = config.breaker
          ? await tool<Board>("post_evidence", {
              key,
              workload: t.workload,
              holder: HOLDER,
            })
          : undefined;
        return { t, e, key, board };
      } catch (err) {
        return { t, err };
      }
    },
  );

  const records: IncidentRecord[] = seen
    .filter((s) => s.err !== undefined)
    .map((s) => failed(s.t, s.err));
  const singles: Seen[] = [];
  const byKey = new Map<string, Seen[]>();
  for (const s of seen.filter((x) => x.e))
    byKey.set(s.key!, [...(byKey.get(s.key!) ?? []), s]);
  for (const [key, group] of byKey) {
    // The last of this sweep to post saw everyone before it.
    const board = group
      .map((s) => s.board)
      .reduce<Board | undefined>(
        (a, b) =>
          b && (!a || b.workloads.length > a.workloads.length) ? b : a,
        undefined,
      );
    if (board && board.workloads.length >= config.breakerWorkloads) {
      group.sort((a, b) => a.t.workload.localeCompare(b.t.workload));
      try {
        records.push(...(await grouped(key, group, board)));
      } catch (err) {
        records.push(...group.map((s) => failed(s.t, err)));
      }
    } else singles.push(...group);
  }

  const handled = await pool(
    singles,
    config.swarmConcurrency,
    async (s): Promise<IncidentRecord | null> => {
      const t = s.t;
      try {
        const key = `${t.namespace}/${t.workload}`;
        const lease = await tool<{ acquired: boolean; holder: string }>(
          "acquire_lease",
          { key, holder: HOLDER, ttl_sec: config.verifyTimeoutSec + 30 },
        );
        if (!lease.acquired) return null;
        const observed: Observed = { e: s.e!, key: s.key!, holder: HOLDER };
        return await handleIncident(t, observed);
      } catch (err) {
        // Whatever went wrong, the incident is not dropped: it is handed
        // to a person with what is known.
        return failed(t, err);
      }
    },
  );
  records.push(...handled.filter((r): r is IncidentRecord => r !== null));
  for (const r of records)
    if (!r.recovered) settled.set(`${r.workload}/${r.reason}`, Date.now());
  return records;
}

export function summarise(r: IncidentRecord): string {
  const outcome = r.executed
    ? r.recovered
      ? "recovered"
      : "NOT recovered"
    : r.escalatedTo === "group"
      ? `grouped under ${r.group?.lead ?? "?"}`
      : `escalated to ${r.escalatedTo}`;
  return (
    `${r.workload.padEnd(14)} ${r.reason.padEnd(17)} ${(r.runbook ?? "-").padEnd(16)} p=${r.runbookProbability.toFixed(2)} ` +
    `inj=${r.injectionProbability.toFixed(2)} ${r.action.padEnd(15)} ${outcome} (${r.ms.total}ms)`
  );
}

/** One completed sweep renews the heartbeat the dead man's switch reads. */
export const heartbeat = (): Promise<unknown> =>
  tool("acquire_lease", {
    key: "heartbeat/dispatcher",
    holder: HOLDER,
    ttl_sec: config.heartbeatTtlSec,
  });

if (
  process.argv[1]?.endsWith("swarm.mjs") ||
  process.argv[1]?.endsWith("dispatcher.js")
) {
  if (process.argv.includes("--load-only")) process.exit(0);
  const watching = process.argv.includes("--watch");
  const everySec = Number(process.env.SWEEP_SEC ?? 5);
  const watch =
    watching && config.sentinels
      ? new SentinelWatch(config.watchNamespace)
      : undefined;
  const stop = watch?.start();
  do {
    try {
      const records = await sweep(config.watchNamespace, watch);
      for (const r of records) {
        console.error(summarise(r));
        console.log(JSON.stringify(r));
      }
      await heartbeat();
    } catch (err) {
      // The sweep failed as a whole: no MCP server, no API server. Say so
      // and try again. No heartbeat is written, so if this goes on, the
      // watcher pages a person.
      console.error(
        JSON.stringify({
          at: new Date().toISOString(),
          sweepFailed: message(err),
        }),
      );
    }
    if (watching) await new Promise((r) => setTimeout(r, everySec * 1000));
  } while (watching);
  stop?.();
  await closeMcp();
}
