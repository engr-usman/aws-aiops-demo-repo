#!/usr/bin/env bash
# common.sh — shared settings and helpers for the Kubeflow lab scripts.
# Runs on your Mac. You don't run this file directly; the other scripts load it.
#
# Design: the EC2 Spot instance is disposable. All Kubeflow state (the Kind
# cluster, pipeline runs, artifacts, notebooks, MLflow data, cached images)
# lives on ONE persistent EBS data volume that is re-attached every session.

# ======================= SETTINGS =======================
export AWS_REGION="ap-south-1"                                   # Mumbai
DATA_AZ="ap-south-1a"            # The data volume (and every instance) lives in this AZ
LAB_NAME="kubeflow-lab"                                          # EC2 Name tag
INSTANCE_TYPES="m6i.2xlarge m6a.2xlarge m5.2xlarge m5a.2xlarge"  # tried in this order
ROOT_DISK_GB=30                  # OS only; deleted with the instance
DATA_VOLUME_NAME="kubeflow-lab-data"
DATA_VOLUME_SIZE_GB=150          # Persistent: Docker, Kind cluster, PVCs, manifests
SNAPSHOTS_TO_KEEP=3              # 05-snapshot-data.sh keeps this many backups
KEY_NAME="kubeflow-key"
KEY_FILE="$HOME/.ssh/${KEY_NAME}.pem"
SG_NAME="kubeflow-sg"
LOCAL_PORT=8080                                                  # http://localhost:8080
# ========================================================

export AWS_PAGER=""
SSH_OPTS="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ServerAliveInterval=30 -o ConnectTimeout=10"

log()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
ok()   { printf '\033[1;32m✔ %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m! %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31m✘ %s\033[0m\n' "$*" >&2; exit 1; }

check_aws() {
  command -v aws >/dev/null 2>&1 || die "AWS CLI not found. Install it with: brew install awscli"
  aws sts get-caller-identity >/dev/null 2>&1 || die "AWS CLI is not configured. Run: aws configure"
}

# --- Lookups by tag, so nothing depends on local state files ---

get_instance_id() {
  aws ec2 describe-instances \
    --filters "Name=tag:Name,Values=$LAB_NAME" "Name=instance-state-name,Values=pending,running,stopping,stopped" \
    --query 'Reservations[].Instances[].InstanceId | [0]' --output text
}

get_volume_id() {
  aws ec2 describe-volumes \
    --filters "Name=tag:Name,Values=$DATA_VOLUME_NAME" "Name=status,Values=creating,available,in-use" \
    --query 'Volumes[0].VolumeId' --output text
}

get_sg_id() {
  aws ec2 describe-security-groups --filters "Name=group-name,Values=$SG_NAME" \
    --query 'SecurityGroups[0].GroupId' --output text 2>/dev/null || echo "None"
}

volume_field() {   # volume_field <volume-id> <JMESPath under Volumes[0]>
  aws ec2 describe-volumes --volume-ids "$1" --query "Volumes[0].$2" --output text
}

public_ip() {
  aws ec2 describe-instances --instance-ids "$1" \
    --query 'Reservations[0].Instances[0].PublicIpAddress' --output text
}

allow_my_ip() {
  local sg="$1" my_ip
  my_ip=$(curl -fsS https://checkip.amazonaws.com | tr -d '[:space:]')
  if aws ec2 authorize-security-group-ingress --group-id "$sg" \
       --protocol tcp --port 22 --cidr "${my_ip}/32" >/dev/null 2>&1; then
    ok "SSH allowed from your current IP ($my_ip)"
  else
    ok "SSH is already allowed from your current IP ($my_ip)"
  fi
}

wait_for_ssh() {
  local ip="$1"
  printf 'Waiting for SSH on %s ' "$ip"
  for _ in $(seq 1 60); do
    if ssh $SSH_OPTS -o BatchMode=yes -i "$KEY_FILE" "ubuntu@$ip" true 2>/dev/null; then
      echo; ok "SSH is ready"; return 0
    fi
    printf '.'; sleep 5
  done
  echo; die "SSH did not become ready after 5 minutes"
}

# Follows ~/setup.log on the instance until 02-setup-on-instance.sh finishes.
# Returns the setup script's exit code. Safe to Ctrl+C; setup keeps running.
wait_for_setup() {
  local ip="$1"
  log "Following the setup log (Ctrl+C is safe; run ./03-connect.sh to come back)"
  ssh $SSH_OPTS -i "$KEY_FILE" "ubuntu@$ip" 'bash -s' <<'REMOTE'
touch ~/setup.log
tail -n 25 -F ~/setup.log 2>/dev/null &
T=$!
while [ ! -f ~/.setup-status ]; do
  if ! tmux has-session -t kubeflow 2>/dev/null; then
    sleep 3
    if [ ! -f ~/.setup-status ]; then
      kill $T 2>/dev/null; echo "Setup is not running on this instance."; exit 3
    fi
  fi
  sleep 5
done
sleep 2; kill $T 2>/dev/null
exit "$(cat ~/.setup-status)"
REMOTE
}

open_tunnel() {
  local ip="$1"
  log "Opening the dashboard tunnel"
  echo "Dashboard: http://localhost:$LOCAL_PORT   Login: user@example.com / 12341234"
  echo "Keep this window open. Press Ctrl+C to close the tunnel (your session keeps running)."
  (sleep 6; open "http://localhost:$LOCAL_PORT" 2>/dev/null || true) &
  ssh $SSH_OPTS -t -i "$KEY_FILE" -L "${LOCAL_PORT}:localhost:8080" "ubuntu@$ip" \
    'fuser -k 8080/tcp >/dev/null 2>&1; while true; do kubectl port-forward svc/istio-ingressgateway -n istio-system 8080:80 >/dev/null 2>&1; sleep 2; done' || true
}
