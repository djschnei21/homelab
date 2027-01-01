# The public game site behind cloudflared. Runs after
# nomad_jobs/shared/game_routes.py.

# The one hostname this site answers for, from nomad_jobs/tunnel/hostname.
# Tailnet names belong to tailscale-proxy.
HOSTNAME = os.environ.get("SJ_HOSTNAME", "")
HOST_FORM = re.compile(r"(?=.{4,200}$)(?!.*\.ts\.net$)(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?")
CADDY = "/alloc/data/Caddyfile"
LOOKUPS = 1
# cloudflared reaches Caddy here, inside the group's network namespace.
LISTEN_HOST = "localhost"
LISTEN_PORT = 8080

def check_hostname():
    if not HOST_FORM.fullmatch(HOSTNAME):
        raise SystemExit("SJ_HOSTNAME is not a lowercase hostname")

# One bare IPv4 or IPv6 address, with no port, zone, brackets or list.
def address_form():
    o = "(?:25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])"
    v4 = rf"{o}(?:\.{o}){{3}}"
    h = "[0-9A-Fa-f]{1,4}"

    def exactly(n):
        return ":".join([h] * n) if n < 3 else f"(?:{h}:){{{n - 1}}}{h}"

    forms = [v4, exactly(8), f"(?:{h}:){{6}}{v4}"]
    # "::" stands for one or more groups of zeros.
    for left in range(8):
        head = exactly(left) if left else ""
        right = 7 - left
        forms.append(f"{head}::" + (f"(?:(?:{h}:){{0,{right - 1}}}{h})?" if right else ""))
        if left < 6:
            forms.append(f"{head}::(?:{h}:){{0,{5 - left}}}{v4}")
    return "^(?:" + "|".join(forms) + ")$"

ADDRESS_FORM = address_form()

# Players reach Cloudflare over https at HOSTNAME, whatever the request says.
GAME_CLIENT = f"""header_up Host {HOSTNAME}
header_up X-Forwarded-For {{http.vars.player}}
header_up X-Real-IP {{http.vars.player}}
header_up X-Forwarded-Proto https
header_up X-Forwarded-Host {HOSTNAME}
"""
GAME_DROP += """header_up -X-Originating-IP
header_up -X-Remote-IP
header_up -X-Remote-Addr
header_up -Client-IP
header_up -Proxy-Client-IP
header_up -WL-Proxy-Client-IP
header_up -X-Original-Forwarded-For
header_up -X-Azure-ClientIP
header_up -X-Envoy-External-Address
"""

# Caddy runs vars first, then header, then request_header, then the handle
# blocks in this order. The player's address is copied out before the CF-*
# headers go. A repeated header arrives joined by a comma and is refused.
#
# no-transform keeps Cloudflare from adding scripts to the page. The game
# server's own caching rules stay. Deferred header blocks apply from the
# last to the first, so the default below comes first.
PUBLIC_GUARDS = f"""vars player {{http.request.header.CF-Connecting-IP}}

request_header -Cookie
request_header -CF-*
request_header -CDN-Loop
request_header -X-Forwarded-*

header {{
  -Set-Cookie
  X-Robots-Tag "noindex, nofollow"
}}
header {{
  match header Content-Type text/html*
  Cache-Control "^(.*?)(?:,? *no-transform)?$" "${{1}}, no-transform"
  Cache-Control "^, " ""
}}
header {{
  match header Content-Type text/html*
  ?Cache-Control no-transform
}}

@stranger {{
  not vars_regexp player `{ADDRESS_FORM}`
}}
handle @stranger {{
  respond 400
}}

@unused {{
  not method GET HEAD
  not {{
    method POST
    vars_regexp {{http.request.orig_uri}} `^/matchmake/[A-Za-z0-9_/-]*(?:[?]|$)`
  }}
}}
handle @unused {{
  respond 405
}}

@upgrade {{
  header Upgrade *
  not path /n/*
}}
handle @upgrade {{
  respond 404
}}
"""

def game_site(servers):
    check_hostname()
    body = f"bind {LISTEN_HOST}\n\n" + PUBLIC_GUARDS + "\n" + GAME_GUARDS + "\n" + game_routes(servers)
    return f"http://{HOSTNAME}:{LISTEN_PORT} {{\n{indent(body, 2)}}}\n"

# No access log. Errors Caddy logs leave out the request, whose query string
# can hold a seat's token. The admin API is off; caddy run --watch needs none.
def render():
    missed.clear()
    check_hostname()
    site = game_site(current_servers())
    return f"""{{
  admin off
  persist_config off
  auto_https off
  log default {{
    format filter {{
      request delete
    }}
  }}
  servers {{
    protocols h1
{indent(GAME_LIMITS, 4)}  }}
}}

{site}
http://:{LISTEN_PORT} {{
  bind {LISTEN_HOST}
  header -Server
  respond 421
}}
"""

def recall(text):
    global known_servers
    known_servers = written_servers(text)

if __name__ == "__main__":
    check_hostname()
    main()
