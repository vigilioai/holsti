// The common-cause breaker. One reflex agent per workload is right when
// faults are independent, and wrong when one cause breaks several workloads
// at once: a shared ConfigMap, a registry, a node. Then each agent applies
// its own runbook to its own workload, each fix is futile or hides the
// cause, and a person is paged once per workload, if at all.
//
// So before anyone acts, every incident is reduced to an evidence key: the
// symptom family plus the loudest log template or the event that explains
// it, with the workload's own name masked. Two workloads with the same key
// within the window are one incident. Nobody acts on it automatically, and
// one person is paged once, with the list of workloads.
import { distill } from "../intake/sift.js";
import { symptomKey } from "../reflex/state.js";
import type { Distilled, Evidence } from "../types.js";

// Kubernetes reports one crash as Error while the container is terminated
// and as CrashLoopBackOff while it waits to restart. Two pods of the same
// fault can be in either state at the moment they are looked at.
const FAMILY: Record<string, string> = {
  CrashLoopBackOff: "crash",
  Error: "crash",
  ImagePullBackOff: "image-pull",
  ErrImagePull: "image-pull",
  InvalidImageName: "image-pull",
};

// For these symptoms the event explains the fault and the log is empty.
const EVENT_EXPLAINS = new Set([
  "ImagePullBackOff",
  "ErrImagePull",
  "InvalidImageName",
  "Unschedulable",
  "NotReady",
  "CreateContainerConfigError",
]);
const EVENT =
  /^(Failed|FailedScheduling|Unhealthy|FailedMount|FailedCreate)/;

/** What the incident says, minus everything that names the workload. */
export function evidenceKey(e: Evidence, d: Distilled): string {
  const symptom = symptomKey(e);
  let text = "";
  if (EVENT_EXPLAINS.has(e.reason)) {
    const event = [...e.events].reverse().find((x) => EVENT.test(x)) ?? "";
    // The event text is masked the way sift masks a log line.
    text =
      distill(event.replace(/^\w+: /, ""), 1).templates[0]?.pattern ?? "";
  } else {
    const loud = d.templates.filter((t) => t.level >= 1);
    text = (loud[0] ?? d.templates[0])?.pattern ?? "";
  }
  const own = [e.pod, e.workload].filter(Boolean);
  for (const name of own) text = text.split(name).join("<workload>");
  return `${FAMILY[symptom] ?? symptom}|${text.slice(0, 300)}`;
}
