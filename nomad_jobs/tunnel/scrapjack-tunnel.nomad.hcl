# Public access to the game through a Cloudflare Tunnel. Two copies on
# different clients dial out to Cloudflare, which sends each request to
# either one. cloudflared hands requests to Caddy inside the same network
# namespace, and Caddy routes them to the game servers.
#
# Needs the secrets that scripts/scrapjack-secrets.sh stores and the public
# hostname in nomad_jobs/tunnel/hostname. The tunnel's route to
# http://localhost:8080 is set in the Cloudflare dashboard.

locals {
  # file() is read from the working directory, the repo root.
  public_host = trimspace(file("nomad_jobs/tunnel/hostname"))
}

job "scrapjack-tunnel" {
  datacenters = ["homelab"]
  namespace   = "default"

  meta {
    version = "2027-01-01-v1"
    # scripts/reconcile-nomad.sh lowers count to the number of available
    # clients.
    fit_count_to_nodes = "true"
  }

  group "edge" {
    # Set to 0 to switch public access off. Deleting this file would leave
    # the job running.
    count = 2

    constraint {
      operator = "distinct_hosts"
      value    = "true"
    }

    network {
      mode = "cni/sj-tunnel"
      # The only port reachable from outside the group. Its address also
      # tells the game servers where this proxy calls from.
      port "metrics" {
        to = 2000
      }
    }

    # One copy at a time, so the other keeps serving.
    update {
      max_parallel      = 1
      health_check      = "checks"
      min_healthy_time  = "10s"
      healthy_deadline  = "3m"
      progress_deadline = "6m"
      auto_revert       = true
    }

    task "render" {
      driver = "docker"
      user   = "65534:65534"

      lifecycle {
        hook    = "prestart"
        sidecar = true
      }

      config {
        image   = "python:3.12.14-alpine"
        command = "python"
        args    = ["-u", "-B", "/local/render.py"]

        init            = true
        readonly_rootfs = true
        cap_drop        = ["all"]
        security_opt    = ["no-new-privileges"]
        pids_limit      = 128
        oom_score_adj   = 500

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
      }

      logs {
        max_files     = 3
        max_file_size = 5
      }

      # Any workload identity may read services. Exposing it also sets
      # NOMAD_UNIX_ADDR, the task API socket.
      identity {
        env         = true
        change_mode = "restart"
      }

      env {
        SJ_HOSTNAME = local.public_host
      }

      # The game routes shared with tailscale-proxy, then the public site.
      template {
        data            = join("\n", [file("nomad_jobs/shared/game_routes.py"), file("nomad_jobs/tunnel/render.py")])
        destination     = "local/render.py"
        change_mode     = "restart"
        perms           = "0644"
        left_delimiter  = "[["
        right_delimiter = "]]"
      }

      resources {
        cpu    = 50
        memory = 64
      }
    }

    task "caddy" {
      driver = "docker"
      user   = "65534:65534"

      # Starts before cloudflared and stops after it.
      lifecycle {
        hook    = "prestart"
        sidecar = true
      }

      config {
        image   = "caddy:2.11.9-alpine"
        command = "/bin/sh"
        args    = ["-c", "while [ ! -s /alloc/data/Caddyfile ]; do echo waiting for Caddyfile; sleep 1; done; exec caddy run --watch --config /alloc/data/Caddyfile --adapter caddyfile"]

        init            = true
        readonly_rootfs = true
        cap_drop        = ["all"]
        security_opt    = ["no-new-privileges"]
        pids_limit      = 128
        oom_score_adj   = 500

        # Socket buffers count against the memory of the task that fills
        # them. Left to grow to megabytes, about thirty parallel downloads
        # of a large file exhaust Caddy's memory. These limits hold for the
        # whole group's network and still carry far more than a home uplink.
        sysctl = {
          "net.ipv4.tcp_wmem" = "4096 16384 262144"
          "net.ipv4.tcp_rmem" = "4096 65536 262144"
        }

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
      }

      logs {
        max_files     = 3
        max_file_size = 5
      }

      env {
        # The root filesystem is read-only.
        XDG_DATA_HOME   = "${NOMAD_TASK_DIR}"
        XDG_CONFIG_HOME = "${NOMAD_TASK_DIR}"
      }

      # Caddy reads the secret from its environment, so the Caddyfile and
      # the render task never hold it.
      template {
        data                 = <<EOF
{{ with nomadVar "nomad/jobs/scrapjack-tunnel/edge/caddy" }}
PROXY_SECRET={{ .PROXY_SECRET }}
{{ end }}
EOF
        destination          = "${NOMAD_SECRETS_DIR}/proxy.env"
        env                  = true
        change_mode          = "restart"
        error_on_missing_key = true
      }

      resources {
        cpu    = 300
        memory = 128
        # Headroom for many downloads in flight.
        memory_max = 384
      }
    }

    task "cloudflared" {
      driver = "docker"
      # The image's own user.
      user = "65532:65532"
      # Longer than --grace-period below.
      kill_timeout = "15s"

      config {
        # Raise this a few times a year. Cloudflare supports releases for
        # about a year.
        image = "cloudflare/cloudflared:2026.12.2"
        ports = ["metrics"]
        args = [
          "tunnel",
          "--no-autoupdate",
          "--metrics", ":2000",
          "--edge-ip-version", "4",
          "--grace-period", "10s",
          "--management-diagnostics=false",
          "run",
          "--token-file", "/secrets/tunnel-token",
        ]

        init            = true
        readonly_rootfs = true
        cap_drop        = ["all"]
        security_opt    = ["no-new-privileges"]
        pids_limit      = 128
        oom_score_adj   = 500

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
      }

      logs {
        max_files     = 3
        max_file_size = 5
      }

      template {
        data                 = <<EOF
{{ with nomadVar "nomad/jobs/scrapjack-tunnel/edge/cloudflared" }}{{ .TUNNEL_TOKEN }}{{ end }}
EOF
        destination          = "secrets/tunnel-token"
        change_mode          = "restart"
        error_on_missing_key = true
        perms                = "0400"
        uid                  = 65532
        gid                  = 65532
      }

      resources {
        cpu    = 300
        memory = 128
        # Headroom for many downloads in flight.
        memory_max = 384
      }

      service {
        name     = "scrapjack-tunnel"
        port     = "metrics"
        provider = "nomad"

        # /ready fails while Cloudflare is unreachable. Restarting would
        # not help, so there is no check_restart.
        check {
          type     = "http"
          path     = "/ready"
          interval = "10s"
          timeout  = "2s"
        }
      }
    }
  }
}
