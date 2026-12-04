# The GPU host as system-manager sees it: Ubuntu stays in charge of the
# kernel, the NVIDIA driver and everything else, and this module adds only
# the scheduler, its authentication and a one-node Kubernetes, each from the
# pinned nixpkgs. A switch to a new version is one generation; health.sh
# decides whether it stays.
{
  lib,
  pkgs,
  gpus,
  holstiTools,
  ...
}:

let
  slurm = pkgs.slurm;
  munge = pkgs.munge;
  k3s = pkgs.k3s;
  files = import ./slurm.nix { inherit gpus; };
  # slurmd announces the node itself; the controller needs no host name.
  nodeConf = "Feature=holsti" + lib.optionalString (gpus > 0) " Gres=gpu:${toString gpus}";
in
{
  nixpkgs.hostPlatform = "x86_64-linux";

  users.users.munge = {
    isSystemUser = true;
    group = "munge";
    description = "MUNGE authentication";
  };
  users.groups.munge = { };
  users.users.slurm = {
    isSystemUser = true;
    group = "slurm";
    description = "Slurm controller";
  };
  users.groups.slurm = { };

  environment.etc =
    lib.mapAttrs (_: text: { inherit text; }) files
    // {
      # One node, the GPU left to Slurm: no ingress, no load balancer.
      "rancher/k3s/config.yaml".text = ''
        write-kubeconfig-mode: "0600"
        disable:
          - traefik
          - servicelb
      '';
    };

  environment.systemPackages = [
    slurm
    munge
    k3s
    holstiTools
  ];

  systemd.tmpfiles.rules = [
    "d /var/lib/slurm 0755 root root -"
    "d /var/lib/slurm/ctld 0700 slurm slurm -"
    "d /var/lib/slurm/d 0755 root root -"
    "d /var/log/slurm 0755 slurm slurm -"
  ];

  # The MUNGE key is made on this machine, once, and never leaves it: it is
  # not in the Nix store, which every user can read.
  systemd.services.munge-key = {
    description = "Create the MUNGE key if there is none";
    wantedBy = [ "multi-user.target" ];
    before = [ "munged.service" ];
    unitConfig.ConditionPathExists = "!/etc/munge/munge.key";
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      install -d -m 0700 -o munge -g munge /etc/munge
      ${munge}/bin/mungekey --create --keyfile=/etc/munge/munge.key
      chown munge:munge /etc/munge/munge.key
      chmod 0400 /etc/munge/munge.key
    '';
  };

  systemd.services.munged = {
    description = "MUNGE authentication";
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" "munge-key.service" ];
    requires = [ "munge-key.service" ];
    serviceConfig = {
      ExecStart = "${munge}/bin/munged --foreground --key-file=/etc/munge/munge.key";
      User = "munge";
      Group = "munge";
      RuntimeDirectory = "munge";
      RuntimeDirectoryMode = "0755";
      StateDirectory = "munge";
      StateDirectoryMode = "0711";
      Restart = "on-failure";
    };
  };

  systemd.services.slurmctld = {
    description = "Slurm controller";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" "munged.service" ];
    wants = [ "network-online.target" ];
    requires = [ "munged.service" ];
    restartTriggers = [ (builtins.toJSON files) ];
    serviceConfig = {
      ExecStart = "${slurm}/bin/slurmctld -D -s";
      ExecReload = "${pkgs.coreutils}/bin/kill -HUP $MAINPID";
      User = "slurm";
      Group = "slurm";
      LimitNOFILE = 65536;
      Restart = "on-failure";
    };
  };

  systemd.services.slurmd = {
    description = "Slurm node daemon";
    wantedBy = [ "multi-user.target" ];
    after = [ "munged.service" "slurmctld.service" ];
    requires = [ "munged.service" ];
    restartTriggers = [ (builtins.toJSON files) ];
    serviceConfig = {
      ExecStart = "${slurm}/bin/slurmd -D -s -Z --conf \"${nodeConf}\"";
      ExecReload = "${pkgs.coreutils}/bin/kill -HUP $MAINPID";
      # Slurm makes one cgroup per job under its own: systemd has to hand
      # the subtree over, and must not kill running jobs on a restart.
      Delegate = "yes";
      KillMode = "process";
      LimitMEMLOCK = "infinity";
      LimitSTACK = "infinity";
      LimitNOFILE = 131072;
      Restart = "on-failure";
    };
  };

  # The same unit as k3s's own installer writes, with the binary from Nix.
  systemd.services.k3s = {
    description = "Lightweight Kubernetes";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    restartTriggers = [ "${k3s}" ];
    serviceConfig = {
      Type = "notify";
      ExecStartPre = [
        "-/sbin/modprobe br_netfilter"
        "-/sbin/modprobe overlay"
      ];
      ExecStart = "${k3s}/bin/k3s server";
      KillMode = "process";
      Delegate = "yes";
      LimitNOFILE = 1048576;
      LimitNPROC = "infinity";
      LimitCORE = "infinity";
      TasksMax = "infinity";
      TimeoutStartSec = 0;
      Restart = "always";
      RestartSec = "5s";
    };
  };
}
