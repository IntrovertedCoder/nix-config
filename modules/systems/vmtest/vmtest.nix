{ self, inputs, ... }: {
  flake.nixosConfigurations.vmtest = inputs.nixpkgs.lib.nixosSystem {
    modules = [
      self.nixosModules.global
      self.nixosModules.vmtestSettings
      self.nixosModules.vmtestDisko
      self.nixosModules.user-shot
      self.nixosModules.sshd
      self.nixosModules.customFirewall
      self.nixosModules.workstation
      self.nixosModules.sunshine
      self.nixosModules.vmtestOrchestrator
      self.nixosModules.fleetCacheServer
      self.nixosModules.ageIdentity
      { nixpkgs.hostPlatform = "x86_64-linux"; }
    ];
  };

  flake.nixosModules.vmtestSettings = { pkgs, lib, ... }: {

    boot.loader.systemd-boot.enable = true;
    boot.loader.efi.canTouchEfiVariables = true;

    networking.hostName = "vmtest";
    networking.networkmanager.enable = true;

    # Hosts vmtest builds and caches for every Thursday. Never includes
    # "vmtest" itself -- see modules/fleet/fleet.nix.
    # The cluster nodes too: they install only what this cache has
    # (modules/cluster/update.nix), an hour after this runs.
    var.fleet.hosts = [ "alaptop" "antimony" ]
      ++ builtins.attrNames (import ../../cluster/_hosts.nix);
    # ...and the systems of the cluster's instances that don't build their
    # own (build = "cache" in modules/cluster/_instances.nix): the node doing
    # the weekly instance updates copies them in from here. No images: an
    # instance updates in place, and is only born from one (nix run .#tofu).
    var.fleet.extraBuilds = map (i: "nixosConfigurations.${i.system}.config.system.build.toplevel")
      (lib.filter (i: i.update == "auto" && i.build == "cache")
        (lib.attrValues (import ../../cluster/_instances.nix)));
    # The console's release follows Ubiquiti's latest (modules/cluster/unifi-os.nix).
    # The check: its system builds (the download, unpacked), as the console
    # will build it.
    var.fleet.pins = [ {
      name = "unifi-os";
      app = "unifi-os-pin";
      file = "modules/cluster/_unifi-os-pin.json";
      check = "nixosConfigurations.unifi-os.config.system.build.toplevel";
    } ];

    # Example two-monitor layout for the not-yet-built desktop: a 1440p
    # ultrawide with a 1080p monitor rotated vertical to its right, bottom
    # edges aligned. Output names (DP-1/DP-2) and refresh rates are
    # placeholders -- check the real ones with `wlr-randr` once it exists
    # and update to match.
    var.monitors = [
      { name = "DP-1"; width = 3440; height = 1440; refresh = 144; x = 0; y = 0; scale = 1.0; primary = true; }
      { name = "DP-2"; width = 1080; height = 1920; refresh = 60; x = 3440; y = -480; scale = 1.0; }
    ];

    fileSystems."/mnt/tv" = {
      device = "10.123.123.10:/mnt/share";
      fsType = "nfs";
    };
    # optional, but ensures rpc-statsd is running for on demand mounting
    boot.supportedFilesystems = [ "nfs" ];

    users.users.sat = {
      isNormalUser = true;
      description = "User for SMB share";
      # Optional: prevent local login if this user is purely for the share
      shell = pkgs.shadow; 
    };

    services.samba = {
      enable = true;
      openFirewall = true; # Opens TCP 139/445 and UDP 137/138
      
      settings = {
        global = {
          "workgroup" = "WORKGROUP";
          "server string" = "NixOS SMB Server";
          "netbios name" = "nixos-smb";
          "security" = "user";
          # Disable guest access globally for extra security
          "guest account" = "nobody";
          "map to guest" = "bad user";
        };
        
        "PrivateShare" = {
          "path" = "/mnt/tv/share/Movies Shows"; # Replace with your actual path
          "browseable" = "yes";
          "read only" = "no";
          "guest ok" = "no";
          "valid users" = "sat";      # Restricts access to this user ONLY
          "force user" = "shot";       # Forces all file operations to be owned by this user
          "create mask" = "0644";
          "directory mask" = "0755";
        };
      };
    };






    boot.initrd.availableKernelModules = [
      "virtio_pci"
      "virtio_scsi"
      "virtio_blk"
      "sd_mod"
      "ata_piix"
    ];

    environment.systemPackages = [
      pkgs.vim
    ];

    networking.firewall.enable = true;

    var.firewall.untrustedInterfaces = {
      "ygg0" = {
        ipGroups = {
          "myDevices" = {
            ips = [ 
              "202:d9a4:dafb:21e6:f536:764b:144b:32a6 "
            ];
            allowedTCPPorts = [ 22 ];
          };

          # "friends" = {
          #   ips = [ 
          #     "200:1234:5678::abcd" 
          #   ];
          #   allowedTCPPorts = [ 25565 ]; 
          # };
        };

        # Open a basic landing page or public service to all of yggdrasil
        # generalAllowedTCPPorts = [ 80 443 ]; 
      };
    };

    home-manager.users.shot.home.stateVersion = "26.05";
    system.stateVersion = "26.05";
  };
}
