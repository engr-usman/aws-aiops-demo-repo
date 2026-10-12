# Kubeflow Lab on an AWS EC2 Spot Instance

Hands-on MLOps learning project: run the full **Kubeflow Platform** (Community
Distribution) on a single AWS EC2 Spot instance, fully driven from your laptop
with a handful of Bash scripts. Part of the AWS Learning / AIOps demo series.

The scripts create the instance, install Docker, kubectl, Kind and kustomize,
build a Kind cluster, install Kubeflow, and then let you start, stop, connect
to and delete the lab with one command each.

## What this covers

- Provisioning a cost-controlled EC2 **Spot** instance from the AWS CLI
  (persistent request, stops instead of terminating on interruption)
- Running the upstream **Kubeflow Community Distribution** on **Kind**
  (Kubernetes in Docker) with plain `kubectl` and `kustomize`
- Reaching the Kubeflow dashboard securely through an **SSH tunnel**, with no
  public ports other than SSH from your own IP
- A start/stop routine so you only pay for compute while you are actually
  working

## Why EC2 and not a laptop

Kubeflow needs roughly 16 GB of RAM and 8 CPU cores, and its components request
about 12 GB of memory and 65 GB of storage. On top of that, several Kubeflow
images have no ARM64 build, so it does not run reliably on Apple Silicon Macs
(even inside a Linux VM). An x86 EC2 instance that you stop after each session
is the cheapest reliable option.

## Why Community Kubeflow and not Charmed Kubeflow

Both work. This lab uses the **Community Distribution** because it is installed
with standard Kubernetes tools (`kubectl`, `kustomize`), the same manifests can
later be applied to EKS, and most tutorials and GitHub issues assume it.
Charmed Kubeflow (Canonical) uses Juju instead, which is a good choice when you
need Canonical's commercial support.

## Architecture

```text
Your laptop                                AWS (ap-south-1)
───────────                                ─────────────────────────────────────────────
AWS CLI  ── 01/03/04/05 scripts ─────────► EC2 Spot instance (Ubuntu 24.04, x86_64)
                                            │  Security group: TCP 22 from your IP only
Browser                                     │
localhost:8080 ── SSH tunnel (port 22) ───► │  Docker
                                            │   └─ Kind cluster (1 control plane + 2 workers)
                                            │       └─ Kubeflow: Istio, Dex, oauth2-proxy,
                                            │          Pipelines, Notebooks, Katib, KServe, ...
                                            │
                                            └─ 120 GB gp3 EBS (kept when the instance is stopped)
```

## Environment used

| Component | Value |
|---|---|
| Instance | `m6i.2xlarge` Spot (8 vCPU, 32 GB RAM), falls back to `m6a`, `m5`, `m5a` |
| Region | `ap-south-1` (Mumbai) |
| OS | Ubuntu Server 24.04 LTS, x86_64 (latest AMI looked up via SSM) |
| Disk | 120 GB gp3 |
| Kubernetes | Kind (node version set by the Kubeflow release, e.g. v1.34) |
| Kubeflow | Latest stable release of `kubeflow/community-distribution` |

## Approximate cost

| State | Cost |
|---|---|
| Instance running (Spot) | Roughly $0.15–0.40/hour, depending on Spot price |
| Instance stopped | About $10/month for the 120 GB disk |
| Everything deleted | $0 |

Prices change; check the current Spot price before you start (see
Troubleshooting). Setting up an **AWS Budgets** alert is recommended.

## Prerequisites (on your laptop)

- macOS or Linux with Bash
- AWS CLI v2 configured with credentials that can manage EC2:

  ```bash
  brew install awscli      # macOS
  aws configure            # region: ap-south-1, output: json
  ```

- A default VPC in the region (every AWS account has one unless it was deleted)

## Scripts

| Script | Runs on | What it does |
|---|---|---|
| `common.sh` | Laptop | Shared settings and helper functions. Loaded by the other scripts; not run directly. |
| `01-create-instance.sh` | Laptop | Creates the key pair, security group and Spot instance, copies the installer to the instance, and optionally starts the install inside `tmux`. |
| `02-install-kubeflow.sh` | EC2 | Installs Docker, kubectl, Kind and kustomize, creates the Kind cluster, installs Kubeflow and waits for every pod. Safe to re-run. |
| `03-start-and-connect.sh` | Laptop | Starts the instance if it is stopped, allows your current IP, waits for Kubeflow, then opens `http://localhost:8080` through an SSH tunnel. |
| `04-stop-instance.sh` | Laptop | Stops the instance. Kubeflow and all data stay on the disk. |
| `05-terminate-all.sh` | Laptop | Permanently deletes the lab: cancels the Spot request, terminates the instance, deletes the security group, key pair and local state. Asks you to type `DELETE`. |
| `ssh-connect.sh` | Laptop | SSH into the instance. `--attach` reconnects to the installer's `tmux` session. |

## Quick start

```bash
git clone https://github.com/engr-usman/aws-aiops-demo-repo.git
cd aws-aiops-demo-repo/demo-9-kubeflow-lab-scripts
chmod +x *.sh

# 1. Create the instance and install Kubeflow (answer "Y" when asked).
#    The install takes about 30-40 minutes.
./01-create-instance.sh

# 2. Open the dashboard. Keep this terminal open while you work.
./03-start-and-connect.sh
#    http://localhost:8080
#    Login: user@example.com / 12341234

# 3. When you are done for the day:
./04-stop-instance.sh
```

If your connection drops during the install, nothing is lost. The installer
runs inside `tmux` on the instance:

```bash
./ssh-connect.sh --attach
```

## Daily routine

```bash
./03-start-and-connect.sh   # start working (instance start + Kubeflow ready: ~5-10 min)
./04-stop-instance.sh       # finished
```

`03-start-and-connect.sh` also adds your current public IP to the security
group, so it keeps working when your home or office IP changes.

## Delete everything

```bash
./05-terminate-all.sh
```

The Spot request is cancelled **before** the instance is terminated. If you
terminate a persistent Spot instance from the console without cancelling its
request, AWS launches a replacement.

## Configuration

Edit the `SETTINGS` section at the top of `common.sh`:

| Setting | Default | Notes |
|---|---|---|
| `AWS_REGION` | `ap-south-1` | Any region with a default VPC |
| `INSTANCE_TYPES` | `m6i.2xlarge m6a.2xlarge m5.2xlarge m5a.2xlarge` | Tried in order until one has Spot capacity. Keep them x86 and at least 32 GB RAM. |
| `DISK_SIZE_GB` | `120` | Kubeflow PVCs alone request about 65 GB |
| `KEY_NAME` | `kubeflow-key` | Private key saved to `~/.ssh/kubeflow-key.pem` |
| `SG_NAME` | `kubeflow-sg` | SSH-only security group |
| `LOCAL_PORT` | `8080` | Local port for the dashboard |

The scripts save the instance and security group IDs in
`~/.kubeflow-lab/state.env` on your laptop.

## How the installer works (`02-install-kubeflow.sh`)

1. Installs `docker.io`, `git`, `curl`, `jq`, `tmux`, and adds the user to the
   `docker` group (re-runs itself under that group, no logout needed)
2. Raises the inotify limits Kubeflow needs
   (`fs.inotify.max_user_instances=2280`, `fs.inotify.max_user_watches=1255360`)
3. Installs `kubectl`
4. Clones `kubeflow/community-distribution` and checks out the latest stable
   tag (remembered in `~/.kubeflow-release`, so re-runs keep the same version)
5. Creates the Kind cluster with the release's own script, detects the cluster
   name, writes the kubeconfig, switches `kubectl` to the cluster's exact
   version, and sets the Kind containers to restart automatically
6. Installs `kustomize` if the release script did not
7. Applies all Kubeflow manifests with retries (early CRD errors are normal)
8. Waits up to 45 minutes for every pod to be Running and Ready

## Troubleshooting

| Problem | Fix |
|---|---|
| `InsufficientInstanceCapacity` when creating or starting | No Spot capacity right now. The create script already tries four types; for a stopped instance, try again later. |
| Can't SSH after a stop/start | Run `./03-start-and-connect.sh` or `./ssh-connect.sh`; both add your current IP. |
| `kubectl: command not found` from the Kind script | Fixed in this installer (kubectl is installed first). Re-run `bash ~/02-install-kubeflow.sh`. |
| `could not locate any control plane nodes for cluster named 'kubeflow'` | The release names the cluster `kind`. The installer detects the name automatically. |
| `x509: certificate signed by unknown authority` | Your kubeconfig is from an older cluster. On the instance run `kind get kubeconfig --name kind > ~/.kube/config`. |
| Some pods stuck after a restart | Give it 5-10 minutes. Check with `kubectl get pods -A`; restart Kind nodes with `docker start kind-control-plane kind-worker kind-worker2`. |
| Login page loops or 403 on the dashboard | Use `http://localhost:8080` exactly (Kubeflow's secure cookies only work over localhost or HTTPS). |

Check current Spot prices:

```bash
aws ec2 describe-spot-price-history \
  --instance-types m6i.2xlarge m6a.2xlarge m5.2xlarge \
  --product-descriptions "Linux/UNIX" \
  --start-time $(date -u +%Y-%m-%dT%H:%M:%S) \
  --query 'SpotPriceHistory[*].[InstanceType,AvailabilityZone,SpotPrice]' \
  --output table
```

## Security notes

- The only open port is SSH (22), and only from the IPs you connect from.
  The dashboard is never exposed publicly.
- The default Kubeflow login (`user@example.com` / `12341234`) is fine for a
  private lab behind an SSH tunnel. Change it before sharing the instance; see
  the "Change Default User Password" section of the Kubeflow manifests README.
- Spot instances can be interrupted at any time. Because the interruption
  behaviour is `stop`, your disk and Kubeflow survive; start the instance again
  with `./03-start-and-connect.sh`.

## References

- [Kubeflow Community Distribution](https://github.com/kubeflow/community-distribution)
- [Kind](https://kind.sigs.k8s.io/)
- [Amazon EC2 Spot Instances](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/using-spot-instances.html)
