{ self, inputs, ... }: {
  flake.nixosModules.ssh = { pkgs, lib, ...}: let
    # Your machines' sshd (sshd.nix): port 20530, user shot. The
    # post-quantum key first, ~/.ssh/nixos for what doesn't take it yet
    # (rescue ISOs built before 2026-12, services on the current cluster).
    #
    # Their host keys are pinned below, and ssh is told to use the
    # post-quantum one (ML-DSA-44 + Ed25519; the default order puts it
    # last). Only for these hosts: with HostKeyAlgorithms set, ssh no longer
    # falls back to a key type it already knows, so a host whose ML-DSA key
    # isn't pinned would fail with "host identification has changed".
    mine = {
      Port = 20530;
      User = "shot";
      IdentityFile = [ "~/.ssh/nixos-pq" "~/.ssh/nixos" ];
      IdentitiesOnly = "yes";
      HostKeyAlgorithms = "^ssh-mldsa44-ed25519";
    };
    # The nodes of the clusters that are live (_clusters.nix).
    clusterHosts = lib.concatMapAttrs (_: c: lib.optionalAttrs c.live c.hosts)
      (import ../../cluster/_clusters.nix);
    # Your machines' ML-DSA host keys (public halves next to each host's
    # config). A reinstalled host makes a new one: replace its file, taking
    # the new key over a connection you already trust (its Ed25519 key).
    machines = [ "vmtest" "alaptop" "antimony" ];
    pqKey = h: lib.removeSuffix "\n"
      (builtins.readFile (../../systems + "/${h}/ssh_host_mldsa44_ed25519_key.pub"));
  in {
    imports = [
      inputs.home-manager.nixosModules.home-manager
    ];

    # /etc/ssh/ssh_known_hosts, read alongside ~/.ssh/known_hosts.
    programs.ssh.knownHosts =
      lib.genAttrs machines (h: {
        hostNames = [ "[${h}]:20530" ];
        publicKey = pqKey h;
      })
      // lib.mapAttrs (_: h: {
        hostNames = [ "[${h.sshAddr}]:20530" ];
        publicKey = h.hostKeyPq;
      }) clusterHosts;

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
        # `ssh test-node1` ...: the node's address from _hosts.nix; its
        # ML-DSA host key is pinned above.
        // lib.mapAttrs (_: h: mine // { HostName = h.sshAddr; }) clusterHosts;
      };
    };
  };
}
