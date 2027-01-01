# The tailnet sites. Runs after nomad_jobs/shared/game_routes.py.

TAILNET = os.environ.get("TS_TAILNET", "whale-sidewinder.ts.net")
CADDY = "/alloc/Caddyfile"
# grafana, prometheus and scrapjack.
LOOKUPS = 3

def svc(name):
    data = instances(name)
    if not data:
        raise RuntimeError(f"no instances for {name}")
    inst = data[0]
    return inst["Address"], inst["Port"]

# The last address found for each other site. While one is missing, its
# site keeps that address, so the game routes still follow replaced servers.
known_sites = {}

def site_upstream(name):
    try:
        known_sites[name] = svc(name)
    except Exception as e:
        if name not in known_sites:
            raise
        missed.append(name)
        failed(f"{name} lookup", e)
        return known_sites[name]
    worked(f"{name} lookup")
    return known_sites[name]

def site(name, upstream):
    return f'''https://{name}.{TAILNET} {{
  bind tailscale/{name}
  reverse_proxy {upstream}
}}
'''

# The game site is shared with guests, so it gets tighter limits than the
# others. Caddy applies only the first matching servers block, so this one
# comes first and repeats the protocols.
GAME_SERVER = f"""  servers tailscale/scrapjack:443 {{
    protocols h1 h2
{indent(GAME_LIMITS, 4)}  }}
"""

# The site stays up with no servers.
def game_site(servers):
    return f"""https://scrapjack.{TAILNET} {{
  bind tailscale/scrapjack

{indent(GAME_GUARDS, 2)}
{indent(game_routes(servers), 2)}}}
"""

def render():
    missed.clear()
    grafana = site_upstream("grafana")
    prometheus = site_upstream("prometheus")
    extra = "\n" + game_site(current_servers())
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

# After a restart of this task, what the Caddyfile on disk holds counts as
# known.
def recall(text):
    global known_servers
    for name, ip, port in re.findall(r"^  bind tailscale/(grafana|prometheus)\n  reverse_proxy ([^\s:]+):([0-9]+)$", text, re.M):
        known_sites[name] = (ip, int(port))
    known_servers = written_servers(text)

if __name__ == "__main__":
    main()
