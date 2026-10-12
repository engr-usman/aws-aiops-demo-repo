#!/usr/bin/env bash
# 05-terminate-all.sh — runs on your Mac.
# PERMANENTLY deletes the lab: cancels the Spot request, terminates the instance
# (its disk is deleted too), removes the security group, key pair and local files.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/common.sh"

check_aws
load_state

echo
warn "This permanently deletes instance $INSTANCE_ID, its disk, Kubeflow and all data on it."
read -r -p "Type DELETE to continue: " CONFIRM
[[ "$CONFIRM" == "DELETE" ]] || die "Cancelled. Nothing was deleted."

# 1. Cancel the Spot request first, otherwise AWS launches a replacement instance
log "Cancelling the Spot request"
SIR=$(aws ec2 describe-instances --instance-ids "$INSTANCE_ID" \
  --query 'Reservations[0].Instances[0].SpotInstanceRequestId' --output text 2>/dev/null || echo "None")
if [[ -n "$SIR" && "$SIR" != "None" ]]; then
  aws ec2 cancel-spot-instance-requests --spot-instance-request-ids "$SIR" >/dev/null
  ok "Cancelled $SIR"
else
  ok "No active Spot request found"
fi

# 2. Terminate the instance
log "Terminating the instance"
S=$(instance_state)
if [[ "$S" != "terminated" && "$S" != "not-found" && "$S" != "None" ]]; then
  aws ec2 terminate-instances --instance-ids "$INSTANCE_ID" >/dev/null
  aws ec2 wait instance-terminated --instance-ids "$INSTANCE_ID"
fi
ok "Instance terminated"

# 3. Security group (AWS needs a short while to release it)
if [[ -n "${SG_ID:-}" ]]; then
  log "Deleting security group $SG_ID"
  DELETED=0
  for _ in $(seq 1 12); do
    if aws ec2 delete-security-group --group-id "$SG_ID" >/dev/null 2>&1; then DELETED=1; break; fi
    if ! aws ec2 describe-security-groups --group-ids "$SG_ID" >/dev/null 2>&1; then DELETED=1; break; fi
    sleep 10
  done
  if [[ $DELETED -eq 1 ]]; then ok "Security group deleted"
  else warn "Could not delete $SG_ID yet. Delete it later in the EC2 console."; fi
fi

# 4. Key pair and local files
log "Deleting key pair and local files"
aws ec2 delete-key-pair --key-name "$KEY_NAME" >/dev/null 2>&1 || true
rm -f "$KEY_FILE" "$STATE_FILE"
ok "Key pair and local state removed"

echo
ok "Everything is deleted. No more charges for this lab."
