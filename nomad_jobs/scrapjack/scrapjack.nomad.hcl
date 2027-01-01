# Game server. One process serves the game and runs the matches in memory.
# Needs nomad/jobs/scrapjack/game/server with items username and token
# (a read-only registry token). Bump the numeric image tag to release.
job "scrapjack" {
  datacenters = ["homelab"]
  namespace   = "default"

  meta {
    version = "2026-12-31-v1"
  }

  group "game" {
    # Matches live in this one process.
    count = 1

    network {
      mode = "bridge"
      # A fixed port outside Nomad's dynamic range (20000-32000), so no other
      # job is handed this port while tailscale-proxy still points at it.
      port "http" {
        static = 18480
        to     = 8080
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
      driver         = "docker"
      kill_timeout   = "10s"
      shutdown_delay = "5s"

      # Read once at task start for the image pull. Not in the container env.
      secret "ghcr" {
        provider = "nomad"
        path     = "nomad/jobs/scrapjack/game/server"
      }

      config {
        image           = "ghcr.io/djschnei21/scrapjack:0.3.0"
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
        MAX_ROOMS      = "6"
        # Group matches running at once. One beside five duels uses about
        # half of this task's CPU. "0" turns group matches off.
        MAX_RAIDS       = "1"
        ALLOWED_ORIGINS = "https://scrapjack.whale-sidewinder.ts.net"

        # Peers whose X-Forwarded-For is believed. tailscale-proxy can run on
        # any client. From another client the container sees that client's
        # address. On the same client the CNI portmap plugin masquerades the
        # connection to the bridge gateway 172.26.64.1.
        TRUSTED_PROXIES = "172.26.64.1/32,192.168.68.51/32,192.168.68.64/32,192.168.68.52/32"
      }

      # On the task, so Nomad starts the grace period each time the process
      # starts. A group service starts it before the image pull and does not
      # start it again after a crash.
      service {
        name     = "scrapjack"
        port     = "http"
        provider = "nomad"

        check {
          type     = "http"
          path     = "/healthz"
          interval = "10s"
          timeout  = "2s"

          # A hung event loop keeps the process alive. Restart after about a
          # minute of failed checks, so a short stall does not end matches.
          #
          # The server builds its maps before it listens. Under this task's
          # CPU share that takes about 21 s, about 47 s with half the share
          # and about 93 s with a quarter. Three minutes leaves room for a
          # busy host and for more maps later.
          check_restart {
            limit = 6
            grace = "3m"
          }
        }
      }

      resources {
        cpu        = 1500
        memory     = 512
        memory_max = 1024
      }
    }
  }
}
