{ ... }: {
  # What the build server (vmtest, then the cluster's cache VM) builds and
  # caches every week.
  flake.nixosModules.fleetBuilds = { lib, ... }: {
    # Never the build server itself -- see modules/fleet/fleet.nix.
    # The cluster nodes too: they install only what this cache has
    # (modules/cluster/update.nix), an hour after this runs.
    var.fleet.hosts = [ "alaptop" "antimony" ]
      ++ builtins.attrNames (import ../cluster/_hosts.nix);
    # ...and the systems of the cluster's instances that don't build their
    # own (build = "cache" in modules/cluster/_instances.nix): the node doing
    # the weekly instance updates copies them in from here. No images: an
    # instance updates in place, and is only born from one (nix run .#tofu).
    var.fleet.extraBuilds = map (i: "nixosConfigurations.${i.system}.config.system.build.toplevel")
      (lib.filter (i: i.update == "auto" && i.build == "cache")
        (lib.attrValues (import ../cluster/_instances.nix)));
    # The console's release follows Ubiquiti's latest (modules/cluster/unifi-os.nix).
    # The check: its system builds (the download, unpacked), as the console
    # will build it.
    var.fleet.pins = [ {
      name = "unifi-os";
      app = "unifi-os-pin";
      file = "modules/cluster/_unifi-os-pin.json";
      check = "nixosConfigurations.unifi-os.config.system.build.toplevel";
    } ];
  };
}
