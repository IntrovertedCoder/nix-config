# The clusters this flake describes, and what differs between them as a
# whole; what differs per machine is in _hosts.nix, whose `cluster` field says
# which of these a node belongs to. Nodes only ever see their own cluster:
# hosts.nix hands each one `var.cluster.hosts` and `var.cluster.settings` from
# here. The LAN's subnets are the same in every cluster (_lan.nix), so two
# clusters must not share a VLAN -- nor the untagged network of a trunk.
# (The leading underscore keeps import-tree from loading this as a module.)
#
#   live          its nodes exist. false: they build (vmtest too), but the
#                 apps refuse to touch them and `ssh <node>` isn't set up
#   alwaysOn      it's meant to be up: it pings healthchecks.io and updates
#                 itself every week. false, for one that's only started when
#                 there's something to try: no pings, so no alerts while it's
#                 off, and it updates when told to (nix run .#elements-update)
#   setupRoot     root may log in from Trusted, for the apps, while the
#                 cluster is being set up (setup-access.nix). Then false.
#   label         names it in alerts: healthchecks.io's <label>-health and
#                 <label>-space, Discord messages, the router's DHCP hostname
#   wanMac        the one MAC its routers show upstream (router.nix). Two
#                 clusters behind the same upstream network need two.
#   tailnetRoute  its nodes offer the tailnet the route to the routers' DNS
#                 (_lan.nix tailnetDns). The same address in every cluster,
#                 so only one may: Tailscale would take the other for its
#                 stand-in.
#   traefikTailnet  Traefik's own Tailscale address, once it has joined
#                 (modules/services/tailnet.nix): what the routers' DNS gives
#                 devices on the tailnet for the web names. null until then
#   meshKey       the SSH key its nodes use between themselves (tools.nix):
#                 one per cluster, so a lab node can't get into a real one
#
# The workstation apps (nix run .#cluster-*, .#tofu, .#elements-update) work
# on the lab unless told otherwise:
#
#   CLUSTER=elements nix run .#cluster-deploy
let
  all = import ./_hosts.nix;
  instances = import ./_instances.nix;
  hostsOf = c: removeAttrs all
    (builtins.filter (n: all.${n}.cluster != c) (builtins.attrNames all));

  # Its instances (_instances.nix), the same way.
  instancesOf = c: removeAttrs instances
    (builtins.filter (i: !(builtins.elem c (instances.${i}.clusters or [ "elements" ]))) (builtins.attrNames instances));

  settings = {
    # Three nested VMs on osmium's Proxmox, for trying things. It stands in
    # for the real cluster until that is live; then it's off unless
    # wanted, and gives up the label and the tailnet route: alwaysOn = false;
    # label = "lab"; tailnetRoute = false; (the check below insists on the
    # last two). It runs only the instances _instances.nix gives it.
    lab = {
      live = true;
      alwaysOn = true;
      setupRoot = false;   # its nodes always allow it (test-access.nix)
      label = "elements";
      wanMac = "02:74:af:00:00:01";
      tailnetRoute = true;
      traefikTailnet = null;
      meshKey = { pub = ./cluster-mesh.pub; secret = ../../secrets/cluster-ssh-key.age; };
    };

    # The three MS-01s. Still running Proxmox: live = true only when the
    # first one is about to be installed.
    elements = {
      live = false;
      alwaysOn = true;
      setupRoot = true;
      label = "elements";
      wanMac = "02:74:af:00:00:02";
      tailnetRoute = true;
      traefikTailnet = null;
      meshKey = { pub = ./cluster-mesh-elements.pub; secret = ../../secrets/cluster-ssh-key-elements.age; };
    };
  };

  # What two live clusters can't have in common.
  live = builtins.filter (s: s.live) (builtins.attrValues settings);
  clash = what: values:
    if builtins.length values == builtins.length (builtins.attrNames (builtins.listToAttrs
      (map (v: { name = v; value = null; }) values)))
    then false
    else throw "_clusters.nix: two live clusters have the same ${what}";
in
  assert !(clash "label" (map (s: s.label) live));
  assert !(clash "wanMac" (map (s: s.wanMac) live));
  assert !(clash "tailnetRoute (only one may have true)"
    (map (_: "true") (builtins.filter (s: s.tailnetRoute) live)));
  builtins.mapAttrs (name: s: s // { inherit name; hosts = hostsOf name; instances = instancesOf name; }) settings
