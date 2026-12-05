# Production runs at the second site, rebuilt from Git and R2

The production cluster runs on the Proxmox cluster `furies` at the second site: one Talos VM per host (`talos-1` on `megaera`, `talos-2` on `alecto`, `talos-3` on `tisiphone`), with the addresses in [the network map](../docs/kubernetes/intro.md#network-map) (VMs `10.0.21.1`-`.3`, API VIP `10.0.21.10`, LoadBalancer pool `10.0.22.0/24`, Gateway `10.0.22.1`). It replaced the cluster on `underworld` (`hecate`, `persephone`) on 2026-12-05. The new cluster was built from scratch, from only what is in Git and in R2: no VM, disk or volume was copied. The old cluster is powered off, not destroyed, and is meant to come back as staging.

This is the right trade-off because:

- **One node per host.** On `underworld`, two of the three control-plane nodes shared `hecate`: losing it lost etcd quorum and the whole cluster. On `furies` each node has its own host, so any one host can fail and the cluster keeps running.
- **The move doubled as the first full disaster-recovery test.** Rebuilding from Git and R2 is exactly what losing the first site would require. It proved that the repository, the SOPS keys (YubiKey and Flux's age key) and the backups ([ADR 0003](0003-backups-to-r2.md)) are enough: every table of the four databases and every file of the three volumes matched the old cluster, so no data was lost. Copying VMs would have proven nothing.
- **Nothing ties the new cluster to the old one.** It has a fresh Terraform state and Talos secrets bundle, and its databases archive to new R2 folders (`<db>-prod-1/`). The old cluster's state, secrets and archives stay intact, so it can be rolled back to or turned into staging.

## DNS

Home DNS stays on `nyx` (Technitium, primary), and app names stay only in Home DNS ([ADR 0001](0001-app-names-only-in-home-dns.md)). The second site has its own Technitium, `dns-2` (`10.0.21.30`), a cluster secondary of `nyx`:

- The Talos nodes resolve through `dns-2` only. They can't reach `nyx`: both sites use `10.0.0.0/16`, so `10.0.1.30` looks local, and Talos isn't on the tailnet.
- ExternalDNS sends its updates to `dns-2`, which forwards them to `nyx`. The zone changes only on the primary, then replicates back.
- Tailnet devices reach the cluster through `megaera`, the second site's subnet router, which advertises `10.0.20.0/24`, `10.0.21.0/24` and `10.0.22.0/24`.

## Considered options

- **Copy the VMs to `furies`** (Proxmox backup and restore, or a cross-cluster migration). Faster and with less to change, but it wouldn't have tested recovery, and every address inside the cluster would still have needed changing for the new subnet.
- **Stretch the cluster across both sites** (add the `furies` nodes, then remove the old ones). No downtime, but etcd and Longhorn would run over the tailnet between sites for the whole transition. Talos isn't on the tailnet, and the overlapping `10.0.0.0/16` makes the sites unable to reach each other's LAN addresses anyway.
- **Promote `dns-2` to primary.** It would let ExternalDNS write to the primary directly. It was the fallback if `dns-2` couldn't forward updates (it could), and it would leave home DNS depending on a server at the other site.
- **Keep production on `underworld` and make `furies` staging.** Staging would get the more resilient hardware, and production would keep its single-host failure.

## Consequences

- From home, the cluster is reachable only over Tailscale: devices on the home LAN without Tailscale can't reach `10.0.22.1`. `megaera` is the only subnet router for the second site, so losing it makes the cluster unreachable from the tailnet even though etcd keeps quorum. A second router on `alecto` or `tisiphone` would fix that.
- The nodes have one resolver, `dns-2`, with no public fallback, because pods need it for `*.lorenzolab.com`. When `dns-2` can't resolve, the nodes can't pull images. This happened during the move: Technitium's DNS-over-QUIC forwarders, a setting replicated from `nyx`, need `libmsquic` on the host, and `dns-2` didn't have it ([DNS: ExternalDNS](../docs/kubernetes/dns-externaldns.md#replica-at-the-second-site)).
- Settings chosen when the VMs shared hosts changed with the move: each CNPG Cluster has two instances (a standby on another host, so a drain switches over instead of restarting the database) with its PDBs back on, and Longhorn keeps three replicas, one per host. This supersedes the "one instance per app" reasoning in [ADR 0002](0002-cloudnativepg-fresh-start.md).
- The old `<db>/` folders in R2 are kept until the `-prod-1` folders' recovery windows cover 30 days, then deleted by hand. A database replaced again archives to `-prod-2`.
- Staging needs a repository that holds two clusters (layouts in the [migration plan's appendix](../plans/furies-migration.md#appendix-repository-layouts-for-two-clusters)), with its own R2 paths and ExternalDNS owner, before `underworld` comes back. Until then its Terraform state and Talos secrets are in `archive/underworld/`, and the last commit before the move is tagged `underworld-final`.
- The move took about 1 h 30 min of downtime. Details in the [migration plan's results](../plans/furies-migration.md#results).
