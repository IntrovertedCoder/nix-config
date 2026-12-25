{ self, inputs, lib, ... }: let
  hosts = import ./_hosts.nix;
  clusters = import ./_clusters.nix;
in {
  flake.nixosConfigurations = lib.mapAttrs (name: host: inputs.nixpkgs.lib.nixosSystem {
    modules = [
      self.nixosModules.global
      self.nixosModules.clusterNode
      self.nixosModules.clusterVersions
      self.nixosModules.clusterTime
      self.nixosModules.clusterCeph
      self.nixosModules.clusterIncus
      self.nixosModules.clusterTailscale
      self.nixosModules.clusterTools
      self.nixosModules.ageIdentity
      self.nixosModules.clusterHealth
      self.nixosModules.clusterHealthchecks
      self.nixosModules.clusterRouter
      self.nixosModules.clusterExporters
      self.nixosModules.clusterOvn
      self.nixosModules.clusterUnifi
      self.nixosModules.clusterUpdate
      self.nixosModules.clusterSetupAccess
      self.nixosModules.clusterDisko
      self.nixosModules.user-shot
      self.nixosModules.sshd
      self.nixosModules.nftFirewall
      {
        nixpkgs.hostPlatform = "x86_64-linux";
        networking.hostName = name;
        var.cluster = {
          inherit name host;
          settings = clusters.${host.cluster};
          inherit (clusters.${host.cluster}) hosts;   # only its own cluster's nodes
        };
        # Weekly, an hour after vmtest's update (update.nix, _schedule.nix).
        var.cluster.autoUpdate.enable = clusters.${host.cluster}.alwaysOn;
      }
    ] ++ lib.optional host.test self.nixosModules.clusterTestAccess;
  }) hosts;
}
