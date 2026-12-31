# Talos machine config with topf. Recipes run in talos/.
#
# secrets.sops.yaml is the Talos secrets bundle, committed only SOPS-encrypted.
# Every topf command that reads it decrypts through sops + gpg, so the YubiKey
# must be plugged in (PIN + touch). Rendered configs, talosconfig and kubeconfig
# are gitignored.

export TALOSCONFIG := justfile_directory() / "talos" / "talosconfig"
export KUBECONFIG := justfile_directory() / "kubeconfig"

[doc("Generate secrets (once), apply config (diff + confirm), bootstrap etcd, write talosconfig/kubeconfig")]
create: _secrets && configs
    topf apply --auto-bootstrap

[doc("Write talosconfig and a 1-year admin kubeconfig from the secrets bundle")]
configs:
    #!/usr/bin/env bash
    set -euo pipefail
    umask 077
    topf talosconfig > "$TALOSCONFIG.tmp" && mv "$TALOSCONFIG.tmp" "$TALOSCONFIG"
    topf kubeconfig --validity 8760h > "$KUBECONFIG.tmp" && mv "$KUBECONFIG.tmp" "$KUBECONFIG"
    echo "wrote $TALOSCONFIG and $KUBECONFIG"

[doc("topf apply: shows the diff and asks before applying")]
apply *args:
    topf apply {{ args }}

[doc("Show what topf apply would change (exits 2 when there are changes)")]
diff *args:
    topf apply --dry-run {{ args }}

[doc("Upgrade Talos to talosVersion / schematic.yaml, one node at a time")]
upgrade *args: _check-orphan-engines
    topf upgrade {{ args }}

[doc("Upgrade Kubernetes to kubernetesVersion from topf.yaml (pass --dry-run to preview)")]
upgrade-k8s *args: _check-k8s-upgrade
    talosctl --nodes 10.0.21.1 upgrade-k8s --to "$(yq '.kubernetesVersion' topf.yaml)" {{ args }}

# --full=false wipes only STATE and EPHEMERAL: a full wipe would also erase the
# Talos install on sda, and the VMs have no other boot media.
[confirm("Reset ALL nodes to maintenance mode? This destroys the cluster.")]
[doc("Reset every node to maintenance mode (keeps the Talos install and the Longhorn disk)")]
reset:
    topf reset --full=false --confirm=false --wait-for-maintenance

# upgrade-k8s restarts the control plane and every kubelet, so start from settled
# nodes and volumes. talosctl itself decides which Kubernetes versions it accepts.
[private]
_check-k8s-upgrade:
    #!/usr/bin/env bash
    set -euo pipefail
    failed=0
    report() { [[ -z "$2" ]] || { printf 'error: %s\n%s\n' "$1" "$2" >&2; failed=1; }; }

    talos="$(yq '.talosVersion' topf.yaml)"
    nodes="$(kubectl get nodes -o json)"
    report "nodes not Ready:" "$(yq -p json '.items[] | select([.status.conditions[] | select(.type == "Ready" and .status == "True")] | length == 0) | .metadata.name' <<< "$nodes")"
    report "nodes cordoned:" "$(yq -p json '.items[] | select(.spec.unschedulable == true) | .metadata.name' <<< "$nodes")"
    report "nodes not on Talos $talos (run just talos::upgrade):" "$(image="Talos (v$talos)" yq -p json '.items[] | select(.status.nodeInfo.osImage != strenv(image)) | .metadata.name + " " + .status.nodeInfo.osImage' <<< "$nodes")"

    volumes="$(kubectl -n longhorn-system get volumes.longhorn.io -o json)"
    report "Longhorn volumes not healthy (wait for the rebuilds):" "$(yq -p json '.items[] | select(.status.state != "detached" and .status.robustness != "healthy") | .metadata.name + " " + .status.kubernetesStatus.namespace + "/" + .status.kubernetesStatus.pvcName' <<< "$volumes")"
    exit "$failed"

# A Longhorn engine left behind by a deleted volume (e.g. a VolSync clone) still
# counts as attached: Longhorn keeps the instance-manager PDB and the drain times out.
[private]
_check-orphan-engines:
    #!/usr/bin/env bash
    set -euo pipefail
    orphans="$(kubectl -n longhorn-system get orphans.longhorn.io \
      -o jsonpath='{range .items[?(@.spec.orphanType=="engine-instance")]}{.metadata.name}{"\t"}{.spec.nodeID}{"\t"}{.spec.parameters.InstanceName}{"\n"}{end}')"
    if [[ -n "$orphans" ]]; then
      echo "error: orphaned Longhorn engines would block the node drain:" >&2
      echo "$orphans" >&2
      echo "Check that each engine's volume is really gone, then: kubectl -n longhorn-system delete orphans.longhorn.io <name>" >&2
      exit 1
    fi

# Generate the bundle if it's missing, then refuse to go on unless it's encrypted.
[private]
_secrets:
    #!/usr/bin/env bash
    set -euo pipefail
    umask 077
    topf secrets --confirm=false > /dev/null
    if [[ "$(sops filestatus secrets.sops.yaml)" != '{"encrypted":true}' ]]; then
      echo "error: talos/secrets.sops.yaml is NOT SOPS-encrypted. Don't commit it." >&2
      echo "Check the talos/ rule in .sops.yaml, then delete the file and run this again." >&2
      exit 1
    fi
