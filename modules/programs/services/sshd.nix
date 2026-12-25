{ self, inputs, ... }: {
  flake.nixosModules.sshd = { pkgs, lib, config, ...}: {
    preservation.preserveAt."/persistent" = {
      files = [
        { file = "/etc/ssh/ssh_host_ed25519_key"; mode = "0600"; how = "symlink"; inInitrd = true; }
        { file = "/etc/ssh/ssh_host_ed25519_key.pub"; mode = "0644"; how = "symlink"; inInitrd = true; }
        { file = "/etc/ssh/ssh_host_rsa_key"; mode = "0600"; how = "symlink"; inInitrd = true; }
        { file = "/etc/ssh/ssh_host_rsa_key.pub"; mode = "0644"; how = "symlink"; inInitrd = true; }
        { file = "/etc/ssh/ssh_host_mldsa44_ed25519_key"; mode = "0600"; how = "symlink"; inInitrd = true; }
        { file = "/etc/ssh/ssh_host_mldsa44_ed25519_key.pub"; mode = "0644"; how = "symlink"; inInitrd = true; }
      ];
    };

    systemd.tmpfiles.rules = [
      "d /persistent/etc/ssh -"
    ];

    users.users.shot.openssh.authorizedKeys.keys = [
      # ~/.ssh/nixos: the original key, from anywhere. Still used by services
      # on the current cluster; remove once they've moved to the key below.
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINdnAXOp0q2Ehf9KwXo2KXOD/UDnam7uyezYnUm1WdnA shot"
      # ~/.ssh/nixos-pq: post-quantum (ML-DSA-44 + Ed25519, OpenSSH 10.6+),
      # only from: the tailnet; the home LAN; the cluster's Trusted segment;
      # the cluster mesh (`ssh -J` through a node, rescue installers reached
      # through a tunnel); link-local (break-glass to a node's fe80::<lanId>,
      # the router VM's management link).
      ''from="${lib.concatStringsSep "," [
        "100.64.0.0/10" "fd7a:115c:a1e0::/48"      # Tailscale
        "10.123.0.0/16"                           # home LAN
        "10.1.0.0/21" "fd9a:7af:74af:1::/64"      # cluster Trusted segment
        "fd9a:7af:74af:ff::/64"                   # cluster mesh
        "fe80::/10"                               # link-local
      ]}" ${lib.removeSuffix "\n" (builtins.readFile ./shot-pq.pub)}''
      # The phone's own key, only over Tailscale. Lost phone: remove this line
      # and the phone from the tailnet.
      ''from="100.64.0.0/10,fd7a:115c:a1e0::/48" ${lib.removeSuffix "\n" (builtins.readFile ./phone-pq.pub)}''
    ];

    services.openssh = {
      enable = true;
      ports = [ 20530 ];
      # hostKeys: NixOS's default since 26.11, RSA, Ed25519 and a post-quantum
      # ML-DSA-44 + Ed25519 key, at the paths we had already chosen; all
      # preserved. The symlinks only appear at boot, so a
      # change here goes in with `nh os boot` + reboot, not a switch (else
      # sshd-keygen makes a throwaway key on the RAM root). Cluster nodes get
      # theirs pre-seeded at install, so the pinned keys in _hosts.nix match
      # (cluster-testlab).
      settings = {
        PasswordAuthentication = false;
        KbdInteractiveAuthentication = false;
        AllowTcpForwarding = false;
        ClientAliveCountMax = 2;
        MaxAuthTries = 3;
        MaxSessions = 4;
        TCPKeepAlive = false;
        PermitRootLogin = "no";
        AllowAgentForwarding = false;
        LogLevel = "VERBOSE";
      };
    };

    services.fail2ban = {
      enable = true; 
      jails.sshd = {
        settings = {
          enabled = true;
          port = lib.concatStringsSep "," (builtins.map toString config.services.openssh.ports);
          backend = "systemd";
        };
      };
    };
  };
}
