#!/usr/bin/env bash
# Record, once, what the GPU job for the reason path needs from a cluster:
# with the stack of scripts/40-dev-up.sh running on the test cluster, inject
# the novel fault, let the real reflex agent hand it over to a stand-in for
# the reason agent, record that hand-over and the read-only tools' answers
# into fixtures/novel-evidence.json, and reset the stack.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"
. ./.dev.env
scripts/30-inject.sh reset >/dev/null
trap 'scripts/30-inject.sh reset >/dev/null' EXIT
scripts/30-inject.sh novel
REASON_URL=http://127.0.0.1:17190 node ts/dist/bundle/record-evidence.mjs \
  > fixtures/novel-evidence.json.part
mv fixtures/novel-evidence.json.part fixtures/novel-evidence.json
echo "recorded fixtures/novel-evidence.json"
