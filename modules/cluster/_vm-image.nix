# A VM's birth image knows what's in its own Nix store. nixpkgs builds the
# image with systemd-repart since 2026-11-26, and that leaves the store's
# database out (a container's image has it): the binary cache doesn't start
# without one, and `nix-store --gc` takes every path for garbage -- the running
# system too. So the image carries the list, and the first boot loads it, the
# way lxc-container.nix does. Drop this when nixpkgs' image does it itself.
# (The leading underscore keeps import-tree from loading this.)
{ config, lib, pkgs, ... }: {
  image.repart.partitions.root.contents."/nix-path-registration".source =
    "${pkgs.closureInfo { rootPaths = [ config.system.build.toplevel ]; }}/registration";

  systemd.services.register-nix-paths = {
    description = "Register Nix Store Paths";
    unitConfig = {
      DefaultDependencies = false;
      ConditionPathExists = "/nix-path-registration";
    };
    wantedBy = [ "sysinit.target" ];
    before = [ "sysinit.target" "shutdown.target" "nix-daemon.socket" "nix-daemon.service" ];
    after = [ "local-fs.target" ];
    conflicts = [ "shutdown.target" ];
    restartIfChanged = false;
    serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
    # The updates also need a "system" profile to go back to.
    script = ''
      ${lib.getExe' config.nix.package.out "nix-store"} --load-db < /nix-path-registration
      ${lib.getExe' config.nix.package.out "nix-env"} -p /nix/var/nix/profiles/system --set "$(readlink -f /run/current-system)"
      rm /nix-path-registration
    '';
  };
}
