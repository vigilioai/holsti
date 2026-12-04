{
  description = "Holsti: the GPU host (Slurm, MUNGE and k3s on Ubuntu) and the GPU jobs";

  # Both inputs name one commit, so the lock file can only ever resolve to
  # these two trees; scripts/gpu/slurm.sh builds everything from them.
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/d4f25a3e562008648d45bcf2d70bcc7422cad84e";
    system-manager = {
      url = "github:numtide/system-manager/7dc61e113afa23d51ceb92feb186dc708297efb3";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    { self, nixpkgs, system-manager }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      version = (builtins.fromJSON (builtins.readFile ./ts/package.json)).version;
      # The GPUs Slurm hands out on this host.
      gpus = 1;
      tools = pkgs.callPackage ./nix/tools.nix { };
      bench = pkgs.callPackage ./nix/bench.nix { inherit version; };
    in
    {
      packages.${system} = {
        inherit bench tools;
        default = bench;
        slurm = pkgs.slurm;
        # The Slurm files for a machine without a GPU or systemd, which is
        # how the jobs were rehearsed before a GPU host existed.
        rehearsal-etc = pkgs.linkFarm "holsti-rehearsal-etc" (
          pkgs.lib.mapAttrsToList (name: text: {
            inherit name;
            path = pkgs.writeText (baseNameOf name) text;
          }) (import ./nix/slurm.nix { gpus = 0; cgroups = false; })
        );
      };

      systemConfigs.default = system-manager.lib.makeSystemConfig {
        modules = [ ./nix/host.nix ];
        specialArgs = {
          inherit gpus;
          holstiTools = tools;
        };
      };
    };
}
