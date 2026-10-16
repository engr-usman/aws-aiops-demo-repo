#!/usr/bin/env bash
# 06-enable-workspaces.sh — runs ON the EC2 instance, after Kubeflow is installed.
# Adds Kubeflow Workspaces (Notebooks 2.0, BETA) next to the existing Notebooks 1.0:
#   1. Deploys the Workspaces controller, backend and frontend (Istio overlays)
#   2. Adds a "Notebooks v2" section to the Central Dashboard sidebar
#   3. Allows the cluster's default StorageClass to be used by Workspaces
#   4. Creates the sample WorkspaceKinds (JupyterLab, code-server, RStudio)
# Safe to re-run. Remove everything again with:  bash 06-enable-workspaces.sh --remove
set -euo pipefail

WORKSPACES_TAG="${KUBEFLOW_WORKSPACE_TAG:-v2.0.0-beta.3}"
REPO="github.com/kubeflow/notebooks"
NS="kubeflow-workspaces"
SECTION='{"icon":"book","text":"Notebooks v2","type":"section","items":[{"link":"/workspaces/","text":"Workspaces","type":"item"},{"link":"/workspaces/workspacekinds/","text":"WorkspaceKinds","type":"item"}]}'

log()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
ok()   { printf '\033[1;32m✔ %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m! %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31m✘ %s\033[0m\n' "$*" >&2; exit 1; }

command -v kubectl >/dev/null || die "kubectl not found. Run this on the Kubeflow EC2 instance."
command -v jq >/dev/null || sudo apt-get install -y jq >/dev/null
kubectl get deployment centraldashboard -n kubeflow >/dev/null 2>&1 \
  || die "Kubeflow Central Dashboard not found. Install Kubeflow first (02-install-kubeflow.sh)."

WORKDIR=$(mktemp -d)
trap 'rm -rf "$WORKDIR"' EXIT
cat > "$WORKDIR/kustomization.yaml" <<EOF
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - ${REPO}//workspaces/controller/manifests/kustomize/overlays/istio?ref=${WORKSPACES_TAG}
  - ${REPO}//workspaces/backend/manifests/kustomize/overlays/istio?ref=${WORKSPACES_TAG}
  - ${REPO}//workspaces/frontend/manifests/kustomize/overlays/istio?ref=${WORKSPACES_TAG}
EOF

# ------------------------------------------------------------------ remove
if [[ "${1:-}" == "--remove" ]]; then
  log "Removing Workspaces (Notebooks 2.0)"
  kubectl delete workspaces --all -A --ignore-not-found 2>/dev/null || true
  kubectl delete --kustomize "${REPO}/workspaces/controller/manifests/kustomize/samples?ref=${WORKSPACES_TAG}" --ignore-not-found 2>/dev/null || true
  kubectl delete --kustomize "$WORKDIR" --ignore-not-found || true
  kubectl get configmap centraldashboard-config -n kubeflow -o json \
    | jq '.data.links |= (fromjson | .menuLinks |= map(select(.text != "Notebooks v2")) | tojson)' \
    | kubectl replace -f - >/dev/null
  kubectl rollout restart deployment centraldashboard -n kubeflow >/dev/null
  ok "Workspaces removed. Notebooks 1.0 is untouched."
  exit 0
fi

# ------------------------------------------------------------------ 1
log "Step 1/4: Deploying Workspaces ${WORKSPACES_TAG} (controller, backend, frontend)"
for i in 1 2 3 4 5; do
  if kubectl apply --server-side --force-conflicts --kustomize "$WORKDIR"; then break; fi
  [[ $i -eq 5 ]] && die "Could not apply the Workspaces manifests."
  warn "Apply not complete yet (attempt $i/5), retrying in 15s ..."
  sleep 15
done
kubectl wait --for=condition=Available deployment --all -n "$NS" --timeout=300s
ok "Workspaces components are running in namespace $NS"

# ------------------------------------------------------------------ 2
log "Step 2/4: Adding 'Notebooks v2' to the dashboard sidebar"
kubectl get configmap centraldashboard-config -n kubeflow -o json \
  | jq --argjson s "$SECTION" '
      .data.links |= (fromjson
        | if any(.menuLinks[]; .text == "Notebooks v2") then .
          else .menuLinks |= ((map(.link) | index("/jupyter/") // -1) as $i
                               | .[:$i+1] + [$s] + .[$i+1:])
          end
        | tojson)' \
  | kubectl replace -f - >/dev/null
kubectl rollout restart deployment centraldashboard -n kubeflow >/dev/null
kubectl rollout status deployment centraldashboard -n kubeflow --timeout=180s >/dev/null
ok "Sidebar updated (your other menu entries are unchanged)"

# ------------------------------------------------------------------ 3
log "Step 3/4: Enabling a StorageClass for Workspaces"
SC=$(kubectl get storageclass -o json | jq -r '
  (.items[] | select(.metadata.annotations["storageclass.kubernetes.io/is-default-class"]=="true") | .metadata.name),
  (.items[0].metadata.name)' | head -1)
[[ -n "$SC" && "$SC" != "null" ]] || die "No StorageClass found in the cluster."
kubectl label storageclass "$SC" "notebooks.kubeflow.org/can-use=true" --overwrite >/dev/null
kubectl annotate storageclass "$SC" \
  "notebooks.kubeflow.org/display-name=Standard (Local Path)" \
  "notebooks.kubeflow.org/description=Node-local disk on the Kind cluster" --overwrite >/dev/null
ok "StorageClass '$SC' can be used by Workspaces"

# ------------------------------------------------------------------ 4
log "Step 4/4: Creating sample WorkspaceKinds (JupyterLab, code-server, RStudio)"
for i in 1 2 3 4 5; do
  if kubectl apply --kustomize "${REPO}/workspaces/controller/manifests/kustomize/samples?ref=${WORKSPACES_TAG}"; then break; fi
  [[ $i -eq 5 ]] && die "Could not create the sample WorkspaceKinds."
  warn "Webhook not ready yet (attempt $i/5), retrying in 15s ..."
  sleep 15
done
ok "WorkspaceKinds: $(kubectl get workspacekinds -o jsonpath='{.items[*].metadata.name}')"

cat <<EOF

==========================================================
 Notebooks 2.0 (Workspaces ${WORKSPACES_TAG}) is enabled

 Open the dashboard (from your Mac):  ./03-start-and-connect.sh
 Sidebar:  Notebooks v2 -> Workspaces / WorkspaceKinds
 Notebooks 1.0 is still available under "Notebooks".

 Remove it again:  bash ~/06-enable-workspaces.sh --remove
==========================================================
EOF
