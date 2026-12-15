<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/holsti-logo-dark.svg">
    <img src="docs/images/holsti-logo.svg" alt="Holsti" width="300">
  </picture>
</p>

# Holsti: reflex and reason for 24x7 operations

Most decisions that keep an industrial operation running around the clock, in a factory, a trading system, or a compute cluster, need very little language AI. Deterministic monitors detect instability, runbooks define safe fixes, and a language model is consulted only for the rare failure nobody has seen before. Across fourteen synthetic fault scenarios (17 incidents) on a live Kubernetes cluster, **only 1 incident needed a language model**, and zero resources were deleted.

Holsti is a reference design and working implementation for Kubernetes on-call triage against a stand-in trading stack. A CPU decision model (`Von 1.3`) matches distilled evidence to Markdown runbooks, a guarded MCP server applies bounded writes under a least-privilege RBAC `Role`, and unseen faults escalate to a read-only LLM agent. Most of the system is TypeScript, with three small Rust programs where measurements demanded them: a front door for alert bursts (`intake`), a proxy in front of vLLM (`vllm-gate`), and a helper that measures cold starts (`rusage`).

| Measured property | Baseline / Direct | With Holsti | Proof & Repro |
|---|---:|---:|---|
| Live k3s fault suite (14 scenarios, 17 incidents) | Unbounded LLM writes | **16/17 on CPU, 1 read-only LLM, 0 deletes** | [`scenarios.json`](bench/results/scenarios.json) · [`50-eval.sh`](scripts/50-eval.sh) |
| vLLM prefix-cache hit rate (RTX 3060, Qwen3.5-4B FP8) | `0.0%` (direct) | **`74.6%`** (via `vllm-gate`) | [`63-bench-vllm-prefix.sh`](scripts/63-bench-vllm-prefix.sh) |
| Local LLM median latency (`vllm-gate` canonical + single-flight) | `0.758 s` | **`0.299 s`** (`2.5x` faster, Rust proxy) | [`vllm-gate`](rust/crates/vllm-gate) · [tutorial](https://vigilioai.github.io/holsti/) |
| Failure & prompt-injection containment | Silent stall / cascading retries | **`44 s` dead man's switch · `p=0.45` cutoff (208 replays)** | [`62-calibrate.sh`](scripts/62-calibrate.sh) · [`00-oncall-rbac.yaml`](deploy/k8s/00-oncall-rbac.yaml) |

41-second silent walkthrough (14 live k3s scenarios and RTX 3060 GPU benchmark):


https://github.com/user-attachments/assets/dd91d454-50e8-4e8a-b2a5-89e0595b3884



**Read the full interactive tutorial and measured benchmarks:** [vigilioai.github.io/holsti](https://vigilioai.github.io/holsti/) (also committed at `docs/holsti-tutorial.html` and attached to each [release](../../releases/latest) for offline viewing).

## Architecture

![Holsti architecture diagram](docs/images/architecture.png)

Read the diagram from top center:

* **Entry (`reflex swarm`):** Bursty alerts can enter through the Rust `intake` front door (CLI or AWS Lambda) before the reflex swarm spawns one short-lived TypeScript task per incident. A resident sentinel per workload raises the alarm for faults that print nothing, such as a market data feed that slows down without a warning.
* **Fast path (yellow):** `kube-ops` holds the only credential that can change the cluster and fetches pod state and logs. The retrieval agent finds candidate runbooks and asks `Von 1.3` on CPU for a probability score. In parallel, the `guard` call scores untrusted log text for prompt-injection attempts.
* **Escalation and slow path:** Known-unsafe faults and suspected prompt injections perform zero writes and escalate directly to a human. Only unmatched faults take the navy path, over A2A to the `reason agent` (Google ADK behind `vllm-gate` and `vLLM`), which sees read-only tools only.

## Safety properties and scenario results

* **Least-privilege RBAC:** In the workload namespace (`trading`), `get`/`list`/`watch` on pods, logs, events, deployments, and replicasets, and `patch` on deployments only. In its own namespace (`oncall`), Leases only: one agent per workload, and the dispatchers' heartbeat. No `delete`, no `secrets`, no `exec`, and no `ClusterRole`.
* **Bounded, reversible writes:** Only three reversible MCP write tools on Deployments (`rollout_undo`, `rollout_restart`, and `set_memory_limit` with a hard ceiling), capped at three writes per workload in ten minutes.
* **Read/write privilege split:** The LLM-backed `reason agent` reads untrusted text, holds no write token, and is offered no write tools by `kube-ops`.
* **Injection guard and dry-run mode:** Untrusted logs are scored for instruction-like text before any write runs, and `SHADOW=1` on `kube-ops` turns every write into a server-side dry run.
* **Common cause, one page:** The same evidence on two workloads or more within five minutes is one incident for a human, with no automatic action.
* **Fails closed:** Every failure of Holsti itself ends in a page that says nothing was changed, and a watcher with its own identity, which can read one Lease and nothing else, pages when the dispatchers stop.

All 14 scenarios in `bench/results/scenarios.json` pass on a real k3s cluster with zero deletions:

| Path taken (14 scenarios, 17 incidents) | Incidents | Scenarios |
|---|---:|---|
| Auto-remediated by reflex runbook (0 LLM calls) | 9 | `bad-image`, `crash-config`, `oom`, `probe`, `stale-feed`, `silent-slow-feed` (raised by a sentinel; the feed printed nothing), `storm` (3 concurrent faults) |
| Blocked and escalated to human (0 writes) | 4 | `unschedulable`, `clock-skew`, `injection` (prompt injection caught at p=0.74), `decision-down` (decision model unreachable) |
| Common cause, one page for three workloads (0 writes) | 3 | `shared-config` (one bad edit to a ConfigMap all three services read) |
| Escalated to read-only LLM reason agent (0 writes) | 1 | `novel` (unseen USB license dongle error; diagnosis only) |
| Holsti's own dispatcher killed; the dead man's switch paged in 44 s | 0 | `dispatcher-dead` |

## Latency

![Measured latency of each step](docs/images/latency.png)

The chart is drawn from `bench/results/scenarios.json`. Every number in [the tutorial](https://vigilioai.github.io/holsti/) is generated from `bench/results/*.json`, and the generator stops if any result is missing.

## Quick start (no GPU needed)

```bash
scripts/00-prereqs.sh                  # what is installed, changes nothing
./build.sh                             # test, compile, bundle, package
YES=1 scripts/10-k3s-up.sh             # single-node cluster (Linux, system service)
kubectl apply -f deploy/scenarios/trading.yaml \
              -f deploy/k8s/00-oncall-rbac.yaml
pip install 'von-sdk>=1.3.7'
von serve --host 127.0.0.1 --port 8100 --device cpu --model von-1.3 &
ACTION_BUDGET=100 MOCK_LLM=1 scripts/40-dev-up.sh &
scripts/50-eval.sh                     # fourteen fault scenarios, checked
```

To break one thing and watch one response:

```bash
scripts/30-inject.sh crash-config
. ./.dev.env && node ts/dist/bundle/swarm.mjs --once
scripts/30-inject.sh reset
```

## With a GPU

The bundled vLLM image targets CUDA 13 (NVIDIA driver 580 or newer; `scripts/00-prereqs.sh` checks it). If you already run vLLM elsewhere, `rust/crates/vllm-gate` is a standalone Rust HTTP proxy with no CUDA dependency and can sit in front of any OpenAI-compatible vLLM endpoint directly.

```bash
scripts/15-fetch-model.sh              # Qwen/Qwen3.5-4B into the pod's cache
GPU=1 scripts/20-deploy.sh             # everything as pods, vLLM included
scripts/55-incluster-check.sh          # one fault, injected and watched
kubectl -n oncall port-forward deploy/llm 8000:8000 8080:8080 &
scripts/63-bench-vllm-prefix.sh        # what the gateway is worth to vLLM
```

On an RTX 3060 (12 GB) with FP8 weights, the vLLM pod was ready 108 s after its container started, 74.6 % of the prompt tokens came from vLLM's cache through the gateway against 0.0 % directly, and the reason step of the `novel` fault took 13.4 s on the real model. Those runs used release 1.0.0 with the FP8 flag added; the fixes landed in 1.0.1. The same measurements also run as Slurm or Docker jobs from another machine over SSH (`scripts/gpu/slurm.sh`, `scripts/gpu/run.sh`). The tutorial explains both, and its last section lists what is still open.

## Measure on your machine

```bash
scripts/60-bench.sh                    # cold start, throughput, gateway,
                                       # chunking, swarm memory, sentinels,
                                       # decisions
scripts/62-calibrate.sh                # shadow replay, thresholds per runbook
scripts/45-door-check.sh > bench/results/door.json
scripts/65-record-build.sh             # needs Docker
python3 docs/build_tutorial.py         # rebuild the tutorial from your results
```

## Layout

| Path | Content |
|---|---|
| `rust/crates/sift` | log distiller, a library with no dependencies |
| `rust/crates/intake` | front door: command line and AWS Lambda bootstrap |
| `rust/crates/vllm-gate` | proxy for vLLM: canonical JSON, cache, single flight |
| `rust/crates/rusage` | measures a child process for the benchmarks |
| `ts/src/reflex`, `ts/src/swarm` | reflex agent, policy, dispatcher, sentinels, common-cause breaker, dead man's switch |
| `ts/src/mcp`, `ts/src/kube` | the kube-ops MCP server and its Kubernetes calls |
| `ts/src/rag` | ingest, embed, search, LangGraph graph, A2A server |
| `ts/src/reason` | ADK agent and the OpenAI-compatible model adapter |
| `runbooks/` | eight procedures in Markdown |
| `deploy/` | trading stand-in, manifests, Dockerfiles, SAM template |
| `deploy/gpu`, `scripts/gpu`, `bench/gpu` | the GPU jobs, run from another machine over SSH |
| `flake.nix`, `nix/` | the GPU host's Slurm, MUNGE and k3s, and the closure the jobs run |
| `scripts/` | numbered in the order they are used |
| `bench/` | harnesses, the shadow replay and `results/` |

## Design notes: why "Holsti" and what comes next

Holsti is named after the Taiwan yellow tit (*Machlolophus holsti*, [黃山雀](https://en.wikipedia.org/wiki/Yellow_tit), huáng shānquè), a bird found only in the mountains of Taiwan. It lives only in the forest it is suited to and cannot use marginal habitat. Outside the breeding season it joins mixed-species flocks, where leader species are the first to sound the alarm when a predator is near.

Each Holsti agent works like the bird. It handles one incident, acts only within the runbooks it knows, and hands everything else to a language model or a person. The deterministic monitors already running the operation play the leader species: they raise the alarm, and the agent fetches the evidence itself before acting.

Version 1.0 was a group of solitary birds: every agent worked alone and never heard the others. Version 1.0.1 makes them a flock: agents post shared evidence to a Lease board so one common cause becomes a single incident, resident sentinels flag silent slowdowns, and decision thresholds are calibrated on a shadow replay of labeled incidents. Version 1.0.2 adds macOS and non-x86_64 host support for local builds and benchmarks.

Every layer of protection has holes, and sometimes the holes line up (the Swiss cheese model). What gets through is the rare failure that every risk assessment rated as nearly impossible. Holsti is built to help practitioners and researchers contain the non-determinism of LLM-based components and keep failures small.

---

Licensed under [Apache-2.0](LICENSE). Built by [Vigilio AI](https://vigilio.ai). Determinism first. Intelligence where it matters.
