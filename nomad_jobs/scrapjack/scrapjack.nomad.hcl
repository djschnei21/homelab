# Game servers. Each client runs one copy. Every copy serves the game and
# runs its own matches in memory.
# Needs nomad/jobs/scrapjack/game/server with items username and token
# (a read-only registry token). Bump the numeric image tag to release.
job "scrapjack" {
  datacenters = ["homelab"]
  namespace   = "default"

  meta {
    version = "2027-01-01-v1"
    # A rolling update stalls while one copy has no client to run on.
    # scripts/reconcile-nomad.sh lowers count to the number of available
    # clients. The missing copy returns on the next reconcile after the
    # client is back.
    fit_count_to_nodes = "true"
  }

  group "game" {
    # One copy for each entry of SJ_PEERS.
    count = 3

    constraint {
      operator = "distinct_hosts"
      value    = "true"
    }

    network {
      mode = "bridge"
      # A fixed port outside Nomad's dynamic range (20000-32000). The other
      # copies and tailscale-proxy reach each copy at this fixed address.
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
      driver = "docker"
      # No shutdown_delay. Nothing reads this job's service entry, so the
      # delay would only keep sending players to a copy about to stop.
      kill_timeout = "10s"

      # Read once at task start for the image pull. Not in the container env.
      secret "ghcr" {
        provider = "nomad"
        path     = "nomad/jobs/scrapjack/game/server"
      }

      config {
        image           = "ghcr.io/djschnei21/scrapjack:0.4.0"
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
        # Limits for each copy.
        MAX_ROOMS = "6"
        # Group matches running at once. Two beside four duels use about
        # half of this task's CPU. "0" turns group matches off.
        MAX_RAIDS       = "2"
        ALLOWED_ORIGINS = "https://scrapjack.whale-sidewinder.ts.net"

        # pinode2, pinode3 and pinode4. The position is the server number.
        # Keep this list and its order equal to GAME_UPSTREAMS in
        # tailscale-proxy.
        SJ_PEERS = "192.168.68.51:18480,192.168.68.64:18480,192.168.68.52:18480"
        # The address Nomad gives this client's mapped ports: the first IPv4
        # address on the interface of the default route.
        SJ_SELF = "${attr.unique.network.ip-address}"
        # Where players reach each copy through tailscale-proxy.
        SJ_PUBLIC = "https://scrapjack.whale-sidewinder.ts.net/n/{n}"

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
