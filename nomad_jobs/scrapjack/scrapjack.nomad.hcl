# Game server. One process serves the game and runs the matches in memory.
# Needs nomad/jobs/scrapjack/game/server with items username and token
# (a read-only registry token). Bump the numeric image tag to release.
job "scrapjack" {
  datacenters = ["homelab"]
  namespace   = "default"

  meta {
    version = "2026-12-30-v1"
  }

  group "game" {
    # Matches live in this one process.
    count = 1

    network {
      mode = "bridge"
      port "http" {
        to = 8080
      }
    }

    update {
      max_parallel      = 1
      health_check      = "checks"
      min_healthy_time  = "10s"
      healthy_deadline  = "3m"
      progress_deadline = "5m"
      auto_revert       = true
    }

    service {
      name     = "scrapjack"
      port     = "http"
      provider = "nomad"

      check {
        type     = "http"
        path     = "/healthz"
        interval = "10s"
        timeout  = "2s"
      }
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
        image           = "ghcr.io/djschnei21/scrapjack:0.1.0"
        ports           = ["http"]
        init            = true
        readonly_rootfs = true
        cap_drop        = ["all"]
        security_opt    = ["no-new-privileges"]

        auth {
          server_address = "ghcr.io"
          username       = "${secret.ghcr.username}"
          password       = "${secret.ghcr.token}"
        }
      }

      env {
        # Keep the V8 heap below memory_max.
        NODE_OPTIONS = "--max-old-space-size=768"
      }

      resources {
        cpu        = 1500
        memory     = 512
        memory_max = 1024
      }
    }
  }
}
