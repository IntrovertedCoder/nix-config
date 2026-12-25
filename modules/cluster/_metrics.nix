# Where the numbers Prometheus collects (modules/services/monitoring.nix)
# come from: each exporter's port, on the nodes (exporters.nix) and on the
# routers (router.nix). The service instances' are in _instances.nix
# (`metrics`). Only the monitoring instance is let in to any of them. (The
# leading underscore keeps import-tree from loading this.)
{
  node = {
    node = 9100;     # CPU, memory, disks, temperatures, failed units
    chrony = 9123;   # the clock
    ceph = 9283;     # the mgr's own; the active one answers for the cluster
    incus = 8444;    # this node's instances
  };
  router = {
    node = 9100;
    blocky = 4000;   # its API too, which can switch blocking off
    unbound = 9167;
  };
  instance.node = 9100;   # on every service instance
}
