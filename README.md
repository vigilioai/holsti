<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/holsti-logo-dark.svg">
    <img src="docs/images/holsti-logo.svg" alt="Holsti" width="420">
  </picture>
</p>

# Holsti: reflex and reason for 24x7 operations

Most decisions that keep an industrial operation running around the clock, in a factory, a trading system or a compute cluster, need very little language AI. Deterministic programs watch stability, runbooks say what to do, and agents apply them. A language model is needed only for the rare failure nobody has seen before. In this project's fourteen synthetic scenarios, 1 of 17 incidents needed one.

Holsti is named after the Taiwan yellow tit (*Machlolophus holsti*, [黃山雀](https://en.wikipedia.org/wiki/Yellow_tit), huáng shānquè), a bird found only in the mountains of Taiwan. It lives only in the forest it is suited to and cannot use marginal habitat. Outside the breeding season it joins mixed-species flocks, and in Taiwan's mountain forests these flocks have leader species that are the first to sound the alarm when a predator is near.

Each Holsti agent works like the bird. It handles one incident, acts only within the runbooks it knows, and hands everything else to a language model or a person. The deterministic monitors already running the operation play the leader species: they raise the alarm, and the agent then fetches the evidence itself before it acts.

Every layer of protection has holes, and sometimes the holes line up (the Swiss cheese model). What gets through is the rare failure that every risk assessment rated as nearly impossible. Holsti is a reference design for practitioners and researchers to find out what their environment actually needs, how to contain the non-determinism of LLM-based components, and how to build a pipeline in which failures stay small.

Version 1.0 was a group of solitary birds: every agent worked alone and never heard the others. Version 1.0.1 makes them a flock. Agents post the evidence they see where every other agent can read it, and a common cause across several workloads becomes one incident with one page, instead of several rollbacks that hide the cause. A resident sentinel per workload sounds the alarm for faults that print nothing, such as a market data feed that slows down without a warning. The thresholds the agents follow are calibrated on a shadow replay of labelled incidents instead of being chosen by hand. And when Holsti itself fails, a deadline, a default record or a dead man's switch makes sure a person hears about it.

The reference implementation is an on-call triage system for a Kubernetes cluster that runs a stand-in for a trading stack. A decision model on CPU matches a fault to a runbook, a guarded MCP tool applies the fix, and **a language model is consulted only when nothing known fits**. The agents are TypeScript. Three small Rust programs sit where measurements said they had to: a front door for alert bursts, a proxy in front of vLLM, and a helper that measures cold starts.

## Architecture

![Holsti architecture diagram](docs/images/architecture.png)

## Latency

![Measured latency of each step](docs/images/latency.png)

The full explanation, with every listing and every number, is
`docs/holsti-tutorial.html`. Each [release](../../releases/latest) carries
the same page built for that version, ready to open in a browser.

## Quick start (no GPU needed)

```
scripts/00-prereqs.sh                  # what is installed, changes nothing
./build.sh                             # test, compile, bundle, package
YES=1 scripts/10-k3s-up.sh             # single-node cluster (system service)
kubectl apply -f deploy/scenarios/trading.yaml \
              -f deploy/k8s/00-oncall-rbac.yaml
pip install 'von-sdk>=1.3.7'
von serve --host 127.0.0.1 --port 8100 --device cpu --model von-1.3 &
ACTION_BUDGET=100 MOCK_LLM=1 scripts/40-dev-up.sh &
scripts/50-eval.sh                     # fourteen scenarios, checked
```

To break one thing and watch one response:

```
scripts/30-inject.sh crash-config
. ./.dev.env && node ts/dist/bundle/swarm.mjs --once
scripts/30-inject.sh reset
```

## With the GPU

The GPU jobs run from any machine that can reach the GPU host over SSH,
a laptop included, and every result comes back into
`bench/results/gpu-*.json`. Here, ssh, rsync and python3 are enough.

As Slurm jobs, with the GPU host left as the Ubuntu it is: Nix and
system-manager add Slurm, MUNGE and a one-node k3s beside it
(`flake.nix`, `nix/host.nix`), uv installs vLLM and the decision model
from `bench/gpu/pyenv/uv.lock`, and each phase is one batch job that asks
for the GPU as a generic resource. Only the switch that changes the host
asks for sudo, and it goes back to the previous generation when the
health check fails.

```
# once, on the GPU host: Nix with flakes
curl -sSfL https://artifacts.nixos.org/nix-installer | sh -s -- install

GPU_HOST=me@rtx-box scripts/gpu/slurm.sh check    # the host, unchanged
GPU_HOST=me@rtx-box scripts/gpu/slurm.sh switch   # Slurm, MUNGE, k3s
GPU_HOST=me@rtx-box scripts/gpu/slurm.sh          # both phases
python3 docs/build_tutorial.py                    # the page, with them
```

Or as containers, through the GPU host's Docker daemon over SSH: the host
needs the NVIDIA driver, Docker Engine and the NVIDIA Container Toolkit,
and nothing of this project.

```
GPU_HOST=me@rtx-box scripts/gpu/run.sh check   # host, images, GPU
GPU_HOST=me@rtx-box scripts/gpu/run.sh         # all jobs, results back
```

Every docker command opens an SSH connection. Docker's documentation
recommends letting them share one, in `~/.ssh/config`:

```
Host rtx-box
  ControlMaster  auto
  ControlPath    ~/.ssh/control-%C
  ControlPersist yes
```

Both ways were rehearsed end to end over SSH against the test machine
itself, without a GPU; the tutorial's section on the GPU jobs gives what
those runs measured and what they cannot show.

Or, on the GPU host itself, everything as pods. The vLLM image is built
on CUDA 13, so the host needs NVIDIA driver 580 or newer;
`scripts/00-prereqs.sh` checks it.

```
scripts/15-fetch-model.sh              # Qwen/Qwen3.5-4B into the pod's cache
GPU=1 scripts/20-deploy.sh             # everything as pods, vLLM included
scripts/55-incluster-check.sh          # one fault, injected and watched
kubectl -n oncall port-forward deploy/llm 8000:8000 8080:8080 &
scripts/63-bench-vllm-prefix.sh        # what the gateway is worth to vLLM
```

This path was measured on an RTX 3060 (12 GB) with version 1.0.0 and FP8
weights: the vLLM pod was ready 108 s after its container started, 74.6 %
of the prompt tokens came from vLLM's cache through the gateway against
0.0 % directly, and the reason step of the novel fault took 13.4 s on the
real model. Version 1.0.0 as published did not run there: in bf16 the
weights left too little memory for the cache, `latest` resolved to a vLLM
that needs driver 580, and the reason pod's image lacked a package that
ADK loads at run time. This version fixes all three. The tutorial's
section "What ran, and on what" says which machine measured what, and its
last section lists what is still open.

## Measure on your machine

```
scripts/60-bench.sh                    # cold start, throughput, gateway,
                                       # chunking, swarm memory, sentinels,
                                       # decisions
scripts/62-calibrate.sh                # shadow replay, thresholds per runbook
scripts/45-door-check.sh > bench/results/door.json
scripts/65-record-build.sh             # needs Docker
python3 docs/build_tutorial.py         # the tutorial, from your results
```

The tutorial contains no measured number typed by hand. It is generated
from `bench/results/*.json`, and the generator stops if a result is missing.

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

## Safety properties, in one place

No tool and no Role contains a delete. Writes are three reversible actions
on Deployments in one namespace, at most three per workload in ten minutes.
The agent that reads untrusted text holds no write token and is offered no
write tool. `SHADOW=1` on the MCP server turns every write into a
server-side dry run. The same evidence on two workloads or more is one
incident: one page, no automatic action. Every failure of Holsti itself
ends in a page that says nothing was changed, and a watcher with its own
identity, which can read one Lease and nothing else, pages when the
dispatchers stop. On the GPU host, the SSH key is the only credential that
leaves it: Slurm jobs are submitted through a slurmrestd that lives for one
run, as the user who logged in, on a Unix socket that serves only that
user, and the MUNGE key is made there and never copied.

Licensed under Apache-2.0.
