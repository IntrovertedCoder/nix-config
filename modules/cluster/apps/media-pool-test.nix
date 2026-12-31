{ ... }: {
  # The media library's erasure-coded pool (_media-pool.nix) under power cuts
  # and dead disks: a throwaway Ceph cluster like the real one (three nodes,
  # two disks each, a kernel RBD client), all in VMs. Needs KVM and ~12 GB.
  #
  #   nix build .#media-pool-test -L
  #
  # A "power cut" ends the VM's QEMU at once. What a disk hadn't been told to
  # flush can still be saved by the host's page cache, so this doesn't show
  # what a disk that lies about flushing would lose.
  perSystem = { pkgs, lib, ... }: let
    fsid = "5b0c7d7e-8a53-4d0e-9d0f-3f1f0e8f6c11";
    ids = { node1 = 1; node2 = 2; node3 = 3; };
    ip = n: "192.168.1.${toString n}";
    osds = n: [ (toString ((n - 1) * 2)) (toString ((n - 1) * 2 + 1)) ];
    addr = n: "[v2:${ip n}:3300,v1:${ip n}:6789]";
    base = n: { pkgs, ... }: {
      virtualisation.vlans = [ 1 ];
      boot.kernelPackages = pkgs.linuxPackages_latest;   # aes256k keys need 7.0
      networking = {
        dhcpcd.enable = false;
        firewall.enable = false;
        interfaces.eth1.ipv4.addresses = lib.mkForce [{ address = ip n; prefixLength = 24; }];
      };
      environment.systemPackages = [ pkgs.ceph pkgs.lvm2 pkgs.fio pkgs.jq ];
      services.ceph = {
        enable = true;
        global = {
          inherit fsid;
          monInitialMembers = lib.concatStringsSep "," (lib.attrNames ids);
          monHost = lib.concatStringsSep "," (map addr (lib.attrValues ids));
          publicNetwork = "192.168.1.0/24";
        };
        extraConfig = {
          osd_pool_default_size = "3";
          osd_pool_default_min_size = "2";
          mon_allow_pool_delete = "true";
          mon_clock_drift_allowed = "2";   # no time server in here
          osd_memory_target = toString (1024 * 1024 * 1024);
        };
      };
    };
    node = name: n: { ... }: {
      imports = [ (base n) ];
      virtualisation = { memorySize = 3072; cores = 4; emptyDiskImages = [ 20480 20480 ]; };
      services.ceph = {
        mon = { enable = true; daemons = [ name ]; };
        mgr = { enable = true; daemons = [ name ]; };
        osd = { enable = true; daemons = osds n; };
      };
      systemd.services = lib.genAttrs
        ([ "ceph-mon-${name}" "ceph-mgr-${name}" ] ++ map (o: "ceph-osd-${o}") (osds n)) (_: {
          serviceConfig.Restart = lib.mkForce "always";
          serviceConfig.RestartSec = lib.mkForce "5";
          unitConfig.StartLimitIntervalSec = lib.mkForce 0;
        });
    };
    mediaPool = pkgs.writeShellScript "media-pool" ''
      set -euo pipefail
      ${import ../_media-pool.nix { pool = "media-ec"; }}
    '';
  in lib.mkIf (pkgs.stdenv.hostPlatform.system == "x86_64-linux") {
    packages.media-pool-test = pkgs.testers.runNixOSTest {
      name = "media-pool";
      skipTypeCheck = true;
      skipLint = true;
      globalTimeout = 6000;
      nodes = lib.mapAttrs node ids // {
        client = { ... }: { imports = [ (base 9) ]; virtualisation = { memorySize = 2048; cores = 2; }; };
      };
      testScript = /* python */ ''
        import time

        nodes = [node1, node2, node3]
        written = []      # (offset, size) in GiB: all that must still be readable
        results = []

        def note(text):
            results.append(text)
            print("RESULT " + text)

        def ceph(cmd):
            # whichever node answers: the first may be the one that's off
            for n in nodes:
                if n.booted and n.connected:
                    status, out = n.execute(f"timeout 20 ceph {cmd} 2>/dev/null")
                    if status == 0:
                        return out
            return ""

        def wait_for(what, check, timeout=600):
            start = time.time()
            while not check():
                if time.time() - start > timeout:
                    print(ceph("health detail")); print(ceph("osd tree"))
                    raise Exception(f"timed out waiting for: {what}")
                time.sleep(2)
            return int(time.time() - start)

        healthy = lambda: ceph("health").strip() == "HEALTH_OK"
        up = lambda n: f"{n} up" in ceph("osd stat")

        def power(*off):
            for n in off:
                n.start()
            for n in off:       # reconnects, or ceph() would never ask them again
                n.connect()

        def new_osd(node, osd, disk):
            node.succeed(
                f"ceph-volume lvm prepare --objectstore bluestore --no-systemd --osd-id {osd} --data {disk}")
            f = node.succeed(f"cat /var/lib/ceph/osd/ceph-{osd}/fsid").strip()
            node.succeed(
                f"ceph-volume lvm deactivate {osd} {f}",
                f"ceph-volume lvm activate --no-tmpfs --no-systemd {osd} {f}",
                "sync",
                f"systemctl start ceph-osd-{osd}")

        FIO = "fio --filename=$(readlink -f /root/ec) --direct=1 --ioengine=libaio --bs=1M --verify=crc32c"

        def start_writes(name, offset, size, rate):
            written.append((offset, size))
            client.succeed(
                f"echo '{FIO} --name={name} --rw=write --iodepth=8 --do_verify=0 --offset={offset}G --size={size}G"
                f" --rate={rate}m --write_lat_log=/root/{name}' > /root/{name}.sh",
                f"systemd-run --unit={name} -p RemainAfterExit=yes -p Environment=PATH=/run/current-system/sw/bin"
                f" /run/current-system/sw/bin/bash /root/{name}.sh")

        state = lambda name: client.succeed(f"systemctl show -p SubState --value {name}").strip()

        def finish_writes(name):
            wait_for(f"{name} to finish", lambda: state(name) != "running", 1500)
            assert state(name) == "exited", client.succeed(f"journalctl -u {name} --no-pager | tail -30")
            ns = client.succeed(f"cut -d, -f2 /root/{name}_lat.1.log | sort -n | tail -1")
            return int(ns) / 1e9

        def verify():
            for o, s in written:
                client.succeed(
                    f"{FIO} --name=verify --rw=read --iodepth=8 --verify_fatal=1 --offset={o}G --size={s}G >&2",
                    timeout=900)

        # ------------------------------------------------------------ set up
        start_all()
        for n in nodes + [client]:
            n.wait_for_unit("multi-user.target")
        node1.succeed(
            "ceph-authtool --create-keyring /tmp/shared/mon --gen-key -n mon. --cap mon 'allow *'",
            "ceph-authtool --create-keyring /tmp/shared/admin --gen-key -n client.admin"
            " --cap mon 'allow *' --cap osd 'allow *' --cap mds 'allow *' --cap mgr 'allow *'",
            "ceph-authtool --create-keyring /tmp/shared/boot --gen-key -n client.bootstrap-osd"
            " --cap mon 'profile bootstrap-osd' --cap mgr 'allow r'",
            "ceph-authtool /tmp/shared/mon --import-keyring /tmp/shared/admin",
            "ceph-authtool /tmp/shared/mon --import-keyring /tmp/shared/boot",
            "monmaptool --create ${lib.concatStringsSep " " (lib.mapAttrsToList (name: n: "--addv ${name} '${addr n}'") ids)}"
            " --auth-allowed-ciphers aes256k --auth-preferred-cipher aes256k --auth-service-cipher aes256k"
            " --fsid ${fsid} /tmp/shared/monmap",
            "chmod 0644 /tmp/shared/*")
        client.succeed("install -D -m 0600 /tmp/shared/admin /etc/ceph/ceph.client.admin.keyring")
        for n in nodes:
            n.succeed(
                "install -D -m 0600 /tmp/shared/admin /etc/ceph/ceph.client.admin.keyring",
                "install -D -m 0600 /tmp/shared/boot /var/lib/ceph/bootstrap-osd/ceph.keyring",
                "install -m 0600 -o ceph /tmp/shared/mon /tmp/mon",
                "install -m 0600 -o ceph /tmp/shared/monmap /tmp/monmap",
                "install -d -o ceph -g ceph /var/lib/ceph/mon",
                f"runuser -u ceph -- ceph-mon --mkfs -i {n.name} --monmap /tmp/monmap --keyring /tmp/mon",
                f"touch /var/lib/ceph/mon/ceph-{n.name}/done",
                f"systemctl start ceph-mon-{n.name}")
        wait_for("quorum", lambda: '"quorum_names":["node1","node2","node3"]' in ceph("quorum_status -f json"))
        ceph("config set mon auth_allow_insecure_global_id_reclaim false")
        for n in nodes:
            n.succeed(
                f"install -d -o ceph -g ceph /var/lib/ceph/mgr/ceph-{n.name}",
                f"ceph auth get-or-create mgr.{n.name} mon 'allow profile mgr' osd 'allow *' mds 'allow *'"
                f" > /var/lib/ceph/mgr/ceph-{n.name}/keyring",
                f"chown -R ceph:ceph /var/lib/ceph/mgr/ceph-{n.name}; sync",
                f"systemctl start ceph-mgr-{n.name}")
        for i, n in enumerate(nodes):
            new_osd(n, 2 * i, "/dev/vdb")
            new_osd(n, 2 * i + 1, "/dev/vdc")
        wait_for("six disks", lambda: up(6))

        node1.succeed("ceph osd pool set noautoscale")
        for pool, size, low in [("media", 3, 2), ("two-copies", 2, 1)]:
            node1.succeed(
                f"ceph osd pool create {pool} 32", f"ceph osd pool set {pool} size {size}",
                f"ceph osd pool set {pool} min_size {low}", f"ceph osd pool application enable {pool} rbd")
        node1.succeed("${mediaPool} >&2", "${mediaPool} >&2")
        wait_for("a healthy cluster", healthy)
        print(ceph("osd pool ls detail"))
        # As Incus makes them: the index in the replicated pool, data in the other.
        client.succeed(
            "rbd create media/library --size 40G --data-pool media-ec"
            " --image-feature layering,exclusive-lock,object-map,fast-diff,deep-flatten",
            "ln -s $(rbd map media/library) /root/ec",
            # the same amount in two copies, to compare
            "rados bench -p two-copies 20 write --no-cleanup >&2")

        # ------------------------------------------------------------ the tests
        with subtest("one node loses power while writing"):
            start_writes("cut1", 0, 4, 40)
            time.sleep(25)
            node3.crash()
            pause = finish_writes("cut1")
            verify()
            note(f"1 node cut: writes paused {pause:.0f} s, all data right with the node off")
            power(node3)
            s = wait_for("recovery", healthy)
            verify()
            note(f"1 node cut: healthy {s} s after power came back, all data right")

        with subtest("the whole cluster loses power while writing"):
            start_writes("cut3", 4, 4, 40)
            time.sleep(25)
            for n in nodes:
                n.crash()
            time.sleep(20)
            power(*nodes)
            s = wait_for("recovery", healthy)
            pause = finish_writes("cut3")
            verify()
            wait_for("a healthy cluster", healthy)
            note(f"all 3 cut: healthy {s} s after power came back, writes paused {pause:.0f} s in all, all data right")

        with subtest("three more cuts of the whole cluster"):
            for i in range(3):
                start_writes(f"again{i}", 8 + i, 1, 40)
                time.sleep(8 + 3 * i)
                for n in nodes:
                    n.crash()
                power(*nodes)
                wait_for("recovery", healthy)
                finish_writes(f"again{i}")
            verify()
            note("all 3 cut, 3 more times: all data right")

        with subtest("a node and another node's disk at once"):
            node3.crash()
            node2.succeed("systemctl stop ceph-osd-2")
            wait_for("three disks", lambda: up(3))
            start_writes("both", 11, 1, 100)
            time.sleep(40)
            assert state("both") == "running", "writes went on with too few parts"
            power(node3)
            wait_for("five disks", lambda: up(5))
            finish_writes("both")
            node2.succeed("systemctl start ceph-osd-2")
            wait_for("recovery", healthy)
            verify()
            note("1 node + 1 disk: writes wait, go on once the node is back, all data right")

        with subtest("two disks die for good"):
            dead = [(node1, 0, "/dev/vdb"), (node2, 2, "/dev/vdb")]
            for n, osd, disk in dead:
                n.succeed(
                    f"systemctl stop ceph-osd-{osd}",
                    f"ceph-volume lvm zap --destroy {disk} >&2", f"rm -r /var/lib/ceph/osd/ceph-{osd}")
            wait_for("four disks", lambda: up(4))
            verify()
            start_writes("dead2", 12, 1, 100)
            pause = finish_writes("dead2")
            # a restarted storage VM has to find the index again
            client.succeed("rbd unmap media/library; ln -sfn $(rbd map media/library) /root/ec", timeout=120)
            verify()
            note(f"2 disks dead: all data right, writes paused {pause:.0f} s, the volume opens again")
            lost = int(node3.succeed(
                "ceph pg ls-by-pool two-copies -f json 2>/dev/null"
                " | jq '[.pg_stats[] | select((.acting - [0,2] | length) == 0 or (.state | test(\"stale|down|incomplete\")))] | length'"))
            note(f"2 disks dead: the pool with two copies lost {lost} of its 32 parts")
            for n, osd, disk in dead:
                node3.succeed(f"ceph osd purge {osd} --force --yes-i-really-mean-it")
            node3.succeed("ceph osd pool delete two-copies two-copies --yes-i-really-really-mean-it")
            start = time.time()
            for n, osd, disk in dead:
                new_osd(n, osd, disk)
            clean = lambda: node3.succeed(
                "ceph pg ls-by-pool media-ec -f json 2>/dev/null | jq -r '.pg_stats[].state' | sort -u").strip() == "active+clean"
            wait_for("the rebuild", lambda: up(6) and clean(), 1200)
            verify()
            note(f"2 disks replaced: rebuilt in {int(time.time() - start)} s (13 GiB of data), all data right")

        print("\n".join(["", "==== RESULTS"] + results))
        with open(driver.out_dir / "results.txt", "w") as f:
            f.write("\n".join(results) + "\n")
      '';
    };
  };
}
