#!/usr/bin/env bash
# 05-snapshot-data.sh — runs on your Mac.
# Backs up the persistent data volume to an EBS snapshot and keeps only the
# newest $SNAPSHOTS_TO_KEEP (set in common.sh). Best run after ./04-end-session.sh,
# when the volume is detached and fully consistent.
#
# 01-start-session.sh restores the latest snapshot automatically if the data
# volume is ever deleted.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/common.sh"

check_aws
VOLUME_ID=$(get_volume_id)
[[ "$VOLUME_ID" != "None" ]] || die "No data volume '$DATA_VOLUME_NAME' found."

if [[ "$(volume_field "$VOLUME_ID" State)" == "in-use" ]]; then
  warn "The volume is attached to a running session. The snapshot will be crash-consistent."
  warn "For a clean backup, use ./04-end-session.sh --snapshot instead."
  read -r -p "Continue anyway? [y/N] " A
  [[ "$A" =~ ^[Yy] ]] || die "Cancelled."
fi

log "Creating snapshot of $VOLUME_ID"
SNAP_ID=$(aws ec2 create-snapshot --volume-id "$VOLUME_ID" \
  --description "Kubeflow lab data $(date +%Y-%m-%d_%H:%M)" \
  --tag-specifications "ResourceType=snapshot,Tags=[{Key=Name,Value=$DATA_VOLUME_NAME}]" \
  --query SnapshotId --output text)
ok "Snapshot $SNAP_ID started (it finishes in the background; you can start a session meanwhile)"

log "Keeping the newest $SNAPSHOTS_TO_KEEP snapshots"
OLD=$(aws ec2 describe-snapshots --owner-ids self \
  --filters "Name=tag:Name,Values=$DATA_VOLUME_NAME" \
  --query 'reverse(sort_by(Snapshots,&StartTime))[].SnapshotId' --output text \
  | tr '\t' '\n' | tail -n +"$((SNAPSHOTS_TO_KEEP + 1))")
for S in $OLD; do
  aws ec2 delete-snapshot --snapshot-id "$S" && echo "Deleted old snapshot $S"
done

aws ec2 describe-snapshots --owner-ids self \
  --filters "Name=tag:Name,Values=$DATA_VOLUME_NAME" \
  --query 'reverse(sort_by(Snapshots,&StartTime))[].[SnapshotId,StartTime,State,Progress]' --output table
