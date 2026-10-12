#!/usr/bin/env bash
# 02-install-kubeflow.sh — runs ON the EC2 instance (Ubuntu 24.04, x86_64).
# Installs Docker, kubectl, Kind and kustomize, creates the Kind cluster,
# then installs Kubeflow (Community Distribution, latest stable release).
# Safe to re-run: finished steps are skipped or re-applied harmlessly.
set -euo pipefail

SCRIPT_PATH="$(readlink -f "$0")"
KF_DIR="$HOME/kubeflow"
RELEASE_FILE="$HOME/.kubeflow-release"
APPLY_LOG="/tmp/kubeflow-apply.log"
APPLY_ATTEMPTS=40
WAIT_MINUTES=45

log()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
ok()   { printf '\033[1;32m✔ %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m! %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31m✘ %s\033[0m\n' "$*" >&2; exit 1; }

install_kubectl() {
  local version="$1"
  curl -fsSLo /tmp/kubectl "https://dl.k8s.io/release/${version}/bin/linux/amd64/kubectl"
  sudo install -m 0755 /tmp/kubectl /usr/local/bin/kubectl
  rm -f /tmp/kubectl
  hash -r
}

# Counts pods that are not Completed and not fully Ready.
not_ready_pods() {
  kubectl get pods -A --no-headers 2>/dev/null | awk '
    { split($3, r, "/");
      if (!($4 == "Completed" || ($4 == "Running" && r[1] == r[2]))) n++ }
    END { print n + 0 }'
}

[[ "$(uname -m)" == "x86_64" ]] || die "This script needs an x86_64 (amd64) machine."

# ---------------------------------------------------------------- 1
log "Step 1/8: System packages"
NEED_PKGS=0
for c in docker git curl jq tmux; do command -v "$c" >/dev/null 2>&1 || NEED_PKGS=1; done
if [[ $NEED_PKGS -eq 1 ]]; then
  sudo apt-get update -y
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y docker.io git curl jq tmux
fi
sudo systemctl enable --now docker >/dev/null 2>&1
id -nG "$USER" | grep -qw docker || sudo usermod -aG docker "$USER"
ok "Docker, git, curl, jq and tmux are installed"

# ---------------------------------------------------------------- 2
log "Step 2/8: Kernel limits for many pods"
sudo tee /etc/sysctl.d/99-kubeflow.conf >/dev/null <<EOF
fs.inotify.max_user_instances=2280
fs.inotify.max_user_watches=1255360
EOF
sudo sysctl --system >/dev/null
ok "inotify limits raised"

# Make sure this session can use Docker without logging out and back in.
if ! docker info >/dev/null 2>&1; then
  log "Reloading the script with Docker permissions"
  exec sg docker -c "bash '$SCRIPT_PATH'"
fi

# ---------------------------------------------------------------- 3
log "Step 3/8: kubectl"
if ! command -v kubectl >/dev/null 2>&1; then
  install_kubectl "$(curl -fsSL https://dl.k8s.io/release/stable.txt)"
fi
ok "kubectl $(kubectl version --client -o json | jq -r .clientVersion.gitVersion)"

# ---------------------------------------------------------------- 4
log "Step 4/8: Kubeflow manifests"
if [[ ! -d "$KF_DIR/.git" ]]; then
  git clone https://github.com/kubeflow/community-distribution.git "$KF_DIR"
fi
cd "$KF_DIR"
git fetch --tags --quiet
if [[ -f "$RELEASE_FILE" ]]; then
  RELEASE=$(cat "$RELEASE_FILE")          # keep the release you installed before
else
  RELEASE=$(git tag -l 'v*' --sort=-v:refname | grep -viE 'rc|alpha|beta' | head -1)
  [[ -n "$RELEASE" ]] || die "Could not find a stable release tag."
  echo "$RELEASE" > "$RELEASE_FILE"
fi
git checkout --quiet "$RELEASE"
ok "Using Kubeflow release $RELEASE"

# ---------------------------------------------------------------- 5
log "Step 5/8: Kind cluster"
CLUSTER=""
if command -v kind >/dev/null 2>&1; then
  CLUSTER=$(kind get clusters 2>/dev/null | head -1 || true)
fi
if [[ -z "$CLUSTER" ]]; then
  KIND_SCRIPT=$(find tests -name 'install_KinD_create_KinD_cluster_install_kustomize.sh' | head -1)
  [[ -n "$KIND_SCRIPT" ]] || die "Kind setup script not found in this release."
  bash "$KIND_SCRIPT"
  CLUSTER=$(kind get clusters | head -1)
  [[ -n "$CLUSTER" ]] || die "Kind cluster was not created."
else
  # Make sure all nodes are running (e.g. after the instance was stopped)
  docker start $(docker ps -aq --filter "label=io.x-k8s.kind.cluster=$CLUSTER") >/dev/null
fi

mkdir -p "$HOME/.kube"
kind get kubeconfig --name "$CLUSTER" > "$HOME/.kube/config.tmp"
mv "$HOME/.kube/config.tmp" "$HOME/.kube/config"
chmod 600 "$HOME/.kube/config"

# Match kubectl to the cluster version
SERVER_VER=$(docker exec "${CLUSTER}-control-plane" kubelet --version | awk '{print $2}')
CLIENT_VER=$(kubectl version --client -o json | jq -r .clientVersion.gitVersion)
if [[ "$SERVER_VER" != "$CLIENT_VER" ]]; then
  echo "Switching kubectl from $CLIENT_VER to $SERVER_VER to match the cluster"
  install_kubectl "$SERVER_VER"
fi

# Restart the cluster automatically when the instance starts again
docker update --restart=unless-stopped \
  $(docker ps -aq --filter "label=io.x-k8s.kind.cluster=$CLUSTER") >/dev/null

kubectl wait --for=condition=Ready nodes --all --timeout=300s >/dev/null
ok "Cluster '$CLUSTER' is ready ($(kubectl get nodes --no-headers | wc -l) nodes, $SERVER_VER)"

# ---------------------------------------------------------------- 6
log "Step 6/8: kustomize"
if ! command -v kustomize >/dev/null 2>&1; then
  (cd /tmp && curl -fsSL "https://raw.githubusercontent.com/kubernetes-sigs/kustomize/master/hack/install_kustomize.sh" | bash >/dev/null)
  sudo mv /tmp/kustomize /usr/local/bin/kustomize
fi
ok "$(kustomize version)"

# ---------------------------------------------------------------- 7
log "Step 7/8: Installing Kubeflow (errors in the first attempts are normal)"
APPLIED=0
for i in $(seq 1 "$APPLY_ATTEMPTS"); do
  if kustomize build example | kubectl apply --server-side --force-conflicts -f - >"$APPLY_LOG" 2>&1; then
    APPLIED=1
    break
  fi
  echo "  Attempt $i/$APPLY_ATTEMPTS not complete yet, retrying in 20s ..."
  sleep 20
done
[[ $APPLIED -eq 1 ]] || die "Kubeflow resources did not apply after $APPLY_ATTEMPTS attempts. See $APPLY_LOG"
ok "All Kubeflow resources applied"

# ---------------------------------------------------------------- 8
log "Step 8/8: Waiting for all pods (up to $WAIT_MINUTES minutes)"
DEADLINE=$((SECONDS + WAIT_MINUTES * 60))
while true; do
  N=$(not_ready_pods)
  if [[ "$N" -eq 0 ]]; then
    ok "All pods are ready"
    break
  fi
  if [[ $SECONDS -ge $DEADLINE ]]; then
    warn "$N pods are still not ready after $WAIT_MINUTES minutes:"
    kubectl get pods -A | awk 'NR==1 || ($4 != "Running" && $4 != "Completed")'
    warn "They may still finish. Check later with: kubectl get pods -A"
    break
  fi
  echo "  $N pods not ready yet ... ($(date +%H:%M:%S))"
  sleep 30
done

cat <<EOF

==========================================================
 Kubeflow is installed (release $RELEASE)

 Open it from your Mac with:   ./03-start-and-connect.sh
 Then browse to:               http://localhost:8080
 Login:                        user@example.com / 12341234
==========================================================
EOF
