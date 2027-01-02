---
name: homelab-architecture
description: Map of this homelab and where to look in the repo. Use when someone needs the cluster layout, which service lives where, or which file to open.
---

# Homelab architecture

A map of the cluster and this repo. Procedures, resource sizes, and maintenance commands are in `AGENTS.md` at the repo root. Read that file for them.

## Topology

Datacenter `homelab`. pinode1 is the Nomad server. pinode2, pinode3, and pinode4 are Nomad clients running Docker.

- Inventory: `bootstrap/inventory.yml` (`nomad_servers`, `nomad_clients`)
- Playbook: `bootstrap/nomad/nomad_cluster.yml`
- Roles: `bootstrap/nomad/roles/common`, `nomad_server`, `nomad_client`

## Jobs

| Job | Namespace | File | What it runs |
| --- | --- | --- | --- |
| `prometheus` | `default` | `nomad_jobs/observability/prometheus.nomad.hcl` | groups `prometheus` and `grafana` |
| `node-exporter` | `default` | `nomad_jobs/observability/node-exporter.nomad.hcl` | system job, group `exporters`, one task per client |
| `democratic-csi-iscsi-controller` | `default` | `nomad_jobs/plugins/democratic-csi-iscsi-controller.nomad.hcl` | CSI controller |
| `democratic-csi-iscsi-nodes` | `default` | `nomad_jobs/plugins/democratic-csi-iscsi-nodes.nomad.hcl` | CSI node plugin |
| `scrapjack` | `default` | `nomad_jobs/scrapjack/scrapjack.nomad.hcl` | game server, group `game` with one copy per client, task `server` |
| `tailscale-proxy` | `default` | `nomad_jobs/tailscale/tailscale-proxy.nomad.hcl` | group `proxy`: `render` and `caddy`, serving the grafana, prometheus, and scrapjack sites |
| `scrapjack-tunnel` | `default` | `nomad_jobs/tunnel/scrapjack-tunnel.nomad.hcl` | group `edge` with two copies: `render`, `caddy`, and `cloudflared`, serving scrapjack to the internet |

`scripts/reconcile-nomad.sh` reads the namespace from the job file, else from the directory (observability, plugins, scrapjack, tailscale, and tunnel → `default`). Namespace `bitcoin` (`nomad_namespaces/bitcoin-ns.nomad.hcl`) holds only the volumes of the retired `bitcoin-stack` job.

Nomad service names: `prometheus`, `grafana`, `node-exporter`, `scrapjack`, `tailscale-proxy`, `scrapjack-tunnel`.

## Discovery and secrets

Grafana finds Prometheus with `{{ range nomadService "prometheus" }}` in a template in `nomad_jobs/observability/prometheus.nomad.hcl`. The `render` task in `nomad_jobs/tailscale/tailscale-proxy.nomad.hcl` reads `/v1/service/<name>` for grafana, prometheus and scrapjack through Nomad's task API socket (`NOMAD_UNIX_ADDR`).

The game servers find each other and their proxy the same way. A template in `nomad_jobs/scrapjack/scrapjack.nomad.hcl` looks up `scrapjack`, `tailscale-proxy` and `scrapjack-tunnel` and writes `local/discovery`, the file named by `SJ_DISCOVERY`. Each copy's number is its allocation index plus one, published as the service tag `index=<n>`. `count` and `SJ_SERVERS` in that job and `GAME_SERVERS` in `nomad_jobs/shared/game_routes.py` must agree, and `scripts/reconcile-nomad_test.sh` checks that and rejects literal IP addresses in either job. Both proxies route `/n/<number>/` to that server and the rest to the first healthy one. Each joins that shared file with the `render.py` in its own directory.

Prometheus finds `scrapjack` and `scrapjack-tunnel` with `nomadService` in its scrape configuration. Their dashboard is `grafana/dashboards/scrapjack.json`, which repeats `count` and `MAX_ROOMS` of the game job. `GAME_METRICS` and `HISTOGRAMS` in `scripts/scrapjack-tunnel_test.sh` list the metrics and label values the game servers export. Each file in `grafana/dashboards/` needs its own `template` block in the `grafana` task.

Secrets are Nomad variables, read in those templates with `nomadVar "nomad/jobs/<job>/<group>/<task>"`. A workload identity reads its own job, group, and task paths. Open the task that consumes the value; that path is the variable. `scrapjack` reads its registry login from the same kind of path through a `secret` block. `scripts/scrapjack-secrets.sh` stores the tunnel token and the `PROXY_SECRET` shared by the game servers and both proxies.

## Public access

The public hostname is in `nomad_jobs/tunnel/hostname` alone. `scrapjack` and `scrapjack-tunnel` read it with `file()`, relative to the repo root. The two jobs use the networks `cni/sj-game` and `cni/sj-tunnel`. `scripts/scrapjack-tunnel_test.sh` covers the tunnel job, the hostname, the secrets' placement and the metrics.

## Storage

iSCSI zvols on TrueNAS nas2 (`192.168.68.50`), plugin id `org.democratic-csi.iscsi`. Specs are `nomad_volumes/iscsi/*.hcl`. A job's volume `source` is the spec id.

- `bitcoin` (retired, no job mounts them): `bitcoin-chain`, `electrs-index`, `mempool-data`, `albyhub-work`
- `default`: `prometheus-tsdb`, `grafana-db`, `tailscale-state`

Create with `scripts/nomad-volume-create.sh`. CHAP is supplied outside git. The specs in the repo have none.

## ACL

Policies live in `nomad_acl/policies/`: `ci-reconcile.hcl`, `ci-patch.hcl`, `storage-admin.hcl`, `dan-ui.hcl`. `.github/workflows/reconcile.yml` applies every `*.hcl` there only when the ref is `refs/heads/main`. Apply from main, not from a PR checkout.

## Deploy

A merge to `main` runs `.github/workflows/reconcile.yml`, which calls `scripts/reconcile-nomad.sh`. The script plans each `nomad_jobs/**/*.nomad.hcl` and submits a real diff. A memory or CPU decrease, or an image downgrade, needs a commit line `Allow-Resource-Decrease: <job>` on the branch. The PR body is not read.

`scrapjack` and `scrapjack-tunnel` set `fit_count_to_nodes` in `meta`. For those jobs the script lowers `count` to the number of available clients and bounds the wait on the deployment. `SJ_SERVERS` stays as it is. A missing copy returns on the next reconcile. `count = 0` switches the tunnel off.

Host patching is `.github/workflows/patch-infra.yml`, `workflow_dispatch` only. The weekly start is the homelab-agent user timer `homelab-patch-dispatch.timer` (Monday 00:00 America/New_York). Units are in `bootstrap/homelab-agent/systemd/user/`. The playbook is `bootstrap/nomad/playbooks/patch_cluster.yml`.

## Leave in AGENTS.md

Tokens, CHAP, drain and scale commands, memory reservations, and NAS reboot handling stay in `AGENTS.md`. This skill names files. It does not repeat those steps or any secret.
