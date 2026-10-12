#!/usr/bin/env bash
# common.sh — shared settings and helpers for the Kubeflow lab scripts.
# Runs on your Mac. You don't run this file directly; the other scripts load it.
# Change the SETTINGS section if you need a different region, size or names.

# ======================= SETTINGS =======================
export AWS_REGION="ap-south-1"                                   # Mumbai
LAB_NAME="kubeflow-lab"                                          # EC2 Name tag
INSTANCE_TYPES="m6i.2xlarge m6a.2xlarge m5.2xlarge m5a.2xlarge"  # tried in this order
DISK_SIZE_GB=120
KEY_NAME="kubeflow-key"
KEY_FILE="$HOME/.ssh/${KEY_NAME}.pem"
SG_NAME="kubeflow-sg"
LOCAL_PORT=8080                                                  # http://localhost:8080
# ========================================================

export AWS_PAGER=""
STATE_DIR="$HOME/.kubeflow-lab"
STATE_FILE="$STATE_DIR/state.env"
SSH_OPTS="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ServerAliveInterval=30 -o ConnectTimeout=10"

log()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
ok()   { printf '\033[1;32m✔ %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m! %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31m✘ %s\033[0m\n' "$*" >&2; exit 1; }

check_aws() {
  command -v aws >/dev/null 2>&1 || die "AWS CLI not found. Install it with: brew install awscli"
  aws sts get-caller-identity >/dev/null 2>&1 || die "AWS CLI is not configured. Run: aws configure"
}

load_state() {
  [[ -f "$STATE_FILE" ]] || die "No lab found ($STATE_FILE is missing). Create one with ./01-create-instance.sh"
  # shellcheck disable=SC1090
  source "$STATE_FILE"
  [[ -n "${INSTANCE_ID:-}" ]] || die "INSTANCE_ID is missing in $STATE_FILE"
}

instance_state() {
  local s
  s=$(aws ec2 describe-instances --instance-ids "$INSTANCE_ID" \
        --query 'Reservations[0].Instances[0].State.Name' --output text 2>/dev/null) || s="not-found"
  echo "$s"
}

public_ip() {
  aws ec2 describe-instances --instance-ids "$INSTANCE_ID" \
    --query 'Reservations[0].Instances[0].PublicIpAddress' --output text
}

allow_my_ip() {
  local my_ip
  my_ip=$(curl -fsS https://checkip.amazonaws.com | tr -d '[:space:]')
  if aws ec2 authorize-security-group-ingress --group-id "$SG_ID" \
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
