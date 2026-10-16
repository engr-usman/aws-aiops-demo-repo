#!/usr/bin/env bash
# 04-end-session.sh — runs on your Mac. Ends the work session.
# Stops Kubeflow cleanly, detaches the data volume, and TERMINATES the instance.
# Your data volume (cluster, pipelines, runs, notebooks) is kept for next time.
#
#   ./04-end-session.sh             end the session
#   ./04-end-session.sh --snapshot  end the session and back up the data volume
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/common.sh"

check_aws
INSTANCE_ID=$(get_instance_id)
VOLUME_ID=$(get_volume_id)

if [[ "$INSTANCE_ID" == "None" ]]; then
  ok "No session is running. Your data volume ($VOLUME_ID) is safe."
  [[ "${1:-}" == "--snapshot" ]] && exec "$SCRIPT_DIR/05-snapshot-data.sh"
  exit 0
fi

log "Ending session $INSTANCE_ID (data volume $VOLUME_ID is kept)"

# 1. Stop the cluster and Docker cleanly so etcd and PVC data are consistent
CLEAN=0
STATE=$(aws ec2 describe-instances --instance-ids "$INSTANCE_ID" \
  --query 'Reservations[0].Instances[0].State.Name' --output text)
if [[ "$STATE" == "running" ]]; then
  allow_my_ip "$(get_sg_id)"
  IP=$(public_ip "$INSTANCE_ID")
  echo "Stopping Kubeflow and Docker on the instance (up to ~2 minutes) ..."
  if ssh $SSH_OPTS -i "$KEY_FILE" "ubuntu@$IP" \
       'if [ -x /usr/local/bin/kubeflow-safe-shutdown ]; then sudo /usr/local/bin/kubeflow-safe-shutdown; else echo "Setup never ran; nothing to stop."; fi'; then
    CLEAN=1
    ok "Kubeflow stopped cleanly"
  else
    warn "Could not reach the instance. Terminating it anyway; the volume is still kept."
  fi
fi

# 2. Detach the volume (after a clean shutdown) and terminate the instance
ATTACHED_TO="None"
[[ "$VOLUME_ID" != "None" ]] && ATTACHED_TO=$(volume_field "$VOLUME_ID" 'Attachments[0].InstanceId')
if [[ $CLEAN -eq 1 && "$ATTACHED_TO" == "$INSTANCE_ID" ]]; then
  log "Detaching data volume"
  aws ec2 detach-volume --volume-id "$VOLUME_ID" >/dev/null
  aws ec2 wait volume-available --volume-ids "$VOLUME_ID"
  ok "Data volume detached"
fi

log "Terminating instance"
aws ec2 terminate-instances --instance-ids "$INSTANCE_ID" >/dev/null
aws ec2 wait instance-terminated --instance-ids "$INSTANCE_ID"
ok "Instance terminated"

if [[ "$VOLUME_ID" != "None" ]]; then
  aws ec2 wait volume-available --volume-ids "$VOLUME_ID"
  ok "Data volume $VOLUME_ID is detached and safe"
fi

if [[ "${1:-}" == "--snapshot" ]]; then
  "$SCRIPT_DIR/05-snapshot-data.sh"
fi

echo
ok "Session ended. Start the next one with ./01-start-session.sh"
