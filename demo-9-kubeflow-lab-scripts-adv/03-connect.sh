#!/usr/bin/env bash
# 03-connect.sh — runs on your Mac.
# Reconnects to the running session: allows your current IP, waits for setup to
# finish if it is still running, then reopens http://localhost:8080.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/common.sh"

check_aws
INSTANCE_ID=$(get_instance_id)
[[ "$INSTANCE_ID" != "None" ]] || die "No session is running. Start one with ./01-start-session.sh"

STATE=$(aws ec2 describe-instances --instance-ids "$INSTANCE_ID" \
  --query 'Reservations[0].Instances[0].State.Name' --output text)
[[ "$STATE" == "pending" ]] && aws ec2 wait instance-running --instance-ids "$INSTANCE_ID" && STATE=running
[[ "$STATE" == "running" ]] || die "Instance $INSTANCE_ID is '$STATE'. Run ./04-end-session.sh, then ./01-start-session.sh"

allow_my_ip "$(get_sg_id)"
IP=$(public_ip "$INSTANCE_ID")
ok "Session $INSTANCE_ID at $IP"
wait_for_ssh "$IP"

if ! wait_for_setup "$IP"; then
  die "Setup did not finish successfully. Inspect it with: ./ssh-connect.sh --log"
fi
open_tunnel "$IP"
echo
echo "Tunnel closed. Reopen it with ./03-connect.sh, or end the session with ./04-end-session.sh"
