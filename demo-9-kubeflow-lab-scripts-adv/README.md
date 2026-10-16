# Kubeflow Lab on EC2 Spot with a Persistent Data Volume

Hands-on MLOps learning project: run the full **Kubeflow Platform** (Community
Distribution) on a **disposable** AWS EC2 Spot instance, while all your work
(pipelines, runs, artifacts, notebooks, experiments) lives on **one persistent
EBS volume** that is re-attached every session. Part of the AWS Learning /
AIOps demo series.

Start a session, work, end the session. The instance is terminated, the data
stays. Next time, a fresh instance attaches the same volume and Kubeflow comes
back exactly as you left it.

## What this covers

- Provisioning a cost-controlled EC2 **Spot** instance from the AWS CLI
- Keeping state on a separate **EBS data volume** that outlives every instance
- Running the upstream **Kubeflow Community Distribution** on **Kind**
  (Kubernetes in Docker) with plain `kubectl` and `kustomize`
- Safe shutdown on **Spot interruption** (2-minute notice handler)
- **EBS snapshots** for backups and for moving the lab between Availability Zones
- Reaching the dashboard through an **SSH tunnel**, with only SSH open to your IP

## How persistence works

The whole Kind cluster runs inside Docker containers. The setup script points
Docker's data directory (`data-root`) at the persistent volume, so everything
Kubernetes stores ends up there:

| On the data volume (`/data`) | What it contains |
|---|---|
| `/data/docker` | Kind node containers: etcd (all Kubernetes objects), PVCs (pipeline artifacts in SeaweedFS/MinIO, MySQL metadata, notebook volumes), and cached container images |
| `/data/kubeflow` | The Kubeflow manifests, pinned to the release you installed |
| `/data/kubeflow-release` | The pinned release tag |
| `/data/.kubeflow-installed` | Marker so later sessions skip the install |

Docker 29 and newer turn on the "containerd snapshotter" by default, which
keeps images and container layers in `/var/lib/containerd` on the root disk.
That disk is deleted with every instance, so the setup script turns the
snapshotter off (`"features": {"containerd-snapshotter": false}`) and checks
that Docker uses the `overlay2` driver. That way every layer stays on `/data`.

Anything you install into the cluster later (for example MLflow, or Notebooks
2.0 with `06-enable-workspaces.sh`) is stored the same way and also persists.

What is **not** kept: the instance itself, its 30 GB root disk, the OS
packages, and the `kind`/`kubectl`/`kustomize` binaries. The setup script
reinstalls those on every new instance in a few minutes.

```text
Your laptop                               AWS (ap-south-1, one AZ: ap-south-1a)
───────────                               ──────────────────────────────────────────────
01-start-session.sh ────────────────────► Spot instance (disposable, 30 GB root disk)
                                           │  Ubuntu 24.04 x86_64, SSH from your IP only
Browser                                    │
localhost:8080 ── SSH tunnel (port 22) ──► │  Docker (data-root = /data/docker)
                                           │   └─ Kind cluster (1 control plane + 2 workers)
                                           │       └─ Kubeflow: Pipelines, Notebooks, Katib,
                                           │          KServe, Istio, Dex, ...
                                           │
                                           └─ /data ◄── EBS data volume "kubeflow-lab-data"
04-end-session.sh ──► clean shutdown,           (persistent, re-attached every session)
                      detach, terminate         └─► EBS snapshots (05-snapshot-data.sh)
```

## Session timeline

| Session | What happens | Time |
|---|---|---|
| First | Creates an empty data volume, formats it, creates the Kind cluster, installs Kubeflow | ~30-40 min |
| Every later one | Mounts the volume, restarts the same cluster, waits for pods | ~10 min |

Later sessions are faster because the container images are already cached on
the volume. Most of the time goes to launching the instance and installing
Docker; the cluster itself is usually back within 2-3 minutes.

## Tested with

| Component | Version |
|---|---|
| Ubuntu (EC2 AMI) | 24.04 LTS, x86_64 |
| Docker (`docker.io` from Ubuntu) | 29.1 |
| Kubeflow Community Distribution | 26.03.1 |
| Kind / Kubernetes node | v0.32.0 / v1.36.1 |
| kustomize | v5.8.1 |
| Kubeflow Pipelines | 2.16.1 |

## Approximate cost

| Item | Cost |
|---|---|
| Spot instance while a session runs | Roughly $0.15-0.40/hour |
| 30 GB root disk while a session runs | A few cents per day |
| 150 GB gp3 data volume (always) | About $12-14/month |
| Snapshots (incremental) | Pay only for changed blocks, usually a few dollars/month |

Prices change by region and time; check the current Spot price before you
start (see Troubleshooting). An **AWS Budgets** alert is recommended.

## Prerequisites (on your laptop)

- macOS or Linux with Bash
- AWS CLI v2 configured with credentials that can manage EC2 and EBS:

  ```bash
  brew install awscli      # macOS
  aws configure            # region: ap-south-1, output: json
  ```

- A default VPC in the region (every AWS account has one unless it was deleted)

## Scripts

| Script | Runs on | What it does |
|---|---|---|
| `common.sh` | Laptop | Settings and helpers. Loaded by the other scripts; not run directly. |
| `01-start-session.sh` | Laptop | Creates the key pair, security group and data volume if needed, launches a Spot instance in the volume's AZ, attaches the volume, runs the setup, and opens the dashboard. |
| `02-setup-on-instance.sh` | EC2 | Mounts the volume, puts Docker on it, then either installs Kubeflow (empty volume) or resumes the existing cluster. Also installs the Spot interruption handler. Safe to re-run. |
| `03-connect.sh` | Laptop | Reconnects to the running session and reopens `http://localhost:8080`. |
| `04-end-session.sh` | Laptop | Stops Kubeflow cleanly, detaches the data volume and terminates the instance. `--snapshot` also backs up the volume. |
| `05-snapshot-data.sh` | Laptop | Snapshots the data volume and keeps the newest 3 (configurable). |
| `06-enable-workspaces.sh` | EC2 | Optional. Adds Kubeflow Workspaces (Notebooks 2.0, beta). `--remove` undoes it. |
| `07-delete-everything.sh` | Laptop | Permanently deletes the instance, data volume, security group and key pair. Asks before deleting snapshots. |
| `ssh-connect.sh` | Laptop | SSH into the session. `--attach` watches the setup in tmux, `--log` shows the setup log. |

All scripts find the instance, volume and security group by their AWS tags and
names, so nothing breaks if you work from a different laptop (copy
`~/.ssh/kubeflow-key.pem` along with the scripts).

## Before your first session (upgrading from the older scripts)

Earlier versions of this demo used a *persistent* Spot request and kept
everything on the instance's root disk. The scripts find the lab instance by
its `kubeflow-lab` tag, so make sure no old instance or Spot request is left:

```bash
aws ec2 describe-instances --region ap-south-1 \
  --filters "Name=tag:Name,Values=kubeflow-lab" "Name=instance-state-name,Values=pending,running,stopping,stopped" \
  --query 'Reservations[].Instances[].[InstanceId,State.Name]' --output table

aws ec2 describe-spot-instance-requests --region ap-south-1 \
  --filters "Name=state,Values=open,active,disabled" \
  --query 'SpotInstanceRequests[].[SpotInstanceRequestId,State,InstanceId]' --output table
```

If either table lists something, cancel the request first, then terminate the
instance:

```bash
aws ec2 cancel-spot-instance-requests --region ap-south-1 --spot-instance-request-ids sir-xxxxxxxx
aws ec2 terminate-instances --region ap-south-1 --instance-ids i-xxxxxxxx
```

An existing `kubeflow-key` key pair and `kubeflow-sg` security group are
reused automatically.

## Quick start

```bash
git clone https://github.com/engr-usman/aws-aiops-demo-repo.git
cd aws-aiops-demo-repo/demo-9-kubeflow-lab-scripts
chmod +x *.sh

./01-start-session.sh       # first time ~30-40 min, later ~10-15 min
#   http://localhost:8080
#   Login: user@example.com / 12341234

./04-end-session.sh         # when you are done (data is kept)
```

Every session after that is the same two commands. Your previous pipelines,
runs and notebooks are there when the dashboard opens.

If the tunnel window closes or your internet drops, the session keeps running:

```bash
./03-connect.sh
```

### What you see during `01-start-session.sh`

| Output | Meaning |
|---|---|
| `First run: creating an empty 150 GB data volume` | Only on the very first session |
| `Trying m6i.2xlarge ... Launched i-...` | Spot instance launched in the volume's AZ |
| `Following the setup log` | The setup is running on EC2; Ctrl+C here is safe |
| `The volume is empty. Formatting ...` | Only on the first session |
| `storage driver: overlay2, all layers on the data volume` | Docker is set up so nothing is lost on termination |
| `No cluster on the data volume yet. Creating one` | First session |
| `Found existing cluster 'kubeflow' ... Resuming it` | Later sessions: your previous work is coming back |
| `Kubeflow is already installed on this volume (skipping install)` | Later sessions |
| `All pods are ready` | Kubeflow is up; the dashboard opens next |

## Verify that persistence works

Do this once after setting up, so you know your work survives:

1. In the dashboard, open **Pipelines**, pick a tutorial pipeline (for example
   `tutorial-data-passing-in-python-components`) and **Create run** with the
   name `persistence-test`. Wait for the green tick.
2. `./04-end-session.sh --snapshot`
3. `./01-start-session.sh`. The log should say `Resuming it ...`.
4. Open **Runs**: `persistence-test` is still there, with its logs and outputs.

## Backups

```bash
./04-end-session.sh --snapshot   # end the session and back up (recommended weekly)
./05-snapshot-data.sh            # back up while no session is running
```

Snapshots taken after `04-end-session.sh` are fully consistent, because the
cluster was stopped cleanly first. If the data volume is ever deleted,
`01-start-session.sh` restores the latest snapshot automatically.

## Moving to another Availability Zone

An EBS volume lives in one AZ, so every instance must launch in that AZ. If
Spot capacity there is short for a while:

```bash
./05-snapshot-data.sh                         # 1. back up (wait until it shows 100%)
aws ec2 delete-volume --volume-id <vol-id>    # 2. delete the old volume
# 3. set DATA_AZ="ap-south-1b" in common.sh
./01-start-session.sh                         # 4. restores the snapshot in the new AZ
```

## Reset the data volume

Use this if the setup reports that the cluster's containers could not be
loaded (volumes created before the containerd-snapshotter fix), or when you
want a clean Kubeflow install on the same volume. It deletes the cluster and
all Kubeflow data, but keeps the volume itself.

While a session is running, on the instance (`./ssh-connect.sh`):

```bash
sudo systemctl stop docker docker.socket
sudo rm -rf /data/docker /data/.kubeflow-installed
rm -f ~/.setup-status ~/setup.log
VOL=$(lsblk -no SERIAL "$(findmnt -no SOURCE /data)" | sed 's/^vol/vol-/')
tmux new-session -d -s kubeflow "bash ~/02-setup-on-instance.sh $VOL"
exit
```

Then on your laptop, `./03-connect.sh` follows the fresh install and opens the
dashboard.

A reset removes everything you deployed into the cluster, including services
your pipelines depend on (see the next section). Deploy those again afterwards.
Snapshots taken before the reset still hold the old state.

## Services your pipelines depend on (MLflow and others)

Kubeflow itself is installed by the setup script, but anything else your
pipelines call, such as an MLflow tracking server, is yours to deploy into the
cluster. Deploy it once; it then persists on the data volume like everything
else.

If a pipeline step fails with an error like:

```text
NameResolutionError: Failed to resolve 'mlflow.mlflow-four-stage.svc.cluster.local'
```

the service it points to does not exist in the cluster (common right after a
fresh install or a reset). Check on the instance:

```bash
kubectl get svc,pods -n mlflow-four-stage
```

Deploy the service if it is missing, then check that pipeline pods can reach
it before you rerun:

```bash
kubectl run mlflow-check --rm -i --restart=Never -n kubeflow-user-example-com \
  --image=curlimages/curl -- curl -s -o /dev/null -w '%{http_code}\n' \
  http://mlflow.mlflow-four-stage.svc.cluster.local:5000/health
```

`200` means it is reachable. Then open the failed run and click **Retry**.

Failed pipeline steps leave their pods in `Error` on purpose, so you can read
the logs. They never become Ready, and the setup script ignores them. Delete
the run in the dashboard to remove them.

## Configuration

Edit the `SETTINGS` section at the top of `common.sh`:

| Setting | Default | Notes |
|---|---|---|
| `AWS_REGION` | `ap-south-1` | Any region with a default VPC |
| `DATA_AZ` | `ap-south-1a` | Where the data volume is created; instances follow the volume |
| `INSTANCE_TYPES` | `m6i.2xlarge m6a.2xlarge m5.2xlarge m5a.2xlarge` | Tried in order. Keep them x86 with at least 32 GB RAM. |
| `ROOT_DISK_GB` | `30` | OS only; deleted with each instance |
| `DATA_VOLUME_SIZE_GB` | `150` | Persistent volume. Can be grown later with `aws ec2 modify-volume` plus `resize2fs`. |
| `SNAPSHOTS_TO_KEEP` | `3` | Older snapshots are deleted by `05-snapshot-data.sh` |
| `KEY_NAME` / `SG_NAME` | `kubeflow-key` / `kubeflow-sg` | |
| `LOCAL_PORT` | `8080` | Local port for the dashboard |

## What the setup script does (`02-setup-on-instance.sh`)

1. Finds the data volume by its ID, formats it only if it is empty, and mounts
   it at `/data`
2. Configures Docker with `data-root: /data/docker` and the containerd
   snapshotter turned off, before Docker starts, then stops if Docker is not
   using `/data/docker` with the `overlay2` driver
3. Raises the inotify limits Kubeflow needs
4. Installs `kubeflow-safe-shutdown` and the `kubeflow-spot-watch` service,
   which stops the cluster cleanly on a Spot interruption notice
5. Uses the manifests on `/data/kubeflow`, pinned to the same release every
   session (first session: latest stable release; releases use calendar tags
   such as `26.03.1`)
6. Installs the `kind`, `kubectl` and `kustomize` versions that release expects
7. Restarts the existing Kind cluster from the volume (control plane first,
   found by its Kind role label), or creates it on the first session, and
   matches `kubectl` to the cluster version
8. Installs Kubeflow only if the volume does not have it yet
9. Waits until every pod that should be running is Running and Ready
   (finished pods, such as old pipeline steps, are ignored)

Progress is logged to `~/setup.log` on the instance, and the setup runs inside
`tmux`, so a dropped connection never interrupts it.

## Optional: Notebooks 2.0 (Workspaces)

```bash
./ssh-connect.sh
bash ~/06-enable-workspaces.sh
```

Deploys Workspaces (`v2.0.0-beta.3` by default, override with
`KUBEFLOW_WORKSPACE_TAG`), adds a **Notebooks v2** section to the sidebar,
allows the default StorageClass and creates sample WorkspaceKinds (JupyterLab,
code-server, RStudio). Run it once; it stays installed on the data volume.
Beta releases can have breaking changes.

## Troubleshooting

| Problem | Fix |
|---|---|
| `No Spot capacity in ap-south-1a` | Try again later, or move the lab to another AZ (see above). |
| `Volume ... is still in use` | A previous instance did not finish terminating. Run `./04-end-session.sh`, then start again. |
| Setup failed | `./ssh-connect.sh --log` to read the log. Fix the cause, then on the instance: `bash ~/02-setup-on-instance.sh <vol-id>`. |
| `Setup is not running on this instance` | The setup was never started or the instance rebooted. Start it with `./ssh-connect.sh`, then `tmux new-session -d -s kubeflow "bash ~/02-setup-on-instance.sh <vol-id>"`. |
| `No such container: kubeflow-control-plane`, or the docker log shows `RW layer ... not found` | The volume was created by an older script while Docker 29 kept container layers on the root disk. Those layers are gone; [reset the data volume](#reset-the-data-volume). The current script prevents this. |
| `The cluster's containers on /data could not be loaded` | Same cause as above; reset the data volume. |
| `Docker storage driver is '...', expected 'overlay2'` | `/etc/docker/daemon.json` was changed by hand. Remove it and rerun the setup. |
| Some pods not ready after resuming | Usually they just need a few more minutes. Check with `kubectl get pods -A` on the instance. |
| A pipeline pod stays in `Error` | That pipeline step failed; read its logs in the dashboard. It does not affect the cluster. |
| Pipeline step fails with `NameResolutionError` | A service the pipeline calls (for example MLflow) is not deployed; see [Services your pipelines depend on](#services-your-pipelines-depend-on-mlflow-and-others). |
| Can't SSH | Every script adds your current IP to the security group; rerun `./03-connect.sh`. |
| Login page loops or 403 | Use `http://localhost:8080` exactly. Kubeflow's secure cookies only work over localhost or HTTPS. |
| Spot instance was interrupted | The handler stopped the cluster cleanly and the volume is intact. Run `./04-end-session.sh` (cleans up), then `./01-start-session.sh`. |

Check current Spot prices in the data volume's AZ:

```bash
aws ec2 describe-spot-price-history \
  --instance-types m6i.2xlarge m6a.2xlarge m5.2xlarge \
  --product-descriptions "Linux/UNIX" --availability-zone ap-south-1a \
  --start-time $(date -u +%Y-%m-%dT%H:%M:%S) \
  --query 'SpotPriceHistory[*].[InstanceType,SpotPrice]' --output table
```

## Lessons learned while building this

- **Moving Docker's `data-root` is not enough on Docker 29+.** With the
  containerd snapshotter on (the new default), container layers live in
  `/var/lib/containerd`. Only turning the snapshotter off kept a Kind cluster
  restartable on a new instance.
- **Stop the cluster before detaching the volume.** etcd and the PVC data are
  only guaranteed consistent after the Kind containers stop cleanly, which is
  why `04-end-session.sh` and the Spot handler run `kubeflow-safe-shutdown`
  first.
- **One-time Spot instances fit this pattern better than persistent ones.**
  The instance is disposable, so there is no Spot request to cancel and
  nothing comes back on its own after termination.
- **Kubeflow moved to calendar versions.** Releases after `v1.11.0` are tagged
  like `26.03.1`, so selecting only `v*` tags silently picks an older release.

## Security notes

- The only open port is SSH (22), and only from the IPs you connect from.
  The dashboard is never exposed publicly.
- The default Kubeflow login (`user@example.com` / `12341234`) is fine for a
  private lab behind an SSH tunnel. Change it before sharing access; see
  "Change Default User Password" in the Kubeflow manifests README.
- The data volume is not encrypted by default. To encrypt it, add
  `--encrypted` to both `create-volume` commands in `01-start-session.sh`
  before the first session.

## References

- [Kubeflow Community Distribution](https://github.com/kubeflow/community-distribution)
- [Kind](https://kind.sigs.k8s.io/)
- [Amazon EC2 Spot Instances](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/using-spot-instances.html)
- [Amazon EBS snapshots](https://docs.aws.amazon.com/ebs/latest/userguide/ebs-snapshots.html)
