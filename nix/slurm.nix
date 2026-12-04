# The Slurm configuration of one machine that is controller, compute node
# and login node at once. A function, so that the rehearsal on a machine
# without systemd or a GPU can ask for the same file with two changes.
#
# Nothing here names the machine. slurmctld runs as "localhost", and slurmd
# registers itself as a dynamic node (slurmd -Z) with the CPUs and memory it
# detects, so the same file works on any host.
{
  gpus ? 1,
  # No systemd to delegate cgroups to: track processes by parent instead.
  cgroups ? true,
}:
{
  "slurm/slurm.conf" = ''
    ClusterName=holsti
    SlurmctldHost=localhost
    SlurmUser=slurm
    AuthType=auth/munge
    CredType=cred/munge
    StateSaveLocation=/var/lib/slurm/ctld
    SlurmdSpoolDir=/var/lib/slurm/d
    # No log files: the daemons run in the foreground under systemd,
    # which keeps what they print in the journal.
    SchedulerType=sched/backfill
    SelectType=select/cons_tres
    SelectTypeParameters=CR_Core_Memory
    ${
      if cgroups then
        ''
          ProctrackType=proctrack/cgroup
          TaskPlugin=task/cgroup,task/affinity
        ''
      else
        ''
          ProctrackType=proctrack/linuxproc
          TaskPlugin=task/none
        ''
    }
    # Without a database, a finished job is still recorded, one line each.
    JobCompType=jobcomp/filetxt
    JobCompLoc=/var/log/slurm/jobcomp.log
    # Finished jobs stay visible to scontrol and the REST API for this long.
    MinJobAge=900
    GresTypes=gpu
    # One dynamic node: slurmd -Z adds it with the hardware it finds.
    MaxNodeCount=1
    ReturnToService=2
    NodeSet=holsti Feature=holsti
    PartitionName=gpu Nodes=holsti Default=YES MaxTime=08:00:00 State=UP
  '';

  "slurm/cgroup.conf" = ''
    CgroupPlugin=${if cgroups then "cgroup/v2" else "disabled"}
    ConstrainCores=yes
    ConstrainRAMSpace=yes
    # A job sees the GPU only if it asked for one.
    ConstrainDevices=yes
  '';

  # The device files of the GPUs, so that a job holding gres/gpu:1 gets
  # CUDA_VISIBLE_DEVICES and the cgroup lets it open that device only.
  "slurm/gres.conf" =
    if gpus == 1 then
      "Name=gpu File=/dev/nvidia0\n"
    else if gpus > 1 then
      "Name=gpu File=/dev/nvidia[0-${toString (gpus - 1)}]\n"
    else
      "# no GPU\n";
}
