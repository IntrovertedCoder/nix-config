{ self, inputs, ... }: {
  flake.nixosModules.sshd = { pkgs, lib, config, ...}: let
    keyDir = ./authorized-keys;
    keyFiles = lib.filter (lib.hasSuffix ".pub") (lib.attrNames (builtins.readDir keyDir));
    # A key works from the tailnet only...
    tailnet = [ "100.64.0.0/10" "fd7a:115c:a1e0::/48" ];
    # ...plus, for these files:
    alsoFrom = {
      "alaptop.pub" = home;
      "antimony.pub" = home;
    };
    # Your computers' own ~/.ssh/nixos-pq. Beyond the tailnet, for when that is
    # down and for working on the cluster.
    home = [
      "10.123.0.0/16"                           # home LAN
      "10.1.0.0/21" "fd9a:7af:74af:1::/64"      # cluster Trusted segment
      "fd9a:7af:74af:ff::/64"                   # cluster mesh (`ssh -J` through a node, rescue installers)
      "fe80::/10"                               # link-local (break-glass to a node, the router VM)
    ];
  in {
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

    # Who may log in as shot: every authorized-keys/*.pub. A new device: put
    # its public key there, push, and rebuild the machines. A lost one: delete
    # its file (and the device from the tailnet), same steps.
    users.users.shot.openssh.authorizedKeys.keys = lib.concatMap (file: let
      from = lib.concatStringsSep "," (tailnet ++ (alsoFrom.${file} or [ ]));
      lines = lib.filter (l: l != "" && !lib.hasPrefix "#" l)
        (map lib.trim (lib.splitString "\n" (builtins.readFile (keyDir + "/${file}"))));
      # One key per line. Anything else, a private key above all, stops the
      # build; an option in front of the key would too.
      check = l: lib.throwIf (builtins.match "(ssh|ecdsa|sk)-[a-z0-9@.-]+ [A-Za-z0-9+/]+=*( .*)?" l == null)
        "authorized-keys/${file}: not a public key (ssh-... AAAA... name)" l;
    in map (l: ''from="${from}" ${check l}'') lines) keyFiles;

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
