{ ... }: {
  # Plex, moved from the Docker container on the old cluster with its
  # library, watch history and users. The library's database names files by
  # the paths that container saw, so they stay the same here:
  #
  #   /data       share/Movies Shows
  #   /music      share/music
  #   /podcasts   share/podcasts
  #   /transcode  scratch space, on this VM's own disk
  #
  # Its state is on the state volume: "/state/plex/Plex Media Server", what
  # was /config/Library/Application Support/Plex Media Server.
  #
  # It listens on IPv4 only: 1.43.5 ignores its own IPv6 settings
  # (EnableIPv6, IPNetworkType; tested 2026-12-24, others report the same).
  # Trusted reaches services over IPv6 only, so the routers let it through to
  # this one port over IPv4 (lanV4Ports in _instances.nix).
  flake.nixosModules.plexService = { lib, pkgs, ... }: let
    lan = import ../cluster/_lan.nix;
    table = import ../cluster/_instances.nix;
  in {
    nixpkgs.config.allowUnfreePredicate = p: lib.getName p == "plexmediaserver";
    services.plex = {
      enable = true;
      dataDir = "/state/plex";
    };
    networking.firewall.allowedTCPPorts = [ 32400 ];

    # Read-only: Plex never needs to change the library. An automount, so a
    # storage VM that's away gives an error rather than an empty folder,
    # which Plex would take for deleted films. Soft, with minutes of patience:
    # a restart of the storage VM is a pause, not a stopped film.
    boot.supportedFilesystems.nfs = true;
    fileSystems."/mnt/media" = {
      device = "[${lan.services.v6}::${toString table.storage.host}]:/export/media";
      fsType = "nfs";
      options = [
        "nfsvers=4.2" "ro" "soft" "timeo=600" "retrans=2" "noatime"
        "noauto" "x-systemd.automount" "x-systemd.mount-timeout=30s" "_netdev"
      ];
    };
    systemd.tmpfiles.rules = [
      "L+ /data - - - - /mnt/media/Movies Shows"
      "L+ /music - - - - /mnt/media/music"
      "L+ /podcasts - - - - /mnt/media/podcasts"
      "d /transcode 0750 plex plex 1d"
      "d /state/plex 0750 plex plex -"
    ];
    systemd.services.plex = {
      after = [ "mnt-media.automount" "network-online.target" ];
      wants = [ "mnt-media.automount" "network-online.target" ];
      # It starts once the library is there, however long that takes (after a
      # power cut the storage VM may come up later). Its launcher only takes
      # in the folders that exist at that moment: a Plex started without them
      # never saw them again (found in testing, 2026-12-24).
      preStart = "until [ -d /data/ ]; do sleep 5; done";
      serviceConfig.TimeoutStartSec = "infinity";
      # Stop Plex itself and wait for it, then its helpers (KillMode mixed).
      # nixpkgs' way, SIGQUIT to all of them at once, dumped core at every
      # stop, and the helpers could hold it up for 90 s.
      serviceConfig.ExecStop = lib.getExe (pkgs.writeShellApplication {
        name = "plex-stop";
        runtimeInputs = [ pkgs.procps pkgs.coreutils ];
        text = /* bash */ ''
          pkill -TERM -x 'Plex Media Serv' || exit 0   # the kernel's 15 letters
          for _ in $(seq 60); do
            pgrep -x 'Plex Media Serv' >/dev/null || exit 0
            sleep 0.5
          done
        '';
      });
      serviceConfig.KillMode = "mixed";
    };
  };
}
