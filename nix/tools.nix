# Two commands on the GPU host. holsti-health says whether the scheduler,
# its authentication and Kubernetes are up; holsti-switch activates a new
# system-manager generation and goes back to the previous one when
# holsti-health says no. system-manager itself has no rollback yet.
{
  writeShellApplication,
  symlinkJoin,
  coreutils,
  gnugrep,
  slurm,
  munge,
  k3s,
}:

let
  health = writeShellApplication {
    name = "holsti-health";
    runtimeInputs = [ coreutils gnugrep slurm munge k3s ];
    text = ''
      # holsti-health [SECONDS]: wait up to SECONDS (default 120) for every
      # check to pass; print the first one still failing, and exit 1.
      limit="''${1:-120}"
      check() {
        for unit in munged slurmctld slurmd k3s; do
          if ! /bin/systemctl is-active --quiet "$unit"; then
            echo "$unit is not active"; return 1
          fi
        done
        munge -n | unmunge >/dev/null 2>&1 || { echo "munge cannot sign"; return 1; }
        scontrol ping 2>/dev/null | grep -q UP || { echo "slurmctld does not answer"; return 1; }
        state="$(sinfo -h -N -o '%T' 2>/dev/null | head -1)"
        case "$state" in
          idle|mixed|allocated|completing) ;;
          *) echo "the node is '$state'"; return 1 ;;
        esac
        if [ "$(id -u)" = 0 ]; then
          k3s kubectl get --raw /readyz >/dev/null 2>&1 || { echo "Kubernetes is not ready"; return 1; }
        fi
      }
      end=$(( $(date +%s) + limit ))
      while :; do
        if why="$(check)"; then echo "healthy"; exit 0; fi
        if [ "$(date +%s)" -ge "$end" ]; then echo "unhealthy: $why" >&2; exit 1; fi
        sleep 3
      done
    '';
  };

  switch = writeShellApplication {
    name = "holsti-switch";
    runtimeInputs = [ coreutils health ];
    text = ''
      # holsti-switch GENERATION: make GENERATION (a system-manager store
      # path) the running one; keep it only if holsti-health passes.
      if [ "$(id -u)" != 0 ]; then echo "run it with sudo" >&2; exit 2; fi
      new="$(readlink -f "$1")"
      profile=/nix/var/nix/profiles/system-manager-profiles/system-manager
      old="$(readlink -f "$profile" 2>/dev/null || true)"
      if [ "$new" = "$old" ]; then
        echo "already running $new"
      else
        echo "switching to $new"
        "$new/bin/register-profile"
        "$new/bin/activate"
      fi
      if holsti-health 180; then exit 0; fi
      if [ -n "$old" ] && [ "$old" != "$new" ]; then
        echo "going back to $old" >&2
        "$old/bin/register-profile"
        "$old/bin/activate"
        holsti-health 180 || echo "the previous generation is not healthy either" >&2
      fi
      exit 1
    '';
  };
in
symlinkJoin {
  name = "holsti-tools";
  paths = [ health switch ];
}
