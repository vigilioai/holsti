// Everything the agents may see or do in the cluster. Reads build an
// Evidence record; writes are the three reversible actions the runbooks
// allow. There is deliberately no delete here: an operation that does not
// exist cannot be talked into running.
import { config } from "../config.js";
import { fnv1a64 } from "../intake/sift.js";
import type { Evidence } from "../types.js";
import { kube, KubeError } from "./api.js";

const WAITING_FAULTS = new Set([
  "ImagePullBackOff",
  "ErrImagePull",
  "InvalidImageName",
  "CrashLoopBackOff",
  "CreateContainerConfigError",
]);
const NOT_READY_GRACE_SEC = 20;
const age = (iso?: string): number =>
  iso ? (Date.now() - Date.parse(iso)) / 1000 : 0;
const seg = encodeURIComponent;
const pods = (ns: string): string => `/api/v1/namespaces/${seg(ns)}/pods`;
const apps = (ns: string, kind: string): string =>
  `/apis/apps/v1/namespaces/${seg(ns)}/${kind}`;

export interface Unhealthy {
  namespace: string;
  workload: string;
  pod: string;
  reason: string;
  /** Seconds since the container started; healthy pods only. */
  ageSec?: number;
  /** The log line this workload declares steady, for its sentinel. */
  steady?: string;
}

/** Pod annotation naming a log line that should arrive at a steady rate. */
export const STEADY = "oncall.holsti/steady";

/**
 * Primary symptom of a pod, or "" when the cluster considers it healthy.
 */
function symptom(pod: any): string {
  const cs = pod.status?.containerStatuses?.[0];
  const waiting = cs?.state?.waiting?.reason as string | undefined;
  if (waiting && WAITING_FAULTS.has(waiting)) return waiting;
  const scheduled = pod.status?.conditions?.find(
    (c: any) => c.type === "PodScheduled",
  );
  if (scheduled?.status === "False" && scheduled.reason === "Unschedulable")
    return "Unschedulable";
  if (cs?.state?.terminated && cs.state.terminated.exitCode !== 0)
    return cs.state.terminated.reason ?? "Error";
  const ready = pod.status?.conditions?.find(
    (c: any) => c.type === "Ready",
  );
  if (
    pod.status?.phase === "Running" &&
    ready?.status === "False" &&
    age(ready.lastTransitionTime) > NOT_READY_GRACE_SEC
  ) {
    return "NotReady";
  }
  return "";
}

const workloadOf = (pod: any): string =>
  pod.metadata?.labels?.app ??
  String(pod.metadata?.name ?? "").replace(/-[a-z0-9]+-[a-z0-9]+$/, "");

/**
 * One entry per unhealthy workload, not per pod: replicas share a cause.
 */
export async function listUnhealthy(
  namespace: string,
): Promise<Unhealthy[]> {
  const list = await kube(`GET`, pods(namespace));
  const seen = new Map<string, Unhealthy>();
  for (const pod of list.items ?? []) {
    if (pod.metadata?.deletionTimestamp) continue;
    const reason = symptom(pod);
    const workload = workloadOf(pod);
    if (reason && !seen.has(workload))
      seen.set(workload, {
        namespace,
        workload,
        pod: pod.metadata.name,
        reason,
      });
  }
  return [...seen.values()];
}

/** Pods the cluster calls healthy; their logs may still say otherwise. */
export async function listHealthy(namespace: string): Promise<Unhealthy[]> {
  const list = await kube("GET", pods(namespace));
  return (list.items ?? [])
    .filter(
      (p: any) =>
        !p.metadata?.deletionTimestamp &&
        p.status?.phase === "Running" &&
        symptom(p) === "",
    )
    .map((p: any) => {
      const started =
        p.status?.containerStatuses?.[0]?.state?.running?.startedAt;
      const steady = p.metadata?.annotations?.[STEADY];
      return {
        namespace,
        workload: workloadOf(p),
        pod: p.metadata.name,
        reason: "LogAnomaly",
        ageSec: Math.round(age(started)),
        ...(steady ? { steady: String(steady) } : {}),
      };
    });
}

export async function podLogs(
  namespace: string,
  pod: string,
  tail = 200,
  previous = false,
  sinceSec = 0,
): Promise<string> {
  const q =
    `tailLines=${tail}${previous ? "&previous=true" : ""}` +
    (sinceSec > 0 ? `&sinceSeconds=${sinceSec}` : "");
  try {
    return await kube<string>(
      "GET",
      `${pods(namespace)}/${seg(pod)}/log?${q}`,
    );
  } catch (e) {
    if (e instanceof KubeError && e.status === 400) return "";
    throw e;
  }
}

export async function podEvents(
  namespace: string,
  pod: string,
): Promise<string[]> {
  const list = await kube(
    "GET",
    `/api/v1/namespaces/${seg(namespace)}/events?fieldSelector=` +
      seg(`involvedObject.name=${pod}`),
  );
  const seen = new Set<string>();
  for (const e of list.items ?? [])
    if (e.type === "Warning")
      seen.add(`${e.reason}: ${String(e.message).slice(0, 200)}`);
  return [...seen].slice(-6);
}

interface History {
  revision: number;
  revisions: number;
  secondsSinceRollout: number | null;
  sets: any[];
}

export async function rolloutHistory(
  namespace: string,
  deployment: string,
): Promise<History> {
  const all = await kube("GET", apps(namespace, "replicasets"));
  const sets = (all.items ?? [])
    .filter((rs: any) =>
      rs.metadata?.ownerReferences?.some(
        (o: any) => o.kind === "Deployment" && o.name === deployment,
      ),
    )
    .sort((a: any, b: any) => rev(a) - rev(b));
  const newest = sets.at(-1);
  return {
    revision: newest ? rev(newest) : 0,
    revisions: sets.length,
    secondsSinceRollout:
      sets.length > 1 && newest
        ? Math.round(age(newest.metadata.creationTimestamp))
        : null,
    sets,
  };
}
const rev = (rs: any): number =>
  Number(
    rs.metadata?.annotations?.["deployment.kubernetes.io/revision"] ?? 0,
  );

export async function describe(
  namespace: string,
  podName: string,
  reasonHint = "",
): Promise<Evidence> {
  const pod = await kube("GET", `${pods(namespace)}/${seg(podName)}`);
  const cs = pod.status?.containerStatuses?.[0];
  const container = pod.spec?.containers?.[0];
  const workload = workloadOf(pod);
  const last = cs?.lastState?.terminated ?? cs?.state?.terminated;
  const [history, events, current] = await Promise.all([
    rolloutHistory(namespace, workload),
    podEvents(namespace, podName),
    podLogs(namespace, podName),
  ]);
  // A container that is waiting to restart has an empty current log; the
  // reason it died is in the previous one.
  const log =
    current.trim() === "" && (cs?.restartCount ?? 0) > 0
      ? await podLogs(namespace, podName, 200, true)
      : current;
  const limit = container?.resources?.limits?.memory as string | undefined;
  return {
    namespace,
    workload,
    pod: podName,
    phase: pod.status?.phase ?? "Unknown",
    ready:
      pod.status?.conditions?.some(
        (c: any) => c.type === "Ready" && c.status === "True",
      ) ?? false,
    reason: symptom(pod) || reasonHint || "Healthy",
    lastTerminated: last
      ? `${last.reason ?? "Error"} exit ${last.exitCode}`
      : "",
    exitCode: last?.exitCode ?? null,
    restarts: cs?.restartCount ?? 0,
    image: container?.image ?? "",
    memoryLimitMi: limit ? toMi(limit) : null,
    revision: history.revision,
    revisions: history.revisions,
    secondsSinceRollout: history.secondsSinceRollout,
    events,
    log,
  };
}

function toMi(q: string): number {
  const m = /^(\d+(?:\.\d+)?)(Ki|Mi|Gi|M|G)?$/.exec(q);
  if (!m) return 0;
  const n = Number(m[1]);
  return Math.round(
    { Ki: n / 1024, Mi: n, Gi: n * 1024, M: n * 0.9537, G: n * 953.7 }[
      m[2] ?? ""
    ] ?? n / 1048576,
  );
}

/** True when every replica runs the current spec and is available. */
export async function rolloutStatus(
  namespace: string,
  deployment: string,
): Promise<{ done: boolean; ready: number; want: number }> {
  const d = await kube(
    "GET",
    `${apps(namespace, "deployments")}/${seg(deployment)}`,
  );
  const want = d.spec?.replicas ?? 1;
  const st = d.status ?? {};
  const done =
    (st.observedGeneration ?? 0) >= (d.metadata?.generation ?? 0) &&
    (st.updatedReplicas ?? 0) === want &&
    (st.replicas ?? 0) === want &&
    (st.availableReplicas ?? 0) === want;
  return { done, ready: st.availableReplicas ?? 0, want };
}

const dry = (dryRun: boolean): string => (dryRun ? "?dryRun=All" : "");
const STRATEGIC = "application/strategic-merge-patch+json";

/**
 * `kubectl rollout undo`: put the previous ReplicaSet's pod template back.
 */
export async function rolloutUndo(
  namespace: string,
  deployment: string,
  dryRun: boolean,
): Promise<string> {
  const { sets } = await rolloutHistory(namespace, deployment);
  const previous = sets.at(-2);
  if (!previous)
    throw new Error(`no earlier revision of ${deployment} to return to`);
  const template = structuredClone(previous.spec.template);
  delete template.metadata?.labels?.["pod-template-hash"];
  await kube(
    "PATCH",
    `${apps(namespace, "deployments")}/${seg(deployment)}${dry(dryRun)}`,
    [{ op: "replace", path: "/spec/template", value: template }],
    "application/json-patch+json",
  );
  return `rolled ${deployment} back to revision ${rev(previous)}`;
}

/** `kubectl rollout restart`: a new pod generation with the same spec. */
export async function rolloutRestart(
  namespace: string,
  deployment: string,
  dryRun: boolean,
): Promise<string> {
  const patch = {
    spec: {
      template: {
        metadata: {
          annotations: {
            "kubectl.kubernetes.io/restartedAt": new Date().toISOString(),
          },
        },
      },
    },
  };
  await kube(
    "PATCH",
    `${apps(namespace, "deployments")}/${seg(deployment)}${dry(dryRun)}`,
    patch,
    STRATEGIC,
  );
  return `restarted ${deployment}`;
}

export async function setMemoryLimit(
  namespace: string,
  deployment: string,
  memoryMi: number,
  dryRun: boolean,
): Promise<string> {
  const dep = await kube(
    "GET",
    `${apps(namespace, "deployments")}/${seg(deployment)}`,
  );
  const name = dep.spec.template.spec.containers[0].name;
  const patch = {
    spec: {
      template: {
        spec: {
          containers: [
            { name, resources: { limits: { memory: `${memoryMi}Mi` } } },
          ],
        },
      },
    },
  };
  await kube(
    "PATCH",
    `${apps(namespace, "deployments")}/${seg(deployment)}${dry(dryRun)}`,
    patch,
    STRATEGIC,
  );
  return `set ${deployment} memory limit to ${memoryMi}Mi`;
}

export const LAST_ACTION = "oncall.holsti/last-action";
// The key used before 1.0.1. Each write removes it, so a deployment never
// carries two last-action notes that disagree.
const OLD_LAST_ACTION = "oncall.rr/last-action";

/** Leave an audit trail on the object that was changed. */
export async function annotate(
  namespace: string,
  deployment: string,
  note: Record<string, unknown>,
): Promise<void> {
  const patch = {
    metadata: {
      annotations: {
        [LAST_ACTION]: JSON.stringify(note),
        [OLD_LAST_ACTION]: null,
      },
    },
  };
  await kube(
    "PATCH",
    `${apps(namespace, "deployments")}/${seg(deployment)}`,
    patch,
    STRATEGIC,
  );
}

/** The Lease name for a key: object names allow [a-z0-9-] only. */
export const leaseName = (key: string): string =>
  "holsti-" + key.replace(/[^a-z0-9]+/g, "-");

const LEASES = (): string =>
  `/apis/coordination.k8s.io/v1/namespaces/${config.leaseNamespace}/leases`;
const microTime = (): string =>
  new Date().toISOString().replace(/\.\d+Z$/, ".000000Z");

/**
 * One agent per workload. A Lease is the Kubernetes primitive for this:
 * create wins, a 409 means someone else holds it, and an expired holder may
 * be replaced with a compare-and-swap on resourceVersion.
 */
export async function acquireLease(
  key: string,
  holder: string,
  ttlSec: number,
): Promise<{ acquired: boolean; holder: string }> {
  const name = leaseName(key);
  const base = LEASES();
  const now = microTime();
  const spec = {
    holderIdentity: holder,
    leaseDurationSeconds: ttlSec,
    acquireTime: now,
    renewTime: now,
  };
  try {
    await kube("POST", base, {
      apiVersion: "coordination.k8s.io/v1",
      kind: "Lease",
      metadata: { name },
      spec,
    });
    return { acquired: true, holder };
  } catch (e) {
    if (!(e instanceof KubeError) || e.status !== 409) throw e;
  }
  const lease = await kube("GET", `${base}/${name}`);
  const expired =
    age(lease.spec?.renewTime) >
    (lease.spec?.leaseDurationSeconds ?? ttlSec);
  if (!expired && lease.spec?.holderIdentity !== holder)
    return { acquired: false, holder: lease.spec?.holderIdentity ?? "?" };
  try {
    await kube("PUT", `${base}/${name}`, { ...lease, spec });
    return { acquired: true, holder };
  } catch (e) {
    if (e instanceof KubeError && e.status === 409)
      return { acquired: false, holder: "raced" };
    throw e;
  }
}

export interface Board {
  /** Workloads that reported this evidence within the window, sorted. */
  workloads: string[];
  /** Those of them on which an automatic action was already taken. */
  acted: string[];
  /** Who paged a person for this evidence, if anyone has. */
  pagedBy: string;
  /** Whether this call made the caller the one who pages. */
  claimed: boolean;
}

const EVIDENCE = "oncall.holsti/evidence";
const EVIDENCE_KEY = "oncall.holsti/evidence-key";
const PAGED_BY = "oncall.holsti/paged-by";

/**
 * The common-cause board. Every agent posts the evidence key of its
 * incident here before it acts, so agents in other processes see it too: a
 * flock passes on what it saw, not only that something is wrong. One Lease
 * per key holds which workloads reported it and when. Updates are
 * compare-and-swap on resourceVersion, so two writers never lose each
 * other's entries; `claim` makes at most one caller the one who pages.
 */
export async function postEvidence(
  key: string,
  workload: string,
  holder: string,
  opts: { acted?: boolean; claim?: boolean; windowSec?: number } = {},
): Promise<Board> {
  const windowSec = opts.windowSec ?? config.breakerWindowSec;
  // The key is long and free text; its hash makes a valid object name.
  const name = leaseName(`evidence-${fnv1a64(key)}`);
  for (let attempt = 0; attempt < 5; attempt++) {
    let lease: any = null;
    try {
      lease = await kube("GET", `${LEASES()}/${name}`);
    } catch (e) {
      if (!(e instanceof KubeError) || e.status !== 404) throw e;
    }
    const notes = lease?.metadata?.annotations ?? {};
    const seen: Record<string, { at: number; acted: boolean }> = JSON.parse(
      notes[EVIDENCE] ?? "{}",
    );
    const now = Date.now() / 1000;
    for (const [w, v] of Object.entries(seen))
      if (now - v.at > windowSec) delete seen[w];
    // Every earlier report has expired: this is a new episode, and the
    // person paged for the last one has not been paged for this one.
    const fresh = Object.keys(seen).length === 0;
    seen[workload] = {
      at: Math.round(now),
      acted: Boolean(opts.acted || seen[workload]?.acted),
    };
    let pagedBy: string = fresh ? "" : (notes[PAGED_BY] ?? "");
    const claimed = Boolean(opts.claim && !pagedBy);
    if (claimed) pagedBy = holder;
    const metadata = {
      name,
      annotations: {
        [EVIDENCE_KEY]: key.slice(0, 1000),
        [EVIDENCE]: JSON.stringify(seen),
        [PAGED_BY]: pagedBy,
      },
      ...(lease ? { resourceVersion: lease.metadata.resourceVersion } : {}),
    };
    const spec = {
      holderIdentity: holder,
      leaseDurationSeconds: windowSec,
      renewTime: microTime(),
    };
    try {
      await kube(
        lease ? "PUT" : "POST",
        lease ? `${LEASES()}/${name}` : LEASES(),
        {
          apiVersion: "coordination.k8s.io/v1",
          kind: "Lease",
          metadata,
          spec,
        },
      );
    } catch (e) {
      // Someone else wrote first: read their entries and try again.
      if (e instanceof KubeError && e.status === 409) continue;
      throw e;
    }
    const workloads = Object.keys(seen).sort();
    return {
      workloads,
      acted: workloads.filter((w) => seen[w]!.acted),
      pagedBy,
      claimed,
    };
  }
  throw new Error(`evidence board ${name}: too many concurrent writers`);
}
