{ ... }: let
  svc = (import ../cluster/_lan.nix).services;
  cache = (import ../cluster/_instances.nix).cache.host;
in {
  # Trusts the fleet's binary cache. Imported automatically by follower.nix --
  # every follower always wants to trust the cache it's built to pull from --
  # and by the cluster's nodes (update.nix).
  flake.nixosModules.fleetCacheClient = { ... }: {
    nix.settings = {
      substituters = [
        # The cluster's cache VM (modules/services/cache.nix): at home, and
        # for the nodes themselves, without Tailscale; elsewhere over it.
        "http://[${svc.v6}::${toString cache}]:5000"
        "http://cache:5000"
        # Its predecessor. TODO: drop it, and its key, once the old cluster
        # is gone and every machine has updated from the new one.
        "http://vmtest:5000"
      ];
      # Public halves: they only verify a signature, never forge one.
      trusted-public-keys = [
        "cache-1:gLDLVGajZWREP7rerw3o4qDPz3vEfr55pzWPKWeffHE="   # secrets/cache-signing-key.age
        "vmtest-1:FHqwA+5C3phjpHYoFAfuBJecLWqQR2rvy2c3SroYrAQ="
      ];
      # Give up quickly on the ones that don't answer.
      connect-timeout = 5;
      # ...and go on without them. By default one unreachable cache fails the
      # whole build ("unable to download", found 2026-12-24 with vmtest away).
      fallback = true;
    };
  };
}
