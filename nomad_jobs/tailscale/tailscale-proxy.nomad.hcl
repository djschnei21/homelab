job "tailscale-proxy" {
  datacenters = ["homelab"]
  namespace   = "default"

  meta {
    version = "2027-01-01-v1"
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
      # no ACL policy.
      identity {
        env         = true
        change_mode = "restart"
      }

      env {
        NOMAD_API  = "http://192.168.68.65:4646"
        TS_TAILNET = "whale-sidewinder.ts.net"
      }

      template {
        data        = <<EOF
import json, os, time, urllib.request

API = os.environ.get("NOMAD_API", "http://192.168.68.65:4646")
TOKEN = os.environ.get("NOMAD_TOKEN", "")
TAILNET = os.environ.get("TS_TAILNET", "whale-sidewinder.ts.net")
CADDY = "/alloc/Caddyfile"

def svc(name):
    url = f"{API}/v1/service/{name}?namespace=default"
    req = urllib.request.Request(url, headers={"X-Nomad-Token": TOKEN})
    with urllib.request.urlopen(req, timeout=5) as r:
        data = json.load(r)
    if not data:
        raise RuntimeError(f"no instances for {name}")
    inst = data[0]
    return inst["Address"], inst["Port"]

# The game site is optional. While its service is missing, keep the last
# address, or leave the site out, so the other sites keep updating.
game_last = None

def game_svc():
    global game_last
    try:
        game_last = svc("scrapjack")
    except Exception as e:
        print(f"scrapjack lookup failed: {e}", flush=True)
    return game_last

def site(name, upstream):
    return f'''https://{name}.{TAILNET} {{
  bind tailscale/{name}
  reverse_proxy {upstream}
}}
'''

# The game site is shared with guests, so it gets tighter limits than the
# others. Caddy applies only the first matching servers block, so this one
# comes first and repeats the protocols. No write timeout: it would cut off
# large downloads.
GAME_SERVER = """  servers tailscale/scrapjack:443 {
    protocols h1 h2
    max_header_size 16KiB
    timeouts {
      read_header 10s
      read_body 15s
      idle 2m
    }
  }
"""

# /healthz is for Nomad's direct check. Caddy replaces X-Forwarded-For by
# default. X-Real-IP is overwritten and other client address headers are
# dropped. Each default response header has its own line, because one block
# would apply them only when all are missing. The timeouts end once response
# headers arrive, so WebSockets stay open. stream_close_delay keeps matches
# connected when a move of another site reloads Caddy.
GAME_SITE = """https://scrapjack.TAILNET {
  bind tailscale/scrapjack

  @health path /healthz /healthz/*
  handle @health {
    respond 404
  }

  request_body {
    max_size 64KiB
  }

  header {
    -Server
    -X-Powered-By
  }
  header ?X-Content-Type-Options nosniff
  header ?Referrer-Policy same-origin
  header ?X-Frame-Options SAMEORIGIN

  reverse_proxy UPSTREAM {
    header_up X-Real-IP {remote_host}
    header_up -Forwarded
    header_up -X-Client-IP
    header_up -X-Cluster-Client-IP
    header_up -True-Client-IP
    header_up -CF-Connecting-IP
    header_up -Fastly-Client-IP
    header_up -X-SJ-Proxy
    header_up -Tailscale-*
    stream_close_delay 1h
    transport http {
      dial_timeout 3s
      response_header_timeout 30s
    }
  }
}
"""

def game_site(upstream):
    return GAME_SITE.replace("TAILNET", TAILNET).replace("UPSTREAM", upstream)

def render():
    grafana = svc("grafana")
    prometheus = svc("prometheus")
    game = game_svc()
    extra = "\n" + game_site(f"{game[0]}:{game[1]}") if game else ""
    return f'''{{
  auto_https disable_redirects
{GAME_SERVER}  servers {{
    protocols h1 h2
  }}
  tailscale {{
    auth_key {{env.TS_AUTHKEY}}
    ephemeral false
    state_dir /data/caddy-ts
    tags tag:homelab

    grafana {{
      hostname grafana
      state_dir /data/caddy-ts/grafana
    }}
    prometheus {{
      hostname prometheus
      state_dir /data/caddy-ts/prometheus
    }}
    scrapjack {{
      hostname scrapjack
      state_dir /data/caddy-ts/scrapjack
      auth_key {{env.TS_AUTHKEY_SCRAPJACK}}
      tags tag:scrapjack
    }}
  }}
}}

:8080 {{
  respond "ok"
}}

{site("grafana", f"{grafana[0]}:{grafana[1]}")}
{site("prometheus", f"{prometheus[0]}:{prometheus[1]}")}
{extra}'''

def main():
    last = None
    while True:
        try:
            caddy = render()
            if caddy != last:
                with open(CADDY, "w") as f:
                    f.write(caddy)
                last = caddy
                print("wrote upstreams", flush=True)
        except Exception as e:
            print("render error:", e, flush=True)
        time.sleep(10)

if __name__ == "__main__":
    main()
EOF
        destination = "local/render.py"
        change_mode = "restart"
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
{{ end }}
EOF
        destination = "${NOMAD_SECRETS_DIR}/ts.env"
        env         = true
        change_mode = "restart"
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
