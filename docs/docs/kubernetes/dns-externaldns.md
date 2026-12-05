---
sidebar_position: 5.5
sidebar_label: "DNS: ExternalDNS"
---

# DNS: ExternalDNS

App names come from [ExternalDNS](https://github.com/kubernetes-sigs/external-dns). It reads the hostnames of every `HTTPRoute` on the shared Gateway and writes an A record for each, pointing at the Gateway address `10.0.22.1`, into **Home DNS**: Technitium on `nyx` (`10.0.1.30`). Nothing goes to Cloudflare. The cluster runs at the second site and can't reach `nyx` (both sites use `10.0.0.0/16`), so ExternalDNS talks to `dns-2` (`10.0.21.30`), the replica there ([below](#replica-at-the-second-site)), which passes the updates on to `nyx` ([Updates through dns-2](#updates-through-dns-2)). Tailnet devices see the same records through split DNS ([Remote access: DNS](/kubernetes/remote-access-tailscale#dns)). The reasons, and the options that were turned down, are in [ADR 0001](https://github.com/lorenzorapetti/homelab/blob/main/docs/adr/0001-app-names-only-in-home-dns.md).

## As built (2026-11-19)

The app is `kubernetes/apps/network/external-dns/` in the `network` namespace (step 7 of the [build order](/kubernetes/adding-apps#build-order)). It `dependsOn` `gateway` and is health-checked on its `HelmRelease`.

| Setting | Value | Why |
| --- | --- | --- |
| Chart | `external-dns` `1.23.0` (app `v0.23.0`), `HelmRepository` `https://kubernetes-sigs.github.io/external-dns` | No OCI chart: `registry.k8s.io/external-dns/charts/external-dns` has no tags (checked 2026-11-19) |
| Provider | `rfc2136`, host `10.0.21.30:53` (`dns-2`), zone `${SECRET_DOMAIN}` | `dns-2` is the only Technitium the cluster can reach. Built into ExternalDNS, so no webhook sidecar. The TSIG key can only change this zone, while a Technitium API token could do anything on the server |
| TSIG | key `external-dns`, `hmac-sha256` | The secret is in `app/secret.sops.yaml` (Secret `external-dns-tsig`, key `secret`) and reaches the container as `EXTERNAL_DNS_RFC2136_TSIG_SECRET` |
| `--rfc2136-axfr` | on | `sync` needs a zone transfer to list existing records. Without it, ExternalDNS behaves as if the zone were empty |
| `--rfc2136-min-ttl` | `5m` | Without it, records are written with TTL 0 and never cached |
| Source | `gateway-httproute` only | The target comes from the Gateway's `status.addresses`, so there is no `--default-targets`. Forgejo SSH will be a `TCPRoute` on the same Gateway and shares its `HTTPRoute`'s name |
| Policy | `sync`, TXT registry, `--txt-owner-id=home`, `--domain-filter=${SECRET_DOMAIN}` | Deletes a record when its route goes away, but only records with its own TXT owner record (`a-<name>`). Hand-made records (`parts`, the `*.home` wildcard) and dnsweaver's are never touched |
| `--events` | on | Changes are picked up within seconds rather than at the next 1-minute interval |

## Technitium side

Settings on `nyx`, not in this repo. Zone options travel to `dns-2` with the catalog zone:

- **Settings → TSIG:** the key `external-dns`, HMAC-SHA256.
- **Zones → `lorenzolab.com` → Zone Options:**
  - *Zone Transfer:* network ACL `10.0.21.0/24` (pod traffic leaves through the Talos node IPs; the old cluster's `10.0.11.0/24` is still listed) and the TSIG key `external-dns`.
  - *Dynamic Updates:* the same ACL plus `100.93.224.101`, `dns-2`'s tailnet IP (updates it forwards reach `nyx` from there), and the security policy `external-dns` | `*.lorenzolab.com` | `A,TXT`. A `*.` domain covers every name under it.
- **On `dns-2`, Zones → `lorenzolab.com` → Zone Options → Dynamic Updates:** *Use Specified ACL*, `10.0.21.0/24`. This one is **not** copied by the catalog zone: on a secondary it is the node's own setting, it defaults to *Deny*, and it decides who may send updates for `dns-2` to forward to `nyx`. A zone transfer doesn't reset it.
- **TCP on port 53.** Zone transfers only work over TCP. systemd-resolved's stub listener held TCP `127.0.0.53:53`/`127.0.0.54:53`, which made Technitium's `0.0.0.0:53` TCP bind fail; only its IPv6-only `[::]:53` socket was left, so IPv4 TCP got "connection refused". `nyx`'s NixOS config turns the stub listener off and points `nyx` at its own Technitium:

  ```nix
  services.resolved.settings.Resolve.DNSStubListener = false;
  networking.nameservers = [ "127.0.0.1" ];
  ```

  Technitium only retries the bind when it starts: `systemctl restart technitium-dns-server` after changing this. Check with `dig +tcp lorenzolab.com SOA @10.0.1.30`.

## Replica at the second site

`nyx`'s Technitium is replicated to `dns-2` (`10.0.21.30`, an LXC on `megaera` at the second site) with Technitium's [clustering](https://blog.technitium.com/2025/11/understanding-clustering-and-how-to.html) (v14+):

| | |
| --- | --- |
| Cluster domain | `dns.internal` (`.internal` is reserved for private use, so it can't shadow anything under `lorenzolab.com`) |
| Primary | `dns-1.dns.internal`, Technitium on `nyx`, node IP `100.111.201.33` (tailnet) |
| Secondary | `dns-2.dns.internal`, node IP `100.93.224.101` (tailnet) |
| Replicated | Settings, allowed/blocked, apps, users and API tokens; zones only when they are members of `cluster-catalog.dns.internal` (`lorenzolab.com` is). Cache, query logs, stats and DHCP stay per node |

- **Node IPs are tailnet IPs.** Both sites use `10.0.0.0/16`, so neither can reach the other's LAN address.
- **Traffic between nodes:** HTTPS on the web service's TLS port `53443` (each node's URL is `https://<DNS server domain>:53443/`, from `DnsServerCore/Cluster/` in the Technitium source), and zone transfers and NOTIFY on 53. The Tailscale policy allows `tag:dns` → `tag:dns` on both. `nyx` trusts `tailscale0` in its NixOS firewall, so nothing is opened on the LAN.
- **ExternalDNS writes through `dns-2`**, which passes the updates on to `dns-1` ([below](#updates-through-dns-2)). The Technitium cluster manages the zone's NS and SOA records.
- **Zone Transfer overrides the catalog.** A catalog member zone uses the catalog zone's transfer ACL (only the cluster nodes) unless **Override Zone Transfer** is checked in its Zone Options. Without it, ExternalDNS's AXFR gets `REFUSED` (`bad xfr rcode: 5`). With it, `lorenzolab.com`'s *Zone Transfer* is the ACL `10.0.21.0/24` (and the old cluster's `10.0.11.0/24`), `100.111.201.33`, `100.93.224.101` and the TSIG keys `external-dns` and `cluster-catalog.dns.internal`, so both ExternalDNS and `dns-2` can transfer.
- **Same version on both nodes.** `nyx` gets Technitium from `nixpkgs-unstable` in `~/nix`. When a flake update bumps it, update `dns-2` too (rerun `https://download.technitium.com/dns/install.sh`, which installs the latest release).
- **DNS-over-QUIC needs `libmsquic` on every node.** The forwarders are Quad9 over QUIC, and that setting is replicated, but Technitium only speaks QUIC when the host has the `libmsquic` library. `nyx` has it; `dns-2` didn't until 2026-12-05 (`apt-get install libmsquic`, then restart `dns.service`). Without it every forwarded query fails at once with "no valid response from name servers [dns.quad9.net:853 …]", no packet leaves the host, and only the zones it holds still answer. Test recursion, not just the zone, after setting up a node: `dig example.com @10.0.21.30`.
- **Changes only on `dns-1`.** `dns-2` keeps serving with its last config while `nyx` is down. If `nyx` is gone for good, **Promote To Primary** on `dns-2`. ExternalDNS already points at it.

Verified 2026-12-04 from a workstation on the tailnet: `lorenzolab.com` had the same SOA serial on `10.0.1.30`, `100.111.201.33`, `10.0.21.30` and `100.93.224.101`, `dns-2` listed both nodes as NS and answered `budget.lorenzolab.com` → `10.0.12.1` (also over TCP), and ExternalDNS went back to "All records are already up to date" once the zone overrode the catalog's Zone Transfer.

## Updates through dns-2

Verified 2026-12-05 ([migration phase 1.3](https://github.com/lorenzorapetti/homelab/blob/main/docs/plans/furies-migration.md#13-test-externaldns-through-dns-2)), with `dig` and `nsupdate` and the `external-dns` TSIG key, from `10.0.21.19` (a temporary address on `megaera`, standing in for a Talos node): AXFR from `dns-2` returned the zone (53 records); an update sent to `dns-2` was on `nyx` at once (serial 69 → 70) and back on `dns-2` within 10 seconds; the delete went the same way (serial 71).

`dns-2` holds `lorenzolab.com` as a secondary, so it can't apply an update itself. How a change is meant to flow:

1. ExternalDNS sends a TSIG-signed dynamic update (RFC 2136) to `dns-2` on `10.0.21.30:53`. `dns-2` checks it against its own *Dynamic Updates* ACL (`10.0.21.0/24`, set on `dns-2`; see [Technitium side](#technitium-side)).
2. `dns-2` forwards it to the primary, `nyx`, over the tailnet. It arrives from `100.93.224.101`, which is why that address is in `nyx`'s *Dynamic Updates* ACL.
3. `nyx` applies it, bumps the SOA serial and sends NOTIFY, and `dns-2` transfers the change back.

Reads don't need `nyx`: `sync` lists the zone by AXFR straight from `dns-2`. So a record written by ExternalDNS shows up on `dns-2` only after the round trip through `nyx`, and while `nyx` is down, updates fail but lookups and `sync`'s AXFR keep working.

If `dns-2` ever refuses updates (`REFUSED`), check its own *Dynamic Updates* ACL first: it defaults to *Deny* and isn't replicated. Promoting `dns-2` to primary ([phase 4 of the migration plan](https://github.com/lorenzorapetti/homelab/blob/main/docs/plans/furies-migration.md#phase-4-dns-fallback-only)) would remove the dependency on `nyx` for writes.

## Tested

2026-11-19, with a throwaway `whoami` Deployment, Service and `HTTPRoute` for `whoami.lorenzolab.com`:

1. ExternalDNS added `whoami.lorenzolab.com A 10.0.12.1` and the TXT record `a-whoami.lorenzolab.com` (`heritage=external-dns,external-dns/owner=home,…`).
2. From a workstation away from home, the name resolved through split DNS, and `https://whoami.lorenzolab.com/` returned HTTP 200 with the wildcard certificate.
3. Deleting the `HTTPRoute` removed both records (`NXDOMAIN`). `parts` and the `*.home` wildcard were untouched.

## Checking it

```sh
kubectl -n network logs deploy/external-dns --tail=20   # "All records are already up to date"
dig +short <app>.lorenzolab.com @10.0.21.30               # → 10.0.22.1 (dns-2, what the cluster uses)
dig +short <app>.lorenzolab.com @10.0.1.30                # → 10.0.22.1 (nyx, the primary: did the update reach it?)
```

`failed to fetch records via AXFR … connection refused` means Technitium isn't taking TCP on port 53 again (see above). `NOTAUTH` or `REFUSED` points at the TSIG key or the zone's ACLs.

## Alerts

Prometheus scrapes ExternalDNS on port `http` (7979) every 30s, through the chart's ServiceMonitor (`serviceMonitor.enabled`; Prometheus `job` `external-dns`). The rules are in `app/prometheusrule.yaml`:

| Alert | Fires when | For | Severity |
| --- | --- | --- | --- |
| `ExternalDNSSyncErrors` | registry, source or apply errors in the last 10 minutes | 10m | warning |
| `ExternalDNSSyncStale` | no successful sync for 15 minutes | 5m | warning |

What the errors mean, for this setup:

- **Registry errors** (`external_dns_registry_errors_total`): listing the zone failed, which for `rfc2136` is the AXFR from `dns-2`. Usually Technitium is down, isn't taking TCP on 53, or refuses the transfer (ACL or TSIG).
- **Source errors** (`external_dns_source_errors_total`): reading HTTPRoutes from the API server failed.
- **Apply errors** (`external_dns_controller_consecutive_soft_errors`): a dynamic update was refused, typically by the zone's update security policy (a record type or name it doesn't allow), or `dns-2` couldn't pass it on to `nyx`.

The rules are written per pod, not for this instance by name, so a second ExternalDNS (for example one writing to Public DNS, if [ADR 0001](https://github.com/lorenzorapetti/homelab/blob/main/docs/adr/0001-app-names-only-in-home-dns.md) ever changes) is covered as soon as its chart's ServiceMonitor is on.

When one fires, the logs say which: `kubectl -n network logs deploy/external-dns --tail=50`, then the checks above. **Cluster Health**'s **Certificates and ExternalDNS** row shows the errors over the selected range and the time since the last successful sync.
