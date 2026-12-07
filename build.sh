#!/usr/bin/env bash
# From a clean checkout to tested binaries, bundles, a search index and
# Lambda packages. Needs Node >= 22.12, Rust (rustup), Python 3 and network
# access to npm, crates.io and huggingface.co. Nothing is installed
# system-wide.
#
#   ./build.sh              build and test everything
#   MUSL_BUILD=1 ./build.sh also build static Linux musl binaries
#   IMAGES=1 ./build.sh     also build the two container images (needs Docker)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT"
step() { printf '\n== %s\n' "$*"; }
# One readable line from the JSON that the ingest step prints.
index_summary() {
  python3 -c 'import json, sys
d = json.load(sys.stdin)
print(d["chunks"], "chunks,", d["dims"], "dimensions,",
      "embedded in", d["embed_ms"], "ms")'
}
HOST_OS="$(uname -s)"
HOST_ARCH="$(uname -m)"
MUSL=x86_64-unknown-linux-musl
# Build static Linux musl binaries by default on Linux x86_64 (and whenever
# IMAGES=1 is set, since rust.Dockerfile packages them). On macOS or non-x86_64
# Linux, default to host release binaries unless MUSL_BUILD=1 is set.
if [ -z "${MUSL_BUILD:-}" ]; then
  if [ "$HOST_OS" = "Linux" ] && [ "$HOST_ARCH" = "x86_64" ]; then
    MUSL_BUILD=1
  elif [ "${IMAGES:-0}" = "1" ]; then
    MUSL_BUILD=1
  else
    MUSL_BUILD=0
  fi
fi
if [ "$MUSL_BUILD" = "1" ]; then
  OUT="rust/target/$MUSL/release"
else
  OUT="rust/target/release"
fi

step "1/7 toolchain"
node -e '
  const [major, minor] = process.versions.node.split(".").map(Number);
  if (major < 22 || (major === 22 && minor < 12)) {
    console.error("Node >= 22.12 required, found " + process.version);
    process.exit(1);
  }'
echo "node $(node -v), $(cargo --version), $(python3 --version)"

if [ "$MUSL_BUILD" = "1" ]; then
  step "2/7 rust: unit tests, host build, static build"
else
  step "2/7 rust: unit tests, host build"
fi
(cd rust && cargo test --release --quiet 2>&1 \
  | grep -E "^test result|FAILED|panicked" \
  | sed -E 's/; [0-9]+ ignored.*//' || true)
(cd rust && cargo build --release --quiet)
if [ "$MUSL_BUILD" = "1" ]; then
  # A static musl binary runs in a scratch container and as a Lambda
  # bootstrap, whatever glibc the host or the runtime has.
  rustup target list --installed | grep -q "$MUSL" \
    || rustup target add "$MUSL"
  (cd rust && cargo build --release --quiet --target "$MUSL")
else
  echo "skipping static $MUSL build on $HOST_OS/$HOST_ARCH (set MUSL_BUILD=1 to cross-compile)"
fi

step "3/7 typescript: install, type-check, compile, bundle, unit tests"
(cd ts && npm ci --no-audit --no-fund --loglevel=error)
(cd ts && npx tsc && node esbuild.mjs)
(cd ts && npm test 2>&1 | grep -E "^# (tests|pass|fail)")

step "4/7 the Rust intake and its TypeScript twin agree"
scripts/check-twins.sh

step "5/7 retrieval index (downloads the 23 MB embedding model once)"
(cd ts && INDEX_PATH="$ROOT/ts/index.json" \
  node dist/bundle/ingest.mjs "$ROOT/runbooks") | index_summary

step "6/7 Lambda packages"
rm -rf dist/lambda
mkdir -p dist/lambda/intake-ts
cp ts/dist/bundle/intake-lambda.mjs dist/lambda/intake-ts/
if [ "$MUSL_BUILD" = "1" ]; then
  mkdir -p dist/lambda/intake-rust
  cp "$OUT/intake" dist/lambda/intake-rust/bootstrap
else
  echo "skipping dist/lambda/intake-rust/bootstrap (needs static $MUSL build)"
fi

step "7/7 artifacts"
ls -l "$OUT/intake" "$OUT/vllm-gate" ts/dist/bundle/*.mjs \
  | awk '{printf "%9d  %s\n", $5, $9}'

if [ "${IMAGES:-0}" = "1" ]; then
  step "images"
  # Only what the bundles cannot contain is installed into the image: the
  # embedding runtime, and three packages that @google/adk loads by a name
  # it computes at run time (toA2a needs express and the A2A server,
  # MCPToolset the MCP client), which a bundler cannot see. Without them
  # the reason pod stops at start with: toA2a requires the optional peer
  # dependency "express". The versions are the ones in ts/package-lock.json.
  # The model is cached now so that pods need no egress.
  RT=dist/runtime
  rm -rf "$RT" && mkdir -p "$RT"
  (cd "$RT" && npm init -y >/dev/null && npm install --no-audit --no-fund \
    --loglevel=error --omit=dev @huggingface/transformers@4.3.2 \
    express@5.3.0 @a2a-js/sdk@0.3.14 @modelcontextprotocol/sdk@1.32.2)
  (cd "$RT" && node --input-type=module -e '
    const t = await import("@huggingface/transformers");
    await t.pipeline("feature-extraction", "Xenova/all-MiniLM-L6-v2",
      { dtype: "q8" });')
  # onnxruntime ships binaries for every platform plus GPU providers and
  # browser builds. Keep only this machine's CPU build.
  ORT="$RT/node_modules/onnxruntime-node/bin/napi-v6"
  KEEP="$ORT/linux/$(node -p process.arch)"
  find "$ORT" -mindepth 2 -maxdepth 2 -type d ! -path "$KEEP" \
    -exec rm -rf {} +
  rm -f "$KEEP"/libonnxruntime_providers_cuda.so \
        "$KEEP"/libonnxruntime_providers_tensorrt.so
  find "$RT/node_modules/onnxruntime-web" \
    \( -name '*.wasm' -o -name '*.map' \) -delete
  docker build -q -f deploy/docker/agents.Dockerfile -t holsti-agents:1.0 .
  docker build -q -f deploy/docker/rust.Dockerfile -t holsti-rust:1.0 .
  # The image has to be able to embed on its own, with no network.
  docker run --rm --network none -e INDEX_PATH=/tmp/index.json \
    holsti-agents:1.0 node bundle/ingest.mjs runbooks | index_summary
  docker image inspect holsti-agents:1.0 holsti-rust:1.0 \
    --format '{{index .RepoTags 0}} {{.Size}}' \
    | awk '{printf "%s  %.1f MB\n", $1, $2 / 1048576}'
fi
echo; echo "build ok"
