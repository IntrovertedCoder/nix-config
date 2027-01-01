{ ... }: {
  perSystem = { pkgs, lib, ... }: let
    cluster = import ./_lib.nix { inherit pkgs lib; };
    # The provider from nixpkgs, pinned by flake.lock: no registry download.
    tofu = pkgs.opentofu.withPlugins (p: [ p.lxc_incus ]);

    # The half that runs on a node, as root: OpenTofu against that node's
    # Incus socket, the state kept in Ceph. The app below copies it there.
    runner = pkgs.writeShellApplication {
      name = "elements-tofu-run";
      runtimeInputs = [ tofu pkgs.jq pkgs.coreutils pkgs.gnugrep ];
      # rados and incus come from the node's own system (its versions).
      text = /* bash */ ''
        #   elements-tofu-run <workdir> <tofu arguments...>
        #
        # The state is one object in the `important` pool (3 copies), in its
        # own namespace: `terraform.tfstate`, plus the previous ones as
        # `terraform.tfstate.<serial>` (the last 20). One run at a time, any
        # node: a Ceph lock on the `lock` object, which expires by itself
        # after 2 hours if a run dies without releasing it.
        W=$1; shift
        cd "$W"
        R=(rados -p important -N opentofu)
        STATE=terraform.tfstate
        cookie="$(uname -n)-$$"

        if ! "''${R[@]}" lock get lock tofu --lock-cookie "$cookie" --lock-duration 7200 \
             --lock-description "$(uname -n) $(date -u +%FT%TZ): tofu $*" 2>/dev/null; then
          echo "another OpenTofu run holds the lock:" >&2
          "''${R[@]}" lock info lock tofu >&2 || true
          echo >&2
          echo "It expires 2 hours after it was taken. If that run is gone, break it on a node:" >&2
          echo "  rados -p important -N opentofu lock break lock tofu <name> --lock-cookie <cookie>" >&2
          exit 1
        fi

        release() {
          local locker
          locker=$("''${R[@]}" lock info lock tofu --format=json \
            | jq -r --arg c "$cookie" '.lockers[] | select(.cookie == $c) | .name') || true
          [ -z "$locker" ] || "''${R[@]}" lock break lock tofu "$locker" --lock-cookie "$cookie" || true
        }

        # Back to Ceph if the run changed it: the old one kept by its serial
        # first, then the new one.
        save() {
          [ -f "$STATE" ] || return 0
          [ "$(sha256sum < "$STATE")" != "$before" ] || return 0
          if [ -f "$STATE.orig" ]; then
            "''${R[@]}" put "$STATE.$(jq .serial "$STATE.orig")" "$STATE.orig" || return 1
          fi
          "''${R[@]}" put "$STATE" "$STATE" || return 1
          echo "== state saved to Ceph (serial $(jq .serial "$STATE"))"
          # (No old copies yet, on a new cluster, isn't a failure.)
          { "''${R[@]}" ls | grep -E "^$STATE\.[0-9]+$" || true; } | sort -t. -k3 -n | head -n -20 \
            | while read -r old; do "''${R[@]}" rm "$old"; done
        }

        finish() {
          local rc=$?
          if ! save; then
            echo "SAVING THE STATE TO CEPH FAILED -- it's in $W/$STATE on $(uname -n); put it back by hand:" >&2
            echo "  rados -p important -N opentofu put $STATE $W/$STATE" >&2
            release; exit 1
          fi
          rm -f "$STATE" "$STATE.orig" "$STATE.backup"
          release
          exit "$rc"
        }
        # A state file here means a run never finished: the node went down
        # before finish() could save it (the work directories are kept on
        # disk for this). The same as Ceph's: nothing was lost (a plan, or an
        # apply that changed nothing). Different: an apply changed things
        # after the last save, and this one is the truth -- never delete it.
        if [ -f "$STATE" ]; then
          if "''${R[@]}" get "$STATE" "$STATE.ceph" 2>/dev/null && cmp -s "$STATE" "$STATE.ceph"; then
            echo "== a run here didn't finish; its state is the same as Ceph's: going on"
            rm -f "$STATE.ceph"
          else
            echo "A run here didn't finish, and its state ($W/$STATE, serial $(jq .serial "$STATE"))" >&2
            echo "differs from Ceph's (serial $(jq .serial "$STATE.ceph" 2>/dev/null || echo none)): an apply changed things after the last save." >&2
            echo "If this one is newer, put it in Ceph, then remove it here and run again:" >&2
            echo "  rados -p important -N opentofu put $STATE $W/$STATE && rm $W/$STATE" >&2
            rm -f "$STATE.ceph"; release; exit 1
          fi
        fi

        trap finish EXIT
        # Wait for tofu to finish (bash runs the trap after the foreground
        # command), then save and unlock.
        trap 'exit 129' HUP INT TERM

        rm -f "$STATE" "$STATE.orig" "$STATE.backup"
        if out=$("''${R[@]}" stat "$STATE" 2>&1); then
          "''${R[@]}" get "$STATE" "$STATE"
          cp "$STATE" "$STATE.orig"
          before=$(sha256sum < "$STATE")
        elif grep -q "No such file" <<<"$out"; then
          # A new cluster: nothing declared yet.
          echo "== no state in Ceph yet: starting from none"
          before=none
        else
          echo "couldn't read the state from Ceph: $out" >&2
          exit 1
        fi

        # The provider is pinned by flake.lock, not by OpenTofu's lock file:
        # .terraform/ and .terraform.lock.hcl only record this runner's build
        # of it (a symlink into its store path, that build's checksum). A
        # nixpkgs bump rebuilds it -- same version, new path, new checksum --
        # and the old path gets garbage-collected: "no package ... cached in
        # .terraform/providers", then init's "doesn't match any of the
        # checksums". So both start over whenever the runner's OpenTofu isn't
        # the one that made them.
        if [ "$(cat .terraform/nix-tofu 2>/dev/null)" != ${tofu} ]; then
          rm -rf .terraform .terraform.lock.hcl
          tofu init -input=false >/dev/null
          echo ${tofu} > .terraform/nix-tofu
        fi

        # The Incus provider force-stops an instance before it deletes it: a
        # power-off for a VM, a kill for a container. So every replacement of
        # the UniFi controller or console stopped its database uncleanly (the
        # controller's MongoDB: "Detected unclean shutdown" after each
        # Monday's update). An apply first stops, cleanly, every instance the
        # plan deletes or replaces; the provider leaves a stopped one alone.
        # That needs the plan before the apply, so a plain `apply` plans into
        # a file, asks as OpenTofu would, then applies that file.
        stop_deleted() {
          local name state
          for name in $(jq -r '.resource_changes[]?
              | select(.type == "incus_instance" and (.change.actions | index("delete")))
              | .change.before.name' <<<"$1"); do
            state=$(incus list -f json </dev/null | jq -r --arg n "$name" '.[] | select(.name == $n) | .status') || state=""
            [ "$state" = Running ] || continue
            echo "== stopping $name cleanly before OpenTofu deletes it"
            incus stop "$name" --timeout 120 </dev/null \
              || echo "$name didn't stop within 120 s: OpenTofu force-stops it" >&2
          done
        }

        apply() {
          local a json auto="" opts=() out=() rc=0 answer
          # A saved plan (apply [options] <plan file>): stop, then apply it.
          if [ $# -gt 0 ] && [ -f "''${!#}" ] && json=$(tofu show -json "''${!#}" 2>/dev/null); then
            stop_deleted "$json"
            tofu apply "$@"
            return
          fi
          # The options for the plan; those about output also for the apply
          # (a saved plan takes no -target, -var and the like).
          for a in "$@"; do
            case $a in
              -auto-approve) auto=1 ;;
              -no-color|-compact-warnings|-parallelism=*) opts+=("$a"); out+=("$a") ;;
              *) opts+=("$a") ;;
            esac
          done
          tofu plan -detailed-exitcode -out=apply.tfplan "''${opts[@]}" || rc=$?
          # 0: nothing to change; 2: changes; anything else: plan failed
          if [ $rc -ne 2 ]; then rm -f apply.tfplan; return $rc; fi
          if [ -z "$auto" ]; then
            printf '\nDo you want to perform these actions?\n  Only "yes" will be accepted to approve.\n\n  Enter a value: '
            read -r answer || answer=""
            if [ "$answer" != yes ]; then printf '\nApply cancelled.\n'; rm -f apply.tfplan; return 1; fi
          fi
          rc=0
          stop_deleted "$(tofu show -json apply.tfplan)"
          tofu apply "''${out[@]}" apply.tfplan || rc=$?
          rm -f apply.tfplan
          return $rc
        }

        if [ "''${1:-}" = apply ]; then
          shift
          apply "$@"
        else
          tofu "$@"
        fi
      '';
    };

    # The work directory for the runner, from a checkout of this repo: the
    # .tf files, and the values from the flake, so nothing is typed twice.
    # Used by the app below (on the workstation) and by cluster-update (on a
    # node, from its own checkout). Builds nothing: the instances' images
    # aren't OpenTofu's (the app imports birth images itself, below).
    #
    #   elements-tofu-prepare <checkout> <workdir> <cluster>
    prepare = pkgs.writeShellApplication {
      name = "elements-tofu-prepare";
      runtimeInputs = [ pkgs.jq pkgs.coreutils pkgs.findutils ];
      # nix comes from the caller's system (its daemon's version).
      text = /* bash */ ''
        src=$1 dest=$2 cluster=$3
        # The cluster's plan (opentofu/cluster.tf): members and their node ids,
        # the transit VLAN and ring MTU (same on every node), and the subnets.
        values=$(nix eval --json --impure --expr "let
            c = (import $src/modules/cluster/_clusters.nix).$cluster;
            inherit (c) hosts;
            l = import $src/modules/cluster/_lan.nix;
            h = builtins.head (builtins.attrValues hosts);
            # opentofu/services.tf: the instances on the services network
            sites = import $src/modules/cluster/_sites.nix;
            metrics = import $src/modules/cluster/_metrics.nix;
            # Which instance may open which ports of instance n (services.tf):
            # Traefik its pages, monitoring its numbers, and the entry's allowFrom.
            allow = n: i: builtins.filter (r: r.ports != [ ] && r.from != n) (
              [ { from = \"traefik\"; ports = builtins.map (s: s.port) (builtins.filter (s: (s.instance or \"\") == n) (builtins.attrValues sites)); }
                { from = \"monitoring\"; ports = [ metrics.instance.node ] ++ builtins.attrValues (i.metrics or {}); } ]
              ++ builtins.map (f: { from = f; ports = i.allowFrom.\''${f}; }) (builtins.attrNames (i.allowFrom or {})));
            services = builtins.listToAttrs (builtins.concatMap (n: let i = c.instances.\''${n}; in
              if i ? host then [ { name = n; value = { inherit (i) host type cpu memory disk; volumes = i.volumes or {}; allow = allow n i; }; } ] else [ ])
              (builtins.attrNames c.instances));
          in { inherit services; cluster = {
            members = builtins.mapAttrs (_: h: h.id) hosts;
            transit_vlan = h.vlans.transit;
            ring_mtu = h.ringMtu;
            lan = { transit = { inherit (l.segments.transit) v4 v6; }; trusted = l.v4net l.segments.trusted; trusted6 = l.segments.trusted.v6; inherit (l) services ovnUplink; };
          }; }")
        mkdir -p "$dest"
        find "$dest" -maxdepth 1 \( -name '*.tf' -o -name '*.tfvars.json' \) -delete
        cp "$src"/opentofu/*.tf "$dest/"
        # ...and what only this cluster runs
        if [ -d "$src/opentofu/$cluster" ]; then cp "$src/opentofu/$cluster"/*.tf "$dest/"; fi
        jq . <<<"$values" > "$dest/flake.auto.tfvars.json"
      '';
    };
  in lib.mkIf pkgs.stdenv.hostPlatform.isLinux {
    devShells.default = pkgs.mkShell { packages = [ tofu ]; };

    # For cluster-update (modules/cluster/update.nix), on the nodes.
    packages.elements-tofu-run = runner;
    packages.elements-tofu-prepare = prepare;

    packages.tofu = cluster.mkApp {
      name = "tofu";
      runtimeInputs = [ pkgs.jq ];
      text = /* bash */ ''
        # OpenTofu for the cluster's Incus objects (opentofu/ in this repo):
        #
        #   nix run .#tofu -- plan
        #   nix run .#tofu -- apply
        #   nix run .#tofu -- --refresh-images apply -replace=incus_instance.unifi_os
        #
        # It runs on the first node that answers, as root, against that node's
        # Incus socket: no API listener, no client certificate. The state is
        # in Ceph, so any node can run it and no workstation holds anything
        # (elements-tofu-run above). This copies the runner to the node, sends
        # the .tf files and the values from the flake to /var/lib/elements-tofu
        # there, and runs it. A saved plan (plan -out=<file>) stays in that
        # directory, on that node.
        #
        # Birth images: each instance in _instances.nix is born from an image of its
        # system, the Incus alias <name>-birth, and then updates in place
        # (cluster-update). This imports one only when its alias is missing
        # (a new cluster, a new instance), or every one anew with
        # --refresh-images (before replacing an instance on purpose; else it
        # is born old and catches up at the next update). Built here, so the
        # console's 1.5 GiB crosses this link then, and only then.

        if [ -e opentofu/terraform.tfstate ]; then
          echo "opentofu/terraform.tfstate: the state lives in Ceph now; move this local copy away" >&2
          exit 1
        fi
        refresh="" args=()
        for a in "$@"; do
          if [ "$a" = --refresh-images ]; then refresh=1; else args+=("$a"); fi
        done

        node=""
        for n in "''${NODES[@]}"; do
          if on "$n" true 2>/dev/null; then node=$n; break; fi
        done
        [ -n "$node" ] || { echo "no node answers over SSH" >&2; exit 1; }

        # ---- the .tf files and the values from this checkout's flake
        ${lib.getExe prepare} "$PWD" "$_TMP/up" "$CLUSTER"

        # ---- to the node: the runner (OpenTofu and the provider), then
        # the birth images it lacks, then this checkout's files
        NIX_SSHOPTS="''${SSH_OPTS[*]}" nix copy --no-check-sigs --to "ssh-ng://root@$(ip "$node")" ${runner}
        births=$(nix eval --json --impure --expr "(import $PWD/modules/cluster/_clusters.nix).$CLUSTER.instances" \
          | jq -r 'to_entries[] | "\(.key) \(.value.system) \(.value.type)"')
        while read -r inst sys type; do
          [ -n "$inst" ] || continue
          alias="$inst-birth"
          if [ -z "$refresh" ] && on "$node" "incus image alias list -f csv </dev/null | grep -q '^$alias,'" </dev/null; then continue; fi
          echo "== $inst: building its birth image ($alias)"
          meta=$(nix build --no-link --print-out-paths ".#nixosConfigurations.$sys.config.system.build.metadata")
          # A VM's disk image, or a container's root filesystem
          case $type in
            virtual-machine) build=repartImage file='*.qcow2' ;;
            container) build=squashfs file='*.squashfs' ;;
            *) echo "_instances.nix, $inst: no such type: $type" >&2; exit 1 ;;
          esac
          data=$(nix build --no-link --print-out-paths ".#nixosConfigurations.$sys.config.system.build.$build")
          NIX_SSHOPTS="''${SSH_OPTS[*]}" nix copy --no-check-sigs --to "ssh-ng://root@$(ip "$node")" "$meta" "$data"
          # An image Incus already has (the same build, imported before
          # without the alias) only gets the alias: a second import of it fails.
          on "$node" bash -euo pipefail -s <<EOF
        m=\$(echo $meta/tarball/*.tar.xz); d=\$(find $data -name '$file')
        fp=\$(cat "\$m" "\$d" | sha256sum | cut -d' ' -f1)
        incus image alias delete $alias </dev/null 2>/dev/null || true
        if incus image info "\$fp" </dev/null >/dev/null 2>&1; then
          incus image alias create $alias "\$fp" </dev/null
        else
          incus image import "\$m" "\$d" --alias $alias </dev/null
        fi
        echo "== $alias: \''${fp:0:12}"
        EOF
        done <<<"$births"
        W=/var/lib/elements-tofu
        tar -C "$_TMP/up" -cf - . | on "$node" \
          "mkdir -p $W && find $W -maxdepth 1 \( -name '*.tf' -o -name '*.tfvars.json' \) -delete && tar -C $W --no-same-owner --no-overwrite-dir -xf -"

        echo "== OpenTofu on $(name "$node")"
        tty=(); [ -t 0 ] && tty=(-t)
        # shellcheck disable=SC2029  # meant to expand here: the arguments, quoted
        ssh "''${SSH_OPTS[@]}" "''${tty[@]}" "root@$(ip "$node")" \
          "${runner}/bin/elements-tofu-run $W $(printf '%q ' "''${args[@]}")"
      '';
    };
  };
}
