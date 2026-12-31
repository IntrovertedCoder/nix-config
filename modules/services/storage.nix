{ self, ... }: {
  # The file server: the Ceph pools `media` and `important`, each as one
  # volume with ext4 on it, shared over NFSv4 (design doc, Storage access).
  # Nothing else on the cluster or the LAN is a Ceph client.
  #
  #   /export/media       films, shows, music: erasure-coded, any two disks or
  #                       one node may fail; can be re-made
  #   /export/important   documents and the like: 3 copies
  #
  # Who may mount what is the exports list below: your own devices, over
  # Tailscale (by this VM's Tailscale address), and the instances that need
  # it, over the services network. Everyone writes as the same user
  # (all_squash), so files never belong to whatever uid a client happens to
  # use -- and one that reaches a share can change everything in it.
  flake.nixosModules.storageService = { lib, pkgs, ... }: let
    lan = import ../cluster/_lan.nix;
    table = import ../cluster/_instances.nix;
    addr = name: "${lan.services.v6}::${toString table.${name}.host}";
    uid = 3000;
    opts = "sync,no_subtree_check,all_squash,anonuid=${toString uid},anongid=${toString uid}";
    tailnet = "100.64.0.0/10";
    share = path: clients: "${path} " + lib.concatMapStringsSep " " (c: "${c.who}(${c.mode},${opts})") clients;
  in {
    imports = [ self.nixosModules.serviceTailnet ];

    users.users.files = { isSystemUser = true; group = "files"; inherit uid; };
    users.groups.files.gid = uid;
    systemd.tmpfiles.rules = [
      "z /export/media 0775 files files -"
      "z /export/important 0770 files files -"
    ];

    services.nfs.server = {
      enable = true;
      exports = lib.concatLines [
        (share "/export/media" [
          { who = addr "plex"; mode = "ro"; }
          { who = tailnet; mode = "rw"; }
        ])
        (share "/export/important" [ { who = tailnet; mode = "rw"; } ])
      ];
    };
    # NFSv4 only: one port (rpcbind runs, but nothing can reach it). After a restart the server waits this
    # long for its clients to reclaim their locks before it answers new ones:
    # 15 s instead of 90, so a weekly restart is a short pause in a film.
    services.nfs.settings.nfsd = {
      vers3 = false; vers4 = true;
      grace-time = 15; lease-time = 15;
    };
    networking.firewall.allowedTCPPorts = [ 2049 ];

    # For copying the library in from the backup drive (its file systems,
    # and a terminal that survives a dropped connection).
    boot.supportedFilesystems = { btrfs = true; exfat = true; ntfs = true; xfs = true; };
    environment.systemPackages = [ pkgs.rsync pkgs.tmux ];
  };
}
