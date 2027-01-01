# Shared by the render tasks of tailscale-proxy and scrapjack-tunnel. Each
# job joins this file with its own render script into one program. That
# script sets CADDY and LOOKUPS and defines render(), game_site() and
# recall(), and may replace GAME_CLIENT and GAME_DROP.
import http.client, ipaddress, json, os, re, socket, tempfile, time

# Nomad's task API socket, such as unix:///secrets/api.sock.
API = os.environ.get("NOMAD_UNIX_ADDR", "")
TOKEN = os.environ.get("NOMAD_TOKEN", "")
POLL = 2
# While every lookup fails, the pause doubles up to this many seconds.
MAX_POLL = 10
# A repeated error is logged again after this many seconds.
QUIET = 300

class UnixConnection(http.client.HTTPConnection):
    def __init__(self, path):
        super().__init__("localhost", timeout=5)
        self.path = path

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(self.timeout)
        self.sock.connect(self.path)

def socket_path():
    if not API.startswith("unix:///"):
        raise RuntimeError("NOMAD_UNIX_ADDR is not a unix socket address")
    return API[len("unix://"):]

def instances(name):
    conn = UnixConnection(socket_path())
    try:
        conn.request("GET", f"/v1/service/{name}?namespace=default", headers={"X-Nomad-Token": TOKEN})
        r = conn.getresponse()
        body = r.read()
        if r.status != 200:
            raise RuntimeError(f"lookup of {name} answered {r.status}")
    finally:
        conn.close()
    data = json.loads(body)
    if not isinstance(data, list):
        raise RuntimeError(f"lookup of {name} gave no list")
    return data

# Logs the first of a run of errors, then one line every QUIET seconds, and
# one line when it works again.
errors = {}

def failed(what, e):
    now = time.monotonic()
    seen = errors.get(what)
    if seen is None:
        errors[what] = [now, 0, 1]
        print(f"{what} error:", e, flush=True)
        return
    seen[1] += 1
    seen[2] += 1
    if now - seen[0] >= QUIET:
        print(f"{what} error ({seen[1]} more):", e, flush=True)
        seen[0], seen[1] = now, 0

def worked(what):
    seen = errors.pop(what, None)
    if seen:
        print(f"{what} works again after {seen[2]} errors", flush=True)

# Lookups that failed in this round.
missed = []

# Number of game server slots. Keep it equal to SJ_SERVERS in the scrapjack
# job.
GAME_SERVERS = 3
GAME_TAG = re.compile(r"index=([0-7])")
GAME_ID = re.compile(r"[A-Za-z0-9._-]{1,64}")
GAME_IP = re.compile(r"[0-9.]{7,15}")

# "ip:port" of a catalog entry, or None. The result goes into the Caddyfile.
def game_upstream(ip, port):
    if not isinstance(ip, str) or not GAME_IP.fullmatch(ip):
        return None
    try:
        ip = str(ipaddress.IPv4Address(ip))
    except ValueError:
        return None
    if type(port) is not int or not 1 <= port <= 65535:
        return None
    return f"{ip}:{port}"

# [(number, "ip:port")] in ascending order. The rules for duplicates are the
# ones the game servers apply: for one number the greatest id wins, then the
# greatest address text, and an address shared by two numbers stays with the
# lower one.
def game_servers(data):
    best = {}
    for inst in data:
        if not isinstance(inst, dict) or inst.get("JobID") != "scrapjack":
            continue
        upstream = game_upstream(inst.get("Address"), inst.get("Port"))
        tags = inst.get("Tags")
        if upstream is None or not isinstance(tags, list):
            continue
        ident = inst.get("AllocID")
        if not isinstance(ident, str) or not GAME_ID.fullmatch(ident):
            ident = ""
        for tag in tags:
            m = GAME_TAG.fullmatch(tag) if isinstance(tag, str) else None
            if not m:
                continue
            n = int(m.group(1)) + 1
            if n <= GAME_SERVERS and (n not in best or (ident, upstream) > best[n]):
                best[n] = (ident, upstream)
    servers, taken = [], set()
    for n in sorted(best):
        upstream = best[n][1]
        if upstream not in taken:
            taken.add(upstream)
            servers.append((n, upstream))
    return servers

# The servers of the last lookup that worked. None before the first one.
known_servers = None

def current_servers():
    global known_servers
    try:
        known_servers = game_servers(instances("scrapjack"))
    except Exception as e:
        # With nothing known yet, leave any earlier Caddyfile alone.
        if known_servers is None:
            raise
        missed.append("scrapjack")
        failed("scrapjack lookup", e)
        return known_servers
    worked("scrapjack lookup")
    return known_servers

# Limits for a game site. No write timeout: it would cut off large
# downloads.
GAME_LIMITS = """max_header_size 16KiB
timeouts {
  read_header 10s
  read_body 15s
  idle 2m
}
"""

# The address of the player. Caddy replaces X-Forwarded-For by default.
# X-Real-IP is overwritten.
GAME_CLIENT = """header_up X-Real-IP {remote_host}
"""

# Other client address headers are dropped.
GAME_DROP = """header_up -Forwarded
header_up -X-Client-IP
header_up -X-Cluster-Client-IP
header_up -True-Client-IP
header_up -CF-Connecting-IP
header_up -Fastly-Client-IP
header_up -Tailscale-*
"""

# X-SJ-Proxy proves to the game servers that a proxy sent the request. Caddy
# reads the secret from its own environment, so it is never in this file.
# The timeouts end once response headers arrive, so WebSockets stay open.
# stream_close_delay keeps matches connected when a change of servers or
# another site reloads Caddy. Every route of the game site uses these
# settings.
GAME_PROXY = """header_up X-SJ-Proxy {env.PROXY_SECRET}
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
    return f"reverse_proxy {' '.join(upstreams)} {{\n{indent(extra + GAME_CLIENT + GAME_DROP + GAME_PROXY, 2)}}}\n"

# /n/<number>/<process>/<room> carries match connections to that server.
def game_node(n, upstream):
    return f"""handle_path /n/{n}/* {{
  @room{n} {{
    method GET
    header_regexp Connection "(?i)(^|[ ,])upgrade($|[ ,])"
    header_regexp Upgrade (?i)^websocket$
    path_regexp ^/[A-Za-z0-9_-]{{1,64}}/[A-Za-z0-9_-]{{1,64}}$
    not path /healthz/* /peer/* /metrics/*
  }}
  handle @room{n} {{
{indent(game_proxy([upstream]), 4)}  }}
  handle {{
    respond 404
  }}
}}

"""

# /healthz and /metrics are for direct checks and /peer is for traffic
# between game servers. Only the proxy and the game servers set X-SJ-*
# headers. They are stripped here, because the same wildcard inside
# reverse_proxy would strip X-SJ-Proxy too. Each default response header has
# its own line, because one block would apply them only when all are missing.
#
# A body declared larger than 64 KiB is refused up front. request_body would
# cut a body off mid-stream, which Caddy counts against the game server, so a
# few such requests would set every server aside. Cloudflare may forward
# bodies without a length. The game servers enforce their own, lower limit
# on those.
GAME_GUARDS = """request_header -X-SJ-*

@hidden path /healthz /healthz/* /peer /peer/* /metrics /metrics/*
handle @hidden {
  respond 404
}

@oversized expression `{http.request.header.Content-Length}.matches("^[0-9]+$") && int({http.request.header.Content-Length}) > 65536`
handle @oversized {
  respond 413
}

header {
  -Server
  -X-Powered-By
}
header ?X-Content-Type-Options nosniff
header ?Referrer-Policy same-origin
header ?X-Frame-Options SAMEORIGIN
"""

# With no servers the /n/ paths fall through to the 404 below them.
def game_routes(servers):
    routes = "".join(game_node(n, u) for n, u in servers)
    front = game_proxy([u for _, u in servers], GAME_FRONT) if servers else "respond 503\n"
    return routes + f"""@nodes path /n /n/*
handle @nodes {{
  respond 404
}}

handle {{
{indent(front, 2)}}}
"""

# Caddy never reads a half-written file.
def write(text):
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(CADDY), prefix=".Caddyfile.")
    try:
        with os.fdopen(fd, "w") as f:
            f.write(text)
        os.chmod(tmp, 0o644)
        os.replace(tmp, CADDY)
    except BaseException:
        os.unlink(tmp)
        raise

def written():
    try:
        with open(CADDY) as f:
            return f.read()
    except (OSError, ValueError):
        return None

# The game servers a Caddyfile routes to.
def written_servers(text):
    servers = []
    for n, ip, port in re.findall(r"^  handle_path /n/([1-8])/\* \{\n(?:  .*\n)*? +reverse_proxy ([0-9.]+):([0-9]+) \{$", text, re.M):
        upstream = game_upstream(ip, int(port))
        if upstream and int(n) <= GAME_SERVERS:
            servers.append((int(n), upstream))
    return servers

def main():
    socket_path()
    last = written()
    if last:
        recall(last)
    pause = POLL
    while True:
        try:
            caddy = render()
            worked("render")
            if caddy != last:
                write(caddy)
                last = caddy
                print("wrote upstreams, game servers:", " ".join(f"{n}={u}" for n, u in known_servers) or "none", flush=True)
            pause = min(pause * 2, MAX_POLL) if len(missed) == LOOKUPS else POLL
        except Exception as e:
            failed("render", e)
            pause = min(pause * 2, MAX_POLL)
        time.sleep(pause)
