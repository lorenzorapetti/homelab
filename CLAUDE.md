# homelab

## IP addresses

Whenever a change gives anything a new or changed IP (a service on a LoadBalancer IP, a VIP, a host, a VM, a subnet), record it in the same change in both:

- the `Network` page in `kubernetes/apps/glance/glance/app/glance.yml` (the homelab inventory), and
- the network map in `docs/docs/kubernetes/intro.md`.

## Linting Kubernetes manifests

Whenever you add or change a Kubernetes manifest under `kubernetes/`, run kube-linter (provided by devenv) before calling the change done, and fix what it reports:

```sh
devenv shell -- kube-linter lint kubernetes
```

It must exit 0 ("No lint errors found!"). If a finding is intentional, silence it on that object with an `ignore-check.kube-linter.io/<check>: "<reason>"` annotation rather than weakening the manifest elsewhere. kube-linter only sees plain manifests (Deployments, Services, ...), not what a HelmRelease renders, so for chart changes also review the values by hand.

## Agent skills

### Issue tracker

Issues are tracked in Orbit, in the Kubernetes project (`K8S`), managed with the `orbit` MCP tools. PRs stay on GitHub. See `docs/agents/issue-tracker.md`.

### Triage labels

Uses the five default triage labels: `needs-triage`, `needs-info`, `ready-for-agent`, `ready-for-human`, `wontfix`. See `docs/agents/triage-labels.md`.

### Domain docs

Single-context: `GLOSSARY.md` at the repo root and ADRs in `docs/adr/`. See `docs/agents/domain.md`.
