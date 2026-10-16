#!/usr/bin/env bash
# ssh-connect.sh — runs on your Mac. Opens SSH to the running session.
#   ./ssh-connect.sh            normal shell
#   ./ssh-connect.sh --attach   watch the setup running in tmux (Ctrl+B then D to leave)
#   ./ssh-connect.sh --log      show the full setup log
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/common.sh"

check_aws
INSTANCE_ID=$(get_instance_id)
[[ "$INSTANCE_ID" != "None" ]] || die "No session is running. Start one with ./01-start-session.sh"
allow_my_ip "$(get_sg_id)"
IP=$(public_ip "$INSTANCE_ID")

case "${1:-}" in
  --attach) ssh $SSH_OPTS -t -i "$KEY_FILE" "ubuntu@$IP" "tmux attach -t kubeflow || bash" ;;
  --log)    ssh $SSH_OPTS -t -i "$KEY_FILE" "ubuntu@$IP" "less +G ~/setup.log" ;;
  *)        ssh $SSH_OPTS -i "$KEY_FILE" "ubuntu@$IP" ;;
esac
