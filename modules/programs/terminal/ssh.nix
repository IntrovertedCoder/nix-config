{ self, inputs, ... }: {
  flake.nixosModules.ssh = { pkgs, lib, ...}: let
    # Your machines' sshd (sshd.nix): port 20530, user shot. The
    # post-quantum key first, ~/.ssh/nixos for what doesn't take it yet
    # (rescue ISOs built before 2026-12, services on the current cluster).
    mine = {
      Port = 20530;
      User = "shot";
      IdentityFile = [ "~/.ssh/nixos-pq" "~/.ssh/nixos" ];
      IdentitiesOnly = "yes";
    };
    clusterHosts = import ../../cluster/_hosts.nix;
  in {
    imports = [
      inputs.home-manager.nixosModules.home-manager
    ];

    preservation.preserveAt."/persistent" = {
      users.shot = {
        directories = [
          { directory = ".ssh"; mode = "0700"; }
        ];
      };
    };

    home-manager.users.shot = {
      home.packages = with pkgs; [
        sshfs
      ];
      programs.ssh = {
        enable = true;
        enableDefaultConfig = false;
        settings = {
          "*" = {
            ServerAliveInterval = 60;
            AddKeysToAgent = "yes";
            ForwardAgent = "no";
            # Prefer the post-quantum host key (ML-DSA-44 + Ed25519) wherever
            # it is known; the default puts it last. Hosts without one, like
            # GitHub, keep using Ed25519. Once logged in, UpdateHostKeys (on
            # by default) learns a host's new keys into known_hosts.
            HostKeyAlgorithms = "^ssh-mldsa44-ed25519";
          };
          "10.123.*.*" = {
            User = "shot";
            IdentityFile = mine.IdentityFile;
            IdentitiesOnly = "yes";
          };
          # `ssh vmtest`, `ssh alaptop`, `ssh antimony`: over Tailscale
          # (MagicDNS names).
          "vmtest alaptop antimony" = mine;
        }
        # `ssh test-node1` ...: the node's address from _hosts.nix, where its
        # host keys are pinned in ~/.ssh/known_hosts (cluster-known-hosts).
        // lib.mapAttrs (_: h: mine // { HostName = h.sshAddr; }) clusterHosts;
      };
    };
  };
}
