#!/usr/bin/env bash
# 02-setup-on-instance.sh — runs ON the EC2 instance (Ubuntu 24.04, x86_64).
# Usage: bash ~/02-setup-on-instance.sh <data-volume-id>
#
# Mounts the persistent data volume at /data and puts Docker's data on it, so the
# whole Kind cluster (etcd, PVCs, pipeline artifacts, notebooks, images) survives
# when the instance is terminated.
#   - Empty volume  -> formats it, creates the Kind cluster, installs Kubeflow
#   - Existing data -> restarts the same cluster, so all previous work is back
# Safe to re-run. Normally started by 01-start-session.sh inside tmux.
set -euo pipefail

VOLUME_ID="${1:-${VOLUME_ID:-}}"
DATA=/data
KF_DIR="$DATA/kubeflow"
RELEASE_FILE="$DATA/kubeflow-release"
INSTALLED_MARK="$DATA/.kubeflow-installed"
LOG="$HOME/setup.log"
STATUS="$HOME/.setup-status"
APPLY_ATTEMPTS=40
WAIT_MINUTES=45
export PATH="/usr/local/bin:$PATH"

# Log everything to ~/setup.log and write the exit code to ~/.setup-status
if [[ -z "${SETUP_LOGGING:-}" ]]; then
  export SETUP_LOGGING=1
  rm -f "$STATUS"
  exec > >(tee -a "$LOG") 2>&1
fi
trap 'echo $? > "$STATUS"' EXIT

log()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
ok()   { printf '\033[1;32m✔ %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m! %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31m✘ %s\033[0m\n' "$*" >&2; exit 1; }

install_kubectl() {
  curl -fsSLo /tmp/kubectl "https://dl.k8s.io/release/$1/bin/linux/amd64/kubectl"
  sudo install -m 0755 /tmp/kubectl /usr/local/bin/kubectl
  rm -f /tmp/kubectl; hash -r
}

# Counts pods that should be running but are not Ready. Finished pods
# (Succeeded/Failed, e.g. old pipeline steps) are ignored: they never become Ready.
not_ready_pods() {
  kubectl get pods -A --no-headers \
    --field-selector=status.phase!=Succeeded,status.phase!=Failed 2>/dev/null | awk '
    { split($3, r, "/");
      if (!($4 == "Completed" || ($4 == "Running" && r[1] == r[2]))) n++ }
    END { print n + 0 }'
}

kind_containers() {   # all node containers of the Kind cluster(s) on this host
  docker ps -aq --filter "label=io.x-k8s.kind.cluster"
}

[[ -n "$VOLUME_ID" ]] || die "Usage: bash $0 <data-volume-id>"
[[ "$(uname -m)" == "x86_64" ]] || die "This script needs an x86_64 (amd64) machine."

# ---------------------------------------------------------------- 1
log "Step 1/9: Mounting data volume $VOLUME_ID at $DATA"
DEV_LINK="/dev/disk/by-id/nvme-Amazon_Elastic_Block_Store_${VOLUME_ID//-/}"
for _ in $(seq 1 60); do [[ -e "$DEV_LINK" ]] && break; sleep 2; done
[[ -e "$DEV_LINK" ]] || die "Volume $VOLUME_ID is not attached to this instance."
DEV=$(readlink -f "$DEV_LINK")

if ! mountpoint -q "$DATA"; then
  if ! sudo blkid "$DEV" >/dev/null 2>&1; then
    echo "The volume is empty. Formatting $DEV (first session only) ..."
    sudo mkfs.ext4 -q -L kubeflow-data "$DEV"
  fi
  sudo mkdir -p "$DATA"
  UUID=$(sudo blkid -s UUID -o value "$DEV")
  grep -q "$UUID" /etc/fstab || echo "UUID=$UUID $DATA ext4 defaults,nofail 0 2" | sudo tee -a /etc/fstab >/dev/null
  sudo mount "$DATA"
fi
sudo chown ubuntu:ubuntu "$DATA"
ok "Mounted $DEV at $DATA ($(df -h "$DATA" | awk 'NR==2 {print $4}') free)"

# ---------------------------------------------------------------- 2
log "Step 2/9: Docker with its data on the persistent volume"
sudo mkdir -p /etc/docker "$DATA/docker" /etc/systemd/system/docker.service.d
# Docker 29+ stores images and container layers in /var/lib/containerd (the
# root disk) when the "containerd snapshotter" is on. That disk is deleted with
# the instance, so turn it off: then EVERYTHING lives under data-root on /data.
DOCKER_CONF_CHANGED=0
DAEMON_JSON="{ \"data-root\": \"$DATA/docker\", \"features\": { \"containerd-snapshotter\": false } }"
if [[ "$(cat /etc/docker/daemon.json 2>/dev/null)" != "$DAEMON_JSON" ]]; then
  echo "$DAEMON_JSON" | sudo tee /etc/docker/daemon.json >/dev/null
  DOCKER_CONF_CHANGED=1
fi
printf '[Unit]\nRequiresMountsFor=%s\n' "$DATA" | sudo tee /etc/systemd/system/docker.service.d/10-data-mount.conf >/dev/null
sudo systemctl daemon-reload

NEED_PKGS=0
for c in docker git curl jq tmux fuser; do command -v "$c" >/dev/null 2>&1 || NEED_PKGS=1; done
if [[ $NEED_PKGS -eq 1 ]]; then
  sudo apt-get update -y
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y docker.io git curl jq tmux psmisc
fi
if [[ $DOCKER_CONF_CHANGED -eq 1 ]] && systemctl is-active -q docker; then
  sudo systemctl restart docker
fi
sudo systemctl enable --now docker >/dev/null 2>&1
id -nG "$USER" | grep -qw docker || sudo usermod -aG docker "$USER"
[[ "$(sudo docker info -f '{{.DockerRootDir}}')" == "$DATA/docker" ]] || die "Docker is not using $DATA/docker."
DRIVER=$(sudo docker info -f '{{.Driver}}')
[[ "$DRIVER" == "overlay2" ]] || die "Docker storage driver is '$DRIVER', expected 'overlay2'. Container layers would not be kept on $DATA."
ok "Docker data root: $DATA/docker (storage driver: $DRIVER, all layers on the data volume)"

# ---------------------------------------------------------------- 3
log "Step 3/9: Kernel limits for many pods"
sudo tee /etc/sysctl.d/99-kubeflow.conf >/dev/null <<EOF
fs.inotify.max_user_instances=2280
fs.inotify.max_user_watches=1255360
EOF
sudo sysctl --system >/dev/null
ok "inotify limits raised"

# ---------------------------------------------------------------- 4
log "Step 4/9: Safe shutdown and Spot interruption handler"
sudo tee /usr/local/bin/kubeflow-safe-shutdown >/dev/null <<'EOF'
#!/bin/bash
# Stops the Kind cluster and Docker cleanly, then unmounts /data, so the
# persistent volume can be detached without corrupting etcd or PVC data.
IDS=$(docker ps -q --filter "label=io.x-k8s.kind.cluster")
[ -n "$IDS" ] && docker stop -t 60 $IDS >/dev/null
systemctl stop docker.socket docker containerd 2>/dev/null
sync
umount /data 2>/dev/null || true
echo "Kubeflow data saved and /data unmounted."
EOF
sudo tee /usr/local/bin/kubeflow-spot-watch >/dev/null <<'EOF'
#!/bin/bash
# Polls instance metadata. On a Spot interruption notice (2 minutes warning),
# shuts the cluster down cleanly so the data volume stays consistent.
while true; do
  TOKEN=$(curl -s -X PUT http://169.254.169.254/latest/api/token -H "X-aws-ec2-metadata-token-ttl-seconds: 300")
  CODE=$(curl -s -o /dev/null -w '%{http_code}' -H "X-aws-ec2-metadata-token: $TOKEN" \
    http://169.254.169.254/latest/meta-data/spot/instance-action)
  if [ "$CODE" = "200" ]; then
    logger "kubeflow-spot-watch: interruption notice received, shutting down safely"
    /usr/local/bin/kubeflow-safe-shutdown
    exit 0
  fi
  sleep 5
done
EOF
sudo chmod 755 /usr/local/bin/kubeflow-safe-shutdown /usr/local/bin/kubeflow-spot-watch
sudo tee /etc/systemd/system/kubeflow-spot-watch.service >/dev/null <<'EOF'
[Unit]
Description=Safe Kubeflow shutdown on EC2 Spot interruption
After=docker.service

[Service]
ExecStart=/usr/local/bin/kubeflow-spot-watch
Restart=on-failure

[Install]
WantedBy=multi-user.target
EOF
sudo systemctl daemon-reload
sudo systemctl enable --now kubeflow-spot-watch >/dev/null 2>&1
ok "kubeflow-spot-watch is running"

# Use Docker in this run without logging out and back in
if ! docker info >/dev/null 2>&1; then
  log "Reloading the script with Docker permissions"
  exec sg docker -c "bash '$(readlink -f "$0")' '$VOLUME_ID'"
fi

# ---------------------------------------------------------------- 5
log "Step 5/9: Kubeflow manifests (stored on the data volume)"
if [[ ! -d "$KF_DIR/.git" ]]; then
  git clone https://github.com/kubeflow/community-distribution.git "$KF_DIR"
fi
cd "$KF_DIR"
git fetch --tags --quiet || warn "Could not fetch tags; using the local copy"
if [[ -f "$RELEASE_FILE" ]]; then
  RELEASE=$(cat "$RELEASE_FILE")          # keep the release already installed on this volume
else
  # Releases use calendar tags since 26.03 (e.g. 26.03.1); older ones are v1.x.y
  RELEASE=$(git tag -l | grep -E '^[0-9]{2}\.[0-9]{2}(\.[0-9]+)?$' | sort -V | tail -1)
  [[ -n "$RELEASE" ]] || RELEASE=$(git tag -l 'v*' | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -1)
  [[ -n "$RELEASE" ]] || die "Could not find a stable release tag."
  echo "$RELEASE" > "$RELEASE_FILE"
fi
git checkout --quiet "$RELEASE"
ok "Kubeflow release $RELEASE"

KIND_SCRIPT=$(find tests -name 'install_KinD_create_KinD_cluster_install_kustomize.sh' | head -1)
[[ -n "$KIND_SCRIPT" ]] || die "Kind setup script not found in release $RELEASE."

# ---------------------------------------------------------------- 6
log "Step 6/9: kind, kubectl and kustomize"
KIND_VERSION=$(grep -oP '^KIND_VERSION="\K[^"]+' "$KIND_SCRIPT" || true)
KUSTOMIZE_VERSION=$(grep -oP '^KUSTOMIZE_VERSION="\K[^"]+' "$KIND_SCRIPT" || true)

if ! command -v kind >/dev/null || [[ -n "$KIND_VERSION" && "$(kind version | awk '{print $2}')" != "$KIND_VERSION" ]]; then
  if [[ -n "$KIND_VERSION" ]]; then
    curl -fsSLo /tmp/kind "https://kind.sigs.k8s.io/dl/${KIND_VERSION}/kind-linux-amd64"
  else
    curl -fsSLo /tmp/kind "https://github.com/kubernetes-sigs/kind/releases/latest/download/kind-linux-amd64"
  fi
  sudo install -m 0755 /tmp/kind /usr/local/bin/kind; rm -f /tmp/kind
fi
command -v kubectl >/dev/null || install_kubectl "$(curl -fsSL https://dl.k8s.io/release/stable.txt)"
if ! command -v kustomize >/dev/null; then
  if [[ -n "$KUSTOMIZE_VERSION" ]]; then
    curl -fsSL "https://github.com/kubernetes-sigs/kustomize/releases/download/kustomize%2F${KUSTOMIZE_VERSION}/kustomize_${KUSTOMIZE_VERSION}_linux_amd64.tar.gz" \
      | tar -xz -C /tmp kustomize
  else
    (cd /tmp && curl -fsSL "https://raw.githubusercontent.com/kubernetes-sigs/kustomize/master/hack/install_kustomize.sh" | bash >/dev/null)
  fi
  sudo install -m 0755 /tmp/kustomize /usr/local/bin/kustomize; rm -f /tmp/kustomize
fi
hash -r
ok "$(kind version | awk '{print "kind", $2}'), $(kustomize version)"

# ---------------------------------------------------------------- 7
log "Step 7/9: Kind cluster"
CLUSTER=$(docker ps -a --filter "label=io.x-k8s.kind.cluster" \
  --format '{{.Label "io.x-k8s.kind.cluster"}}' | sort -u | head -1)

if [[ -n "$CLUSTER" ]]; then
  echo "Found existing cluster '$CLUSTER' on the data volume. Resuming it ..."
  CP=$(docker ps -a --filter "label=io.x-k8s.kind.cluster=$CLUSTER" \
    --filter "label=io.x-k8s.kind.role=control-plane" --format '{{.Names}}' | head -1)
  if [[ -z "$CP" ]]; then
    die "The cluster's containers on $DATA could not be loaded (their layers are missing).
   This happens with volumes created before the containerd-snapshotter fix.
   Reset the volume and reinstall: see 'Reset the data volume' in the README."
  fi
  docker start "$CP" >/dev/null
  sleep 5
  docker start $(kind_containers) >/dev/null
else
  echo "No cluster on the data volume yet. Creating one (first session) ..."
  bash "$KIND_SCRIPT"
  CLUSTER=$(docker ps -a --filter "label=io.x-k8s.kind.cluster" \
    --format '{{.Label "io.x-k8s.kind.cluster"}}' | sort -u | head -1)
  [[ -n "$CLUSTER" ]] || die "Kind cluster was not created."
fi

mkdir -p "$HOME/.kube"
kind get kubeconfig --name "$CLUSTER" > "$HOME/.kube/config.tmp"
mv "$HOME/.kube/config.tmp" "$HOME/.kube/config"
chmod 600 "$HOME/.kube/config"

CP=$(docker ps -a --filter "label=io.x-k8s.kind.cluster=$CLUSTER" \
  --filter "label=io.x-k8s.kind.role=control-plane" --format '{{.Names}}' | head -1)
SERVER_VER=$(docker exec "$CP" kubelet --version | awk '{print $2}')
CLIENT_VER=$(kubectl version --client -o json | jq -r .clientVersion.gitVersion)
if [[ "$SERVER_VER" != "$CLIENT_VER" ]]; then
  echo "Switching kubectl from $CLIENT_VER to $SERVER_VER to match the cluster"
  install_kubectl "$SERVER_VER"
fi
docker update --restart=unless-stopped $(kind_containers) >/dev/null

echo "Waiting for the API server and nodes ..."
for _ in $(seq 1 60); do kubectl get nodes >/dev/null 2>&1 && break; sleep 5; done
kubectl wait --for=condition=Ready nodes --all --timeout=600s >/dev/null
ok "Cluster '$CLUSTER' is ready ($(kubectl get nodes --no-headers | wc -l) nodes, $SERVER_VER)"

# ---------------------------------------------------------------- 8
if [[ -f "$INSTALLED_MARK" ]]; then
  log "Step 8/9: Kubeflow is already installed on this volume (skipping install)"
  WAIT_MINUTES=25
else
  log "Step 8/9: Installing Kubeflow (errors in the first attempts are normal)"
  APPLIED=0
  for i in $(seq 1 "$APPLY_ATTEMPTS"); do
    if kustomize build example | kubectl apply --server-side --force-conflicts -f - >/tmp/kubeflow-apply.log 2>&1; then
      APPLIED=1; break
    fi
    echo "  Attempt $i/$APPLY_ATTEMPTS not complete yet, retrying in 20s ..."
    sleep 20
  done
  [[ $APPLIED -eq 1 ]] || die "Kubeflow resources did not apply after $APPLY_ATTEMPTS attempts. See /tmp/kubeflow-apply.log"
  touch "$INSTALLED_MARK"
  ok "All Kubeflow resources applied"
fi

# ---------------------------------------------------------------- 9
log "Step 9/9: Waiting for all pods (up to $WAIT_MINUTES minutes)"
DEADLINE=$((SECONDS + WAIT_MINUTES * 60))
while true; do
  N=$(not_ready_pods)
  if [[ "$N" -eq 0 ]]; then ok "All pods are ready"; break; fi
  if [[ $SECONDS -ge $DEADLINE ]]; then
    warn "$N pods are still not ready after $WAIT_MINUTES minutes:"
    kubectl get pods -A --field-selector=status.phase!=Succeeded,status.phase!=Failed | awk 'NR==1 || $4 != "Running"'
    warn "They may still finish. Check later with: kubectl get pods -A"
    break
  fi
  echo "  $N pods not ready yet ... ($(date +%H:%M:%S))"
  sleep 30
done

cat <<EOF

==========================================================
 Kubeflow $RELEASE is ready. All data lives on $VOLUME_ID ($DATA).
 Dashboard login: user@example.com / 12341234
==========================================================
EOF
