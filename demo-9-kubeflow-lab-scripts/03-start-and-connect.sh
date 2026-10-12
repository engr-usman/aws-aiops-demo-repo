#!/usr/bin/env bash
# 03-start-and-connect.sh — runs on your Mac.
# Starts the instance if it is stopped, allows your current IP, makes sure the
# Kind cluster is up, then opens the Kubeflow dashboard at http://localhost:8080.
# Keep this terminal open while you use Kubeflow. Press Ctrl+C to close the tunnel.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/common.sh"

check_aws
load_state

log "Checking instance $INSTANCE_ID"
S=$(instance_state)
case "$S" in
  running)
    ok "Already running" ;;
  stopping)
    echo "Instance is stopping, waiting before starting it again ..."
    aws ec2 wait instance-stopped --instance-ids "$INSTANCE_ID"
    S="stopped" ;;
  pending)
    aws ec2 wait instance-running --instance-ids "$INSTANCE_ID"
    S="running" ;;
  terminated|not-found|None)
    die "The instance no longer exists. Create a new lab with ./01-create-instance.sh" ;;
esac

if [[ "$S" == "stopped" ]]; then
  echo "Starting instance ..."
  if ! aws ec2 start-instances --instance-ids "$INSTANCE_ID" >/dev/null 2>/tmp/kubeflow-start.err; then
    cat /tmp/kubeflow-start.err >&2
    die "Could not start the instance. If the error mentions capacity, AWS has no Spot capacity right now; try again in a while."
  fi
  aws ec2 wait instance-running --instance-ids "$INSTANCE_ID"
  ok "Instance is running"
fi

allow_my_ip
IP=$(public_ip)
ok "Public IP: $IP"
wait_for_ssh "$IP"

log "Making sure Kubeflow is up (can take 5-10 minutes after a start)"
ssh $SSH_OPTS -i "$KEY_FILE" "ubuntu@$IP" 'bash -s' <<'REMOTE'
set -e
CLUSTER=$(kind get clusters 2>/dev/null | head -1)
if [ -z "$CLUSTER" ]; then
  echo "No Kind cluster found. Run: bash ~/02-install-kubeflow.sh"; exit 1
fi
docker start $(docker ps -aq --filter "label=io.x-k8s.kind.cluster=$CLUSTER") >/dev/null
kind get kubeconfig --name "$CLUSTER" > ~/.kube/config.tmp && mv ~/.kube/config.tmp ~/.kube/config
for i in $(seq 1 60); do
  N=$(kubectl get pods -A --no-headers 2>/dev/null | awk '
      { split($3, r, "/");
        if (!($4 == "Completed" || ($4 == "Running" && r[1] == r[2]))) n++ }
      END { print n + 0 }')
  if kubectl get svc istio-ingressgateway -n istio-system >/dev/null 2>&1 && [ "$N" -eq 0 ]; then
    echo "All pods are ready"; exit 0
  fi
  echo "  $N pods not ready yet ... ($(date +%H:%M:%S))"
  sleep 20
done
echo "Some pods are still starting. The dashboard may need a few more minutes."
REMOTE

log "Opening the tunnel"
echo "Dashboard: http://localhost:$LOCAL_PORT   Login: user@example.com / 12341234"
echo "Keep this window open. Press Ctrl+C to close the tunnel."
(sleep 6; open "http://localhost:$LOCAL_PORT") &
ssh $SSH_OPTS -i "$KEY_FILE" -L "${LOCAL_PORT}:localhost:8080" "ubuntu@$IP" \
  'kubectl port-forward svc/istio-ingressgateway -n istio-system 8080:80'
