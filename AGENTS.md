# AGENTS.md

## Project Overview

This homelab uses HashiCorp Nomad to run the Scrapjack game server and its supporting services on a Raspberry Pi cluster.

## Architecture

**Cluster Topology:**
- 4 Raspberry Pi nodes in datacenter "homelab"
- 1 Nomad server (pinode1) with single-node bootstrap
- 3 Nomad clients (pinode2, pinode3, pinode4) running Docker

**Services:**
- Scrapjack - three copies of the game server, one per client, on dynamic ports (default namespace)
- tailscale-proxy - Caddy sites for Grafana, Prometheus, and Scrapjack on the tailnet
- scrapjack-tunnel - two copies of cloudflared and Caddy that open Scrapjack to the internet
- Prometheus + Grafana - Metrics collection and visualization (default namespace)
- Node Exporter - OS-level metrics from each client node (system job)
- democratic-csi - iSCSI controller and node plugins

**Storage:**
- iSCSI zvols under `homelab-general/nomad-csi` on TrueNAS (nas2.local / 192.168.68.50)
- Volumes from the retired `bitcoin-stack` job are kept (see Storage)

## Repository Structure

- `bootstrap/` - Ansible playbooks and roles for cluster initialization
  - `inventory.yml` - Node definitions
  - `nomad/roles/` - common, nomad_server, nomad_client roles
  - `nomad/playbooks/` - Operational playbooks (patching, maintenance)
- `nomad_jobs/` - Nomad job definitions (HCL)
  - `observability/` - Prometheus, Grafana, and node-exporter jobs
  - `plugins/` - democratic-csi iSCSI controller and node plugin jobs
  - `scrapjack/` - Game server job
  - `shared/` - Game routes both proxies load
  - `tailscale/` - tailscale-proxy job
  - `tunnel/` - scrapjack-tunnel job and the public hostname
- `grafana/dashboards/` - Dashboards Grafana loads from `prometheus.nomad.hcl`
- `nomad_acl/policies/` - Least-privilege ACL policies for CI tokens
- `nomad_namespaces/` - Namespace definitions (bitcoin-ns, kept for the retired volumes)
- `nomad_volumes/` - iSCSI volume specs in `iscsi/`

## Commands

Nomad server runs on pinode1. Set the address:
```bash
export NOMAD_ADDR=http://pinode1.local:4646
```

With ACLs enabled, every command also needs a token. The anonymous token gets nothing.
```bash
export NOMAD_TOKEN="$(cat ~/.nomad/<name>.token)"   # file holds only the secret ID
```
Policies live in `nomad_acl/policies/`. Reconcile applies every `*.hcl` there
from main; do not apply a checkout copy. The apply step reads
`/home/agent/.nomad-management-token` (`NOMAD_TOKEN=<secret>`) and does not
mint tokens. Each header has its token-create command. `dan-ui` is Dan's
read-plus-alloc-lifecycle UI token. CI reads
`$HOME/.nomad/reconcile.token` (reconcile) and `$HOME/.nomad/patch.token`
(patch workflows) on the runner and runs without a token when the file is absent. The
Ansible playbooks pass `NOMAD_TOKEN` to the `nomad` commands they run on the Pis.

Reconcile CI refuses a plan that lowers `MemoryMB`, `MemoryMaxMB` (including removing
`memory_max`), or `CPU` unless the job is declared, and refuses an image downgrade even
then. Declare it on its own line in a commit message on the PR branch, not the PR body,
which never reaches main. Only commits in the pushed range count. A squash commit's body
is the branch's commit messages, so keep the line if you edit the squash message. A
manual run takes the same job list in the `allow_resource_decrease` input.
```text
Allow-Resource-Decrease: scrapjack, prometheus
```

Memory oversubscription is enabled
(`nomad operator scheduler set-config -memory-oversubscription=true`, bootstrap
token). `memory` is the reservation the scheduler has to place. `memory_max` is
the cgroup ceiling (`memory.low` is the reservation, `memory.max` is the ceiling).
Size `memory` from the observed RSS peak and set `memory_max` only where the task
needs cache or headroom above that peak. A job with `memory_max` is rejected
while oversubscription is off. Turning it on does nothing to a task that leaves
`memory_max` unset.

Each Scrapjack copy reserves 2400 MHz and 512 MB with a 1024 MB ceiling. Prometheus reserves
256 MB with a 512 MB ceiling. Grafana reserves 512 MB with a 768 MB ceiling.
Keep enough unreserved memory on the other clients that a drain can move the
largest group.

**Deploy a Nomad job** from the repo root, where `file()` looks for its files:
```bash
nomad job run -namespace=default nomad_jobs/scrapjack/scrapjack.nomad.hcl
```

**Check job status:**
```bash
nomad job status -namespace=default <job-name>
```

**View job logs:**
```bash
nomad alloc logs <alloc-id>
```

**Plan changes before deploy:**
```bash
nomad job plan -namespace=default nomad_jobs/scrapjack/scrapjack.nomad.hcl
```

**Restart a job (re-pulls image):**
```bash
nomad job restart -namespace=default scrapjack
```

**Bootstrap cluster (Ansible):**
```bash
cd bootstrap/nomad && ansible-playbook -i ../inventory.yml nomad_cluster.yml
```

TrueNAS iSCSI disks report an 8 MB optimal I/O size, and the kernel then sets
`read_ahead_kb` to 16384. LevelDB does not use `MADV_RANDOM`, so one fault can
pull 16 MB. The client role writes `99-truenas-iscsi-readahead.rules` for
`ID_VENDOR=TrueNAS` and `ID_MODEL=iSCSI_Disk`, and `iscsi_read_ahead_kb`
defaults to 128. Apply only that work with:

```bash
cd bootstrap/nomad && ansible-playbook -i ../inventory.yml nomad_cluster.yml --tags iscsi_readahead
```

That tag installs the rule and runs `udevadm trigger` for block devices. It
does not notify Restart Nomad or Restart iscsid, and it does not install
Docker or Nomad, so those restarts cannot run. A full playbook run still
restarts Nomad when `client.hcl` changes.

The Pi 5 fan curve lives in the common role (`pi_fan_curve` in
`defaults/main.yml`). The same marked block contains `dtparam=cooling_fan=on`.
The fan stays off until 70 C and is at full speed at 80 C. Apply only that
work with:

```bash
cd bootstrap/nomad && ansible-playbook -i ../inventory.yml nomad_cluster.yml --tags pi_fan
```

The tag writes a marked block in `/boot/firmware/config.txt`. The curve takes
effect at the next reboot. When the block changes, the role creates
`/var/run/reboot-required`. The weekly patch reboots a node when that file
exists, so Monday's run applies the curve. The role runs only where
`/proc/device-tree/model` starts with `Raspberry Pi 5`.

## Scrapjack

The `scrapjack` job runs three identical copies, one per client. Each copy holds up to
6 rooms and runs up to 2 group matches. A match lives in the memory of one copy.

The copies, `tailscale-proxy` and `scrapjack-tunnel` find each other through Nomad's
service catalog. None of these jobs holds an IP address, so a client whose address
changes needs no edit here.

Each copy's server number is its allocation index plus one. Nomad keeps the index when
it replaces a copy, also on another client. The service tag `index=<n>` carries it.
`SJ_SERVERS` fixes the number of slots at 3, however many copies run, so room codes
keep their owner. To change it, edit `count`, `SJ_SERVERS` and `GAME_SERVERS` in
`nomad_jobs/shared/game_routes.py` together. `scripts/reconcile-nomad_test.sh` checks that they agree.

A template in the job writes the running copies and the proxies' addresses to
`/local/discovery`. The server rereads that file, and a change does not restart it. The
server believes forwarding headers only from a proxy's address and only with the shared
`PROXY_SECRET`, which calls between copies carry too. The container holds
no Nomad token. The job has no `shutdown_delay`, because a copy still running after it
left the catalog could act as a second front.
```bash
nomad service info scrapjack
nomad alloc fs <alloc-id> server/local/discovery
```

Both proxies send match connections under `/n/<number>/` to that server and everything
else to the first healthy server. They hide `/healthz`, `/peer` and `/metrics`. These
routes live in `nomad_jobs/shared/game_routes.py`. Each proxy's job joins that file with
the `render.py` beside it into one script, so both share one namespace. The `render` task
reads the catalog every 2 seconds through Nomad's task API socket. A copy that starts
or stops reloads Caddy, and open match connections survive the reload. With no copy
running the site answers 503. While lookups fail, the proxy keeps the last servers it
saw. A missing Grafana or Prometheus keeps its last address and does not hold back the
game routes. Only IPv4 addresses are used.

**Deploys with a client missing.** Nomad updates one copy at a time. If a copy has no
client to run on, that update stalls. The job sets `fit_count_to_nodes = "true"` in
`meta`, so `scripts/reconcile-nomad.sh` lowers `count` to the number of ready, eligible
clients (at least 1) before it plans. If a client goes away during the deploy, the
script plans again with the lower count. It stops waiting after 30 minutes.

The missing copy returns on the next reconcile after the client is back. To bring it
back sooner, run the reconcile workflow by hand:
```bash
gh workflow run reconcile.yml --ref main
```
A manual `nomad job run` of this file skips that handling. Use the workflow while a
client is unavailable.

## Public access to Scrapjack

`scrapjack-tunnel` runs two copies on different clients in the `cni/sj-tunnel` network.
The game servers run in `cni/sj-game`. Each tunnel copy holds `render`, `caddy` and
`cloudflared`, all unprivileged with read-only filesystems. `cloudflared` dials out to
Cloudflare and passes requests to Caddy on `localhost:8080` inside the group. The route
is set in the Cloudflare dashboard. Only `cloudflared`'s metrics port is mapped.

The public Caddy answers only for the game's hostname and only with a valid
`CF-Connecting-IP`, which it passes on as the player's address. It accepts `GET`, `HEAD`
and `POST` under `/matchmake/`, and WebSockets only under `/n/`. It drops cookies and
Cloudflare's headers, marks pages `no-transform` and every answer `noindex`, and keeps no
access log. The game job sets `SJ_OPEN = "1"` for the limits an open server needs.

**Hostname.** `nomad_jobs/tunnel/hostname` is the only place that names it. Both jobs
read that file. Reconcile refuses a malformed name.

**Switch off.** Merge `count = 0` in `nomad_jobs/tunnel/scrapjack-tunnel.nomad.hcl`.
Deleting the file leaves the job running. The tailnet address keeps working.

**Secrets.** `scripts/scrapjack-secrets.sh` stores them. Run it as `agent` on
`homelab-agent`, where it reads the management token file. It asks for the tunnel token
without echo and accepts the whole install command. Other items in the variables stay.

| Variable | Item |
| --- | --- |
| `nomad/jobs/scrapjack-tunnel/edge/cloudflared` | `TUNNEL_TOKEN` |
| `nomad/jobs/scrapjack-tunnel/edge/caddy` | `PROXY_SECRET` |
| `nomad/jobs/scrapjack/game/server` | `PROXY_SECRET` |
| `nomad/jobs/tailscale-proxy/proxy/caddy` | `PROXY_SECRET` |

```bash
bash scripts/scrapjack-secrets.sh                   # store what is missing
bash scripts/scrapjack-secrets.sh --rotate tunnel   # after refreshing the token at Cloudflare
bash scripts/scrapjack-secrets.sh --rotate proxy    # restarts game servers and both proxies
```

**Upkeep.** Raise the `cloudflare/cloudflared` tag a few times a year. The `/ready`
check fails while Cloudflare is unreachable and has no `check_restart`. Such a copy
stays in the catalog, so Prometheus keeps scraping it.

**Metrics.** Prometheus finds the game servers and tunnel copies through the catalog
and reloads its configuration when they change. `grafana/dashboards/scrapjack.json` is
the Scrapjack dashboard in Grafana. It covers modes and matches, simulation health,
players and rooms, capacity, server health, performance, errors, refusals, kicks and the
tunnel. Every game server reports the same `scrapjack_cooldowns_active`, so take its
maximum.

The game servers export players and rooms by mode, matches and their outcomes, joins
and wait time, group match slots, tick lateness and overload, player latency, drops and
leaves, errors, refusals, anti-cheat corrections, and their version and start time. Only
clustered servers export `scrapjack_peer_up` and `scrapjack_peer_failures_total`. These
panels stay empty on image 0.5.0 and older. Labels take fixed values, listed in the test
below. Few players are online at once, so match length and wait time are averages over
the whole selected range. Sustained tick lateness of 40 ms or more means overload.

CPU and memory come from Nomad, matched to a server through the client's address. The
dashboard repeats the number of servers and `MAX_ROOMS` from the game job, and the test
below fails when they differ. Totals on the dashboard cover the selected time range.
The dashboard files travel inside the `prometheus` job, so the test caps them at 256 KiB
together.

`scripts/scrapjack-tunnel_test.sh` checks all of this, and serves both sites when
`caddy` is on `PATH`.

## Key Patterns

- Services discover each other via Nomad service templates using `nomadService` lookups.
- Secrets stored in Nomad variables and accessed via `nomadVar` at the consuming task's path,
  `nomad/jobs/<job>/<group>/<task>`. A workload identity reads only its job, group, and task
  paths without a policy, and a job or group path is readable by every task under it.
- Services use bridge networking, or a `cni/` network of their own, with explicit port mappings
- Volumes are single-node-writer ext4 filesystems on iSCSI
- Jobs define resource constraints (memory/CPU) and health checks
- Use pinned image versions (e.g., `prom/prometheus:v3.14.0`), not `latest`

## Forcing Job Updates

Jobs include a `meta.version` field. Nomad deduplicates identical jobs, so re-submitting
the same HCL won't create a new version. To force a new job version:

1. Bump `meta.version` in the job file
2. Run `nomad job run -namespace=default <job>.nomad.hcl`

This is useful when you need to update the job definition stored in Nomad (e.g., after
cleaning up comments) without changing the functional config.

## Cluster Maintenance

**Patch all nodes (OS, Nomad, Docker):**
```bash
cd bootstrap/nomad && ansible-playbook -i ../inventory.yml playbooks/patch_cluster.yml
```

The weekly run is the homelab-agent user timer `homelab-patch-dispatch.timer` at Monday 00:00 America/New_York. It dispatches `patch-infra.yml` on `main`. There is no GitHub cron; a `schedule:` trigger must not be added back.

The playbook handles rolling updates safely:
1. Pre-flight check verifies cluster health
2. Clients patched one-by-one: drain (15m deadline) → apt upgrade → reboot if needed → rejoin
3. Server patched last with health verification

Nodes only reboot when `/var/run/reboot-required` exists or packages changed.

Draining a client stops its Scrapjack copy and ends the matches on it. The copy has
nowhere else to run and starts again, under the same server number, when the client
is back.

## Rebalancing Jobs

After rolling updates or node maintenance, jobs may end up unevenly distributed. The cluster
uses the `spread` scheduler algorithm, but it only applies when placing new allocations.

To rebalance jobs across nodes:

1. Get the running allocation ID for each job:
   ```bash
   nomad job status -namespace=default <job-name> | grep "run.*running"
   ```

2. Stop each allocation to force rescheduling:
   ```bash
   nomad alloc stop -namespace=default <alloc-id>
   ```

The scheduler will place new allocations using the spread algorithm. This is disruptive
(brief downtime per job) so only run when rebalancing is needed.

Note: `nomad job eval -force-reschedule` does NOT move healthy allocations. You must
use `nomad alloc stop` to force actual rescheduling.

## Storage

Volumes are iSCSI zvols under `homelab-general/nomad-csi` on TrueNAS
(nas2.local / 192.168.68.50). Create one with `scripts/nomad-volume-create.sh`
from `nomad_volumes/iscsi/*.hcl`. Use a 24h storage-admin token. The policy and
the mint command are in `nomad_acl/policies/storage-admin.hcl`. CHAP secrets
live in `~/.nomad/iscsi-chap.env` on homelab-agent (mode 0600). The script
writes them into a temporary spec. The files in git have none.

```bash
scripts/nomad-volume-create.sh nomad_volumes/iscsi/<name>.hcl
```

`bitcoin-chain`, `electrs-index`, `mempool-data`, and `albyhub-work` in the
`bitcoin` namespace hold the data of the retired `bitcoin-stack` job. No job
mounts them. Their specs, the namespace, and the `bitcoin` grants in the ACL
policies stay so the data remains reachable. `albyhub-work` and the `nwc`
PostgreSQL database on the NAS hold Lightning wallet state.

Reconcile never stops a job whose file is removed. Stop `bitcoin-stack` by
hand with the management token, only after every channel is closed and the
funds have left the wallet. bitcoind can take up to 15 minutes to stop.

```bash
nomad job stop -namespace=bitcoin bitcoin-stack
```

## NAS maintenance

Leave the iSCSI consumers running across a short NAS reboot. I/O pauses and
resumes. A planned reboot of a few minutes is inside the 600s `iscsid`
`replacement_timeout`. An outage past 600s becomes ext4 I/O errors. A NAS
reboot takes cluster DNS (AdGuard) down with it. Scrapjack has no volume.

A session revalidation can put `read_ahead_kb` back to 16384 until udev runs
again. After the NAS is up, on each client:

```bash
grep -H . /sys/block/sd*/queue/read_ahead_kb
```

TrueNAS disks should read 128. If one reads 16384, reload and trigger block
devices only. Do not restart Nomad or Docker to apply it.

```bash
sudo udevadm control --reload-rules
sudo udevadm trigger --action=change --subsystem-match=block --type=devices
```

Scale these groups to 0 only when the outage will exceed 600s. Scale the same
groups back to 1 after the NAS is up.

```bash
nomad job scale -namespace=default prometheus prometheus 0
nomad job scale -namespace=default prometheus grafana 0
nomad job scale -namespace=default tailscale-proxy proxy 0
```

Do not upgrade TrueNAS to 26 until democratic-csi ships WebSocket (JSON-RPC)
support. v1.9.5 is REST-only, and TrueNAS 25.10 REST needs the FULL_ADMIN
`nomad-csi` key.

## Scrapjack network isolation

The `sj_firewall` Ansible role gives each client two container networks,
`cni/sj-game` (container port 8080) and `cni/sj-tunnel` (metrics on 2000),
and an nftables table `inet sj_firewall` that loads before Nomad starts.
Game servers accept connections only from the clients and open them only to
other game servers. The tunnel reaches only game servers, Cloudflare's
tunnel endpoints on port 7844, its bootstrap API `api.cftunnel.com` on 443
and public DNS. Only Prometheus reaches its metrics. Everything else is dropped. A caller on the same client arrives
from the bridge gateway.

The `sj-firewall` system job renders the current addresses from discovery.
`sj-firewall-feed.service` on the host checks them and loads them. A bad or
missing feed keeps the last good entries. The same service looks up
`api.cftunnel.com` every five minutes and accepts only addresses in
Cloudflare's published ranges. Subnets, resolvers, Cloudflare endpoints and
ranges are in `bootstrap/nomad/roles/sj_firewall/files/config.json`.

The weekly patch applies the role to each drained client. The same role
sets unlimited template retries in `client.hcl`.

```bash
sudo sj-firewall status
journalctl -u sj-firewall-feed
```
