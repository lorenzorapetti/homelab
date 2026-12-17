---
sidebar_position: 5.98
sidebar_label: Headlamp
---

# Headlamp

[Headlamp](https://headlamp.dev/) is a Kubernetes web UI, at `https://headlamp.<domain>`. It is here for three plugins:

- **CloudNativePG** ([cnpg-headlamp-plugin](https://github.com/cloudnative-pg/cnpg-headlamp-plugin)): Clusters with their instances, primary and standbys, backups and ScheduledBackups, ObjectStores, and actions such as switchover, fencing, hibernation and an on-demand backup. CNPG has no UI of its own.
- **Flux** ([headlamp_flux](https://artifacthub.io/packages/headlamp/headlamp-plugins/headlamp_flux)): Flux objects with their state, and reconcile, suspend and resume. The [Flux Web UI](/kubernetes/flux/web-ui) does the same. The plugin also marks resources that Flux manages and hides Edit, Scale and Delete on them.
- **cert-manager** ([headlamp_cert-manager](https://artifacthub.io/packages/headlamp/headlamp-plugins/headlamp_cert-manager)): Certificates, CertificateRequests, Orders, Challenges and the issuers, following a certificate through its lifecycle, with the Cloudflare DNS01 solver's settings. Read-only here: Headlamp's roles don't include `cert-manager-edit`.

Grafana's **CloudNativePG** dashboard (folder **Databases**) is still where the metrics are. Glance has Headlamp under **Cluster**.

## As built

Chart `0.46.0` (Headlamp `v0.46.0`) from the `HelmRepository` `https://kubernetes-sigs.github.io/headlamp/`, because Headlamp publishes no OCI chart. Everything is in `kubernetes/apps/headlamp/headlamp/`, namespace `headlamp`:

| What | File |
| --- | --- |
| HelmRelease and its values | `app/helmrelease.yaml` |
| What Headlamp may do: ClusterRoleBindings `headlamp-flux-web-admin`, `headlamp-cloudnative-pg-edit` | `app/clusterrolebinding.yaml` |
| `CiliumNetworkPolicy` `headlamp-from-gateway` | `app/ciliumnetworkpolicy.yaml` |
| `HTTPRoute` `headlamp`, with the `ExternalAuth` filter | `app/httproute.yaml` |
| Provider and application `Headlamp` | `kubernetes/apps/auth/authentik/app/blueprints/forward-auth.yaml` |

**Plugins.** The chart's plugin manager is a `node` sidecar. At every pod start it runs `@headlamp-k8s/pluginctl`, which downloads the plugins listed in `pluginsManager.configContent` from Artifact Hub into a shared `emptyDir`. Headlamp watches that folder (`config.watchPlugins`). Versions are pinned there: CNPG `0.1.9`, Flux `0.8.0`, cert-manager `0.1.1`, pluginctl `0.2.0` (the first release that reads a plugin's `version`). Pod start therefore needs Artifact Hub, npm and GitHub. If a plugin's sidebar entry is missing, check `kubectl -n headlamp logs deploy/headlamp -c headlamp-plugin`.

## Login and permissions

The Kubernetes API server doesn't trust authentik as an OIDC issuer. Headlamp can't hand a user's own token on to it, and unlike the Flux Web UI it can't impersonate. So:

1. **authentik decides who gets in.** The route has the same `ExternalAuth` filter as the Longhorn UI, `authentik Admins` only ([Authentik forward auth](/kubernetes/observability/intro#authentik-forward-auth)). The outpost puts the user in `x-authentik-username` and `x-authentik-email`, overwriting anything the client sent.
2. **Headlamp trusts those headers and skips its token login** (`-proxy-auth`, with the header names set in `config.extraArgs`) ([Identity-Aware Proxy](https://headlamp.dev/docs/latest/installation/in-cluster/identity-aware-proxy)).
3. **Every user acts as ServiceAccount `headlamp`** (`config.unsafeUseServiceAccountToken`). It is bound to:
   - `flux-web-admin` (from the flux-operator chart, the same role the Flux Web UI gives admins): read everything, Secrets included, plus reconcile, suspend and resume on Flux objects, restart of Deployments, StatefulSets and DaemonSets, and deleting pods;
   - `cloudnative-pg-edit` (from the cloudnative-pg chart): create, change and delete CNPG resources, including `clusters/status` for a switchover.

The chart's own ClusterRoleBinding (cluster-admin by default) is off. Anything beyond those roles fails with `Forbidden` in the UI. That covers editing or deleting other resources, `exec` into a pod (the CNPG plugin's `psql` terminal), port-forwarding, and changing a Barman `ObjectStore`. To allow one of these, bind one more role in `app/clusterrolebinding.yaml`.

## Network

With one shared identity, whoever reaches Headlamp's port has its rights. The `CiliumNetworkPolicy` `headlamp-from-gateway` therefore admits only Cilium's Gateway, with its reserved `ingress` identity, and the node itself (`host`, for the kubelet's probes), on port `4466`. Requests from other pods are dropped, so authentik's check can't be skipped from inside the cluster.

## Checks

```sh
flux get kustomizations -n headlamp                        # headlamp Ready
kubectl -n headlamp get httproute headlamp                 # Accepted, ResolvedRefs
kubectl -n headlamp logs deploy/headlamp -c headlamp-plugin   # all plugins installed
kubectl auth can-i patch clusters.postgresql.cnpg.io/status \
  --as system:serviceaccount:headlamp:headlamp -A          # yes
kubectl auth can-i create pods/exec \
  --as system:serviceaccount:headlamp:headlamp -A          # no
```

Then open `https://headlamp.<domain>`: authentik's login, then Headlamp with no token prompt, and **CloudNativePG**, **Flux** and **cert-manager** in the sidebar.
