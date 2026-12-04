#!/usr/bin/env bash
# Run the GPU jobs on another machine, from this one, and bring the results
# back into bench/results as gpu-*.json. Every docker command below runs on
# the GPU host through a Docker context over SSH: images are built there
# from this checkout, the models are cached there in a Docker volume, and
# nothing keeps running there after a run.
#
#   GPU_HOST=me@rtx-box scripts/gpu/run.sh          everything
#   GPU_HOST=me@rtx-box scripts/gpu/run.sh check    the host and the image
#   GPU_HOST=me@rtx-box scripts/gpu/run.sh von      decision model jobs
#   GPU_HOST=me@rtx-box scripts/gpu/run.sh llm      language model jobs
#
# Here: this checkout, ssh with a key for GPU_HOST, and the docker CLI with
# its compose plugin (Docker Desktop, OrbStack, or Homebrew's docker and
# docker-compose); no Docker daemon, Node, Rust or Python is needed.
# There: the NVIDIA driver, Docker Engine, the NVIDIA Container Toolkit, a
# user in the docker group, and about 40 GB of free disk.
#
# GPU_COMPOSE_OVERRIDE=my.yaml adds a compose file of your own to this
# project's, for what a particular host needs; TORCH_INDEX picks the CUDA
# build of PyTorch for the decision model (default cu128).
#
# Then rebuild the tutorial: python3 docs/build_tutorial.py
# The whole script is one block, which bash reads completely before it runs
# any of it: a git pull during a long run cannot change what runs.
{
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"
: "${GPU_HOST:?set GPU_HOST, for example GPU_HOST=me@rtx-box}"
WHAT="${1:-all}"
case "$WHAT" in all|check|von|llm) ;; *) echo "unknown: $WHAT" >&2; exit 2 ;; esac
CONTEXT="${GPU_CONTEXT:-holsti-gpu}"
OUT=bench/results
MODEL=Qwen/Qwen3.5-4B
say() { printf '\n== %s %s\n' "$(date +%H:%M:%S)" "$*" >&2; }

# The context names the GPU host once; every later command uses it.
want="ssh://$GPU_HOST"
have="$(DOCKER_CONTEXT=default docker context inspect "$CONTEXT" \
  --format '{{.Endpoints.docker.Host}}' 2>/dev/null || true)"
if [ -z "$have" ]; then
  DOCKER_CONTEXT=default docker context create "$CONTEXT" \
    --docker "host=$want" >/dev/null
elif [ "$have" != "$want" ]; then
  DOCKER_CONTEXT=default docker context update "$CONTEXT" \
    --docker "host=$want" >/dev/null
fi
export DOCKER_CONTEXT="$CONTEXT"
# GPU_COMPOSE_OVERRIDE names a compose file of your own, read after this
# project's, for a host that needs what it does not say: a proxy, another
# place for the model cache, one GPU of several.
compose() {
  docker compose -f deploy/gpu/compose.yaml \
    ${GPU_COMPOSE_OVERRIDE:+-f "$GPU_COMPOSE_OVERRIDE"} "$@"
}
# Leave nothing running on the host, however the run ends.
trap 'compose --profile von --profile llm down >/dev/null 2>&1 || true' EXIT

# Facts about this run, written into gpu-env.json by the env job.
HOLSTI_VERSION="$(sed -n 's/^  "version": "\(.*\)",$/\1/p' ts/package.json | head -1)"
HOLSTI_COMMIT="$(git rev-parse --short=12 HEAD 2>/dev/null || true)"
if [ -n "$HOLSTI_COMMIT" ] && [ -n "$(git status --porcelain 2>/dev/null)" ]; then
  HOLSTI_COMMIT="$HOLSTI_COMMIT with uncommitted changes"
fi
DOCKER_SERVER="$(docker version --format '{{.Server.Version}}')"
VLLM_IMAGE="${VLLM_IMAGE:-vllm/vllm-openai:v0.34.0}"
VLLM_IMAGE_DIGEST=""
export HOLSTI_VERSION HOLSTI_COMMIT DOCKER_SERVER VLLM_IMAGE VLLM_IMAGE_DIGEST
say "GPU host $GPU_HOST, Docker $DOCKER_SERVER, Holsti $HOLSTI_VERSION"

FAILED=""
# job NAME PROFILE [extra docker compose run options]: the job's stdout
# becomes bench/results/gpu-NAME.json, but only if the job succeeded.
job() {
  local name="$1" profile="$2" part="$OUT/gpu-$1.json.part"
  shift 2
  say "job $name"
  if compose --profile "$profile" run --rm --no-deps -T "$@" bench "$name" \
      > "$part" && [ -s "$part" ]; then
    mv "$part" "$OUT/gpu-$name.json"
    echo "   wrote $OUT/gpu-$name.json" >&2
  else
    echo "   job $name failed; its output so far is in $part" >&2
    FAILED="$FAILED $name"
  fi
}

say "build the images on the GPU host (the first time takes a while)"
# A line "http2: server: error reading preface from client dummy-1" may
# appear here: the build session over SSH closing, not an error.
compose --profile von --profile llm build
job env von

if [ "$WHAT" = all ] || [ "$WHAT" = von ]; then
  say "phase 1: the decision model on the GPU"
  compose --profile von up -d --wait --wait-timeout 1800 von-gpu
  job decisions von -e SYSTEMONE_URL=http://von-gpu:8100
  job swarm von -e SYSTEMONE_URL=http://von-gpu:8100
  compose --profile von down
fi

if [ "$WHAT" = all ] || [ "$WHAT" = llm ]; then
  say "phase 2: the language model on the GPU"
  compose --profile llm pull vllm
  VLLM_IMAGE_DIGEST="$(docker image inspect "$VLLM_IMAGE" \
    --format '{{index .RepoDigests 0}}' 2>/dev/null || true)"
  export VLLM_IMAGE_DIGEST
  job env llm
  # The weights go into the cache volume once; the timed start reads them
  # from there.
  compose --profile llm run --rm --no-deps -T -e HF_HUB_OFFLINE=0 \
    --entrypoint python3 vllm -c \
    "from huggingface_hub import snapshot_download as s; print(s('$MODEL'))" >&2
  compose --profile llm up -d --wait --wait-timeout 1800 von-cpu
  t0="$(date +%s)"
  compose --profile llm up -d --wait --wait-timeout 1800 vllm
  START_SEC="$(( $(date +%s) - t0 ))"
  job fit llm -e START_SEC="$START_SEC"
  job prefix llm
  job reason llm -e SYSTEMONE_URL=http://von-cpu:8100
  compose --profile llm down
fi

if [ -n "$FAILED" ]; then
  say "failed:$FAILED"
  exit 1
fi
say "done; now run: python3 docs/build_tutorial.py"
exit
}
