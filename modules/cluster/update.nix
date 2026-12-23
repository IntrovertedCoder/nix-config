{ self, lib, ... }: {
  # The weekly update, pulled by the nodes themselves: vmtest updates
  # flake.lock, pushes it and builds everything into its cache (Monday
  # 03:00, modules/fleet); an hour later (_schedule.nix) every node fetches GitHub's main,
  # takes its new system from vmtest's cache -- never building it -- and
  # they install it one at a time, each rebooting into it. Nothing reaches
  # into the cluster from outside.
  #
  #   nix run .#elements-update   by hand, from a workstation: starts this
  #                               on every node and follows it (apps/update.nix)
  #
  # On a node, as root:
  #   cluster-update run          what the timer starts
  #   cluster-update status       each node's state this cycle, and the lock
  #   cluster-update release      after a failed node is fixed: let the others go
  #   cluster-update instances    only the last steps (the instances, the
  #                               OpenTofu drift check), for the checkout the
  #                               last run fetched
  #
  # One cycle, per node:
  # - Fetch main; build this node's system from the cache only (retrying
  #   every 10 min, for up to 4 h, while vmtest is still building). Already
  #   booted into it: done.
  # - Wait for its turn: a Ceph lock, one node at a time. The node whose
  #   router holds the gateway goes last (as cluster-deploy does): one
  #   router hand-over instead of up to three.
  # - Check the cluster is healthy, install the system for the next boot,
  #   live-migrate its running VMs to the other nodes (containers restart
  #   with it), switch healing off and reboot (cluster-deploy's reasoning).
  # - Back up (cluster-update-resume): once the cluster is healthy again,
  #   bring the VMs back and release the lock. If the node doesn't come
  #   back healthy it keeps the lock, so no other node updates this week.
  #   Healthy means Ceph and Incus, and then `cluster selftest` (every
  #   node's network, each instance's services) with no failure that
  #   wasn't there before this node started.
  # - The last node to finish updates the instances in _instances.nix in
  #   place (each: its new system installed, one clean restart, rolled back
  #   if its checks fail), then runs an OpenTofu plan of the checkout: only
  #   reported, never applied (`nix run .#tofu -- apply` is yours).
  #
  # Each node's state is an object in Ceph (pool `important`, namespace
  # `update`): status.<node> = "<unix time> <state> <rev>".
  flake.nixosModules.clusterUpdate = { config, lib, pkgs, ... }: let
    inherit (config.var.cluster) name host hosts;
    cfg = config.var.cluster.autoUpdate;
    lan = import ./_lan.nix;
    others = lib.filter (n: n != name) (lib.attrNames hosts);
    tofuRun = self.packages.${pkgs.stdenv.hostPlatform.system}.elements-tofu-run;
    tofuPrepare = self.packages.${pkgs.stdenv.hostPlatform.system}.elements-tofu-prepare;
    # Discord: only once a webhook secret is encrypted for this node too
    # (secrets.nix); until then the update says nothing there. Two channels:
    # updates (the summary) and action required (problems); with only the
    # first shared, problems go there too.
    sharedWith = secret: builtins.elem host.ageKey
      ((import ../../secrets.nix).${secret}.publicKeys or []);
    webhookShared = sharedWith "secrets/discord-webhook.age";
    urgentShared = sharedWith "secrets/discord-urgent-webhook.age";
    # The instances the update brings current after the nodes (_instances.nix):
    # "<name> <system> <build> <build memory>" each
    table = config.var.cluster.settings.instances;
    autoInstances = lib.mapAttrsToList (n: i: "${n} ${i.system} ${i.build} ${i.buildMemory or "1536M"}")
      (lib.filterAttrs (_: i: i.update == "auto") table);
    manualInstances = lib.attrNames (lib.filterAttrs (_: i: i.update != "auto") table);

    clusterUpdate = pkgs.writeShellApplication {
      name = "cluster-update";
      runtimeInputs = with pkgs; [
        coreutils gnugrep gnused gawk jq git iproute2 iputils curl util-linux
        ceph config.virtualisation.incus.clientPackage
        config.nix.package config.systemd.package
        tofuRun tofuPrepare
      ];
      text = /* bash */ ''
        D=/var/lib/cluster-update
        SELF=${name}
        OTHERS=(${lib.escapeShellArgs others})
        R=(rados -p important -N update)
        # The checkout is a shallow clone: Nix only reads one as a flake with this.
        FLAKE="git+file://$D/src?shallow=1"
        # Only what vmtest's cache (or cache.nixos.org) has: nothing is built
        # here. always-allow-substitutes: the small local-only derivations
        # (unit files, scripts) come from the cache too.
        NIXB=(--max-jobs 0 --option always-allow-substitutes true)

        # Discord, once the webhook secrets are shared with the nodes
        # (secrets.nix): every problem as it happens (`discord --urgent`, the
        # action-required channel), and one summary per update (last_steps(),
        # the updates channel). Never fails the run.
        discord() {
          local hook=${lib.optionalString webhookShared config.age.secrets.discord-webhook.path}
          if [ "$1" = --urgent ]; then
            shift
            ${lib.optionalString urgentShared "hook=${config.age.secrets.discord-urgent-webhook.path}"}
          fi
          [ -n "$hook" ] || return 0
          curl -sf -m 15 -H 'Content-Type: application/json' \
            -d "$(jq -n --arg c "${config.var.cluster.settings.label}: $*" '{content: $c}')" \
            "$(cat "$hook")" >/dev/null || true
        }
        # Something for you to look at: also kept for `cluster debug`
        # (cluster-agent's attention list, tools.nix) until an update of this
        # node succeeds or `cluster-update release`.
        PROBLEM=/var/lib/cluster-update-status/problem
        problem() {
          echo "$*"; discord --urgent "$SELF: $*"
          printf '%s %s\n' "$(date '+%F %T')" "$*" > "$PROBLEM"; chmod 0644 "$PROBLEM"
        }
        set_status() { printf '%s %s %s\n' "$(date +%s)" "$1" "''${2:--}" | "''${R[@]}" put "status.$SELF" - ; }

        # Nodes still on their way through this cycle: a status from the last
        # 6 h that isn't final.
        pending_others() {
          local n s t st now; now=$(date +%s)
          for n in "''${OTHERS[@]}"; do
            s=$("''${R[@]}" get "status.$n" - 2>/dev/null) || continue
            read -r t st _ <<<"$s"
            [ $((now - t)) -lt 21600 ] || continue
            case $st in building|waiting|updating) echo "$n" ;; esac
          done
        }

        # Which node's router holds the gateway (same as cluster-agent's, in
        # tools.nix: LAN MACs end in the node id; ping first, since a stopped
        # router's MAC lingers as STALE).
        MGMT_IF=br-trunk.${toString host.vlans.trusted}
        GATEWAY=${lan.segments.trusted.v4}.1
        gateway_router() {
          local mac
          ping -c1 -W1 -I "$MGMT_IF" "$GATEWAY" >/dev/null 2>&1 || return 1
          mac=$(ip -4 neigh show "$GATEWAY" dev "$MGMT_IF" | awk '/lladdr/ && !/FAILED|INCOMPLETE/ {print $3}')
          [ -n "$mac" ] || return 1
          case $(( 16#''${mac##*:} )) in
            ${lib.concatStrings (lib.mapAttrsToList (n: h: "${toString h.id}) echo ${n} ;; ") hosts)}
            *) return 1 ;;
          esac
        }

        # Ceph OK, every Incus member online, and healing re-armed on this
        # node -- so a pending re-arm can't undo the switch-off before a
        # reboot (cluster-deploy found that one).
        #
        # Once one node runs a newer Incus, the members still on the old
        # one show BLOCKED, "Needs updating to newer version", until they
        # update too. They're the nodes this update is about to fix, so
        # they count (requiring ONLINE deadlocked the first update from
        # GitHub, Incus 7.0.1 -> 7.0.2: the lock held by a node waiting
        # for the very nodes it kept from updating).
        healthy() {
          local m
          ceph health 2>/dev/null | grep -q HEALTH_OK || return 1
          m=$(incus cluster list -f csv -c s,m </dev/null 2>/dev/null) && [ -n "$m" ] || return 1
          ! grep -v '^ONLINE,' <<<"$m" | grep -qv '^BLOCKED,Needs updating to newer version' || return 1
          systemctl is-active --quiet incus-healing-arm
        }
        wait_healthy() {  # wait_healthy <seconds>
          local until=$((SECONDS + $1))
          until healthy; do [ $SECONDS -lt "$until" ] || return 1; sleep 10; done
        }

        # The functional check on top (`cluster selftest`, tools.nix, as
        # shot): every node's network, each instance's services. Taken
        # before this node installs anything and again once it's back, and
        # only FAIL lines that are new since before stop the roll -- so an
        # upstream outage that started before 04:00 neither holds the lock
        # nor pages you. Lines compare with their numbers masked: "12 min
        # old" and "14 min old" are the same failure.
        selftest_fails() {
          timeout 300 runuser -u shot -- ${lib.getExe config.var.cluster.tool} selftest 2>&1 \
            | grep -E '^[^ ]+: FAIL' || true
        }
        mask() { sed -E 's/\b[0-9]+\b/N/g'; }
        # Both take the command that lists the failures (default: the whole
        # selftest's; an instance's update uses inst_fails).
        new_fails() {  # new_fails <the FAIL lines from before> [command...]
          local before=$1 l now get=(selftest_fails)
          shift; [ $# -eq 0 ] || get=("$@")
          now=$("''${get[@]}")
          while IFS= read -r l; do
            [ -n "$l" ] || continue
            mask <<<"$l" | grep -qxF -f <(mask < "$before") || echo "$l"
          done <<<"$now"
        }
        # The "before": only what fails twice, 30 s apart. A blip caught by a
        # single run (DNS timing out while every node builds) would otherwise
        # count as failing already, and hide that check breaking for real
        # after the update. Blips after the update get the 10 min of retries.
        steady_fails() {  # steady_fails [command...]
          local l first get=(selftest_fails)
          [ $# -eq 0 ] || get=("$@")
          first=$("''${get[@]}")
          [ -n "$first" ] || return 0
          sleep 30
          while IFS= read -r l; do
            [ -n "$l" ] || continue
            if mask <<<"$l" | grep -qxF -f <(mask <<<"$first"); then echo "$l"; fi
          done <<<"$("''${get[@]}")"
        }

        unlock() {
          local cookie locker
          cookie=$(cat "$D/cookie" 2>/dev/null) || return 0
          locker=$("''${R[@]}" lock info lock update --format=json \
            | jq -r --arg c "$cookie" '.lockers[] | select(.cookie == $c) | .name') || true
          [ -z "$locker" ] || "''${R[@]}" lock break lock update "$locker" --lock-cookie "$cookie" || true
          rm -f "$D/cookie"
        }

        # Running VMs that can live-migrate go to another node and come back
        # afterwards; the rest (containers, VMs without migration.stateful)
        # restart with this node, as before.
        vms_away() {
          local vm m moved
          : > "$D/moved-vms"
          for vm in $(incus list -f json </dev/null | jq -r --arg n "$SELF" '.[]
              | select(.location == $n and .type == "virtual-machine" and .status == "Running"
                       and .expanded_config["migration.stateful"] == "true") | .name'); do
            moved=""
            for m in $(incus cluster list -f json </dev/null | jq -r --arg n "$SELF" '.[]
                | select(.server_name != $n and .status == "Online") | .server_name'); do
              if incus move "$vm" --target "$m" </dev/null >/dev/null; then
                echo "$vm" >> "$D/moved-vms"; echo "  $vm moved to $m (live)"; moved=1; break
              fi
            done
            [ -n "$moved" ] || echo "  couldn't live-migrate $vm: it restarts with this node"
          done
        }
        vms_back() {
          local vm
          [ -s "$D/moved-vms" ] || return 0
          while read -r vm; do
            if incus move "$vm" --target "$SELF" </dev/null >/dev/null; then
              echo "  $vm back (live)"
            else
              echo "  couldn't bring $vm back -- it's still running elsewhere; cluster restore won't know (move it by hand)"
            fi
          done < "$D/moved-vms"
          rm -f "$D/moved-vms"
        }

        # ---- after the nodes: the instances, and OpenTofu's drift
        # By the last node to finish, once per revision: the first node to
        # create instances.<rev> in Ceph does it (when every node was already
        # up to date, they all get here). `cluster-update instances` (force)
        # skips that, and the summary. The node that does it also sends the
        # update's one Discord summary: every node, every instance, OpenTofu,
        # the selftest.
        last_steps() {
          local rev=$1 force=''${2:-} n s t st nodes="" f sel cookie tries=0
          if [ -z "$force" ]; then
            if [ -n "$(pending_others)" ]; then echo "other nodes are still updating: the last one does the instances"; return 0; fi
            if ! "''${R[@]}" create "instances.$rev" 2>/dev/null; then echo "another node did the instances for $rev"; return 0; fi
            "''${R[@]}" ls | grep -E '^(controller|instances)\.' | grep -vx "instances.$rev" | while read -r o; do "''${R[@]}" rm "$o"; done
          fi
          INST_SUMMARY="not run" TOFU_RESULT="not run"
          # Under the update lock: no node starts updating meanwhile, and the
          # console's backup copies wait for it (unifi.nix).
          cookie="$SELF-inst-$(date +%s)"
          until "''${R[@]}" lock get lock update --lock-cookie "$cookie" --lock-duration 7200 \
                --lock-description "$SELF instances" 2>/dev/null; do
            tries=$((tries + 1))
            [ $tries -lt 120 ] || { problem "instances: no turn within an hour"; INST_SUMMARY="no turn"; break; }
            sleep 30
          done
          if [ $tries -lt 120 ]; then
            echo "$cookie" > "$D/cookie"
            instances_step "$rev" || true
            drift_step || true
            unlock
          fi
          [ -z "$force" ] || return 0
          for n in "$SELF" "''${OTHERS[@]}"; do
            s=$("''${R[@]}" get "status.$n" - 2>/dev/null) || s="0 unknown -"
            read -r t st _ <<<"$s"
            nodes="$nodes''${nodes:+, }$n $st"
          done
          # ...and the selftest once more, now everything has updated
          f=$(selftest_fails)
          if [ -z "$f" ]; then sel="selftest: ok"
          else sel="selftest: $(wc -l <<<"$f") FAIL ($(paste -sd';' <<<"$f" | cut -c1-600))"; fi
          echo "$sel"
          discord "update to $rev: $nodes; instances: $INST_SUMMARY; tofu: $TOFU_RESULT; $sel"
        }

        # Each instance with update = "auto" in _instances.nix gets this
        # revision's system the way the nodes do: installed for its next boot,
        # then one clean restart -- never a switch. Where its system comes from
        # is the table's `build`: "self", the instance builds it from this
        # checkout (sent in; its own nix, cache.nixos.org, a memory limit), or
        # "cache", this node takes it from vmtest's cache and copies the paths
        # the instance lacks in. Failing checks after the restart (new ones,
        # as for the nodes) put the previous system back. Stopped instances
        # wait for the next run.
        INSTANCES=(${lib.escapeShellArgs autoInstances})
        MANUAL=(${lib.escapeShellArgs manualInstances})
        SRC_IN=/var/lib/cluster-update-src   # the checkout, inside a "self" instance

        # A command inside the instance, with NixOS's PATH (incus exec's
        # default has no /run/current-system).
        iexec() { local i=$1; shift; incus exec "$i" -- /run/current-system/sw/bin/env PATH=/run/current-system/sw/bin:/run/wrappers/bin "$@"; }
        # What fails for one instance: its selftest lines (service-check,
        # instance-net), and its failed units.
        inst_fails() {
          selftest_fails | grep -F "$1: " | grep "^$1: " || true
          { iexec "$1" systemctl --failed --no-legend --plain </dev/null 2>/dev/null || true; } \
            | awk -v i="$1" 'NF {print i ": FAIL  failed unit inside: " $1}'
        }
        # Back from a restart: booted the system it should have, finished
        # starting, and nothing failing that didn't before -- within 10 min.
        # Sets WHY when not.
        inst_wait() {  # inst_wait <instance> <system> <before file>
          local i=$1 want=$2 until=$((SECONDS + 600)) b="" new
          WHY=""
          until b=$(iexec "$i" readlink -f /run/booted-system </dev/null 2>/dev/null) && [ -n "$b" ]; do
            [ $SECONDS -lt $until ] || { WHY="not back within 10 min"; return 1; }
            sleep 5
          done
          [ "$b" = "$want" ] || { WHY="it booted $b instead"; return 1; }
          iexec "$i" timeout $((until - SECONDS > 0 ? until - SECONDS : 1)) systemctl is-system-running --wait </dev/null >/dev/null 2>&1 || true
          while new=$(new_fails "$3" inst_fails "$i") && [ -n "$new" ] && [ $SECONDS -lt $until ]; do
            sleep 20
          done
          [ -z "$new" ] || { WHY="new failures: $(paste -sd';' <<<"$new" | cut -c1-600)"; return 1; }
        }
        # Two system generations stay (the console's closure carries a 1.4 GB
        # image per release; its root is 12 GiB), and the boot menu follows.
        inst_gc() {
          iexec "$1" sh -c "rm -rf $SRC_IN; nix-env -p /nix/var/nix/profiles/system --delete-generations +2 \
            && /run/current-system/bin/switch-to-configuration boot && nix-store --gc" </dev/null >/dev/null 2>&1 || true
        }

        instance_update() {  # instance_update <name> <system> <build> <memory> <rev>; sets RESULT
          local i=$1 sys=$2 build=$3 mem=$4 rev=$5 st new cur prev missing rc=0 t0
          st=$(incus list -f json </dev/null | jq -r --arg i "$i" '.[] | select(.name == $i) | .status') || st=""
          case $st in
            Running) ;;
            "") RESULT="not in Incus"; return 0 ;;   # the selftest says so too
            *) RESULT="$st, skipped (next run)"; return 0 ;;
          esac
          # Its agent answers a little after a live migration (this node has
          # just brought its VMs back: "VM agent isn't currently running").
          local wait_agent=$((SECONDS + 120))
          until iexec "$i" true </dev/null >/dev/null 2>&1; do
            if [ $SECONDS -ge $wait_agent ]; then
              problem "$i: its agent doesn't answer (incus exec) -- not updated"; RESULT="agent not answering"; return 1
            fi
            sleep 5
          done
          echo "== $i: its system for $rev (build: $build)"
          if [ "$build" = cache ]; then
            if ! new=$(nix build --no-link --print-out-paths "''${NIXB[@]}" \
                "$FLAKE#nixosConfigurations.$sys.config.system.build.toplevel" 2>"$D/build-$i.log"); then
              problem "$i: its system for $rev isn't in vmtest's cache -- not updated"; RESULT="not in the cache"; return 1
            fi
          else
            if ! git -C "$D/src" archive --format=tar HEAD \
                | iexec "$i" sh -c "rm -rf $SRC_IN && mkdir -p $SRC_IN && tar -x -C $SRC_IN"; then
              problem "$i: couldn't send it the checkout -- not updated"; RESULT="checkout not sent"; return 1
            fi
            # The evaluation is what needs memory, and it runs in this scope
            # (the daemon's builds don't): over the limit, it's killed instead
            # of the instance's own services. (Tested: the console kept
            # answering.) incus exec says only 255 then, and nix nothing: the
            # scope's Result says oom-kill. A failed scope stays until reset,
            # and would count as a failed unit inside.
            iexec "$i" systemctl reset-failed cluster-update-build.scope </dev/null 2>/dev/null || true
            new=$(timeout 3600 incus exec "$i" -- /run/current-system/sw/bin/env PATH=/run/current-system/sw/bin \
                systemd-run --scope --quiet --unit=cluster-update-build -p MemoryMax="$mem" -p MemorySwapMax=0 \
                nix --extra-experimental-features 'nix-command flakes' build --no-link --print-out-paths \
                "path:$SRC_IN#nixosConfigurations.$sys.config.system.build.toplevel" </dev/null 2>"$D/build-$i.log") || rc=$?
            new=$(tail -n1 <<<"$new")
            local result=""
            if [ $rc -ne 0 ]; then
              result=$(iexec "$i" systemctl show -p Result --value cluster-update-build.scope </dev/null 2>/dev/null) || result=""
              iexec "$i" systemctl reset-failed cluster-update-build.scope </dev/null 2>/dev/null || true
            fi
            if [ "$result" = oom-kill ]; then
              problem "$i: building its system ran out of memory (MemoryMax=$mem inside it) -- not updated. Have the cache build it: build = \"cache\" in _instances.nix (or a larger buildMemory)"
              RESULT="build out of memory"; inst_gc "$i"; return 1
            elif [ $rc -ne 0 ] || [ -z "$new" ]; then
              problem "$i: building its system failed ($(grep -m1 'error' "$D/build-$i.log" || tail -n1 "$D/build-$i.log")) -- not updated"
              RESULT="build FAILED"; inst_gc "$i"; return 1
            fi
          fi
          cur=$(iexec "$i" readlink -f /run/booted-system </dev/null) || cur=""
          if [ "$new" = "$cur" ]; then echo "$i: up to date"; RESULT="up to date"; inst_gc "$i"; return 0; fi

          if [ "$build" = cache ]; then
            missing=$(nix-store -qR "$new" | iexec "$i" xargs nix-store --check-validity --print-invalid) || missing=""
            echo "  copying $(grep -c . <<<"$missing" || true) store paths in"
            # shellcheck disable=SC2086  # one path per word
            if [ -n "$missing" ] && ! nix-store --export $missing | iexec "$i" nix-store --import >/dev/null; then
              problem "$i: copying its system in failed -- not updated"; RESULT="copy FAILED"; return 1
            fi
          fi
          echo "  what fails before (only new failures count afterwards)"
          steady_fails inst_fails "$i" > "$D/before-$i"
          prev=$(iexec "$i" readlink -f /nix/var/nix/profiles/system </dev/null)
          if ! { iexec "$i" nix-env -p /nix/var/nix/profiles/system --set "$new" </dev/null \
                 && iexec "$i" "$new/bin/switch-to-configuration" boot </dev/null; }; then
            problem "$i: installing its new system failed -- not updated (it still runs the old one)"; RESULT="install FAILED"; return 1
          fi
          echo "  installed for the next boot; restarting it"
          t0=$SECONDS
          incus restart "$i" --timeout 120 </dev/null || incus restart "$i" --force </dev/null || true
          if inst_wait "$i" "$new" "$D/before-$i"; then
            echo "$i: updated ($((SECONDS - t0)) s)"; RESULT="updated ($((SECONDS - t0)) s)"
            rm -f "$D/before-$i"; inst_gc "$i"; return 0
          fi
          # Back to the system it ran before, the same way
          echo "  $WHY: back to $prev"
          local why=$WHY back="rolled back"
          { iexec "$i" nix-env -p /nix/var/nix/profiles/system --set "$prev" </dev/null \
            && iexec "$i" "$prev/bin/switch-to-configuration" boot </dev/null; } || back="ROLLBACK FAILED"
          incus restart "$i" --timeout 120 </dev/null || incus restart "$i" --force </dev/null || true
          if [ "$back" = "rolled back" ] && ! inst_wait "$i" "$prev" "$D/before-$i"; then back="rolled back, but: $WHY"; fi
          rm -f "$D/before-$i"
          problem "$i: after updating to $rev, $why -- $back to its previous system (the failed boot's journal: incus exec $i -- journalctl -b -1)"
          RESULT="FAILED, $back"; return 1
        }

        instances_step() {
          local rev=$1 e i sys build mem
          INST_SUMMARY=""
          for e in "''${INSTANCES[@]}"; do
            read -r i sys build mem <<<"$e"
            RESULT=""
            instance_update "$i" "$sys" "$build" "$mem" "$rev" || true
            INST_SUMMARY="$INST_SUMMARY''${INST_SUMMARY:+, }$i $RESULT"
          done
          for i in "''${MANUAL[@]}"; do INST_SUMMARY="$INST_SUMMARY''${INST_SUMMARY:+, }$i manual"; done
          INST_SUMMARY=''${INST_SUMMARY:-none}
          echo "instances: $INST_SUMMARY"
        }

        # OpenTofu only reports here: what a plan of this checkout would
        # change. Nothing is applied unattended; a non-empty plan waits for
        # you (nix run .#tofu -- plan / apply).
        drift_step() {
          local work=$D/tofu rc=0 n
          echo "== OpenTofu: anything declared that the cluster doesn't match?"
          if ! elements-tofu-prepare "$D/src" "$work" ${host.cluster} >/dev/null; then
            problem "tofu: couldn't prepare the plan (journalctl -u cluster-update)"; TOFU_RESULT="plan FAILED"; return 1
          fi
          rm -f "$work/drift.plan"
          elements-tofu-run "$work" plan -input=false -detailed-exitcode -out=drift.plan > "$D/tofu.log" 2>&1 || rc=$?
          case $rc in
            0) TOFU_RESULT="no changes" ;;
            2) n=$(elements-tofu-run "$work" show -json drift.plan | grep '^{' \
                 | jq '[.resource_changes[]? | select(.change.actions != ["no-op"] and .change.actions != ["read"])] | length') || n="some"
               TOFU_RESULT="$n changes waiting (nix run .#tofu -- plan)" ;;
            *) problem "tofu: the plan failed ($(grep -m1 -i error "$D/tofu.log" || tail -n1 "$D/tofu.log"))"; TOFU_RESULT="plan FAILED" ;;
          esac
          rm -f "$work/drift.plan"
          echo "tofu: $TOFU_RESULT"
        }

        # The boot menu entry that starts <system>, or nothing. By what's in
        # it, not its name: NixOS 26.11 names entries after a hash of their
        # contents (nixos-<sha256>.conf, before: nixos-generation-<n>.conf),
        # and a rewritten entry gets a new name, so bootctl's "Current Entry"
        # can be one that's gone.
        boot_entry() {
          local e
          for e in /boot/loader/entries/*.conf; do
            if grep -qF "init=$1/init " "$e" 2>/dev/null; then basename "$e"; return 0; fi
          done
        }

        cmd_run() {
          local repo rev target cookie master start=$SECONDS
          mkdir -p "$D"
          if [ -e "$D/in-progress" ]; then echo "this node's last update hasn't finished (cluster-update-resume): not starting another" >&2; exit 1; fi
          if [ -e "$D/failed" ]; then echo "this node's last update failed ($D/failed): fix it, then cluster-update release" >&2; exit 1; fi
          # `elements-update --local` points one run at a git bundle of the
          # workstation's checkout instead of GitHub (before a push, or in the
          # test lab). One run only: a forgotten override can't pin the node.
          repo=${lib.escapeShellArg cfg.repo}
          if [ -s "$D/source" ]; then repo=$(cat "$D/source"); rm -f "$D/source"; echo "this run: $repo"; fi
          [ -d "$D/src/.git" ] || git init -q "$D/src"

          # ---- this node's system, from the cache (vmtest may still be building)
          set_status building
          while :; do
            # Shallow from GitHub; a bundle is a file, which has no shallow fetch.
            depth=(--depth 1); [ -f "$repo" ] && depth=()
            if git -C "$D/src" fetch -q "''${depth[@]}" "$repo" main && git -C "$D/src" checkout -q -f FETCH_HEAD; then
              rev=$(git -C "$D/src" rev-parse --short HEAD)
              if target=$(nix build --no-link --print-out-paths "''${NIXB[@]}" \
                  "$FLAKE#nixosConfigurations.$SELF.config.system.build.toplevel" 2>"$D/build.log"); then
                break
              fi
              # Refused by the config itself (versions.nix): waiting won't help.
              if grep -q 'Failed assertions' "$D/build.log"; then
                set_status failed "$rev"
                problem "$rev doesn't build, so nothing is updated: $(sed -n '/Failed assertions/,$ s/^ *- //p' "$D/build.log" | paste -sd';' | cut -c1-900)"
                exit 1
              fi
              echo "$rev: not in vmtest's cache yet ($(grep -m1 -E 'error|will be built' "$D/build.log" || tail -1 "$D/build.log"))"
            else
              echo "couldn't fetch $repo"
            fi
            if [ $((SECONDS - start)) -ge 14400 ]; then
              set_status failed "''${rev:-}"; problem "no system for ''${rev:-main} in the cache after 4 h -- not updating this week"; exit 1
            fi
            sleep 600
          done
          if [ "$target" = "$(readlink -f /run/booted-system)" ]; then
            set_status uptodate "$rev"; rm -f "$PROBLEM"; echo "already running $rev"
            last_steps "$rev" || true
            return 0
          fi

          # ---- its turn: the gateway's node last, then one at a time
          set_status waiting "$rev"
          while master=$(gateway_router) && [ "$master" = "$SELF" ] && [ -n "$(pending_others)" ]; do
            [ $((SECONDS - start)) -lt 14400 ] || { set_status skipped "$rev"; problem "still waiting for the others after 4 h -- skipped this week"; exit 1; }
            sleep 30
          done
          cookie="$SELF-$(date +%s)"
          until "''${R[@]}" lock get lock update --lock-cookie "$cookie" --lock-duration 21600 \
                --lock-description "$SELF $rev" 2>/dev/null; do
            [ $((SECONDS - start)) -lt 14400 ] || { set_status skipped "$rev"; problem "no turn within 4 h (a failed node holds the lock?) -- skipped this week"; exit 1; }
            sleep 30
          done
          echo "$cookie" > "$D/cookie"

          echo "== $rev: checking the cluster is healthy"
          if ! wait_healthy 900; then
            unlock; set_status failed "$rev"; problem "the cluster isn't healthy -- not updating"; exit 1
          fi
          echo "== $rev: the selftest, before"
          steady_fails > "$D/selftest-before"
          if [ -s "$D/selftest-before" ]; then
            echo "failing already (only new failures stop the update):"; cat "$D/selftest-before"
          else echo "every check passes"; fi
          set_status updating "$rev"
          printf '%s %s\n' "$target" "$rev" > "$D/in-progress"
          echo "== $rev: installing for the next boot"
          nix-env -p /nix/var/nix/profiles/system --set "$target"
          "$target/bin/switch-to-configuration" boot
          # Boot the new system once: the one running now stays the firmware's
          # default until the new one has proved itself (cmd_resume). If the
          # new one crashes (panic=10 restarts it) or is reset, the node comes
          # back on this one, and resume sees the wrong system: failed, the
          # lock held, and a problem report.
          cur=$(boot_entry "$(readlink -f /run/booted-system)")
          new=$(boot_entry "$target")
          if [ -n "$cur" ] && [ -n "$new" ] && [ "$cur" != "$new" ] \
             && bootctl set-default "$cur" && bootctl set-oneshot "$new"; then
            echo "== booting $new once; $cur stays the default until it's healthy"
          else
            bootctl set-default "" 2>/dev/null || true
            echo "== couldn't arrange a one-time boot (''${cur:-no entry for the running system}, ''${new:-no entry for the new one}): the new system is the default straight away"
            discord --urgent "$SELF: updating to $rev without a way back: couldn't arrange a one-time boot, so if the new system crashes it won't fall back (journalctl -u cluster-update)"
          fi
          echo "== moving running VMs away"
          vms_away
          incus config set cluster.healing_threshold=0 </dev/null
          echo "== rebooting"
          systemctl reboot
        }

        cmd_resume() {
          local target rev
          read -r target rev < "$D/in-progress"
          if [ "$(readlink -f /run/booted-system)" != "$target" ]; then
            # Its old system stays the default (cmd_run), so it keeps booting that.
            mv "$D/in-progress" "$D/failed"; set_status failed "$rev"
            problem "$rev's system didn't boot (crashed or was reset): back on its previous system -- holding the update lock, so no other node updates. Fix it, then cluster-update release"
            exit 1
          fi
          echo "== waiting for the cluster to be healthy"
          if ! wait_healthy 1200; then
            mv "$D/in-progress" "$D/failed"; set_status failed "$rev"
            problem "not healthy 20 min after updating to $rev -- holding the update lock, so no other node updates. Fix it, then cluster-update release"
            exit 1
          fi
          # Healthy by Ceph and Incus; now what the house uses. New failures
          # get 10 minutes to clear (a router VM still starting, a service
          # still loading), then count like the above.
          if [ -e "$D/selftest-before" ]; then
            echo "== the selftest: anything failing that didn't before?"
            local new until=$((SECONDS + 600))
            while new=$(new_fails "$D/selftest-before") && [ -n "$new" ] && [ $SECONDS -lt $until ]; do
              sleep 30
            done
            if [ -n "$new" ]; then
              mv "$D/in-progress" "$D/failed"; set_status failed "$rev"
              problem "selftest: new since updating to $rev: $(paste -sd';' <<<"$new" | cut -c1-900) -- holding the update lock, so no other node updates. Fix it, then cluster-update release"
              exit 1
            fi
            echo "nothing new"
          else
            # This run started on a system without the selftest
            echo "== no selftest from before this update (it started on an older system): not checked this time"
          fi
          rm -f "$D/selftest-before"
          # Healthy: the new system becomes the default (loader.conf's again).
          bootctl set-default "" 2>/dev/null || true
          echo "== bringing VMs back"
          vms_back
          rm -f "$D/in-progress"
          set_status "done" "$rev"
          unlock
          rm -f "$PROBLEM"
          echo "updated to $rev"
          last_steps "$rev" || true
        }

        cmd_status() {
          local n s
          for n in "$SELF" "''${OTHERS[@]}"; do
            s=$("''${R[@]}" get "status.$n" - 2>/dev/null) || s="- never -"
            read -r t st rev <<<"$s"
            [ "$t" = - ] && when=never || when=$(date -d "@$t" '+%F %T')
            printf '%-12s %-9s %-10s %s\n' "$n" "$st" "$rev" "$when"
          done
          echo
          "''${R[@]}" lock info lock update --format=json 2>/dev/null \
            | jq -r '.lockers[]? | "update lock held: \(.description) (expires \(.expiration))"' || true
          [ ! -e "$D/failed" ] || echo "THIS NODE'S LAST UPDATE FAILED: $(cat "$D/failed")"
        }

        cmd_release() {
          # The node is fixed: its VMs that waited elsewhere come home, and
          # the failed resume stops showing in cluster debug.
          vms_back
          systemctl reset-failed cluster-update-resume.service 2>/dev/null || true
          # After a fallback the boot menu's default is still the system that
          # didn't boot; only the firmware's one-off default (cmd_run) keeps
          # the node off it. Make the running system the default for good.
          local running
          running=$(readlink -f /run/booted-system)
          if [ "$(readlink -f /nix/var/nix/profiles/system)" != "$running" ]; then
            nix-env -p /nix/var/nix/profiles/system --set "$running"
            "$running/bin/switch-to-configuration" boot
            echo "the system it's running is the default again"
          fi
          bootctl set-default "" 2>/dev/null || true
          rm -f "$D/failed" "$D/in-progress" "$D/selftest-before"
          unlock
          # Also a lock left by this node's failed run under an older cookie.
          "''${R[@]}" lock info lock update --format=json 2>/dev/null \
            | jq -r --arg n "$SELF " '.lockers[]? | select(.description | startswith($n)) | "\(.name) \(.cookie)"' \
            | while read -r locker cookie; do "''${R[@]}" lock break lock update "$locker" --lock-cookie "$cookie"; done
          rm -f "$PROBLEM"
          echo "released: the other nodes can update again"
        }

        case "''${1:-}" in
          run) cmd_run ;;
          resume) cmd_resume ;;
          instances)  # by hand, for this checkout's revision
            last_steps "$(git -C "$D/src" rev-parse --short HEAD)" force ;;
          status) cmd_status ;;
          release) cmd_release ;;
          vms-away) mkdir -p "$D"; vms_away ;;
          vms-back) vms_back ;;
          *) echo "usage: cluster-update run|status|release|instances|vms-away|vms-back" >&2; exit 1 ;;
        esac
      '';
    };
  in {
    imports = [ self.nixosModules.fleetCacheClient ];

    options.var.cluster.autoUpdate = {
      enable = lib.mkEnableOption ''
        the weekly timer. Off until this repo's main on GitHub has the
        cluster in it: the nodes install exactly what's on main, so a node
        deployed from an unpushed checkout would be taken back to main'';
      repo = lib.mkOption {
        type = lib.types.str;
        default = "https://github.com/IntrovertedCoder/nix-config.git";
        description = "Where the nodes fetch main from (public: no key).";
      };
      onCalendar = lib.mkOption {
        type = lib.types.str;
        # An hour after vmtest's weekly update (_schedule.nix).
        default = (import ./_schedule.nix { inherit self lib; }).clusterUpdate.onCalendar;
        description = "When every node starts its update.";
      };
    };

    config = {
      environment.systemPackages = [ clusterUpdate ];

      # A kernel that panics restarts after 10 s instead of sitting there, so
      # an update whose new system crashes falls back by itself (cmd_run
      # boots a new system once; the old one stays the default).
      boot.kernelParams = [ "panic=10" ];

      age.secrets.discord-webhook = lib.mkIf webhookShared {
        file = ../../secrets/discord-webhook.age;
      };
      age.secrets.discord-urgent-webhook = lib.mkIf urgentShared {
        file = ../../secrets/discord-urgent-webhook.age;
      };

      # vmtest's cache, over Tailscale; give up on it quickly when it's away.
      nix.settings.connect-timeout = 5;

      systemd.services.cluster-update = {
        description = "Update this node from main, in turn with the others";
        after = [ "network-online.target" "ceph-online.service" "incus.service" ];
        wants = [ "network-online.target" ];
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${lib.getExe clusterUpdate} run";
          TimeoutStartSec = "infinity";  # it may wait hours for vmtest or its turn
        };
      };
      systemd.timers.cluster-update = lib.mkIf cfg.enable {
        wantedBy = [ "timers.target" ];
        # Not Persistent: a cluster powered on after the time waits a week
        # rather than updating while it's still coming up.
        timerConfig.OnCalendar = cfg.onCalendar;
      };

      systemd.services.cluster-update-resume = {
        description = "Finish this node's update after its reboot";
        wantedBy = [ "multi-user.target" ];
        after = [ "incus.service" "ceph-online.service" "incus-healing-arm.service" ];
        unitConfig.ConditionPathExists = "/var/lib/cluster-update/in-progress";
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${lib.getExe clusterUpdate} resume";
          # Up to 20 min for health, 10 (+5) for the selftest, then on the
          # last node the instances (its turn: up to an hour; then each
          # instance's build, at most an hour, and its restart and checks).
          TimeoutStartSec = "4h";
        };
      };

      preservation.preserveAt."/persistent".directories = [
        { directory = "/var/lib/cluster-update"; mode = "0700"; }
        # Readable by cluster-agent, for `cluster debug`.
        { directory = "/var/lib/cluster-update-status"; mode = "0755"; }
      ];
    };
  };
}
