#!/usr/bin/env bash
# The entry point of the GPU bench image: one job per call, its result as
# one JSON document on stdout, progress on stderr. scripts/gpu/run.sh calls
# it through docker compose on the GPU host and writes stdout to
# bench/results/gpu-<job>.json on the machine it runs on.
#
#   env        the host: GPU, driver, CPU, versions
#   decisions  the decision benchmark against the decision model on the GPU
#   swarm      a hundred agents against the decision model on the GPU
#   fit        the language model: start, memory, speed, tool calls
#   prefix     the gateway's effect on vLLM's prefix cache
#   reason     the reason agent on the novel fault, three times
set -euo pipefail
# /app in the bench image; the Nix closure sets HOLSTI_APP to its own copy.
cd "${HOLSTI_APP:-/app}"
B="$PWD/bundle"
PIDS=()
trap 'for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null || true; done' EXIT
bg() { "$@" >&2 & PIDS+=($!); }
# The gateway in front of vLLM, as the cluster runs it beside the model.
gate() {
  bg env GATE_LISTEN=127.0.0.1:8080 GATE_UPSTREAM="$VLLM_URL" \
    GATE_MAX_INFLIGHT=8 vllm-gate
  sleep 1
}

case "${1:?job}" in
  env)
    python3 - <<'PY'
import json, os, platform, subprocess
def run(*cmd):
    # A missing program is an empty answer: without a GPU the job still runs.
    try:
        return subprocess.run(cmd, capture_output=True, text=True).stdout.strip()
    except OSError:
        return ""
first = (run("nvidia-smi", "--query-gpu=name,driver_version,memory.total",
             "--format=csv,noheader").splitlines() or [""])[0]
gpu = [x.strip() for x in first.split(",") if x.strip()]
cpu = next((l.split(":", 1)[1].strip() for l in open("/proc/cpuinfo")
            if l.startswith("model name")), platform.processor())
print(json.dumps({
    "gpu": gpu[0] if gpu else None,
    "driver": gpu[1] if len(gpu) > 1 else None,
    "gpu_memory": gpu[2] if len(gpu) > 2 else None,
    "cpu": cpu, "cpus": os.cpu_count(),
    "memory_gib": round(os.sysconf("SC_PAGE_SIZE")
                        * os.sysconf("SC_PHYS_PAGES") / 2**30, 1),
    "node": run("node", "--version"),
    "holsti": os.environ.get("HOLSTI_VERSION"),
    "commit": os.environ.get("HOLSTI_COMMIT") or None,
    "docker": os.environ.get("DOCKER_SERVER") or None,
    "vllm_image": os.environ.get("VLLM_IMAGE_DIGEST") or None,
    "torch_index": os.environ.get("TORCH_INDEX") or None,
    # Set by bench/gpu/phase.sh when the job runs under Slurm.
    "runner": os.environ.get("HOLSTI_RUNNER") or "docker",
    "slurm_job": os.environ.get("SLURM_JOB_ID") or None,
    "python_layer": json.loads(os.environ.get("HOLSTI_PYLAYER") or "null"),
}, indent=1))
PY
    ;;
  decisions)
    node "$B/bench-decisions.mjs" fixtures/decisions.jsonl
    ;;
  swarm)
    bg env PORT=17111 node "$B/mock-mcp.mjs"
    bg env PORT=17112 node "$B/rag-server.mjs"
    sleep 3
    MCP_URL=http://127.0.0.1:17111/mcp RAG_URL=http://127.0.0.1:17112 \
      REASON_URL= VERIFY_TIMEOUT_SEC=20 \
      node --expose-gc "$B/bench-swarm-mem.mjs" 1 16 100
    ;;
  fit)
    python3 gpu/fit.py
    ;;
  prefix)
    gate
    VLLM="$VLLM_URL" GATE=http://127.0.0.1:8080 MODEL="$MODEL" \
      scripts/63-bench-vllm-prefix.sh
    ;;
  reason)
    gate
    LLM_UPSTREAM=http://127.0.0.1:8080 LLM_MODEL="$MODEL" RUNS="${RUNS:-3}" \
      node "$B/bench-reason.mjs" fixtures/novel-evidence.json
    ;;
  *)
    echo "unknown job: $1" >&2
    exit 2
    ;;
esac
