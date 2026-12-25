# The web names, as plain data: https://<name> and what answers it. Traefik
# (modules/services/traefik.nix) serves them, Authelia (authelia.nix) decides
# who gets in, the routers' DNS answers them and their firewall lets Traefik
# reach what isn't on the services network (router.nix). A new site is an
# entry here. (The leading underscore keeps import-tree from loading this.)
#
#   "<name>" = {
#     instance = "<x>";       # what answers: an instance (_instances.nix)...
#     infra    = 10;          # ...or a host on the infra network, 10.4.0.<n>
#     port     = 9091;
#     https    = true;        # it speaks HTTPS itself, with a certificate of
#                             # its own making, which isn't checked
#     login    = "two_factor";# Authelia first: "one_factor" (password),
#                             # "two_factor" (and a code), or "none"
#   };
#
# Each domain gets one wildcard certificate, so the public certificate logs
# name the domain and not the services -- and never two domains on one.
{
  "auth.trotnic.xyz" = { instance = "authelia"; port = 9091; login = "none"; };
  "unifi.trotnic.xyz" = { infra = 10; port = 11443; https = true; login = "two_factor"; };
  "grafana.trotnic.xyz" = { instance = "monitoring"; port = 3000; login = "two_factor"; };
  "alerts.trotnic.xyz" = { instance = "monitoring"; port = 9093; login = "two_factor"; };
}
