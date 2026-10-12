#!/usr/bin/env bash
# ssh-connect.sh — runs on your Mac.
# Opens an SSH session to the lab instance.
#   ./ssh-connect.sh            normal shell
#   ./ssh-connect.sh --attach   return to the running installer (tmux session)
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/common.sh"

check_aws
load_state

[[ "$(instance_state)" == "running" ]] || die "Instance is not running. Start it with ./03-start-and-connect.sh"
allow_my_ip
IP=$(public_ip)

if [[ "${1:-}" == "--attach" ]]; then
  ssh $SSH_OPTS -t -i "$KEY_FILE" "ubuntu@$IP" "tmux attach -t kubeflow || bash"
else
  ssh $SSH_OPTS -i "$KEY_FILE" "ubuntu@$IP"
fi
