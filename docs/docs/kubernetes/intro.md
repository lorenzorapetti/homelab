---
sidebar_position: 1
sidebar_label: Introduction
---

# Kubernetes

This section documents my homelab Kubernetes cluster. It is being rebuilt from scratch on:

- **[Talos Linux](https://www.talos.dev/)** as OS and Kubernetes distribution, configured with **[topf](https://postfinance.github.io/topf/main/)**, on Proxmox VMs created with **Terraform**.
- **[Cilium](https://cilium.io/)** for everything network: CNI, kube-proxy replacement, LoadBalancer IPs (LB IPAM + L2 announcements) and ingress through **Gateway API**. There is no Traefik and no separate gateway.
- **[Flux](https://fluxcd.io/)** for GitOps, installed and upgraded by the **[Flux Operator](https://fluxoperator.dev/)** through a `FluxInstance`.
- **[Longhorn](https://longhorn.io/)** for persistent volumes, inside the cluster.
- **[SOPS](https://github.com/getsops/sops)** for secrets: my YubiKeys for humans and an age key for Flux.
- **[just](https://just.systems/)** to wrap the commands.

The repository uses the "home-ops" layout of [onedr0p/cluster-template](https://github.com/onedr0p/cluster-template) ([Repository Architecture](/kubernetes/flux/repository-architecture)). The narrative backbone is Jonas Hietala's [Modern Kubernetes homelab](https://www.jonashietala.se/series/kube-homelab/) series, followed with Flux instead of ArgoCD ([Jonas's series in Flux](/kubernetes/jonas-series-flux)).

The cluster starts as a [bare skeleton](/kubernetes/getting-started/bootstrap), and apps are added one at a time, following [Adding apps](/kubernetes/adding-apps).

## Hardware

The cluster runs at the second site, on the Proxmox cluster `furies`: three 6-core hosts with 16GB of RAM, `megaera` (`10.0.20.1`), `alecto` (`10.0.20.2`) and `tisiphone` (`10.0.20.3`). Each runs one Talos VM: `talos-1`, `talos-2` and `talos-3` (see [Deploying the infrastructure](/kubernetes/getting-started/deploying-the-infrastructure#nodes)).

The first cluster ran at home on two Intel N100 mini PCs (4 cores, 16GB of RAM, 1TB SSD), `hecate` (`10.0.10.1`) and `persephone` (`10.0.10.2`), the Proxmox cluster `underworld`. It moved to `furies` in December 2026 ([migration plan](https://github.com/lorenzorapetti/homelab/blob/main/docs/plans/furies-migration.md)); its VMs are powered off and kept as the future staging cluster.

## Network map

The LAN is one flat `10.0.0.0/16` behind the router at `10.0.0.1`. DHCP only hands out `10.0.0.x`, so everything outside `10.0.0.0/24` is free for static use.

| Range / address | What | Notes |
| --- | --- | --- |
| `10.0.0.1` | Router / default gateway | |
| `10.0.0.0/24` | DHCP clients | Not used for anything static |
| `10.0.1.30` | `nyx`: Technitium (Home DNS) and Traefik for `*.home.lorenzolab.com` | Primary for `lorenzolab.com`. The cluster can't reach it (both sites use `10.0.0.0/16`): ExternalDNS's updates reach it through `dns-2` ([DNS: ExternalDNS](/kubernetes/dns-externaldns)) |
| `10.0.10.0/24` | Proxmox hosts | Cluster `underworld`: the old cluster, powered off, future staging |
| `10.0.10.1` | `hecate` | Tailscale subnet router. Ran the old `talos-1`, `talos-2` |
| `10.0.10.2` | `persephone` | On the tailnet, not a subnet router. Ran the old `talos-3` |
| `10.0.11.0/24` | Old cluster's Talos VMs (`10.0.11.1`–`.3`, API VIP `10.0.11.10`) | Powered off, future staging |
| `10.0.12.0/24` | Old cluster's LB pool (Gateway `10.0.12.1`) | Powered off, future staging |
| `10.0.20.0/24` | Proxmox hosts, second site | Cluster `furies`, which runs the cluster. Another location with its own router, also `10.0.0.1` on `10.0.0.0/16`. That site only uses `10.0.2x.x` (and DHCP `10.0.0.x`), and this one never uses `10.0.2x.x`, so the two can be routed over Tailscale without overlapping. Routed from the tailnet via `megaera` ([Remote access over Tailscale](/kubernetes/remote-access-tailscale#second-site-megaera)) |
| `10.0.20.1` | `megaera` | Proxmox API endpoint for Terraform; Tailscale subnet router. Runs `talos-1`, `dns-2` |
| `10.0.20.2` | `alecto` | Runs `talos-2` |
| `10.0.20.3` | `tisiphone` | Runs `talos-3` |
| `10.0.21.30` | `dns-2`: DNS (Technitium), second site | LXC on `megaera`, a cluster replica of `nyx`'s Technitium ([DNS: ExternalDNS](/kubernetes/dns-externaldns#replica-at-the-second-site)). The second site's Proxmox hosts and DHCP use it first and the router (`10.0.0.1`) second. Nameserver on the Talos nodes (`ResolverConfig`); ExternalDNS sends its updates here, and it passes them on to `nyx` |
| `10.0.21.0/24` | Talos VMs | Static, set by Terraform cloud-init. Netmask `/16`, gateway `10.0.0.1`. `.1`–`.19` are reserved for the cluster |
| `10.0.21.1`–`10.0.21.3` | `talos-1`…`talos-3` | Control plane + workloads |
| `10.0.21.10` | Kubernetes API VIP | Talos `Layer2VIPConfig` on the control-plane nodes ([Install Talos](/kubernetes/getting-started/install-talos#control-plane-patches)) |
| `10.0.22.0/24` | Cilium LB IPAM pool, `10.0.22.1`–`10.0.22.254` | Announced with Cilium L2 announcements (ARP). Everything is on one flat L2 segment, so no BGP is needed ([Bootstrap: Cilium](/kubernetes/getting-started/bootstrap#cilium-networking)) |
| `10.0.22.1` | Shared Cilium `Gateway` | HTTP/HTTPS entry point for all apps |
| `10.244.0.0/16` | Pod CIDR | **Cluster-internal only.** Doesn't overlap the LAN |
| `10.96.0.0/12` | Service CIDR | **Cluster-internal only** (`10.96.0.0`–`10.111.255.255`). Doesn't overlap the LAN |

`10.0.20.0/24`, `10.0.21.0/24` and `10.0.22.0/24` are reachable from the tailnet through `megaera`. `10.0.1.30/32`, `10.0.10.1/32`, `10.0.11.0/24` and `10.0.12.0/24` (the old cluster) are also reachable from the tailnet, through hecate as a subnet router ([Remote access over Tailscale](/kubernetes/remote-access-tailscale)).

The pod and service CIDRs are the values in Talos's `KubeNetworkConfig` reference example ([reference](https://docs.siderolabs.com/talos/v1.14/reference/configuration/kubernetes/kubenetworkconfig.md)). That page doesn't state defaults, so I set them explicitly in the Talos patches to be safe.

## Versions

I checked these against upstream release pages on 2026-11-18. Renovate keeps the pinned versions current after that.

| Component | Version | Source |
| --- | --- | --- |
| Talos Linux | v1.14.5 pinned (= devenv `talosctl`; v1.14.6 is out) | [siderolabs/talos releases](https://github.com/siderolabs/talos/releases) |
| Kubernetes | v1.37.2 (cluster-template pins the same) | [cluster-template `topf.yaml`](https://github.com/onedr0p/cluster-template/blob/main/template/config/talos/topf.yaml.j2) |
| topf | v0.6.2 | [postfinance/topf releases](https://github.com/postfinance/topf/releases) |
| Terraform provider `bpg/proxmox` | v0.123.1 | [releases](https://github.com/bpg/terraform-provider-proxmox/releases) |
| Flux | v2.10.0 (supports Kubernetes 1.35–1.37) | [flux2 v2.10.0 release notes](https://github.com/fluxcd/flux2/releases/tag/v2.10.0) |
| Flux Operator / `flux-instance` chart | v0.62.1 | [flux-operator releases](https://github.com/controlplaneio-fluxcd/flux-operator/releases) |
| Cilium | 1.20.5 | [cilium releases](https://github.com/cilium/cilium/releases) |
| Gateway API CRDs | v1.6.3 (the version Cilium 1.20 documents) | [Cilium Gateway API docs](https://docs.cilium.io/en/stable/network/servicemesh/gateway-api/gateway-api/) |
| Longhorn | v1.13.0 | [longhorn releases](https://github.com/longhorn/longhorn/releases) |
| helmfile | v1.8.4 | [helmfile releases](https://github.com/helmfile/helmfile/releases) |
| just | 1.59.0 | [just releases](https://github.com/casey/just/releases) |
| SOPS / age | v3.13.3 / v1.3.2 | [sops releases](https://github.com/getsops/sops/releases), [age releases](https://github.com/FiloSottile/age/releases) |
