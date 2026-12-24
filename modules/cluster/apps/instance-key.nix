{ ... }: {
  perSystem = { pkgs, lib, ... }: let
    cluster = import ./_lib.nix { inherit pkgs lib; };
  in lib.mkIf pkgs.stdenv.hostPlatform.isLinux {
    packages.cluster-instance-key = cluster.mkApp {
      name = "cluster-instance-key";
      runtimeInputs = [ pkgs.age ];
      text = /* bash */ ''
        # Give a service instance its age identity, so it can open its secrets
        # (modules/services/instances.nix):
        #
        #   nix run .#cluster-instance-key -- <instance>
        #
        # Once per instance, right after OpenTofu created it: the identity
        # stays on its state volume (/state/age/identity), through updates and
        # replacements. It comes from secrets/agekeys/<instance>.age, which
        # only you can open. Then the instance restarts, to decrypt them.
        #
        # For a new instance with secrets, first:
        #   age-keygen -pq | tee >(age-keygen -y > secrets/recipients/<name>.pub) \
        #     | age -R secrets/recipients/shot.pub -o secrets/agekeys/<name>.age
        # and add it to secrets.nix, there and to each secret it needs.
        inst=''${1:?usage: cluster-instance-key <instance>}
        AGE_IDENTITY=''${AGE_IDENTITY:-$HOME/.ssh/nixos-age}
        file=secrets/agekeys/$inst.age
        [ -f "$file" ] || { echo "no $file: see the top of modules/cluster/apps/instance-key.nix" >&2; exit 1; }

        node=""
        for n in "''${NODES[@]}"; do
          if on "$n" true 2>/dev/null; then node=$n; break; fi
        done
        [ -n "$node" ] || { echo "no node answers over SSH" >&2; exit 1; }

        # Never through a file: decrypted here, straight into the instance.
        age -d -i "$AGE_IDENTITY" "$file" | on "$node" "incus exec $inst -- /run/current-system/sw/bin/sh -c '
          PATH=/run/current-system/sw/bin; umask 077
          [ -d /state ] || { echo \"it has no /state\" >&2; exit 1; }
          mkdir -p /state/age && cat > /state/age/identity.new && [ -s /state/age/identity.new ] \
            && mv /state/age/identity.new /state/age/identity && sync'"
        echo "== $inst has its identity; restarting it"
        on "$node" "incus restart $inst --timeout 120" </dev/null
        echo "== done. What it opened:"
        for _ in $(seq 30); do
          if out=$(on "$node" "incus exec $inst -- /run/current-system/sw/bin/ls /run/agenix/" </dev/null 2>/dev/null); then
            echo "$out"; exit 0
          fi
          sleep 5
        done
        echo "nothing yet: look at  incus exec $inst -- journalctl -b" >&2; exit 1
      '';
    };
  };
}
