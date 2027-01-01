job "tailscale-proxy" {
  datacenters = ["homelab"]
  namespace   = "default"

  meta {
    version = "2027-01-01-v2"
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

# The game servers on pinode2, pinode3 and pinode4, in the order of SJ_PEERS
# in the scrapjack job. The list is fixed, so a game server that restarts
# leaves the Caddyfile unchanged.
GAME_UPSTREAMS = (
    "192.168.68.51:18480",
    "192.168.68.64:18480",
    "192.168.68.52:18480",
)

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

# Caddy replaces X-Forwarded-For by default. X-Real-IP is overwritten. Other
# client address headers are dropped, and so are the X-SJ-* headers that only
# the proxy and the game servers set. The timeouts end once response headers
# arrive, so WebSockets stay open. stream_close_delay keeps matches connected
# when a move of another site reloads Caddy. Every route of the game site
# uses these settings.
GAME_PROXY = """header_up X-Real-IP {remote_host}
header_up -Forwarded
header_up -X-Client-IP
header_up -X-Cluster-Client-IP
header_up -True-Client-IP
header_up -CF-Connecting-IP
header_up -Fastly-Client-IP
header_up -X-SJ-*
header_up -Tailscale-*
stream_close_delay 1h
transport http {
  dial_timeout 3s
  response_header_timeout 30s
}
"""

# The first healthy server is the front. lb_policy first would retry the
# same server, so fail_duration sets aside a server that refuses a
# connection and the retry goes to the next one. Two failed checks in a row
# take a server out, so one slow answer does not move the front.
GAME_FRONT = """lb_policy first
lb_try_duration 5s
fail_duration 10s
max_fails 1
health_uri /healthz
health_interval 3s
health_timeout 2s
health_fails 2
"""

def indent(text, n):
    return "".join(" " * n + line if line.strip() else line for line in text.splitlines(True))

def game_proxy(upstreams, extra=""):
    return f"reverse_proxy {' '.join(upstreams)} {{\n{indent(extra + GAME_PROXY, 2)}}}\n"

# /n/<number>/<process>/<room> carries match connections to that server.
def game_node(n, upstream):
    return f"""handle_path /n/{n}/* {{
  @room{n} {{
    method GET
    header_regexp Connection "(?i)(^|[ ,])upgrade($|[ ,])"
    header_regexp Upgrade (?i)^websocket$
    path_regexp ^/[A-Za-z0-9_-]{{1,64}}/[A-Za-z0-9_-]{{1,64}}$
    not path /healthz/* /peer/*
  }}
  handle @room{n} {{
{indent(game_proxy([upstream]), 4)}  }}
  handle {{
    respond 404
  }}
}}

"""

# /healthz is for direct checks and /peer is for traffic between game
# servers. Each default response header has its own line, because one block
# would apply them only when all are missing.
GAME_SITE = """https://scrapjack.TAILNET {
  bind tailscale/scrapjack

  @hidden path /healthz /healthz/* /peer /peer/*
  handle @hidden {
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

ROUTES  @nodes path /n /n/*
  handle @nodes {
    respond 404
  }

  handle {
FRONT  }
}
"""

def game_site():
    routes = "".join(game_node(n, u) for n, u in enumerate(GAME_UPSTREAMS, 1))
    front = game_proxy(GAME_UPSTREAMS, GAME_FRONT)
    return (GAME_SITE.replace("TAILNET", TAILNET)
            .replace("ROUTES", indent(routes, 2))
            .replace("FRONT", indent(front, 4)))

def render():
    grafana = svc("grafana")
    prometheus = svc("prometheus")
    extra = "\n" + game_site()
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
