// Dead man's switch for the dispatcher. Every completed sweep renews a
// Lease; this watcher reads it and pages a person when it has not been
// renewed for HEARTBEAT_STALE_SEC seconds. A dispatcher that crashed, hung,
// lost its MCP server or lost its credentials falls silent, and silence is
// the one failure the dispatcher cannot report about itself.
//
// The watcher runs in its own process (in the cluster, its own pod) and
// reads the Lease from the Kubernetes API directly, not through the MCP
// server, so it does not depend on anything the dispatcher depends on
// except the API server. On a one-node cluster it still shares the node's
// fate; in production it runs elsewhere, or the heartbeat goes to an
// external dead man's switch service.
//
//   node heartbeat-watch.mjs     check every WATCH_SEC seconds, forever
import { config } from "../config.js";
import { kube, KubeError } from "../kube/api.js";
import { leaseName } from "../kube/ops.js";

export const HEARTBEAT_LEASE = leaseName("heartbeat/dispatcher");

export interface Heartbeat {
  /** Seconds since the last renewal, or null if there never was one. */
  ageSec: number | null;
  holder: string;
}

export async function readHeartbeat(): Promise<Heartbeat> {
  try {
    const lease = await kube(
      "GET",
      `/apis/coordination.k8s.io/v1/namespaces/${config.leaseNamespace}` +
        `/leases/${HEARTBEAT_LEASE}`,
    );
    const at = Date.parse(lease.spec?.renewTime ?? "");
    return {
      ageSec: Number.isFinite(at) ? (Date.now() - at) / 1000 : null,
      holder: lease.spec?.holderIdentity ?? "",
    };
  } catch (e) {
    if (e instanceof KubeError && e.status === 404)
      return { ageSec: null, holder: "" };
    throw e;
  }
}

export interface Page {
  at: string;
  source: "heartbeat-watch";
  escalatedTo: "human";
  why: string;
}

/** A page if the heartbeat is stale, missing or unreadable, else null. */
export async function check(
  staleSec: number = config.heartbeatStaleSec,
): Promise<Page | null> {
  let why = "";
  try {
    const hb = await readHeartbeat();
    if (hb.ageSec === null)
      why = "no dispatcher heartbeat has ever been written";
    else if (hb.ageSec > staleSec)
      why =
        `no dispatcher heartbeat for ${Math.round(hb.ageSec)} s ` +
        `(last from ${hb.holder}); incidents are not being handled`;
  } catch (err) {
    why = `cannot read the dispatcher heartbeat: ${
      err instanceof Error ? err.message : String(err)
    }`.slice(0, 200);
  }
  return why
    ? {
        at: new Date().toISOString(),
        source: "heartbeat-watch",
        escalatedTo: "human",
        why,
      }
    : null;
}

if (process.argv[1]?.endsWith("heartbeat-watch.mjs")) {
  const everySec = Number(process.env.WATCH_SEC ?? 5);
  let paging = false;
  for (;;) {
    const page = await check();
    // One page per outage, and one line when the heartbeat returns.
    if (page && !paging) console.log(JSON.stringify(page));
    if (!page && paging)
      console.log(
        JSON.stringify({ at: new Date().toISOString(), resolved: true }),
      );
    paging = page !== null;
    await new Promise((r) => setTimeout(r, everySec * 1000));
  }
}
