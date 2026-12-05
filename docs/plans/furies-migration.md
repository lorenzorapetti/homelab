# Migration plan: production cluster to the second site (Furies)

Status: **done** (2026-12-05). Production runs on `furies`; see [Results](#results). The "Afterwards" items are still open.

## Goal

Build a **new** Kubernetes cluster on the Proxmox cluster `furies` at the second site (`megaera`, `alecto`, `tisiphone`) and move production to it, **using only what is in Git and in R2**. No VM, disk or volume is copied from the current cluster.

This doubles as the first full disaster-recovery test: it proves that the repository, the SOPS keys (YubiKey + Flux's age key) and the R2 backups are enough to rebuild everything after losing the whole first site.

The current cluster on `underworld` (`hecate`, `persephone`) is frozen and powered off, not destroyed. It later becomes the staging cluster on `*.staging.lorenzolab.com`, after the repo is restructured to hold two clusters. **Staging is out of scope here**; this plan only makes sure the old cluster is kept recoverable and can't interfere with the new one.

### What is restored, and from where

| State | Source | Restored by |
| --- | --- | --- |
| Manifests, Talos patches, Terraform code | Git (`main`) | Flux, topf, Terraform |
| Secrets (Flux age key, app secrets, R2 token, TSIG key) | SOPS files in Git | YubiKey (bootstrap), Flux's age key (everything else) |
| `authentik-db`, `observability-db` (Grafana), `forgejo-db`, `orbit-db` | R2, Barman Cloud (base backup + WAL) | CNPG `bootstrap.recovery` |
| PVCs `forgejo` (`git`), `orbit` (`orbit`), `actual` (`actual`) | R2, restic (VolSync) | `ReplicationDestination` |
| Talos PKI, etcd, Kubernetes PKI | **Not restored**: a new cluster gets a new secrets bundle | `just talos::create` |
| Prometheus TSDB, Loki logs, Alertmanager silences, Longhorn snapshots | **Not backed up, lost by design** (ADR 0006: logs on Longhorn) | - |
| Wildcard TLS certificate | **Not restored**: cert-manager issues a new one (DNS-01, Cloudflare) | cert-manager |

What we measure: **RPO** (data lost: should be zero, since writes are stopped before the final backup) and **RTO** (time from "old cluster off" to "every app verified").

### Downtime

Everything on the cluster is down from the freeze ([phase 3](#phase-3-freeze-the-old-cluster)) until [phase 7](#phase-7-verify). That includes **Orbit (the issue tracker and the `orbit` MCP), Forgejo, Grafana (and the `grafana` MCP), authentik and Actual**. Have this file open locally, not on Forgejo. Expect 2-4 hours.

## Decisions

| # | Decision | Recommendation |
| --- | --- | --- |
| D1 | Address plan at the second site | **Confirmed.** Talos VMs `10.0.21.1`-`.3`, API VIP `10.0.21.10`, LB pool `10.0.22.1`-`.254`, Gateway `10.0.22.1`. Mirrors home (`10.0.11` VMs, `10.0.12` LB) inside the `10.0.2x.x` space the second site owns. `10.0.21.0/24` is already routed via `megaera`; `10.0.21.1`-`.19` are reserved for the cluster (`dns-2` is `.30`) |
| D2 | Node names | **Confirmed.** Keep `talos-1`, `talos-2`, `talos-3` (one per Furies host). Dashboards, docs and runbooks keep working; staging gets new names when it is rebuilt |
| D3 | Where the old cluster's Terraform state and Talos secrets go | **Open: the repo will hold both clusters, layout not decided yet** (options in the [appendix](#appendix-repository-layouts-for-two-clusters)). Until then, the interim below keeps the old cluster recoverable without choosing a layout: the restructure moves `archive/underworld/` to wherever staging ends up. If the layout is decided first, do the restructure before this migration and skip the interim. Interim: tag the last commit before the migration `underworld-final`, and `git mv` the two encrypted files to `archive/underworld/` (they are the only way to manage the old VMs and Talos nodes until the staging restructure). Top-level `infrastructure/` and `talos/` then describe the new cluster, with a fresh state and a fresh secrets bundle |
| D4 | DNS for the new cluster | **Confirmed: no promotion.** The Talos nodes resolve through `dns-2` (`10.0.21.30`), and `nyx` stays primary. ExternalDNS also points at `dns-2`, since the new cluster can't reach `nyx` (both sites use `10.0.0.0/16`, and Talos isn't on the tailnet). Lookups through a secondary always work, and **`dns-2` forwards ExternalDNS's updates to `nyx`: verified 2026-12-05 in [phase 1.3](#13-test-externaldns-through-dns-2)**, so [phase 4](#phase-4-dns-fallback-only) is skipped |
| D5 | Postgres archive folders | **Confirmed.** Each restored database reads `<db>` and archives to `<db>-prod-1` (the procedure in [Backups: Postgres](../docs/kubernetes/backups-postgres.md#replacing-a-lost-database)) |
| D6 | VM sizing | **Confirmed.** One VM per host, 4 cores and 12 GB each (the hosts have 6 cores and 16 GB), 50 + 256 GB disks. That leaves about 4 GB per host for Proxmox and `dns-2` on `megaera` |

Changing D1 means changing every address below.

## Phase 0: pre-flight checks

Days before the migration. Nothing here changes the running cluster.

### 0.1 Furies hosts

On each of `megaera`, `alecto`, `tisiphone` (over the tailnet):

```sh
pvecm status            # cluster name "furies", 3 nodes, quorate
pvesm status            # VM datastore (local-lvm? local-zfs?) and an iso-capable one (local)
ip -br addr show vmbr0  # bridge name and address (10.0.20.x/16)
getent passwd root | cut -d: -f7   # must be a POSIX shell (Terraform's SSH disk import)
```

Fill in [the tfvars](#21-terraform-infrastructure) with the real datastore and bridge names.

Then create the same `terraform@pve` user, role and API token on `furies` as on `underworld` ([Deploying the infrastructure](../docs/kubernetes/getting-started/deploying-the-infrastructure.md)). Keep the token for [2.1](#21-terraform-infrastructure).

### 0.2 Network from the second site

From a Furies host (it stands in for a Talos node on that LAN):

```sh
dig +short budget.lorenzolab.com @10.0.21.30            # dns-2 answers (→ 10.0.12.1 today)
dig +short github.com @10.0.21.30                       # recursion works
curl -sI https://factory.talos.dev | head -1            # Image Factory
curl -sI https://ghcr.io | head -1                      # images
curl -sI <SECRET_R2_ENDPOINT> | head -1                   # R2 (value from kubernetes/components/sops/secret.sops.yaml)
ping -c1 10.0.21.1; ping -c1 10.0.21.10; ping -c1 10.0.22.1   # must NOT answer: the addresses are free
```

Check the second site's router doesn't hand out or use `10.0.21.1`-`.19` or `10.0.22.0/24` (DHCP is `10.0.0.x` only, per the network map).

### 0.3 Backups are healthy

On the old cluster ([Backups: Postgres](../docs/kubernetes/backups-postgres.md#checking-that-backups-work), [Backups: volumes](../docs/kubernetes/backups-volsync.md#checking-that-backups-work)):

```sh
for c in auth/authentik-db observability/observability-db git/forgejo-db orbit/orbit-db; do
  ns=${c%/*} name=${c#*/}
  echo "== $c"
  kubectl get cluster "$name" -n "$ns" -o json \
    | jq -r '.status.conditions[] | select(.type=="ContinuousArchiving" or .type=="LastBackupSucceeded") | "\(.type)=\(.status)"'
done
kubectl get objectstore -A -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,WINDOW:.status.serverRecoveryWindow
kubectl get replicationsource -A -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,LAST:.status.lastSyncTime,RESULT:.status.latestMoverStatus.result
```

All `True`, every ReplicationSource `Successful` from last night. Also run the [restore test](../docs/kubernetes/backups-postgres.md#restore-test) for `authentik-db` once more: if it fails, stop here.

### 0.4 Offline prerequisites

- YubiKey with the GPG key `CFACE1C5…2805`, PIN known (bootstrap decrypts the Flux age key and the Talos/Terraform secrets with it).
- `devenv shell` works on the workstation (`devenv test`).
- Tailnet access to `10.0.20.0/24` and `10.0.21.0/24` via `megaera` (`ip route get 10.0.21.10` → `tailscale0`).
- Pause the **healthchecks.io** dead man's switch check, or it pages as soon as the old Alertmanager goes away.

## Phase 1: prepare the second site

Outside the repo. Can be done the day before; none of it affects the running cluster.

### 1.1 Tailscale

On `megaera` (`set --advertise-routes` replaces the whole list):

```sh
tailscale set --advertise-routes=10.0.20.0/24,10.0.21.0/24,10.0.22.0/24
```

`autoApprovers` covers `10.0.0.0/16` for `tag:exit`, so no approval click. In the tailnet policy, add `10.0.22.1/32` to the phones' `gateway-address` host (keep `10.0.12.1/32` until staging is decided, or replace it at cutover).

### 1.2 Technitium

On `dns-1` (`nyx`), `lorenzolab.com` → **Zone Options**:

- *Zone Transfer* ACL: add `10.0.21.0/24` (pod traffic leaves through the Talos node IPs).
- *Dynamic Updates* ACL: add `10.0.21.0/24`. Keep the `external-dns` | `*.lorenzolab.com` | `A,TXT` policy.

- If `dns-2` forwards updates to `nyx`, they arrive from `dns-2`'s tailnet IP: add `100.93.224.101` to the *Dynamic Updates* ACL too (it is already in *Zone Transfer*).

Check in `dns-2`'s UI that the zone options replicated (they travel with the catalog zone). **Except Dynamic Updates:** on the secondary it is `dns-2`'s own setting, *Deny* by default. Set it to *Use Specified ACL* with `10.0.21.0/24` (done 2026-12-05).

### 1.3 Test ExternalDNS through dns-2

This decides D4. From a Furies host (same LAN as the Talos nodes will be), with the TSIG secret from `kubernetes/apps/network/external-dns/app/secret.sops.yaml`:

```sh
KEY="hmac-sha256:external-dns:<secret>"

# 1. AXFR from the secondary: ExternalDNS's sync lists the zone this way
dig +tcp AXFR lorenzolab.com @10.0.21.30 -y "$KEY" | tail -3

# 2. A dynamic update sent to the secondary
nsupdate -y "$KEY" <<'EOF'
server 10.0.21.30
zone lorenzolab.com
update add migration-test.lorenzolab.com 300 A 10.0.22.250
send
EOF
dig +short migration-test.lorenzolab.com @10.0.1.30    # from the tailnet: did nyx apply it?
dig +short migration-test.lorenzolab.com @10.0.21.30   # and did it replicate back?

# 3. Clean up
nsupdate -y "$KEY" <<'EOF'
server 10.0.21.30
zone lorenzolab.com
update delete migration-test.lorenzolab.com A
send
EOF
```

(`dig` and `nsupdate` are in Debian's `bind9-dnsutils`; or run the same from a throwaway pod on the new cluster right after bootstrap.)

**Result (2026-12-05): both work** (run from a temporary `10.0.21.19/32` on `megaera`'s `vmbr0` with `dig -b` / nsupdate `local`, since the hosts' own `10.0.20.x` isn't in the ACL). 53 records by AXFR; the update reached `nyx` at once and replicated back within 10 s; the delete too.

- **Both work**: keep D4, nothing else to do. Record in `dns-externaldns.md` that updates through `dns-2` are forwarded.
- **AXFR works, the update is `REFUSED` or `NOTIMP`**: `dns-2` doesn't forward. Check `dns-2`'s Technitium for a per-zone setting that allows dynamic updates on the secondary zone, and test again. If there is none, use the fallback in [phase 4](#phase-4-dns-fallback-only).
- **AXFR fails**: the zone's *Zone Transfer* ACL on `dns-2` doesn't include the second site's LAN or the TSIG key; fix and retest.

## Phase 2: prepare the repository

Write and validate on the workstation; **do not commit to `main` until [phase 5](#phase-5-push-and-build)**. The old cluster syncs `main`: if these changes land while its Flux is running, it moves the Gateway to `10.0.22.1`, points ExternalDNS at `dns-2`, and restores databases into its own namespaces.

First: `git tag underworld-final && git push origin underworld-final`.

### 2.1 Terraform (`infrastructure/`)

- `git mv infrastructure/terraform.tfstate.sops.json archive/underworld/infrastructure/terraform.tfstate.sops.json`, and the same for `infrastructure/secrets.sops.yaml` (the underworld token). Both paths still match rule 2 of `.sops.yaml`. Terraform then starts from an empty state and never touches the old VMs.
- New `infrastructure/secrets.sops.yaml` with the Furies token: `sops infrastructure/secrets.sops.yaml`, key `proxmox_api_token`.
- `infrastructure/image.tf`: delete the `moved` block (it describes the old state).
- `infrastructure/variables.auto.tfvars`:

  ```hcl
  # Proxmox cluster "furies" at the second site. Any node serves the whole API.
  proxmox_hosts = {
    megaera   = "10.0.20.1"
    alecto    = "10.0.20.2"
    tisiphone = "10.0.20.3"
  }
  proxmox_endpoint = "https://10.0.20.1:8006/"
  vm_datastore     = "<from 0.1>"
  image_datastore  = "local"
  bridge           = "vmbr0"           # <from 0.1>

  talos_version      = "1.14.7"         # = talosVersion in talos/topf.yaml, so the nodes don't upgrade right after install
  talos_schematic_id = "88d1f7a5c4f1d3aba7df787c448c1d3d008ed29cfb34af53fa0df4336a56040b"

  gateway = "10.0.0.1"                  # the second site's router

  nodes = {
    "talos-1" = { proxmox_node = "megaera",   ip = "10.0.21.1/16", cores = 4, memory_mb = 12288, system_disk_gb = 50, longhorn_disk_gb = 256 }
    "talos-2" = { proxmox_node = "alecto",    ip = "10.0.21.2/16", cores = 4, memory_mb = 12288, system_disk_gb = 50, longhorn_disk_gb = 256 }
    "talos-3" = { proxmox_node = "tisiphone", ip = "10.0.21.3/16", cores = 4, memory_mb = 12288, system_disk_gb = 50, longhorn_disk_gb = 256 }
  }
  ```

- `just tf::init && just tf::plan`: 3 image downloads + 3 VMs to add, **nothing to change or destroy**. A plan run needs the token only, so it is safe before the cutover.

### 2.2 Talos (`talos/`)

- `git mv talos/secrets.sops.yaml archive/underworld/talos/secrets.sops.yaml`. `just talos::create` then generates a new bundle (new PKI, new etcd).
- Before anything overwrites them, copy the gitignored `kubeconfig` and `talos/talosconfig` out of the repo (e.g. `~/.kube/underworld`). They can be regenerated from the archived bundle, but keep them anyway.
- `talos/topf.yaml`: `clusterEndpoint: https://10.0.21.10:6443`; nodes `10.0.21.1`-`.3` with `proxmoxHost` `megaera`, `alecto`, `tisiphone`.
- `talos/control-plane/00-cluster.yaml`: `Layer2VIPConfig` `name: 10.0.21.10`. Check the link name is still `eth0` after install (`talosctl get links`).
- `talos/all/10-network.yaml`: `ResolverConfig` nameserver `10.0.21.30` (`dns-2`).
- `talos/mod.just`: `upgrade-k8s` uses `--nodes 10.0.21.1`.
- Render without applying: `cd talos && topf apply --dry-run` can't reach the nodes yet, so just check the patches parse (`yq` each file) and review the diff.

### 2.3 Kubernetes manifests

| File | Change |
| --- | --- |
| `kubernetes/apps/kube-system/cilium/app/networks.yaml` | Pool `10.0.22.1`-`10.0.22.254` |
| `kubernetes/apps/kube-system/cilium/app/helmrelease.yaml` | Comment: `10.0.22.0/24` |
| `kubernetes/apps/kube-system/gateway/app/gateway.yaml` | `addresses` `10.0.22.1` |
| `kubernetes/apps/kube-system/gateway/ks.yaml` | Comment: `10.0.22.1` |
| `kubernetes/apps/network/external-dns/app/helmrelease.yaml` | `--rfc2136-host=10.0.21.30`; comment `10.0.22.1`. Keep `txtOwnerId: home`, so the new ExternalDNS adopts and updates the existing records instead of refusing to touch them |
| `kubernetes/apps/observability/kube-prometheus-stack/app/helmrelease.yaml` | `controlPlaneNodes` `[10.0.21.1, 10.0.21.2, 10.0.21.3]` |
| The four CNPG `cluster.yaml` files | Restore from R2, archive to `-prod-1` ([2.4](#24-postgres-restore-from-r2)) |
| `kubernetes/apps/git/forgejo/ks.yaml`, `kubernetes/apps/orbit/orbit/ks.yaml`, `kubernetes/apps/actual/actual/ks.yaml` | `suspend: true` on the **app** Kustomizations (`forgejo`, `orbit`, `actual`; not the `-db` ones) ([2.5](#25-volumes-hold-the-apps-until-restored)) |
| `kubernetes/apps/auth/authentik/ks.yaml`, `kubernetes/apps/observability/kube-prometheus-stack/ks.yaml` | `suspend: true` on the `authentik` and `kube-prometheus-stack` (Grafana) Kustomizations, so the databases are compared before anything writes to them ([5.4](#54-check-the-data)) |

### 2.4 Postgres: restore from R2

Each `cluster.yaml` replaces `bootstrap.initdb` with `bootstrap.recovery`, adds `externalClusters`, and archives to a new folder. For `authentik-db`:

```yaml
  bootstrap:
    recovery:
      source: authentik-db-r2
      database: authentik
      owner: authentik
  externalClusters:
    - name: authentik-db-r2
      plugin:
        name: barman-cloud.cloudnative-pg.io
        parameters:
          barmanObjectName: authentik-r2
          serverName: authentik-db           # read: the old cluster's folder
  plugins:
    - name: barman-cloud.cloudnative-pg.io
      isWALArchiver: true
      parameters:
        barmanObjectName: authentik-r2
        serverName: authentik-db-prod-1      # write: a new folder
```

| Cluster | Namespace | `barmanObjectName` | database / owner | read `serverName` | archive `serverName` |
| --- | --- | --- | --- | --- | --- |
| `authentik-db` | `auth` | `authentik-r2` | `authentik` | `authentik-db` | `authentik-db-prod-1` |
| `observability-db` | `observability` | `observability-r2` | `grafana` | `observability-db` | `observability-db-prod-1` |
| `forgejo-db` | `git` | `forgejo-r2` | `forgejo` | `forgejo-db` | `forgejo-db-prod-1` |
| `orbit-db` | `orbit` | `orbit-r2` | `orbit` | `orbit-db` | `orbit-db-prod-1` |

Notes:

- `orbit-db`'s `initdb` locale settings (`builtin`, `C.UTF-8`) go away with `initdb`: the restored database keeps the locale it was created with.
- Keep the `imageName` (`18.7-minimal-trixie`): the restore must run the same Postgres major as the backup.
- No `recoveryTarget`: replay to the end of the archived WAL, which [phase 3](#phase-3-freeze-the-old-cluster) makes the last write.
- `ScheduledBackup`s have `immediate: true`, so each restored Cluster takes its first base backup into `<db>-prod-1` right away. Until then, the new folder has WAL but no base backup.
- `bootstrap.recovery` stays in Git afterwards: CNPG ignores `bootstrap` on an existing Cluster, and if the Cluster is lost again it restores instead of starting empty (pointed at `-prod-1`, archiving to `-prod-2`).

### 2.5 Volumes: hold the apps until restored

The apps with VolSync PVCs (`forgejo`, `orbit`, `actual`) **must not start on an empty volume**, for two reasons:

1. The app would run against its restored database with empty data (Forgejo with no repositories on disk, Actual creating a new empty server).
2. The new cluster's `ReplicationSource` would back the empty volume up into **the same restic repository** (`s3://<bucket>/<app>/volsync`). VolSync runs a new ReplicationSource's first sync without waiting for the schedule, and with `retain.daily: 7` restic keeps only the newest snapshot per day: the empty snapshot would make today's good one eligible for `forget`.

So their app Kustomizations start suspended (`spec.suspend: true`). The namespace-level Kustomization still creates the namespace and its `cluster-secrets`, `r2-backup` and `volsync-restic` Secrets, which the restore in [phase 6](#phase-6-restore-the-volumes) uses. Their `-db` Kustomizations are not suspended, so the databases restore in the meantime.

`authentik` and `kube-prometheus-stack` (which runs Grafana) start suspended too, for a different reason: both write to their database as soon as they start (authentik's worker records events and tasks, Grafana its locks and alert state), and the row counts in [5.4](#54-check-the-data) must be taken before that. Everything that depends on `authentik` (`longhorn-ui`, `flux-web`, `glance`) waits with them. None of it holds data.

### 2.6 Docs and inventory (same change, per CLAUDE.md)

- `kubernetes/apps/glance/glance/app/glance.yml` (Network page) and `docs/docs/kubernetes/intro.md` (network map, hardware): new rows `10.0.21.1`-`.3` (`talos-1`…`talos-3`), `10.0.21.10` (API VIP), `10.0.22.0/24` (LB pool), `10.0.22.1` (Gateway); Furies as the production site; underworld rows marked "old cluster, powered off, future staging"; the cluster now resolves through `dns-2`, and ExternalDNS writes through it (or `dns-2` is primary, if phase 4 ran); megaera's routes including `10.0.22.0/24`; the Talos VMs widget.
- `GLOSSARY.md`: **API VIP** `10.0.21.10`, **Gateway address** `10.0.22.1`, **Home DNS** (the second site's cluster uses `dns-2`; change the primary only if phase 4 ran), **Subnet router** (`megaera` for the cluster).
- `docs/docs/kubernetes/getting-started/deploying-the-infrastructure.md` (nodes, provider endpoint), `install-talos.md` (VIP), `remote-access-tailscale.md` (routes, phone grant), `dns-externaldns.md` (rfc2136 host, ACLs, primary), `observability/control-plane-metrics.md` (node IPs).
- `docs/docs/kubernetes/backups-postgres.md`: the R2 paths table (`-prod-1` folders) and a Results row; `backups-volsync.md`: the volumes table (it lists only `forgejo`; `orbit` and `actual` are missing) and a restore Results row.

### 2.7 Validate

```sh
flux build kustomization flux-system --path kubernetes/apps --dry-run >/dev/null   # or kustomize build per changed dir
rg -n '10\.0\.1[12]\.' --glob '!archive/**' --glob '!docs/plans/**'          # only intentional mentions of the old cluster left
yamllint -c .yamllint.yaml kubernetes talos
just tf::plan
```

## Phase 3: freeze the old cluster

From here on, apps are down. Note the time (**T0**).

Commands run with the **old** kubeconfig. Helper used below:

```sh
DBS="auth/authentik-db observability/observability-db git/forgejo-db orbit/orbit-db"
primary() { kubectl get cluster "$2" -n "$1" -o jsonpath='{.status.currentPrimary}'; }
psqlx() { kubectl exec -n "$1" "$(primary "$1" "$2")" -c postgres -- psql -U postgres "${@:3}"; }
mkdir -p ~/migration/baseline ~/migration/after
```

### 3.1 Stop Flux

Flux must not undo the scale-downs below, nor apply `main` after phase 5.

```sh
kubectl -n flux-system scale deploy flux-operator --replicas 0
kubectl -n flux-system scale deploy source-controller kustomize-controller helm-controller notification-controller --replicas 0
```

### 3.2 Stop the writers

```sh
kubectl -n auth   scale deploy --all --replicas 0          # authentik server + worker (CNPG pods aren't Deployments)
kubectl -n git    scale deploy --all --replicas 0          # forgejo
kubectl -n orbit  scale deploy --all --replicas 0
kubectl -n actual scale deploy --all --replicas 0
kubectl -n observability get deploy -o name | grep grafana | xargs kubectl -n observability scale --replicas 0
kubectl -n network scale deploy external-dns --replicas 0   # so it never writes again, even if the VMs come back up
```

### 3.3 Baseline: exact row counts

Every table of every database, so the comparison doesn't depend on knowing each app's schema:

```sh
COUNTS="select table_schema||'.'||table_name, (xpath('/row/c/text()', query_to_xml(format('select count(*) as c from %I.%I', table_schema, table_name), false, true, '')))[1]::text::bigint from information_schema.tables where table_schema not in ('pg_catalog','information_schema') and table_type='BASE TABLE' order by 1;"
for c in $DBS; do
  ns=${c%/*} name=${c#*/}
  db=$(kubectl get cluster "$name" -n "$ns" -o jsonpath='{.spec.bootstrap.initdb.database}')
  psqlx "$ns" "$name" -d "$db" -At -F ' ' -c "$COUNTS" > ~/migration/baseline/"$name".counts
done
wc -l ~/migration/baseline/*.counts
```

### 3.4 Baseline: file lists of the PVCs

The app images may have no shell (Orbit runs as 65532, likely distroless), so read the volumes from a throwaway pod. The apps are scaled down, so the RWO volumes are free:

```sh
pvc_list() {  # namespace pvc
  kubectl -n "$1" run "ls-$2" --rm -i --restart=Never --image=busybox:1.37 --overrides='{
    "spec":{"securityContext":{"runAsUser":0},
      "volumes":[{"name":"d","persistentVolumeClaim":{"claimName":"'"$2"'","readOnly":true}}],
      "containers":[{"name":"ls","image":"busybox:1.37","command":["sh","-c","cd /d && find . -type f -exec stat -c \"%n %s %Y\" {} + | sort"],
        "volumeMounts":[{"name":"d","mountPath":"/d","readOnly":true}]}]}}'
}
pvc_list git forgejo > ~/migration/baseline/forgejo.files
pvc_list orbit orbit > ~/migration/baseline/orbit.files
pvc_list actual actual > ~/migration/baseline/actual.files
```

(Drop the `%Y` mtime from the comparison if restic doesn't preserve it on restore; it should.)

### 3.5 Final WAL and base backups

Force the last WAL segment out and wait until it's archived:

```sh
for c in $DBS; do
  ns=${c%/*} name=${c#*/}
  wal=$(psqlx "$ns" "$name" -At -c 'checkpoint' -c 'select pg_walfile_name(pg_switch_wal())' | tail -1)
  echo "$c switched $wal"
  until [ "$(psqlx "$ns" "$name" -At -c 'select last_archived_wal from pg_stat_archiver')" \> "$wal" ] \
     || [ "$(psqlx "$ns" "$name" -At -c 'select last_archived_wal from pg_stat_archiver')" = "$wal" ]; do sleep 5; done
  echo "$c archived"
done
```

Then one manual base backup per database, so the restore replays almost no WAL (it also shows how long a base-backup restore takes):

```sh
for c in $DBS; do
  ns=${c%/*} name=${c#*/}
  kubectl apply -f - <<EOF
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata: {name: $name-final-underworld, namespace: $ns}
spec:
  cluster: {name: $name}
  method: plugin
  pluginConfiguration: {name: barman-cloud.cloudnative-pg.io}
EOF
done
kubectl get backups.postgresql.cnpg.io -A -w     # all four "completed"
```

### 3.6 Final volume backups

With the apps stopped, the clone is a consistent copy:

```sh
for r in git/forgejo orbit/orbit actual/actual; do
  kubectl -n ${r%/*} patch replicationsource ${r#*/} --type merge -p '{"spec":{"trigger":{"manual":"final-underworld"}}}'
done
kubectl get replicationsource -A -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,LAST:.status.lastManualSync,RESULT:.status.latestMoverStatus.result -w
```

Wait for `lastManualSync: final-underworld` and `Successful` on all three. Save each mover log (`.status.latestMoverStatus.logs`): restic's summary has the snapshot ID.

### 3.7 Make the old cluster harmless

If the old VMs ever boot again (rollback, a Proxmox host reboot, the future staging work), they must not write to R2 or DNS:

```sh
kubectl delete scheduledbackups.postgresql.cnpg.io -A --all
kubectl delete replicationsource -A --all
for c in $DBS; do kubectl annotate cluster -n ${c%/*} ${c#*/} cnpg.io/hibernation=on; done   # stops Postgres, keeps the PVCs
for ns in auth observability git orbit actual; do kubectl -n $ns delete secret r2-backup; done
```

Then power off. On each underworld host, stop the VMs from starting with the host (Terraform no longer manages them), then shut down cleanly:

```sh
qm set <vmid> --onboot 0        # for talos-1, talos-2 on hecate; talos-3 on persephone
talosctl -n 10.0.11.1,10.0.11.2,10.0.11.3 shutdown
```

Note the time (**T1**: old cluster gone).

## Phase 4: DNS (fallback only)

Skip this phase if [1.3](#13-test-externaldns-through-dns-2) passed: `nyx` stays primary and ExternalDNS writes through `dns-2`.

If `dns-2` can't forward updates, promote it here, after the old cluster is down and before the new ExternalDNS starts. In `dns-2`'s Technitium UI: **Cluster → Promote To Primary**. Then check:

```sh
dig +short SOA lorenzolab.com @10.0.21.30              # dns-2 serves the zone
dig +short budget.lorenzolab.com @10.0.21.30           # still 10.0.12.1 until the new ExternalDNS runs
```

- Re-check the zone's *Zone Transfer* and *Dynamic Updates* ACLs and the TSIG key `external-dns` on `dns-2` (they should have replicated in phase 1.2).
- What happens to `nyx` after the promotion (does it rejoin as a secondary, or need to be re-added?) isn't documented in this repo: read Technitium's clustering notes before doing it, and record the answer in `dns-externaldns.md`. Home clients keep using `10.0.1.30` first, so `nyx` must keep receiving the zone.

## Phase 5: push and build

1. Commit the phase 2 changes to `main` and push. `git add -A`: the new `infrastructure/secrets.sops.yaml` is untracked.
2. Build:

   ```sh
   just tf::apply          # T2: 3 image downloads, 3 VMs, booted into maintenance mode
   just talos::create      # new secrets bundle (YubiKey), apply config, bootstrap etcd, write talosconfig + kubeconfig
   git add talos/secrets.sops.yaml && git commit   # the new bundle; check it's encrypted (the recipe refuses otherwise)
   just bootstrap::apps    # Flux secrets, Gateway API CRDs, Cilium, Flux Operator, FluxInstance
   ```

   (`just full` runs the three in a row.) Commit the new `infrastructure/terraform.tfstate.sops.json` too.

3. Watch Flux bring the tree up, in the [build order](../docs/kubernetes/adding-apps.md#build-order):

   ```sh
   kubectl get nodes -o wide                 # T3: three Ready nodes, zones megaera/alecto/tisiphone
   flux get kustomizations -A --watch        # all Ready except authentik, kube-prometheus-stack, forgejo, orbit, actual (Suspended)
                                             # and longhorn-ui, flux-web, glance (waiting on authentik)
   kubectl get cluster -A -w                 # the four CNPG Clusters: "Cluster in healthy state"
   ```

   Note **T4** (everything Ready) and the time each database took to recover (`kubectl get cluster -A` age vs. `.status.conditions`).

If a database recovery fails, the operator log and the `*-full-recovery` job's log say why: `kubectl -n cnpg-system logs deploy/cloudnative-pg`, `kubectl -n auth logs job/authentik-db-1-full-recovery`.

### 5.4 Check the data

No app has touched the databases yet: `authentik` and `kube-prometheus-stack` are suspended ([2.5](#25-volumes-hold-the-apps-until-restored)), and so are Forgejo and Orbit. With the **new** kubeconfig, and `DBS`, `primary`, `psqlx` and `COUNTS` from phase 3:

```sh
for c in $DBS; do
  ns=${c%/*} name=${c#*/}
  db=$(kubectl get cluster "$name" -n "$ns" -o jsonpath='{.spec.bootstrap.recovery.database}')
  psqlx "$ns" "$name" -d "$db" -At -F ' ' -c "$COUNTS" > ~/migration/after/"$name".counts
  diff ~/migration/baseline/"$name".counts ~/migration/after/"$name".counts && echo "$name identical"
done
```

Expected: identical. Any difference is a lost write (RPO > 0) and needs explaining before going on.

## Phase 6: restore the volumes

For each of `git/forgejo` (uid 1000), `orbit/orbit` (uid 65532), `actual/actual` (uid 1001). The app Kustomization is suspended, so the PVC and the `<app>-volsync` Secret don't exist yet: create both by hand from what the namespace already has.

```sh
restore() {  # namespace app uid app-dir
  ns=$1 app=$2 uid=$3 dir=$4
  s() { kubectl -n "$ns" get secret "$1" -o jsonpath="{.data.$2}" | base64 -d; }

  # The PVC, exactly as in Git, so Flux adopts it later (storage class, size and access mode are immutable)
  kubectl -n "$ns" apply -f "$dir/pvc.yaml"

  # The same Secret the volsync component renders
  kubectl -n "$ns" create secret generic "$app-volsync" \
    --from-literal=RESTIC_REPOSITORY="s3:$(s cluster-secrets SECRET_R2_ENDPOINT)/$(s cluster-secrets SECRET_R2_BUCKET)/$app/volsync" \
    --from-literal=RESTIC_PASSWORD="$(s volsync-restic VOLSYNC_RESTIC_PASSWORD)" \
    --from-literal=AWS_ACCESS_KEY_ID="$(s r2-backup AWS_ACCESS_KEY_ID)" \
    --from-literal=AWS_SECRET_ACCESS_KEY="$(s r2-backup AWS_SECRET_ACCESS_KEY)"

  kubectl apply -f - <<EOF
apiVersion: volsync.backube/v1alpha1
kind: ReplicationDestination
metadata: {name: $app-restore, namespace: $ns}
spec:
  trigger: {manual: restore-1}
  restic:
    repository: $app-volsync
    destinationPVC: $app
    copyMethod: Direct
    moverSecurityContext: {runAsUser: $uid, runAsGroup: $uid, fsGroup: $uid}
EOF
}
restore git    forgejo 1000  kubernetes/apps/git/forgejo/app
restore orbit  orbit   65532 kubernetes/apps/orbit/orbit/app
restore actual actual  1001  kubernetes/apps/actual/actual/app
kubectl get replicationdestination -A -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,LAST:.status.lastManualSync,RESULT:.status.latestMoverStatus.result -w
```


Check each mover log restored the snapshot ID saved in 3.6, then compare the files **before** the apps start:

```sh
pvc_list git forgejo > ~/migration/after/forgejo.files   # pvc_list from 3.4
pvc_list orbit orbit > ~/migration/after/orbit.files
pvc_list actual actual > ~/migration/after/actual.files
for a in forgejo orbit actual; do diff ~/migration/baseline/$a.files ~/migration/after/$a.files && echo "$a identical"; done
```

Then clean up and release the apps:

```sh
kubectl delete replicationdestination -A --all
```

Commit "unsuspend authentik, kube-prometheus-stack, forgejo, orbit, actual" (drop the five `suspend: true`), push, `just bootstrap::reconcile`. Flux adopts the PVC and the `<app>-volsync` Secret (same names and values), starts the apps, and creates the ReplicationSources, whose first sync now backs up the restored data. Note **T5**.

## Phase 7: verify

With the **new** kubeconfig.

### 7.1 Data

Done in [5.4](#54-check-the-data), before any app started.

### 7.2 Platform

- `kubectl get nodes`: 3 Ready, one per zone. `kubectl -n longhorn-system get nodes.longhorn.io`: 3 schedulable, disks at `/var/mnt/longhorn`.
- `cilium status`, `kubectl get gateway -n kube-system main`: Programmed, address `10.0.22.1`.
- `kubectl get certificate -A`: the wildcard Ready (new Let's Encrypt cert).
- `kubectl -n network logs deploy/external-dns --tail=20`: updates (through `dns-2`) then "All records are already up to date". `dig +short budget.lorenzolab.com @10.0.21.30` → `10.0.22.1`, and the same answer from `10.0.1.30` and over split DNS on the tailnet.
- Prometheus targets: control-plane (`kube-controller-manager`, `kube-scheduler`, `kube-etcd`) up on `10.0.21.x`.
- Alertmanager: only expected alerts. Unpause the healthchecks.io check and see it go green (`Watchdog` pings again).

### 7.3 Apps (from a workstation on the tailnet and from a phone)

| App | Check |
| --- | --- |
| authentik | Log in with the passkey at `auth.lorenzolab.com`; existing users, applications and providers present |
| Grafana | OIDC login; dashboards and the data sources there; history starts at T4 (expected) |
| Flux web | OIDC login at `flux.lorenzolab.com` |
| Forgejo | Web login (OIDC); browse a repo; `git clone` and `git push` over SSH (port 22 on the Gateway) and HTTPS; an issue and an attachment open |
| Orbit | `board.lorenzolab.com` loads, tasks present, an attachment downloads; the `orbit` MCP answers (`/mcp` to reconnect if needed) |
| Actual | Budget opens in the browser; `devenv shell -- actual accounts list` |
| Glance, Longhorn UI, Prometheus, Alertmanager | Load through forward auth |

### 7.4 Backups on the new cluster

```sh
kubectl get cluster -A -o json | jq -r '.items[] | "\(.metadata.namespace)/\(.metadata.name) " + ([.status.conditions[] | select(.type=="ContinuousArchiving" or .type=="LastBackupSucceeded") | "\(.type)=\(.status)"] | join(" "))'
kubectl get backups.postgresql.cnpg.io -A      # one "immediate" backup per Cluster, completed
kubectl get replicationsource -A -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,LAST:.status.lastSyncTime,RESULT:.status.latestMoverStatus.result
```

In R2, the `<db>-prod-1/` folders now hold WAL and a base backup. Run the [restore test](../docs/kubernetes/backups-postgres.md#restore-test) against `authentik-db` with `serverName: authentik-db-prod-1`: the new archive is only trusted once restored from.

Note **T6**. RTO = T6 - T1.

## Results

Run on 2026-12-05. Times are CET (UTC+1).

| | Time | |
| --- | --- | --- |
| T0 | 15:27 | Freeze: Flux and the apps stopped |
| T1 | 15:36 | Old cluster off (final WAL, base backups and restic snapshots done) |
| T2 | 15:46 | Terraform: 3 VMs created |
| T3 | 16:29 | 3 nodes Ready (about 40 minutes lost to the two problems below) |
| T4 | 16:36 | Everything Ready except the held apps; the 4 databases recovered by 16:33 |
| T5 | 16:58 | Apps released, all Kustomizations Ready |
| T6 | 17:01 | Verification done, restore test from `authentik-db-prod-1` passed |

- **Downtime** (apps unavailable): T0 to T5, about 1 h 30 min. **RTO** (T6 - T1): about 1 h 25 min.
- **RPO: zero.** The row counts of every table of the four databases (230, 92, 131 and 191 tables) matched the baseline from 3.3, and the three volumes' file lists (path, size, mtime) matched 3.4.
- **Databases:** each CNPG recovery took about 2 minutes (base backups from 3.5, so almost no WAL to replay). **Volumes:** restic restores took 18 s (Forgejo, 231 MiB), 7 s (Orbit, empty) and 7 s (Actual).
- **New archive proven:** the restore test from `serverName: authentik-db-prod-1` passed in 114 s; the first base backups and VolSync syncs on the new cluster succeeded.
- **The new Let's Encrypt wildcard certificate** was issued within minutes; ExternalDNS rewrote every record to `10.0.22.1` through `dns-2`.

What went wrong:

1. **`dns-2` couldn't resolve anything outside its own zones.** Its forwarders are Quad9 over DNS-over-QUIC, a setting replicated from `dns-1`, but the container lacked `libmsquic`, so every forwarded query failed without sending a packet. The nodes have only `dns-2` as resolver, so kubelet and etcd couldn't pull their images. Phase 0.2 and 1.3 had only tested the zone, not recursion. Fixed by installing `libmsquic` on `dns-2` ([DNS: ExternalDNS](../docs/kubernetes/dns-externaldns.md#replica-at-the-second-site)).
2. **Talos doesn't retry a failed image pull.** `etcd` and `kubelet` stayed `Failed` after DNS was fixed; rebooting the three (still empty) nodes started them. etcd then waited for a bootstrap again, because the one from `talos::create` ran before etcd had ever started: `talosctl -n 10.0.21.1 bootstrap`.
3. **`kubectl run --rm -i` can print a volume's file list twice** when it can't attach in time and falls back to streaming the logs (Actual's list in 3.4). Compare with `sort -u` on both sides.

## Rollback

Possible until the new cluster has taken writes that matter (in practice: until the end of phase 7).

1. `just tf::destroy` the new VMs (or power them off). Their `-prod-1` R2 folders don't interfere with anything.
2. Revert the migration commits on `main` (the `underworld-final` tag is the reference), and `git mv` the archived Terraform state and Talos secrets back.
3. Technitium: only if phase 4 ran, promote `nyx` back to primary.
4. Power on the underworld VMs (`qm set <vmid> --onboot 1`, start). Scale `flux-operator` back to 1: it restores the controllers, Flux re-applies `main` (r2-backup Secrets, ScheduledBackups, ReplicationSources, replica counts). Remove the hibernation annotation from the four Clusters (`kubectl annotate cluster … cnpg.io/hibernation-`); Flux doesn't own it.
5. The old Clusters archive into their original folders again; the timeline continues from where it stopped, since nothing else wrote there.

## Afterwards

- **Done:** ~~**Record the results**~~ ([Results](#results)): T0-T6, RTO, RPO, restore times per database and volume, anything that went wrong. Add rows to the Results tables in `backups-postgres.md` and `backups-volsync.md`, and mark "Replacing a lost database" as tested.
- **Done:** ~~**ADR**~~ ([ADR 0008](../adr/0008-production-at-the-second-site.md)): production moved to the second site, and why (more hosts, three failure domains), and how DNS works for it (resolving and updates through `dns-2`).
- **Done:** ~~**Revisit single-host assumptions**~~ (CNPG `instances: 2` with PDBs, Longhorn 3 replicas) now that each node has its own host: `instances: 1` and `enablePDB: false` on the CNPG Clusters (comments say "while all VMs share one host"), Longhorn `defaultReplicaCount: 2`, and the hardware-redundancy text in `deploying-the-infrastructure.md`.
- **Tailscale**: hecate's routes `10.0.11.0/24` and `10.0.12.0/24` now only reach a powered-off cluster; leave them for staging or drop them. Consider a second subnet router at the second site for failover.
- **R2**: the old `<db>/` folders stay until the `-prod-1` recovery windows cover 30 days, then delete them by hand.
- **Staging**: decide the two-cluster layout (D3), restructure the repo, and bring the underworld cluster back on `*.staging.lorenzolab.com` from `archive/underworld/`. It must get its own R2 paths (or bucket), its own ExternalDNS `txtOwnerId`, and must never sync production's `kubernetes/apps` as is.


## Appendix: repository layouts for two clusters

Sketches for D3. None is decided; each needs its own plan (and probably an ADR) before it's built.

### What differs between the clusters

Everything else (charts, versions, app manifests, SOPS rules, components) is the same. These are the values a layout has to make per-cluster, from what this migration had to change:

| Area | Per-cluster values |
| --- | --- |
| Terraform | Proxmox hosts and endpoint, datastore, bridge, API token, node table, **state** |
| Talos | **Secrets bundle**, `clusterEndpoint` and VIP, nodes and `proxmoxHost`, `ResolverConfig` nameserver |
| Bootstrap / devenv | `KUBECONFIG` and `TALOSCONFIG` paths (today single files at fixed paths) |
| Flux | Sync path (and maybe ref) in the `FluxInstance` |
| Kubernetes | `SECRET_DOMAIN` (`lorenzolab.com` / `staging.lorenzolab.com`), LB pool, Gateway address, kube-prometheus-stack control-plane endpoints, ExternalDNS server, zone, `txtOwnerId` and domain filter, R2 bucket (or prefix), Alertmanager receivers and the dead man's switch check |

Two of these are traps, whatever the layout:

- **ExternalDNS zone.** Today `--rfc2136-zone` and `domainFilters` both use `${SECRET_DOMAIN}`. For staging, `staging.lorenzolab.com` isn't a zone, so the zone (`lorenzolab.com`) and the filter (`staging.lorenzolab.com`) need separate values, and `txtOwnerId` must differ (`home` / `staging`), or the two clusters delete each other's records.
- **R2.** Two clusters writing the same `s3://<bucket>/<app>/…` paths corrupt each other's backups (see [2.5](#25-volumes-hold-the-apps-until-restored)). A **separate bucket per cluster** needs no manifest change (`SECRET_R2_BUCKET` differs) and lets the staging R2 token be scoped so it can't touch production's backups.

### Layout A: one tree, per-cluster variables

All manifests stay shared; each cluster gets a small directory with its entry point and its values, and every difference goes through Flux's `postBuild.substituteFrom`, which the repo already uses for `cluster-secrets`.

```
kubernetes/
  apps/                          # unchanged, shared by both clusters
  components/
  clusters/
    prod/
      kustomization.yaml         # resources: [../../apps]
      cluster-settings.yaml      # ConfigMap: CLUSTER_GATEWAY_IP, CLUSTER_LB_START/STOP, CLUSTER_CP_NODES, CLUSTER_DNS_SERVER, CLUSTER_DNS_ZONE, CLUSTER_DNS_OWNER
      cluster-secrets.sops.yaml  # SECRET_DOMAIN, SECRET_R2_BUCKET, …
    staging/
      …
talos/
  patches/                       # shared: all/, control-plane/ (VIP and resolver become templates)
  prod/topf.yaml   prod/secrets.sops.yaml
  staging/topf.yaml   staging/secrets.sops.yaml
infrastructure/
  modules/talos-vms/             # today's vms.tf, image.tf, variables.tf, outputs.tf
  prod/      main.tf  variables.auto.tfvars  secrets.sops.yaml  terraform.tfstate.sops.json
  staging/   …
```

- `just` recipes take the cluster: `just tf::apply prod`, `just talos::create staging`; kubeconfigs become `kubeconfig.prod` / `kubeconfig.staging`, and devenv's `KUBECONFIG` points at one (or a `just use <cluster>` switch).
- The `components/sops` component, which copies `cluster-secrets` into each namespace, would read the per-cluster file instead (it can't today: a component path is fixed). Simplest: each cluster's Flux root Kustomization creates `cluster-secrets` and `cluster-settings` in `flux-system`, and the namespace copies come from the same per-cluster file via a kustomize `replacements`/patch, or the apps read them from `flux-system` (`substituteFrom` only reads the Kustomization's own namespace, so this needs checking).
- **Pros:** the smallest change from today; the two clusters can't drift, which is the point of a staging cluster; app manifests don't change.
- **Cons:** an app that should run on only one cluster needs a per-cluster list (e.g. `clusters/staging/kustomization.yaml` listing namespaces instead of `../../apps`); every per-cluster value becomes a variable, so manifests get less readable; topf's support for patches outside the `topf.yaml` directory needs checking (otherwise symlinks, or templates on `.Node.Data`).

### Layout B: base and overlays

The pattern of Flux's [flux2-kustomize-helm-example](https://github.com/fluxcd/flux2-kustomize-helm-example): shared manifests in `base`, and each cluster an overlay that patches them.

```
kubernetes/
  base/<namespace>/<app>/…       # today's apps
  clusters/
    prod/<namespace>/kustomization.yaml      # resources: [../../../base/<namespace>], patches: […]
    staging/<namespace>/kustomization.yaml
```

Talos and Terraform as in layout A.

- **Pros:** differences are explicit patches next to the cluster, not variables; apps can be added to one cluster only; reviewing "what is different in staging" is reading one directory.
- **Cons:** the biggest restructure: every Flux `ks.yaml` holds a `path: ./kubernetes/apps/…`, so each app's Flux Kustomization needs a per-cluster path (patched in each overlay, or duplicated), and this departs from the cluster-template layout the docs follow; patches against HelmRelease values are verbose and break silently when a chart's values move.

### Layout C: one repository per cluster

Staging gets its own repository (or a long-lived branch with its own tree), copied from this one.

- **Pros:** no restructure at all; total isolation.
- **Cons:** the clusters drift from the first commit; every change is made twice, or ported by hand; Renovate runs twice. Staging stops testing what production runs.

### How changes reach each cluster

Separate from the layout: which Git ref each cluster's `FluxInstance` syncs.

- **Both follow `main`.** As today. Staging is a second copy (restore tests, experiments with manual changes), not a gate.
- **Staging follows `main`, production a `production` branch** (or tags) that is fast-forwarded once staging looks good. Renovate's updates reach staging first. Changes the current "commit to `main`, reconcile" workflow.

### Recommendation

**Layout A, both clusters on `main` at first**, done after this migration:

- It keeps the repo close to cluster-template and the existing docs, and the per-cluster value table above is short.
- Doing it after the migration means the restructure never touches a running production cluster's Flux path while it is also moving sites: the old cluster stays frozen, and only comes back up once its `clusters/staging/` values (domain, bucket, DNS owner, addresses) exist.
- Moving to a staging-first ref later only changes the production `FluxInstance`'s `sync.ref`.

Questions to settle before building it: one SOPS age key for both clusters or one each; staging's R2 bucket and token; whether staging gets authentik of its own (it would, with this layout) and its own OIDC client secrets; whether staging alerts go anywhere.
