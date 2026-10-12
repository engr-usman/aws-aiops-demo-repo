#!/usr/bin/env bash
# 01-create-instance.sh — runs on your Mac.
# Creates the key pair, security group and a persistent Spot instance (Ubuntu 24.04, x86),
# copies 02-install-kubeflow.sh to it, and optionally starts the Kubeflow installation.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/common.sh"

check_aws
mkdir -p "$STATE_DIR" "$HOME/.ssh"

# --- Don't create a second lab by accident ---
if [[ -f "$STATE_FILE" ]]; then
  source "$STATE_FILE"
  if [[ -n "${INSTANCE_ID:-}" ]]; then
    s=$(instance_state)
    if [[ "$s" != "terminated" && "$s" != "not-found" && "$s" != "None" ]]; then
      die "A lab instance already exists ($INSTANCE_ID, state: $s). Use ./03-start-and-connect.sh, or ./05-terminate-all.sh first."
    fi
  fi
fi

# --- Key pair ---
log "Checking key pair '$KEY_NAME'"
if aws ec2 describe-key-pairs --key-names "$KEY_NAME" >/dev/null 2>&1; then
  [[ -f "$KEY_FILE" ]] || die "Key pair '$KEY_NAME' exists in AWS but $KEY_FILE is missing. Delete it with: aws ec2 delete-key-pair --key-name $KEY_NAME  — then run this script again."
  ok "Using existing key pair"
else
  rm -f "$KEY_FILE"
  aws ec2 create-key-pair --key-name "$KEY_NAME" --key-type ed25519 \
    --query KeyMaterial --output text > "$KEY_FILE"
  chmod 400 "$KEY_FILE"
  ok "Created key pair, saved to $KEY_FILE"
fi

# --- Security group (SSH from your IP only) ---
log "Checking security group '$SG_NAME'"
VPC_ID=$(aws ec2 describe-vpcs --filters Name=is-default,Values=true --query 'Vpcs[0].VpcId' --output text)
[[ "$VPC_ID" != "None" ]] || die "No default VPC found in $AWS_REGION."
SG_ID=$(aws ec2 describe-security-groups \
  --filters Name=group-name,Values="$SG_NAME" Name=vpc-id,Values="$VPC_ID" \
  --query 'SecurityGroups[0].GroupId' --output text)
if [[ "$SG_ID" == "None" ]]; then
  SG_ID=$(aws ec2 create-security-group --group-name "$SG_NAME" \
    --description "Kubeflow lab - SSH only" --vpc-id "$VPC_ID" --query GroupId --output text)
  ok "Created security group $SG_ID"
else
  ok "Using existing security group $SG_ID"
fi
allow_my_ip

# --- AMI ---
log "Finding the latest Ubuntu 24.04 x86 AMI"
AMI_ID=$(aws ssm get-parameter \
  --name /aws/service/canonical/ubuntu/server/24.04/stable/current/amd64/hvm/ebs-gp3/ami-id \
  --query Parameter.Value --output text)
ok "AMI: $AMI_ID"

# --- Launch Spot instance (tries each type until one has capacity) ---
log "Launching Spot instance"
INSTANCE_ID=""
USED_TYPE=""
for TYPE in $INSTANCE_TYPES; do
  echo "Trying $TYPE ..."
  if INSTANCE_ID=$(aws ec2 run-instances \
      --image-id "$AMI_ID" \
      --instance-type "$TYPE" \
      --key-name "$KEY_NAME" \
      --security-group-ids "$SG_ID" \
      --block-device-mappings "DeviceName=/dev/sda1,Ebs={VolumeSize=${DISK_SIZE_GB},VolumeType=gp3,DeleteOnTermination=true}" \
      --instance-market-options 'MarketType=spot,SpotOptions={SpotInstanceType=persistent,InstanceInterruptionBehavior=stop}' \
      --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=$LAB_NAME}]" "ResourceType=volume,Tags=[{Key=Name,Value=$LAB_NAME}]" \
      --query 'Instances[0].InstanceId' --output text 2>/tmp/kubeflow-run.err); then
    USED_TYPE="$TYPE"
    break
  fi
  warn "$TYPE failed: $(tail -1 /tmp/kubeflow-run.err)"
  INSTANCE_ID=""
done
[[ -n "$INSTANCE_ID" ]] || die "No Spot capacity for any of: $INSTANCE_TYPES. Try again later or change INSTANCE_TYPES in common.sh."

cat > "$STATE_FILE" <<EOF
export AWS_REGION="$AWS_REGION"
export INSTANCE_ID="$INSTANCE_ID"
export SG_ID="$SG_ID"
export INSTANCE_TYPE="$USED_TYPE"
EOF
ok "Launched $INSTANCE_ID ($USED_TYPE). Details saved to $STATE_FILE"

aws ec2 wait instance-running --instance-ids "$INSTANCE_ID"
IP=$(public_ip)
ok "Instance is running. Public IP: $IP"
wait_for_ssh "$IP"

# --- Copy the installer ---
log "Copying 02-install-kubeflow.sh to the instance"
scp $SSH_OPTS -i "$KEY_FILE" "$SCRIPT_DIR/02-install-kubeflow.sh" "ubuntu@$IP:~/"
ok "Copied"

echo
read -r -p "Start the Kubeflow installation now? It takes about 30-40 minutes. [Y/n] " ANSWER
if [[ "$ANSWER" =~ ^[Nn] ]]; then
  echo
  echo "Later, run:  ./ssh-connect.sh   then on EC2:  bash ~/02-install-kubeflow.sh"
  exit 0
fi

echo
echo "The installer runs inside tmux. If your connection drops, nothing is lost:"
echo "run ./ssh-connect.sh --attach to return to it."
sleep 3
ssh $SSH_OPTS -t -i "$KEY_FILE" "ubuntu@$IP" \
  "tmux new-session -A -s kubeflow 'bash ~/02-install-kubeflow.sh; exec bash'"
