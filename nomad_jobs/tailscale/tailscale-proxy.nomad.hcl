job "tailscale-proxy" {
  datacenters = ["homelab"]
  namespace   = "default"

  meta {
    version = "2027-01-01-v4"
  }

  group "proxy" {
    volume "tailscale-proxy-state" {
      type            = "csi"
      read_only       = false
      attachment_mode = "file-system"
      access_mode     = "single-node-writer"
      source          = "tailscale-state"
    }

    network {
      mode = "bridge"
      port "health" {
        to = 8080
      }
    }

    task "render" {
      driver = "docker"

      lifecycle {
        hook    = "prestart"
        sidecar = true
      }

      config {
        image   = "python:3.12.14-alpine"
        command = "python"
        args    = ["-u", "/local/render.py"]
      }

      # Nomad lets any workload identity read services, so this token needs
      # no ACL policy. Exposing it also sets NOMAD_UNIX_ADDR, the task API
      # socket that render reads services from.
      identity {
        env         = true
        change_mode = "restart"
      }

      env {
        TS_TAILNET = "whale-sidewinder.ts.net"
      }

      template {
        # The game routes shared with scrapjack-tunnel, then the tailnet
        # sites. file() is read from the working directory, the repo root.
        data            = join("\n", [file("nomad_jobs/shared/game_routes.py"), file("nomad_jobs/tailscale/render.py")])
        destination     = "local/render.py"
        change_mode     = "restart"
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

      config {
        image      = "ghcr.io/tailscale/caddy-tailscale@sha256:d9607d404af12e76df51c5593412bf2a2185126cd2c63b48c6917881166cd3d8"
        entrypoint = ["/bin/sh", "-c"]
        args       = ["while [ ! -s /alloc/Caddyfile ]; do echo waiting for Caddyfile; sleep 2; done; exec caddy run --watch --config /alloc/Caddyfile --adapter caddyfile"]
        ports      = ["health"]
      }

      volume_mount {
        volume      = "tailscale-proxy-state"
        destination = "/data"
        read_only   = false
      }

      # Task-level path. A job or group path would let render read the key.
      template {
        data        = <<EOF
{{ with nomadVar "nomad/jobs/tailscale-proxy/proxy/caddy" }}
TS_AUTHKEY={{ .TS_AUTHKEY }}
TS_AUTHKEY_SCRAPJACK={{ .TS_AUTHKEY_SCRAPJACK }}
PROXY_SECRET={{ .PROXY_SECRET }}
{{ end }}
EOF
        destination          = "${NOMAD_SECRETS_DIR}/ts.env"
        env                  = true
        change_mode          = "restart"
        error_on_missing_key = true
      }

      resources {
        cpu    = 200
        memory = 256
      }

      service {
        name     = "tailscale-proxy"
        port     = "health"
        provider = "nomad"

        check {
          type     = "http"
          path     = "/"
          interval = "10s"
          timeout  = "2s"
        }
      }
    }
  }
}
