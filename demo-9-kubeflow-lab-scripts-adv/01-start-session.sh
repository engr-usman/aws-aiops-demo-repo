#!/usr/bin/env bash
# 01-start-session.sh — runs on your Mac. Starts a Kubeflow work session.
#
#   1. Makes sure the key pair, security group and persistent DATA volume exist
#      (first run: creates an empty volume, or restores the latest snapshot)
#   2. Launches a fresh Spot instance in the volume's Availability Zone
#   3. Attaches the data volume and runs 02-setup-on-instance.sh:
#        - first session: installs Kubeflow onto the data volume (~30-40 min)
#        - later sessions: resumes the existing cluster with all your work (~10 min)
#   4. Opens the Kubeflow dashboard at http://localhost:8080
#
# End the session with ./04-end-session.sh (terminates the instance, keeps the data).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/common.sh"

check_aws
mkdir -p "$HOME/.ssh"

# --- Only one session at a time ---
EXISTING=$(get_instance_id)
if [[ "$EXISTING" != "None" ]]; then
  warn "A session is already running ($EXISTING). Connecting to it instead."
  exec "$SCRIPT_DIR/03-connect.sh"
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
SG_ID=$(get_sg_id)
if [[ "$SG_ID" == "None" ]]; then
  SG_ID=$(aws ec2 create-security-group --group-name "$SG_NAME" \
    --description "Kubeflow lab - SSH only" --vpc-id "$VPC_ID" --query GroupId --output text)
  ok "Created security group $SG_ID"
else
  ok "Using existing security group $SG_ID"
fi
allow_my_ip "$SG_ID"

# --- Persistent data volume ---
log "Checking the persistent data volume '$DATA_VOLUME_NAME'"
VOLUME_ID=$(get_volume_id)
if [[ "$VOLUME_ID" == "None" ]]; then
  SNAP_ID=$(aws ec2 describe-snapshots --owner-ids self \
    --filters "Name=tag:Name,Values=$DATA_VOLUME_NAME" "Name=status,Values=completed" \
    --query 'reverse(sort_by(Snapshots,&StartTime))[0].SnapshotId' --output text)
  if [[ "$SNAP_ID" != "None" ]]; then
    echo "No data volume found. Restoring the latest snapshot $SNAP_ID in $DATA_AZ ..."
    VOLUME_ID=$(aws ec2 create-volume --availability-zone "$DATA_AZ" --snapshot-id "$SNAP_ID" \
      --volume-type gp3 --size "$DATA_VOLUME_SIZE_GB" \
      --tag-specifications "ResourceType=volume,Tags=[{Key=Name,Value=$DATA_VOLUME_NAME}]" \
      --query VolumeId --output text)
  else
    echo "First run: creating an empty ${DATA_VOLUME_SIZE_GB} GB data volume in $DATA_AZ ..."
    VOLUME_ID=$(aws ec2 create-volume --availability-zone "$DATA_AZ" \
      --volume-type gp3 --size "$DATA_VOLUME_SIZE_GB" \
      --tag-specifications "ResourceType=volume,Tags=[{Key=Name,Value=$DATA_VOLUME_NAME}]" \
      --query VolumeId --output text)
  fi
  aws ec2 wait volume-available --volume-ids "$VOLUME_ID"
  ok "Data volume $VOLUME_ID is ready"
else
  ok "Using data volume $VOLUME_ID"
fi

VOL_AZ=$(volume_field "$VOLUME_ID" AvailabilityZone)
VOL_STATE=$(volume_field "$VOLUME_ID" State)
if [[ "$VOL_STATE" == "in-use" ]]; then
  echo "The volume is still attached to an old instance. Waiting for it to be released ..."
  aws ec2 wait volume-available --volume-ids "$VOLUME_ID" \
    || die "Volume $VOLUME_ID is still in use. Run ./04-end-session.sh, then try again."
fi
[[ "$VOL_AZ" == "$DATA_AZ" ]] || warn "The volume is in $VOL_AZ (DATA_AZ is $DATA_AZ). Launching in $VOL_AZ."

SUBNET_ID=$(aws ec2 describe-subnets \
  --filters "Name=vpc-id,Values=$VPC_ID" "Name=availability-zone,Values=$VOL_AZ" "Name=default-for-az,Values=true" \
  --query 'Subnets[0].SubnetId' --output text)
[[ "$SUBNET_ID" != "None" ]] || die "No default subnet found in $VOL_AZ."

# --- AMI ---
log "Finding the latest Ubuntu 24.04 x86 AMI"
AMI_ID=$(aws ssm get-parameter \
  --name /aws/service/canonical/ubuntu/server/24.04/stable/current/amd64/hvm/ebs-gp3/ami-id \
  --query Parameter.Value --output text)
ok "AMI: $AMI_ID"

# --- Launch a one-time Spot instance in the volume's AZ ---
log "Launching a Spot instance in $VOL_AZ"
INSTANCE_ID=""
for TYPE in $INSTANCE_TYPES; do
  echo "Trying $TYPE ..."
  if INSTANCE_ID=$(aws ec2 run-instances \
      --image-id "$AMI_ID" \
      --instance-type "$TYPE" \
      --key-name "$KEY_NAME" \
      --subnet-id "$SUBNET_ID" \
      --security-group-ids "$SG_ID" \
      --block-device-mappings "DeviceName=/dev/sda1,Ebs={VolumeSize=${ROOT_DISK_GB},VolumeType=gp3,DeleteOnTermination=true}" \
      --instance-market-options 'MarketType=spot,SpotOptions={SpotInstanceType=one-time,InstanceInterruptionBehavior=terminate}' \
      --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=$LAB_NAME}]" "ResourceType=volume,Tags=[{Key=Name,Value=${LAB_NAME}-root}]" \
      --query 'Instances[0].InstanceId' --output text 2>/tmp/kubeflow-run.err); then
    ok "Launched $INSTANCE_ID ($TYPE)"
    break
  fi
  warn "$TYPE failed: $(tail -1 /tmp/kubeflow-run.err)"
  INSTANCE_ID=""
done
[[ -n "$INSTANCE_ID" ]] || die "No Spot capacity in $VOL_AZ for: $INSTANCE_TYPES. Try again later, or see 'Moving to another AZ' in the README."

aws ec2 wait instance-running --instance-ids "$INSTANCE_ID"

# --- Attach the data volume ---
log "Attaching data volume $VOLUME_ID"
aws ec2 attach-volume --volume-id "$VOLUME_ID" --instance-id "$INSTANCE_ID" --device /dev/sdf >/dev/null
aws ec2 wait volume-in-use --volume-ids "$VOLUME_ID"
ok "Data volume attached"

IP=$(public_ip "$INSTANCE_ID")
ok "Public IP: $IP"
wait_for_ssh "$IP"

# --- Copy the scripts and start setup in tmux (survives disconnects) ---
log "Starting setup on the instance"
scp $SSH_OPTS -i "$KEY_FILE" "$SCRIPT_DIR/02-setup-on-instance.sh" "$SCRIPT_DIR/06-enable-workspaces.sh" "ubuntu@$IP:~/"
ssh $SSH_OPTS -i "$KEY_FILE" "ubuntu@$IP" \
  "command -v tmux >/dev/null || sudo apt-get install -y tmux >/dev/null; rm -f ~/.setup-status ~/setup.log; tmux new-session -d -s kubeflow 'bash ~/02-setup-on-instance.sh $VOLUME_ID'"

if ! wait_for_setup "$IP"; then
  die "Setup did not finish successfully. Inspect it with: ./ssh-connect.sh --log  (fix, then run: bash ~/02-setup-on-instance.sh $VOLUME_ID)"
fi

open_tunnel "$IP"
echo
echo "Tunnel closed. Reopen it with ./03-connect.sh, or end the session with ./04-end-session.sh"
