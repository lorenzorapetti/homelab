---
sidebar_position: 4
sidebar_label: Web UI
---

# Flux Web UI

The Flux Operator ships a web UI, served by the operator itself on port `9080` of Service `flux-operator`. It is at `https://flux.<domain>`. It lists every Flux object with its state, source and history, and lets you reconcile, suspend and resume them. Grafana's **Flux** dashboard ([Monitoring Flux](/kubernetes/flux/monitoring)) is still where the metrics and alert history are. Each one links to the other: the dashboard's **Flux Web UI** link opens the UI, and Glance has it under **Cluster**.

Documentation: [fluxoperator.dev/docs/web-ui](https://fluxoperator.dev/docs/web-ui/web-config-api/).

## Where it's defined

| What | Where |
| --- | --- |
| The UI (on by default, `web.enabled`) and the `flux-web-user` / `flux-web-admin` ClusterRoles (`web.rbac.createRoles`) | The flux-operator chart, `flux-operator/app/helmrelease.yaml` |
| The UI's config, `web.config`: base URL, OIDC login, impersonation | SOPS Secret `flux-web-values` (`flux-operator/app/flux-web-values.sops.yaml`), merged in through the HelmRelease's `valuesFrom` |
| `HTTPRoute` `flux-web`, ClusterRoleBinding `flux-web-admins`, `CiliumNetworkPolicy` `flux-web-from-gateway` | Kustomization `flux-web`, `kubernetes/apps/flux-system/flux-web/` |
| OIDC provider and application `Flux` | `kubernetes/apps/auth/authentik/app/blueprints/flux.yaml` |

**Why `web.config` is in a Secret.** It holds the client secret and the domain, and the `flux-operator` Kustomization has no `${SECRET_DOMAIN}` substitution. bootstrap/helmfile reads only `spec.values`, so on a fresh cluster the first install has the chart default: a read-only UI with no login. Nothing routes to it until Flux has taken over the release and `flux-web` adds the route. The Secret has the label `reconcile.fluxcd.io/watch: Enabled`, so helm-controller upgrades the release when it changes. The chart puts a checksum of the config on the pod, so the operator restarts with it.

**Why the route isn't the chart's `web.httpRoute`.** It needs `${SECRET_DOMAIN}`, and every object the `flux-operator` Kustomization applies is never pruned ([Flux must never uninstall itself](/kubernetes/flux/intro#flux-must-never-uninstall-itself)). The `flux-web` Kustomization prunes normally.

## Login and permissions

The UI logs in against authentik with its own OIDC support (`authentication.type: OAuth2`, callback `https://flux.<domain>/oauth2/callback`), so the route has no `ExternalAuth` filter. Only `authentik Admins` can log in, because of the application's policy binding.

The operator runs as cluster-admin, but the UI doesn't act with those rights. It **impersonates** the logged-in user: their email as the username, and their authentik groups (the `groups` claim, from the `profile` scope) as groups. Kubernetes RBAC then decides what they see and can do. ClusterRoleBinding `flux-web-admins` gives group `authentik Admins` the chart's `flux-web-admin` role: read access to everything, plus reconcile, suspend and resume on Flux objects, restart of Deployments, StatefulSets and DaemonSets, and deleting pods. Anyone without a binding would see an empty UI.

To let someone in read-only later: add a policy binding for their group to the authentik application and bind that group to `flux-web-user`.

### The client secret

One random value in two SOPS Secrets, like [Grafana's](/kubernetes/observability/grafana-login#the-client-secret):

| Namespace | Secret | Key | Read by |
| --- | --- | --- | --- |
| `auth` | `authentik-flux-oidc` (`authentik/app/flux-oidc.sops.yaml`) | `FLUX_OIDC_CLIENT_SECRET` | The blueprint, as `!Env FLUX_OIDC_CLIENT_SECRET` |
| `flux-system` | `flux-web-values` (`flux-operator/app/flux-web-values.sops.yaml`) | `values.yaml`, at `web.config.authentication.oauth2.clientSecret` | The operator |

To rotate it, set the new value in both files (`sops kubernetes/apps/flux-system/flux-operator/app/flux-web-values.sops.yaml` to edit the values block), commit, push, let Flux reconcile, then `kubectl rollout restart -n auth deploy/authentik-worker`. The operator restarts by itself.

## Network

The FluxInstance's NetworkPolicies (`networkPolicy: true`) and the chart's `flux-operator-web` only admit traffic from pods. Cilium's Gateway proxies with the reserved `ingress` identity, which no `namespaceSelector` matches, so `CiliumNetworkPolicy` `flux-web-from-gateway` lets that identity reach port `9080` on the operator's pod.

The operator calls authentik's issuer by its public name, `auth.<domain>`, through the Shared Gateway, like Grafana does. The FluxInstance's `allow-egress` policy allows all egress.

## Checks

```sh
flux get kustomizations -n flux-system                     # flux-operator, flux-web Ready
kubectl -n flux-system get httproute flux-web              # Accepted, ResolvedRefs
kubectl -n flux-system logs deploy/flux-operator | grep -i web
curl -sI https://flux.<domain>/ | head -1                  # 200 (the login page)
```

Then log in at `https://flux.<domain>`: authentik's login, back to the UI, and the Kustomizations list should be full. An empty list means the impersonated groups have no binding.
