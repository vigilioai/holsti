#!/usr/bin/env bash
# Run the GPU jobs on the GPU host under Slurm, from this machine, and bring
# the results back into bench/results as gpu-*.json. The GPU host stays
# Ubuntu; Nix and system-manager add Slurm, MUNGE and k3s to it (nix/host.nix),
# and everything the jobs run is built there from flake.nix.
#
#   GPU_HOST=me@rtx-box scripts/gpu/slurm.sh check    the host, unchanged
#   GPU_HOST=me@rtx-box scripts/gpu/slurm.sh switch   apply nix/host.nix
#   GPU_HOST=me@rtx-box scripts/gpu/slurm.sh von      decision model jobs
#   GPU_HOST=me@rtx-box scripts/gpu/slurm.sh llm      language model jobs
#   GPU_HOST=me@rtx-box scripts/gpu/slurm.sh          both, llm after von
#   GPU_HOST=me@rtx-box scripts/gpu/slurm.sh status   the queue and the node
#
# Here: ssh with a key for GPU_HOST, rsync and python3, all part of macOS.
# There: Ubuntu with the NVIDIA driver, and Nix with flakes enabled. The
# first switch, which asks for your sudo password there, adds the rest; a
# job never needs it.
#
# A phase whose inputs did not change is not run again: its run directory
# is named by a hash of the bench closure's store path, the Python
# environment, the phase and the device, and a finished run is reused.
# RERUN=1 runs it anyway. HOLSTI_SUBMIT=cli submits with sbatch instead of
# slurmrestd.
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
case "$WHAT" in all|check|switch|von|llm|status) ;; *) echo "unknown: $WHAT" >&2; exit 2 ;; esac
DEVICE="${HOLSTI_DEVICE:-cuda}"
SUBMIT="${HOLSTI_SUBMIT:-rest}"
NIX=/nix/var/nix/profiles/default/bin/nix
PROFILE=/nix/var/nix/profiles/system-manager-profiles/system-manager
OUT=bench/results
say() { printf '\n== %s %s\n' "$(date +%H:%M:%S)" "$*" >&2; }

# One SSH connection for the whole run: every ssh and rsync below reuses it.
TMP="$(mktemp -d)"
SSHO="-o ControlMaster=auto -o ControlPath=$TMP/cm -o ControlPersist=600 -o ServerAliveInterval=30"
on() { ssh $SSHO "$GPU_HOST" "$@"; }
cleanup() {
  # Closing the pipe ends the slurmrestd of this run, if there is one.
  exec 9>&- 2>/dev/null || true
  ssh $SSHO -O exit "$GPU_HOST" >/dev/null 2>&1 || true
  rm -rf "$TMP"
}
trap cleanup EXIT

say "connect to $GPU_HOST"
RHOME="$(on 'printf %s "$HOME"')"
R="$RHOME/holsti"
on "test -x $NIX" || { echo "no Nix at $NIX on $GPU_HOST" >&2; exit 1; }

say "copy the source"
on "mkdir -p $R/src $R/runs"
# The host keeps its own flake.lock: flake.nix names both commits, so every
# lock resolves to the same trees.
rsync -az --delete --exclude .git --exclude node_modules --exclude target \
  --exclude /dist --exclude /ts/dist --exclude .logs --exclude .dev.env \
  --exclude '*.part' --exclude __pycache__ --exclude .gpu-runs \
  --exclude /flake.lock -e "ssh $SSHO" ./ "$GPU_HOST:$R/src/"

say "build there: the jobs, Slurm, the host generation"
built="$(on "cd $R/src && $NIX build --no-link --json .#bench .#slurm .#tools .#systemConfigs.default")"
eval "$(printf '%s' "$built" | python3 -c '
import json, sys
for d in json.load(sys.stdin):
    out = d["outputs"]["out"]
    for var, part in (("BENCH", "-holsti-bench-"), ("SLURM", "-slurm-"),
                      ("TOOLS", "-holsti-tools"), ("HOSTGEN", "-system-manager")):
        if part in out:
            print(f"{var}={out}")')"
for v in BENCH SLURM TOOLS HOSTGEN; do
  if [ -z "${!v:-}" ]; then echo "the build did not name $v" >&2; exit 1; fi
done
echo "   bench   $BENCH" >&2
echo "   host    $HOSTGEN" >&2

CURRENT="$(on "readlink -f $PROFILE 2>/dev/null || true")"
if [ "$WHAT" = check ]; then
  echo "   generation now  ${CURRENT:-none}" >&2
  on "set +e
    . /etc/os-release && echo \"   system  \$PRETTY_NAME\"
    echo \"   nix     \$($NIX --version)\"
    if command -v nvidia-smi >/dev/null; then
      nvidia-smi --query-gpu=name,driver_version,memory.total --format=csv,noheader \
        | sed 's/^/   gpu     /'
    else echo '   gpu     none found (no nvidia-smi)'; fi
    [ -z '$CURRENT' ] || $TOOLS/bin/holsti-health 5
    # What the first switch would collide with: the same programs from apt
    # or from k3s's own installer, whose files it will not overwrite.
    for pkg in slurm-wlm slurmctld slurmd munge; do
      dpkg-query -W -f='\${Status}' \$pkg 2>/dev/null | grep -q 'ok installed' \
        && echo \"   apt has \$pkg installed: remove it before the first switch\"
    done
    u=/etc/systemd/system/k3s.service
    [ -f \$u ] && [ ! -L \$u ] \
      && echo '   k3s from its own installer: run k3s-uninstall.sh before the first switch'
    true" >&2
  driver="$(on "nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>/dev/null | head -1" || true)"
  if [ -n "$driver" ] && [ "${driver%%.*}" -lt 580 ]; then
    echo "   driver $driver: the CUDA 13 wheels in bench/gpu/pyenv/uv.lock need 580 or newer" >&2
  fi
  if [ "$CURRENT" != "$HOSTGEN" ]; then say "a switch is due: scripts/gpu/slurm.sh switch"; fi
  exit 0
fi

if [ "$CURRENT" != "$HOSTGEN" ]; then
  if [ -n "${NO_SWITCH:-}" ]; then
    say "the host generation differs; NO_SWITCH is set, so it stays as it is"
  else
    say "switch $GPU_HOST to the new generation (sudo asks for your password there)"
    ssh -t $SSHO "$GPU_HOST" "sudo $TOOLS/bin/holsti-switch $HOSTGEN"
  fi
fi
[ "$WHAT" = switch ] && exit 0

if [ "$WHAT" = status ]; then
  on "$SLURM/bin/sinfo -N -o '%N %T %c %m %f %G'; $SLURM/bin/squeue -o '%i %j %T %M %R'"
  exit 0
fi

# The Python layer: one environment per uv.lock, built once and kept.
LOCK="$(on "sha256sum $R/src/bench/gpu/pyenv/uv.lock" | cut -c1-16)"
PYENV="${HOLSTI_PYENV:-$R/pyenv/$LOCK}"
if [ -z "${HOLSTI_PYENV:-}" ]; then
  say "the Python layer from uv.lock (the first time downloads several GB)"
  on "UV_PROJECT_ENVIRONMENT=$PYENV $BENCH/bin/uv sync --frozen --python 3.12 \
    --project $R/src/bench/gpu/pyenv"
fi

VERSION="$(sed -n 's/^  "version": "\(.*\)",$/\1/p' ts/package.json | head -1)"
COMMIT="$(git rev-parse --short=12 HEAD 2>/dev/null || true)"
if [ -n "$COMMIT" ] && [ -n "$(git status --porcelain 2>/dev/null)" ]; then
  COMMIT="$COMMIT with uncommitted changes"
fi

# The REST session: slurmrestd as the user who logged in, on a Unix socket
# in that user's directory, forwarded to a socket here that only this user
# can open; rest_auth/local admits only that user's processes, which the
# forwarded connection is. It lasts as long as file descriptor 9 is open.
LS="$TMP/rest.sock"
rest_start() {
  local rs="$R/.rest.sock" run
  # On the host: slurmrestd, until the input of this connection ends.
  run="rm -f $rs; $SLURM/bin/slurmrestd -a rest_auth/local unix:$rs &"
  run="$run p=\$!; cat >/dev/null; kill \$p"
  mkfifo "$TMP/hold"
  ssh -o ControlPath=none -o ServerAliveInterval=30 \
    -o ExitOnForwardFailure=yes -o StreamLocalBindUnlink=yes \
    -L "$LS:$rs" "$GPU_HOST" "$run" < "$TMP/hold" 2> "$TMP/rest.log" &
  exec 9> "$TMP/hold"
  python3 scripts/gpu/rest.py "$LS" ping >&2 \
    || { cat "$TMP/rest.log" >&2; exit 1; }
}

FAILED=""
AFTER=""
# phase NAME MINUTES: submit one phase, wait for it, fetch its files.
phase() {
  local name="$1" minutes="$2" key run gpus=1 job state
  [ "$DEVICE" = cuda ] || gpus=0
  key="$(printf '%s\n' "$BENCH" "$PYENV" "$name" "$DEVICE" \
    | python3 -c 'import hashlib, sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest()[:12])')"
  run="$R/runs/$name-$key"
  if [ -z "${RERUN:-}" ] && on "test -f $run/done"; then
    say "phase $name: inputs unchanged, reusing $run"
  else
    on "rm -rf $run && mkdir -p $run"
    set -- "PATH=/usr/local/bin:/usr/bin:/bin" "HOME=$RHOME" "LANG=C.UTF-8" \
      "HOLSTI_BENCH=$BENCH" "HOLSTI_PHASE=$name" "HOLSTI_PYENV=$PYENV" \
      "HOLSTI_OUT=$run" "HOLSTI_DEVICE=$DEVICE" "HOLSTI_VERSION=$VERSION" \
      "HOLSTI_COMMIT=$COMMIT" ${HOLSTI_HF_HOME:+"HF_HOME=$HOLSTI_HF_HOME"}
    say "phase $name: submit (Slurm decides when it starts)"
    if [ "$SUBMIT" = rest ]; then
      [ -e "$TMP/hold" ] || rest_start
      printf '#!/bin/bash\nexec "$HOLSTI_BENCH/bin/holsti-phase" "$HOLSTI_PHASE"\n' > "$TMP/job.sh"
      job="$(python3 scripts/gpu/rest.py "$LS" submit "holsti-$name" "$run" "$TMP/job.sh" \
        --gpus "$gpus" --minutes "$minutes" ${AFTER:+--after "$AFTER"} --env "$@")"
      echo "   job $job; on the host: scontrol show job $job" >&2
      python3 scripts/gpu/rest.py "$LS" wait "$job" > "$TMP/state" || true
    else
      local export="NONE"
      for kv in "$@"; do export="$export,$kv"; done
      job="$(on "cd $run && printf '#!/bin/bash\nexec \"\$HOLSTI_BENCH/bin/holsti-phase\" \"\$HOLSTI_PHASE\"\n' > job.sh \
        && $SLURM/bin/sbatch --parsable --job-name=holsti-$name --chdir=$run \
          --output=$run/job.log --exclusive --time=$minutes \
          $( [ "$gpus" -gt 0 ] && echo "--gres=gpu:$gpus" ) \
          ${AFTER:+--dependency=afterany:$AFTER} --export='$export' job.sh")"
      echo "   job $job" >&2
      on "while s=\$($SLURM/bin/scontrol show job -o $job | grep -o 'JobState=[A-Z_]*'); do \
            case \$s in *PENDING|*RUNNING|*CONFIGURING|*COMPLETING) sleep 5;; *) echo \$s; break;; esac; done" \
        > "$TMP/state" || true
    fi
    state="$(cat "$TMP/state")"
    echo "   $state" >&2
    AFTER="$job"
  fi
  mkdir -p ".gpu-runs/$name-$key"
  # --delete: a marker left from an earlier run must not pass for this one.
  rsync -az --delete -e "ssh $SSHO" "$GPU_HOST:$run/" ".gpu-runs/$name-$key/"
  if [ -f ".gpu-runs/$name-$key/done" ] && [ "$DEVICE" != cuda ]; then
    # Not a GPU measurement, so it must not become one in bench/results.
    echo "   device $DEVICE: the files stay in .gpu-runs/$name-$key" >&2
  elif [ -f ".gpu-runs/$name-$key/done" ]; then
    for f in ".gpu-runs/$name-$key"/gpu-*.json; do
      cp "$f" "$OUT/"
      echo "   wrote $OUT/${f##*/}" >&2
    done
    cp ".gpu-runs/$name-$key/run.json" "$OUT/gpu-$name-run.json"
  else
    echo "   phase $name did not finish; its files and logs are in .gpu-runs/$name-$key" >&2
    FAILED="$FAILED $name"
  fi
}

case "$WHAT" in
  von) phase von 60 ;;
  llm) phase llm 120 ;;
  all) phase von 60; phase llm 120 ;;
esac

if [ -n "$FAILED" ]; then
  say "failed:$FAILED"
  exit 1
fi
say "done; now run: python3 docs/build_tutorial.py"
exit
}
