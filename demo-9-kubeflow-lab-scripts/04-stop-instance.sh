#!/usr/bin/env bash
# 04-stop-instance.sh — runs on your Mac.
# Stops the instance. Kubeflow and all your data stay on the disk.
# While stopped you only pay for the EBS disk (about $10/month for 120 GB gp3).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/common.sh"

check_aws
load_state

S=$(instance_state)
case "$S" in
  stopped)
    ok "Instance $INSTANCE_ID is already stopped"; exit 0 ;;
  stopping)
    echo "Instance is already stopping ..." ;;
  terminated|not-found|None)
    die "The instance no longer exists." ;;
  *)
    log "Stopping instance $INSTANCE_ID"
    aws ec2 stop-instances --instance-ids "$INSTANCE_ID" >/dev/null ;;
esac

aws ec2 wait instance-stopped --instance-ids "$INSTANCE_ID"
ok "Instance stopped. Start it again with ./03-start-and-connect.sh"
