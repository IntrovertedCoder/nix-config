{ self, inputs, lib, ... }: let
  table = import ../cluster/_instances.nix;
  lan = import ../cluster/_lan.nix;
  metrics = import ../cluster/_metrics.nix;
  # The entries on the services network (`host` set); the UniFi console has
  # its own module and address.
  services = lib.filterAttrs (_: i: i ? host) table;
  hosts = lib.mapAttrsToList (_: i: i.host) services;
in {
  # Every service instance is a small NixOS system: what they share is here
  # (serviceInstance), what each one does is flake.nixosModules.<name>Service
  # in its own file beside this one. A new service is that file plus an entry
  # in modules/cluster/_instances.nix; opentofu/services.tf creates it from
  # the entry.
  flake.nixosConfigurations =
    assert lib.assertMsg (lib.allUnique hosts) "_instances.nix: two instances have the same host number";
    lib.mapAttrs' (name: i: lib.nameValuePair i.system (inputs.nixpkgs.lib.nixosSystem {
      specialArgs.incusType = i.type;
      modules = [
        self.nixosModules.serviceInstance
        self.nixosModules."${name}Service"
        { var.instance = { inherit name; } // i; }
      ];
    })) services;

  flake.nixosModules.serviceInstance = { config, lib, pkgs, modulesPath, incusType, ... }: let
    cfg = config.var.instance;
    vm = incusType == "virtual-machine";
    volumes = cfg.volumes or { };
  in {
    imports = [
      "${modulesPath}/virtualisation/${if vm then "incus-virtual-machine" else "lxc-container"}.nix"
      inputs.agenix.nixosModules.default
    ] ++ lib.optional vm ../cluster/_vm-image.nix;

    options.var.instance = lib.mkOption {
      type = lib.types.attrs;
      description = "This instance's entry in modules/cluster/_instances.nix, plus its name.";
    };

    config = lib.mkMerge [
      {
        nixpkgs.hostPlatform = "x86_64-linux";
        networking.hostName = cfg.name;
        system.stateVersion = "26.11";

        # Static, both families: 10.90.0.<host> and ...:90::<host>, the same
        # digits. OpenTofu gives the NIC the same addresses, so OVN agrees.
        networking.useDHCP = false;
        networking.useNetworkd = true;
        systemd.network.networks."10-services" = {
          # By MAC: a VM calls it enp5s0, a container eth0.
          matchConfig.MACAddress = "02:74:af:5a:00:${lib.fixedWidthString 2 "0" (lib.toLower (lib.toHexString cfg.host))}";
          address = [ "${lan.services.v4}.${toString cfg.host}/24" "${lan.services.v6}::${toString cfg.host}/64" ];
          routes = [
            { Gateway = "${lan.services.v4}.1"; }
            # Only what's local: there's no IPv6 internet (design doc, IPv6).
            { Gateway = "${lan.services.v6}::1"; Destination = lan.ula; }
          ];
          dns = [ "${lan.segments.transit.v4}.1" ];
          networkConfig = { IPv6AcceptRA = false; };
        };
        networking.nftables.enable = true;

        # No SSH: `incus exec <name> -- ...` from a node, like the console.
        services.openssh.enable = lib.mkForce false;

        # Its numbers, for the monitoring instance only.
        services.prometheus.exporters.node = { enable = true; port = metrics.instance.node; enabledCollectors = [ "systemd" ]; };
        networking.firewall.extraInputRules = ''
          ip6 saddr ${lan.services.v6}::${toString table.monitoring.host} tcp dport { ${
            lib.concatMapStringsSep ", " toString ([ metrics.instance.node ] ++ lib.attrValues (cfg.metrics or { }))} } accept
        '';

        # Small: no bundled nixpkgs (the console ran out of inodes on it,
        # unifi-os.nix), no manuals.
        system.installer.channel.enable = false;
        documentation.enable = lib.mkForce false;
        documentation.nixos.enable = lib.mkForce false;
        services.journald.settings.Journal.SystemMaxUse = "200M";
        nix.settings.experimental-features = [ "nix-command" "flakes" ];

        # Secrets: the instance's own age identity, on its state volume, put
        # there once by `nix run .#cluster-instance-key -- <name>`. A birth
        # image holds none, so nothing secret is in the store or in Incus.
        age.identityPaths = lib.mkForce [ "/state/age/identity" ];
      }

      # Its own DNS (above), not a copy of the node's.
      (lib.mkIf (!vm) { networking.useHostResolvConf = false; })

      # A VM formats and mounts its volumes itself; a container gets them
      # mounted by Incus at the same paths (services.tf).
      (lib.mkIf vm {
        services.fstrim.enable = true;   # freed blocks go back to Ceph
        fileSystems = lib.mapAttrs' (v: d: lib.nameValuePair d.path {
          device = "/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_incus_${v}";
          fsType = "ext4";
          autoFormat = true;
          autoResize = true;             # a bigger size in the table is enough
          options = [ "noatime" ];
          # The age identity is read before stage 2 mounts anything.
          neededForBoot = d.path == "/state";
        }) volumes;
      })
    ];
  };
}
