{ self, inputs, ... }: {
  # Binary-cache server for the fleet, imported by vmtest and its successor,
  # the cache VM (modules/services/cache.nix), which
  # builds every host's config and serves the results over Tailscale;
  # followers pull from this cache during their own local `nh os boot`
  # instead of compiling from source (see cache-client.nix).
  flake.nixosModules.fleetCacheServer = { pkgs, lib, ... }: {
    # The signing key is the importer's: services.harmonia.cache.signKeyPaths.
    services.harmonia.cache.enable = true;

    # harmonia's default bind is [::]:5000 -- only open it on the Tailscale
    # interface. Unlike SSH (already open fleet-wide via openFirewall),
    # this is new and should never be reachable off the tailnet.
    networking.firewall.interfaces.tailscale0.allowedTCPPorts = [ 5000 ];
  };
}
