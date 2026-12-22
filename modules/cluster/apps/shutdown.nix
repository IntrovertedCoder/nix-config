{ ... }: {
  perSystem = { pkgs, lib, ... }: let
    cluster = import ./_lib.nix { inherit pkgs lib; };
  in lib.mkIf pkgs.stdenv.hostPlatform.isLinux {
    packages.cluster-shutdown = cluster.mkApp {
      name = "cluster-shutdown";
      runtimeInputs = [ ];
      text = /* bash */ ''
        # Take the whole cluster down on purpose (power work, a move), or
        # reboot it all at once:
        #
        #   nix run .#cluster-shutdown              power every node off
        #   nix run .#cluster-shutdown -- --reboot  reboot every node
        #
        # Shutting all three down together hung each of them for 10 minutes
        # (found in testing): the first one down took Ceph's quorum with it,
        # and the others' Incus then waited on instance disks that could no
        # longer be written. So every node first stops its own instances, in
        # parallel and while Ceph and Incus still have quorum -- the way
        # Incus does at shutdown (`incusd shutdown`), which remembers them as
        # running, so they start again at the next boot -- and only then do
        # the nodes go down, all at once. Incus's socket goes too: a
        # timer asking Incus something (the healthchecks.io ping) woke a stopped
        # daemon through it while another node was still stopping. The boot
        # brings it back. The router VMs live on each node's
        # own disk and simply stop with it.
        #
        # For one node, a plain reboot (or cluster-deploy) is right instead:
        # the other two keep everything running.

        action=poweroff
        case "''${1:-}" in
          --reboot) action=reboot ;;
          "") ;;
          *) echo "usage: cluster-shutdown [--reboot]" >&2; exit 1 ;;
        esac

        for n in "''${NODES[@]}"; do
          on "$n" true 2>/dev/null || { echo "$(name "$n") doesn't answer: shut the others down one at a time instead" >&2; exit 1; }
        done

        # VMs first, while every Incus is up: one takes longer to stop than
        # the containers, and by then the other nodes' daemons were gone, and
        # the database's majority with them. The console had shut down after
        # 38 s, but its node couldn't record that and hung on for 5 minutes
        # (seen in testing). `incus stop` notes them as stopped on purpose;
        # noted as running again, they start at the next boot like the rest.
        echo "== stopping the VMs"
        on "''${NODES[0]}" bash -uo pipefail -s <<'EOF' || { echo "not taking the nodes down: a VM didn't stop (incus list)" >&2; exit 1; }
        vms=$(incus list -f csv -c nts </dev/null | awk -F, '$2 == "VIRTUAL-MACHINE" && $3 == "RUNNING" {print $1}') || exit 1
        rc=0
        for v in $vms; do
          if incus stop "$v" --timeout 180 </dev/null && incus config set "$v" volatile.last_state.power=RUNNING </dev/null; then
            echo "  ok  $v stopped"
          else rc=1; fi
        done
        exit $rc
        EOF

        echo "== stopping every node's instances (they start again at boot)"
        pids=()
        for n in "''${NODES[@]}"; do
          on "$n" 'systemctl stop incus-startup.service incus.service incus.socket' & pids+=($!)
        done
        rc=0
        for p in "''${pids[@]}"; do wait "$p" || rc=1; done
        # Not `incus list`: with the daemon down, its socket would start it again.
        for n in "''${NODES[@]}"; do
          if on "$n" 'pgrep -x incusd >/dev/null || pgrep -f "^\[lxc monitor\]" >/dev/null'; then
            echo "  $(name "$n"): Incus or an instance is still running" >&2; rc=1
          else
            echo "  ok  $(name "$n"): instances stopped, Incus down"
          fi
        done
        [ "$rc" = 0 ] || { echo "not taking the nodes down: check the above (journalctl -u incus-startup). To start them again, on each node: systemctl start incus.socket incus-startup" >&2; exit 1; }

        echo "== $action every node"
        for n in "''${NODES[@]}"; do on "$n" "systemctl $action" 2>/dev/null & done
        wait
        echo "done"
      '';
    };
  };
}
