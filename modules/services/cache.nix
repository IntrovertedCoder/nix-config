{ self, inputs, lib, ... }: {
  # The fleet's build server and binary cache, what vmtest was: every Monday
  # it updates flake.lock, pushes it, builds every host and serves the
  # results (modules/fleet/). It updates itself in that same run, so its
  # entry in _instances.nix says update = "manual".
  #
  # Differences from vmtest: only this job, no desktop; its home, with the
  # checkout, is on the state volume; and its keys come from agenix instead
  # of having been put there by hand. It pushes with a deploy key of its own:
  # secrets/cache-github.pub, on GitHub, with write access.
  flake.nixosModules.cacheService = { config, pkgs, ... }: {
    imports = [
      self.nixosModules.serviceTailnet
      self.nixosModules.vmtestOrchestrator
      self.nixosModules.fleetBuilds
      self.nixosModules.fleetCacheServer
    ];

    age.secrets.cache-signing-key.file = ../../secrets/cache-signing-key.age;
    age.secrets.cache-github = { file = ../../secrets/cache-github.age; owner = "shot"; };
    services.harmonia.cache.signKeyPaths = [ config.age.secrets.cache-signing-key.path ];

    # The nodes fetch over the services network; your own machines over that
    # at home and over Tailscale elsewhere. Everything in it is public anyway
    # (this repo's builds), and signed.
    networking.firewall.allowedTCPPorts = [ 5000 ];

    users.users.shot = {
      isNormalUser = true;
      uid = 1000;
      extraGroups = [ "wheel" ];
      home = "/state/home";
    };
    nix.settings.trusted-users = [ "root" "@wheel" ];
    nix.registry.nixpkgs.flake = inputs.nixpkgs;
    # Three weeks: a machine that skipped an update still finds its old one.
    nix.gc = { automatic = true; dates = "Sun 12:00"; options = "--delete-older-than 21d"; };
    zramSwap.enable = true;

    programs.git = {
      enable = true;
      config.user = { name = "IntrovertedCoder"; email = "NATrotnic@gmail.com"; };
    };
    programs.ssh.knownHosts."github.com".publicKey =
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl";
    programs.ssh.extraConfig = ''
      Host github.com
        User git
        IdentityFile ${config.age.secrets.cache-github.path}
    '';

    # The checkout, on the first boot.
    systemd.services.nix-config-checkout = {
      description = "Clone nix-config";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      unitConfig.ConditionPathExists = "!/state/home/nix-config/.git";
      path = [ pkgs.git pkgs.openssh ];
      serviceConfig = { Type = "oneshot"; User = "shot"; Restart = "on-failure"; RestartSec = 60; };
      # Read over HTTPS (it's public), pushed over SSH
      script = ''
        git clone https://github.com/IntrovertedCoder/nix-config.git /state/home/nix-config
        git -C /state/home/nix-config remote set-url origin git@github.com:IntrovertedCoder/nix-config.git
      '';
    };
  };
}
