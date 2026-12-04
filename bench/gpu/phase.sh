#!/usr/bin/env bash
# One phase of the GPU jobs inside one Slurm allocation, as submitted by
# scripts/gpu/slurm.sh. It starts the models the phase needs from the
# locked Python environment, runs the phase's jobs one after another, each
# into its own file in the run directory, and stops the models however the
# allocation ends.
#
#   von   the decision model on the GPU; jobs env, decisions, swarm
#   llm   vLLM on the GPU, the decision model on the CPU beside it; jobs
#         env, fit, prefix, reason
#
# HOLSTI_PYENV   the environment that uv built from bench/gpu/pyenv/uv.lock
# HOLSTI_OUT     the run directory; the job's working directory
# HOLSTI_DEVICE  cuda, or cpu for a rehearsal on a machine without a GPU
set -uo pipefail
phase="${1:?von or llm}"
: "${HOLSTI_PYENV:?}" "${HOLSTI_OUT:?}"
here="$(cd "$(dirname "$0")" && pwd)"
device="${HOLSTI_DEVICE:-cuda}"
export MODEL="${MODEL:-Qwen/Qwen3.5-4B}"
export HOLSTI_RUNNER=slurm
cd "$HOLSTI_OUT" || exit 1
started="$(date -u +%FT%TZ)"
pids=()
stop() { for p in "${pids[@]}"; do kill "$p" 2>/dev/null; done; wait 2>/dev/null; }
trap stop EXIT
say() { printf '== %s %s\n' "$(date +%T)" "$*" >&2; }

# http URL [JSON]: GET, or POST the JSON; true when the answer is 2xx.
http() {
  python3 - "$@" <<'PY'
import sys, urllib.request
url, body = sys.argv[1], (sys.argv[2].encode() if len(sys.argv) > 2 else None)
req = urllib.request.Request(url, body, {"content-type": "application/json"})
try:
    urllib.request.urlopen(req, timeout=300).read()
except Exception:
    sys.exit(1)
PY
}
# until SECONDS COMMAND...: retry COMMAND every 2 s for at most SECONDS.
until_ok() {
  local end=$(( $(date +%s) + $1 )); shift
  until "$@"; do
    [ "$(date +%s)" -ge "$end" ] && return 1
    sleep 2
  done
}

# The decision model; started means it has answered one real question,
# because the weights load on the first one.
von() {
  local dev="$1"
  say "decision model on $dev"
  if [ "$dev" = cpu ]; then
    CUDA_VISIBLE_DEVICES= "$HOLSTI_PYENV/bin/von" serve --host 127.0.0.1 \
      --port 8100 --device cpu --model von-1.3 > von.log 2>&1 &
  else
    "$HOLSTI_PYENV/bin/von" serve --host 127.0.0.1 --port 8100 \
      --device "$dev" --model von-1.3 > von.log 2>&1 &
  fi
  pids+=($!)
  until_ok 1800 http http://127.0.0.1:8100/v1/systemone \
    '{"state":"warm-up","questions":{"q":{"type":"noul","instructions":"Is this a warm-up?"}}}' \
    || { say "the decision model did not answer; see von.log"; return 1; }
  export SYSTEMONE_URL=http://127.0.0.1:8100
}

# The versions this phase actually ran, for gpu-env.json.
HOLSTI_PYLAYER="$("$HOLSTI_PYENV/bin/python" - <<'PY'
import json, importlib.metadata as m
found = {}
for name in ("torch", "vllm", "von-sdk", "transformers"):
    try:
        found[name] = m.version(name)
    except m.PackageNotFoundError:
        pass
print(json.dumps(found))
PY
)"
export HOLSTI_PYLAYER

failed=""
# run NAME: one job of job.sh; its output becomes gpu-NAME.json only if it
# succeeded, and its own log stays beside it.
run() {
  say "job $1"
  if bash "$here/job.sh" "$1" > "gpu-$1.json.part" 2> "$1.log" \
      && [ -s "gpu-$1.json.part" ]; then
    mv "gpu-$1.json.part" "gpu-$1.json"
  else
    say "job $1 failed; see $1.log"
    failed="$failed $1"
  fi
}

case "$phase" in
  von)
    von "$device" || exit 1
    run env
    run decisions
    run swarm
    ;;
  llm)
    von cpu || exit 1
    # The weights go into the cache first, so the timed start reads them
    # from disk, as the cluster's pod does.
    say "weights of $MODEL"
    HF_HUB_OFFLINE=0 "$HOLSTI_PYENV/bin/python" -c \
      "from huggingface_hub import snapshot_download as s; print(s('$MODEL'))" \
      > weights.log 2>&1 || { say "download failed; see weights.log"; exit 1; }
    mapfile -t args < "$here/vllm.args"
    t0="$(date +%s)"
    say "vLLM"
    VLLM_USE_RUST_FRONTEND=1 HF_HUB_OFFLINE=1 "$HOLSTI_PYENV/bin/vllm" serve \
      "${args[@]}" --host 127.0.0.1 --port 8000 > vllm.log 2>&1 &
    pids+=($!)
    until_ok 1800 http http://127.0.0.1:8000/health \
      || { say "vLLM did not become healthy; see vllm.log"; exit 1; }
    export START_SEC="$(( $(date +%s) - t0 ))" VLLM_URL=http://127.0.0.1:8000
    run env
    run fit
    run prefix
    run reason
    ;;
  *)
    say "unknown phase: $phase"
    exit 2
    ;;
esac

# What ran, where, and how it ended; "done" marks a run whose jobs all
# succeeded, which is what the driver reuses instead of running it again.
python3 - "$phase" "$started" "$failed" <<'PY'
import json, os, socket, sys, time
phase, started, failed = sys.argv[1], sys.argv[2], sys.argv[3].split()
json.dump({
    "phase": phase,
    "slurm_job": os.environ.get("SLURM_JOB_ID"),
    "node": socket.gethostname(),
    "device": os.environ.get("HOLSTI_DEVICE", "cuda"),
    "gpus": os.environ.get("CUDA_VISIBLE_DEVICES"),
    "started": started,
    "ended": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
    "failed": failed,
}, open("run.json", "w"), indent=1)
PY
if [ -n "$failed" ]; then exit 1; fi
touch done
