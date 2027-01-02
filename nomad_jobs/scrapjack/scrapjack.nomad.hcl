# Game servers. Each client runs one copy. Every copy serves the game and
# runs its own matches in memory.
# Needs nomad/jobs/scrapjack/game/server with items username and token
# (a read-only registry token) and PROXY_SECRET, which
# scripts/scrapjack-secrets.sh stores. Bump the numeric image tag to release.

locals {
  # file() is read from the working directory, the repo root.
  public_host = trimspace(file("nomad_jobs/tunnel/hostname"))
}

job "scrapjack" {
  datacenters = ["homelab"]
  namespace   = "default"

  meta {
    version = "2027-01-01-v3"
    # A rolling update stalls while one copy has no client to run on.
    # scripts/reconcile-nomad.sh lowers count to the number of available
    # clients. The missing copy returns on the next reconcile after the
    # client is back.
    fit_count_to_nodes = "true"
  }

  group "game" {
    # One copy for each server slot in SJ_SERVERS.
    count = 3

    constraint {
      operator = "distinct_hosts"
      value    = "true"
    }

    network {
      # A network of its own, fenced off from the rest of the cluster.
      mode = "cni/sj-game"
      # Nomad picks the host port. The other copies and both proxies find
      # it in the service catalog.
      port "http" {
        to = 8080
      }
    }

    # healthy_deadline starts before the image pull. Five minutes covers the
    # three-minute grace period below, one check interval, min_healthy_time
    # and close to two minutes for the pull.
    update {
      max_parallel      = 1
      health_check      = "checks"
      min_healthy_time  = "10s"
      healthy_deadline  = "5m"
      progress_deadline = "10m"
      auto_revert       = true
    }

    task "server" {
      driver = "docker"
      # No shutdown_delay. A copy that keeps running after it left the
      # catalog is unknown to the others and can act as a second front.
      # tailscale-proxy moves on as soon as a stopped copy refuses.
      kill_timeout = "10s"

      # Read once at task start for the image pull. Not in the container env.
      secret "ghcr" {
        provider = "nomad"
        path     = "nomad/jobs/scrapjack/game/server"
      }

      config {
        image           = "ghcr.io/djschnei21/scrapjack:0.6.0"
        ports           = ["http"]
        init            = true
        readonly_rootfs = true
        cap_drop        = ["all"]
        security_opt    = ["no-new-privileges"]

        # Nomad leaves the process count unlimited by default.
        pids_limit = 128
        # If the host runs out of memory, kill this stateless task first.
        oom_score_adj = 500

        # No nproc limit: it counts every process of uid 1000 on the host.
        ulimit {
          nofile = "4096"
          core   = "0"
        }

        logging {
          type = "json-file"
          config {
            max-file = "2"
            max-size = "2m"
          }
        }

        auth {
          server_address = "ghcr.io"
          username       = "${secret.ghcr.username}"
          password       = "${secret.ghcr.token}"
        }
      }

      logs {
        max_files     = 3
        max_file_size = 5
      }

      env {
        # Keep the V8 heap below memory_max.
        NODE_OPTIONS = "--max-old-space-size=768"
        # Also keeps the load-test switch for abuse limits off.
        NODE_ENV = "production"

        # The image leaves multiplayer off unless this is set.
        SJ_MULTIPLAYER = "1"
        # Rules for a server anyone can reach: tighter limits per address,
        # a name filter, cooldowns and /metrics.
        SJ_OPEN = "1"
        # Limits for each copy.
        MAX_ROOMS = "6"
        # Group matches running at once. Two beside four duels use about
        # half of this task's CPU. "0" turns group matches off.
        MAX_RAIDS       = "2"
        ALLOWED_ORIGINS = "https://scrapjack.whale-sidewinder.ts.net"

        # Number of server slots. Room codes map to these slots, so this
        # stays fixed when reconcile lowers count. Keep it equal to count
        # and to GAME_SERVERS in nomad_jobs/shared/game_routes.py.
        SJ_SERVERS = "3"
        # The host address and port that the service catalog lists for
        # this copy.
        SJ_ADDRESS = "${NOMAD_HOST_ADDR_http}"
        # Written by the template below.
        SJ_DISCOVERY = "${NOMAD_TASK_DIR}/discovery"
        # Where players reach each copy through tailscale-proxy.
        SJ_PUBLIC = "https://scrapjack.whale-sidewinder.ts.net/n/{n}"
        # The same for players who come through scrapjack-tunnel.
        SJ_PUBLIC_ALSO = "https://${local.public_host}/n/{n}"
      }

      # This copy's server number. Nomad keeps the index when it replaces
      # a copy, also on another client.
      template {
        data        = <<EOF
SJ_SELF={{ add 1 (parseInt (env "NOMAD_ALLOC_INDEX")) }}
EOF
        destination = "local/self.env"
        env         = true
      }

      # Forwarding headers and calls between copies count only with this
      # secret. A new one restarts the server.
      template {
        data                 = <<EOF
{{ with nomadVar "nomad/jobs/scrapjack/game/server" }}
PROXY_SECRET={{ .PROXY_SECRET }}
{{ end }}
EOF
        destination          = "${NOMAD_SECRETS_DIR}/proxy.env"
        env                  = true
        change_mode          = "restart"
        error_on_missing_key = true
      }

      # The running copies and the addresses of tailscale-proxy and the
      # scrapjack-tunnel copies, whose forwarding headers are believed. The server rereads this file, so
      # a change does not restart it. Nomad does the lookups, and the
      # container gets no Nomad token.
      #
      # One malformed line makes the server reject the whole file, and a
      # template error stops the task. So entries that do not fit are
      # skipped, among them copies without the index tag. Only IPv4
      # addresses are used, as in tailscale-proxy.
      template {
        data        = <<EOF
{{- $o := `(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])` -}}
{{- $ip := printf `^%s(\.%s){3}$` $o $o -}}
discovery 1
{{ range $s := nomadService "scrapjack" -}}
{{- if and (eq $s.JobID "scrapjack") (regexMatch $ip $s.Address) (ge $s.Port 1) (le $s.Port 65535) -}}
{{- range $s.Tags -}}
{{- if regexMatch `^index=[0-7]$` . -}}
server {{ add 1 (parseInt (trimPrefix `index=` .)) }} {{ $s.Address }}:{{ $s.Port }}{{ if regexMatch `^[A-Za-z0-9._-]{1,64}$` $s.AllocID }} {{ $s.AllocID }}{{ end }}
{{ end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{ range nomadService "tailscale-proxy" -}}
{{- if and (eq .JobID "tailscale-proxy") (regexMatch $ip .Address) -}}
proxy {{ .Address }}
{{ end -}}
{{- end -}}
{{ range nomadService "scrapjack-tunnel" -}}
{{- if and (eq .JobID "scrapjack-tunnel") (regexMatch $ip .Address) -}}
proxy {{ .Address }}
{{ end -}}
{{- end -}}
end
EOF
        destination = "local/discovery"
        change_mode = "noop"
        perms       = "0644"

        wait {
          min = "500ms"
          max = "2s"
        }
      }

      # On the task, so Nomad starts the grace period each time the process
      # starts. A group service starts it before the image pull and does not
      # start it again after a crash.
      service {
        name     = "scrapjack"
        port     = "http"
        provider = "nomad"
        # The server number minus one. tailscale-proxy and the other
        # copies read it from here.
        tags = ["index=${NOMAD_ALLOC_INDEX}"]

        check {
          type     = "http"
          path     = "/healthz"
          interval = "10s"
          timeout  = "2s"

          # A hung event loop keeps the process alive. Restart after about a
          # minute of failed checks, so a short stall does not end matches.
          #
          # The server builds its maps before it listens. Under a 1500 MHz
          # share that took about 21 s, about 47 s with half of it and about
          # 93 s with a quarter. Three minutes leaves room for a busy host
          # and for more maps later.
          check_restart {
            limit = 6
            grace = "3m"
          }
        }
      }

      resources {
        # One core of a Pi 5.
        cpu        = 2400
        memory     = 512
        memory_max = 1024
      }
    }
  }
}
