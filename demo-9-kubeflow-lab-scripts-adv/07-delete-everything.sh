#!/usr/bin/env bash
# 07-delete-everything.sh — runs on your Mac.
# PERMANENTLY deletes the whole lab: the running instance, the persistent DATA
# volume (all pipelines, runs, notebooks), the security group and the key pair.
# Snapshots are deleted only if you say so.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/common.sh"

check_aws
INSTANCE_ID=$(get_instance_id)
VOLUME_ID=$(get_volume_id)
SG_ID=$(get_sg_id)

echo
warn "This permanently deletes:"
echo "   - instance:    $INSTANCE_ID"
echo "   - data volume: $VOLUME_ID  (ALL your Kubeflow work)"
echo "   - security group $SG_ID and key pair $KEY_NAME"
read -r -p "Type DELETE to continue: " CONFIRM
[[ "$CONFIRM" == "DELETE" ]] || die "Cancelled. Nothing was deleted."

if [[ "$INSTANCE_ID" != "None" ]]; then
  log "Terminating instance $INSTANCE_ID"
  aws ec2 terminate-instances --instance-ids "$INSTANCE_ID" >/dev/null
  aws ec2 wait instance-terminated --instance-ids "$INSTANCE_ID"
  ok "Instance terminated"
fi

if [[ "$VOLUME_ID" != "None" ]]; then
  log "Deleting data volume $VOLUME_ID"
  aws ec2 wait volume-available --volume-ids "$VOLUME_ID"
  aws ec2 delete-volume --volume-id "$VOLUME_ID"
  ok "Data volume deleted"
fi

SNAPS=$(aws ec2 describe-snapshots --owner-ids self \
  --filters "Name=tag:Name,Values=$DATA_VOLUME_NAME" --query 'Snapshots[].SnapshotId' --output text)
if [[ -n "$SNAPS" && "$SNAPS" != "None" ]]; then
  read -r -p "Also delete the backup snapshots ($SNAPS)? [y/N] " A
  if [[ "$A" =~ ^[Yy] ]]; then
    for S in $SNAPS; do aws ec2 delete-snapshot --snapshot-id "$S"; done
    ok "Snapshots deleted"
  else
    ok "Snapshots kept. ./01-start-session.sh will restore the latest one."
  fi
fi

if [[ "$SG_ID" != "None" ]]; then
  log "Deleting security group $SG_ID"
  for _ in $(seq 1 12); do
    aws ec2 delete-security-group --group-id "$SG_ID" >/dev/null 2>&1 && break
    sleep 10
  done
fi

aws ec2 delete-key-pair --key-name "$KEY_NAME" >/dev/null 2>&1 || true
rm -f "$KEY_FILE"
echo
ok "Lab deleted."
