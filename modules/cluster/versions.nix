{ ... }: {
  # The releases of Ceph, Incus and OVN the cluster runs, held here so a new
  # one is always a decision: Ceph and Incus can't go back once upgraded, and
  # a new OVN can need its databases converted (ovn.nix). When flake.lock
  # brings another release than these, the nodes' systems don't build --
  # vmtest says so, and every node keeps running what it has (update.nix).
  # Point releases (20.2.4 -> 20.2.5) are the same release and pass.
  #
  # To move: read the release notes, set the new release below, try it with
  # `nix run .#elements-update -- --local`, then push.
  flake.nixosModules.clusterVersions = { config, lib, pkgs, ... }: let
    releases = {
      Ceph  = { release = "20.2";  version = pkgs.ceph.version; };
      Incus = { release = "7.0";   version = config.virtualisation.incus.package.version; };
      OVN   = { release = "26.09"; version = pkgs.ovn.version; };
    };
  in {
    assertions = lib.mapAttrsToList (what: { release, version }: {
      assertion = lib.versions.majorMinor version == release;
      message = "${what} would move from ${release} to ${version}: upgrade it by hand (modules/cluster/versions.nix)";
    }) releases;
  };
}
