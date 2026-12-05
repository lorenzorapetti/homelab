---
sidebar_position: 9
sidebar_label: "Remote access: Tailscale"
---

# Remote access over Tailscale

The Talos nodes are not on the tailnet. The Proxmox host `megaera`, at the second site where the cluster runs, is, and it works as a Tailscale [subnet router](https://tailscale.com/kb/1019/subnets) for the cluster ranges. At home, `hecate` does the same for `nyx` and the old cluster on `underworld`. Away from home, `kubectl`, `talosctl`, the Proxmox UI and `just tf::*` work through it unchanged: kubeconfig, talosconfig and the Terraform variables keep their LAN addresses. Nothing in Talos or the cluster is involved.

## Advertised routes

Addresses come from the [network map](/kubernetes/intro#network-map).

| Route | Via | What it reaches |
| --- | --- | --- |
| `10.0.20.0/24` | megaera | The second site's Proxmox hosts `megaera`, `alecto`, `tisiphone`: Proxmox UI and API (`proxmox_endpoint`), SSH (`proxmox_hosts`) |
| `10.0.21.0/24` | megaera | `talos-1`…`talos-3` (Talos API on `:50000`), the Kubernetes API VIP `10.0.21.10:6443`, and the second site's Technitium `dns-2` on `10.0.21.30` |
| `10.0.22.0/24` | megaera | Cilium LoadBalancer IPs, including the shared Gateway on `10.0.22.1` |
| `10.0.1.30/32` | hecate | `nyx` on the LAN: Technitium (Home DNS) and its Traefik for `*.home.lorenzolab.com` (e.g. the Attic cache at `cache.home…`) |
| `10.0.10.1/32` | hecate | hecate's LAN address: the old cluster's Proxmox UI and API |
| `10.0.11.0/24`, `10.0.12.0/24` | hecate | The old cluster's Talos VMs and LoadBalancer IPs: powered off, future staging |

The Terraform variables use the hosts' LAN addresses (`https://10.0.20.1:8006/`), which `10.0.20.0/24` covers, so they don't need a tailnet-only variant. `10.0.10.1/32` is hecate's own address, routed for the same reason when hecate ran the cluster. Packets for it arrive on `tailscale0` and are delivered locally.

`10.0.1.30/32` is there because Home DNS answers LAN addresses for everything, `nyx`'s own services included ([DNS](#dns)). `nyx` is on the tailnet itself, but its names resolve to `10.0.1.30`, so that address has to be reachable. Traffic to it goes through hecate: one extra LAN hop.

The rest of `10.0.0.0/16` (router, DHCP clients) is deliberately not advertised.

## DNS

Tailnet devices resolve `lorenzolab.com` the same way the LAN does, through **split DNS**: in the admin console under **DNS → Nameservers**, `100.111.201.33` (`nyx`'s tailnet IP, the same Technitium as `10.0.1.30`) and `100.93.224.101` (`dns-2`, its replica at the second site) are restricted to `lorenzolab.com`. There is no global nameserver override, so other domains use each device's own resolver. App records come from ExternalDNS ([DNS: ExternalDNS](/kubernetes/dns-externaldns)), and Cloudflare has none of them ([ADR 0001](https://github.com/lorenzorapetti/homelab/blob/main/docs/adr/0001-app-names-only-in-home-dns.md)).

Split DNS uses `nyx`'s tailnet IP rather than `10.0.1.30`, so names still resolve when hecate is down. Devices need `--accept-dns` (the default) for split DNS, and `--accept-routes` to reach the answers.

## Tailnet policy

The policy lives in the Tailscale admin console, not in this repo. The parts that matter here:

- megaera and hecate carry **`tag:hypervisor`** (Proxmox node) and **`tag:exit`** (exit nodes and subnet routers). A tagged device gets the union of its tags' grants. `tag:exit` adds nothing beyond DNS, so their access is the same as with `tag:hypervisor` alone.
- `autoApprovers.routes` approves `10.0.0.0/16` for `tag:exit`. Any narrower route inside it is approved automatically, so the routes above need no click in the console. With only `tag:hypervisor`, they would stay "awaiting approval".
- The workstation grant (`group:admin` with `posture:workstation`, `dst: ["*"]`) covers approved subnet routes. Laptops and desktops reach everything in the table.
- Phones (`group:admin` without the workstation posture) get `tcp:80`/`tcp:443` to two named `hosts`: `gateway-address` (`10.0.22.1/32`) and `nyx-lan` (`10.0.1.30/32`), plus `gateway-address-staging` (`10.0.12.1/32`, the old cluster's Gateway, which becomes staging). DNS needs no extra grant: split DNS goes to `nyx`'s tailnet IP, and phones already reach `tag:dns` on 53. Forgejo SSH from a phone would need `tcp:22` on `gateway-address`.

## Setting up hecate

hecate is the home subnet router. It ran the cluster before the move to `furies`, and still routes `nyx` and the old cluster's ranges. It joins with an auth key from **Add device → Linux server**: tags `tag:hypervisor` and `tag:exit`, not reusable, not ephemeral. Tagged devices have key expiry disabled ([tags](https://tailscale.com/kb/1068/tags)).

As root on hecate, from the LAN or the Proxmox console (not over Tailscale: `logout` drops the connection):

```sh
# Forwarding for the subnet router
echo 'net.ipv4.ip_forward = 1' > /etc/sysctl.d/99-tailscale.conf
sysctl -p /etc/sysctl.d/99-tailscale.conf

# Join (or move from another tailnet). --reset clears flags from an earlier `up`.
tailscale logout
tailscale up --reset --auth-key=tskey-auth-XXXX --accept-dns=false \
  --advertise-routes=10.0.10.1/32,10.0.11.0/24,10.0.12.0/24,10.0.1.30/32
```

The tags come from the auth key, so there is no `--advertise-tags`. `tailscale set --advertise-routes=…` replaces the whole list, so always pass all four routes.

### DNS on the Proxmox hosts

Every Proxmox host on the tailnet runs with `--accept-dns=false` (`tailscale set --accept-dns=false` on an existing one). With the default, Tailscale rewrites `/etc/resolv.conf` to MagicDNS (`100.100.100.100`), and the host can't resolve anything while `tailscaled` is down or starting. The resolvers are set in **System → DNS** instead, in this order (Linux waits about 5s for a dead one before trying the next):

| Host | DNS 1 | DNS 2 | DNS 3 |
| --- | --- | --- | --- |
| hecate, persephone | `10.0.1.30` (`dns-1` on `nyx`, LAN) | `100.93.224.101` (`dns-2`, by tailnet IP) | `1.1.1.1` |
| megaera, alecto, tisiphone | `10.0.21.30` (`dns-2`, LAN) | `100.111.201.33` (`dns-1` on `nyx`, by tailnet IP) | `1.1.1.1` |

Each site reaches the other site's DNS by tailnet IP, not LAN address: both sites use `10.0.0.0/16`, so the other site's LAN addresses look local and never reach Tailscale. `tag:hypervisor` → `tag:dns` on 53 is already granted.

### Warnings from `tailscale up`

- **"IPv6 forwarding is disabled"**: ignored on purpose. Only IPv4 routes are advertised and hecate isn't an exit node. Enabling `net.ipv6.conf.all.forwarding` would also make Linux stop accepting router advertisements, which can cost hecate its SLAAC address (unless `accept_ra = 2` is set on `vmbr0`).
- **"UDP GRO forwarding is suboptimally configured on vmbr0"**: fixed with the `ethtool` settings from [Tailscale's performance guide](https://tailscale.com/s/ethtool-config-udp-gro), made permanent in the `vmbr0` stanza of `/etc/network/interfaces` (ifupdown2 doesn't care about option order):

  ```
  iface vmbr0 inet static
          post-up ethtool -K vmbr0 rx-udp-gro-forwarding on rx-gro-list off
          address 10.0.10.1/16
          ...
  ```

## Second site: megaera

The second site ([network map](/kubernetes/intro#network-map)), where the cluster runs, has its own subnet router, `megaera` (`10.0.20.1`), set up like hecate: tags `tag:hypervisor` and `tag:exit`, `net.ipv4.ip_forward = 1` in `/etc/sysctl.d/99-tailscale.conf`, `--accept-dns=false`.

```sh
tailscale set --advertise-routes=10.0.20.0/24,10.0.21.0/24,10.0.22.0/24
```

The routes are the `megaera` rows in [Advertised routes](#advertised-routes): the Proxmox hosts, the Talos VMs and `dns-2`, and the LoadBalancer pool. `set --advertise-routes` replaces the whole list, so always pass all three.

Both sites use `10.0.0.0/16` behind a router on `10.0.0.1`, so the routes must never overlap: the second site only uses `10.0.2x.x` and home never does. With `--accept-routes`, a `/24` from Tailscale wins over the local `/16`, so tailnet devices reach both sites. Machines without Tailscale (Proxmox hosts, VMs, Talos) can't reach the other site's LAN addresses.

Neither the subnet routers nor the DNS container accept routes: they would send traffic for their own LAN through Tailscale.

The second site's Technitium, `dns-2`, is an LXC on `megaera` (tailnet IP `100.93.224.101`) with `/dev/net/tun` passed through (**Resources → Add → Device Passthrough**), on the tailnet as `tag:dns` with `--accept-dns=false`. Its own resolvers are `1.1.1.1` and `9.9.9.9` (container **DNS** tab), so it never depends on itself or the router. It is a cluster secondary of `nyx`'s Technitium ([DNS: ExternalDNS](/kubernetes/dns-externaldns#replica-at-the-second-site)).

## Clients

Linux clients ignore subnet routes until told otherwise ([subnets](https://tailscale.com/kb/1019/subnets)). `tailscale status` warns "Some peers are advertising routes but --accept-routes is false":

```sh
sudo tailscale set --accept-routes
```

Check that the routes are approved, and that the cluster goes through Tailscale:

```sh
tailscale status --json | jq '.Peer[] | select(.HostName=="megaera") | {Tags, PrimaryRoutes}'
ip route get 10.0.21.10    # → dev tailscale0 table 52
```

**At the second site**, with `--accept-routes` on, Tailscale's routing table 52 takes priority over the LAN route, so cluster traffic hairpins through megaera over Tailscale. It works, with one extra hop. From home, the cluster is only reachable through Tailscale.

## Verified

2026-11-19, from a workstation on another network: `ip route get 10.0.11.10` went through `tailscale0`, `kubectl get nodes` listed all three nodes `Ready` through the VIP, `talosctl -n 10.0.11.1 version` answered, and `https://10.0.10.1:8006/` returned HTTP 200.

Later the same day, after split DNS and the `10.0.1.30/32` route: `tailscale dns status` listed `lorenzolab.com -> 100.111.201.33`, `cache.home.lorenzolab.com` resolved to `10.0.1.30` and returned HTTP 200, and an ExternalDNS test record `whoami.lorenzolab.com` resolved to `10.0.12.1` and returned HTTP 200 through the Gateway.

## Later

- **Subnet router failover.** megaera is the only subnet router for the second site. Losing it takes only `talos-1` down and etcd keeps quorum, but the cluster becomes unreachable from the tailnet. Advertising the same routes from `alecto` or `tisiphone` would give [subnet router failover](https://tailscale.com/kb/1115/high-availability).
- **Tailscale Kubernetes operator.** The policy already reserves `tag:k8s-operator`, `tag:k8s` and the `tag:k8s-gateway*` tags: the operator can expose the Cilium Gateway and individual Services on the tailnet with MagicDNS names, and its API server proxy gives `kubectl` access tied to Tailscale identity. It doesn't cover `talosctl`, so the subnet route stays.
- **`siderolabs/tailscale` extension on Talos** (`tag:k8s-node`). Not planned: every node would need an auth key and extra `certSANs`, for nothing the subnet route doesn't already give.
