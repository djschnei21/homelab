#!/usr/bin/env bash
# Checks the scrapjack-tunnel job, the public hostname, the shared game
# routes and the metrics around them. No cluster. With caddy on PATH the
# rendered sites are also served for real.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

exec python3 -B - "$ROOT" <<'PY'
import contextlib, http.client, http.server, io, ipaddress, json, os, random, re, shutil, socket, subprocess, sys, tempfile, threading, time, traceback, types

ROOT = sys.argv[1]
TUNNEL = "nomad_jobs/tunnel/scrapjack-tunnel.nomad.hcl"
GAME = "nomad_jobs/scrapjack/scrapjack.nomad.hcl"
TAIL = "nomad_jobs/tailscale/tailscale-proxy.nomad.hcl"
PROM = "nomad_jobs/observability/prometheus.nomad.hcl"
HOSTFILE = "nomad_jobs/tunnel/hostname"
SHARED = "nomad_jobs/shared/game_routes.py"
DASHBOARDS = "grafana/dashboards"
DASH = f"{DASHBOARDS}/scrapjack.json"

passed = failed = 0

def check(name):
    def wrap(fn):
        global passed, failed
        try:
            fn()
            print(f"ok {name}")
            passed += 1
        except Exception as e:
            print(f"FAIL {name}: {e!r}\n{traceback.format_exc(limit=-3)}", file=sys.stderr)
            failed += 1
        return fn
    return wrap

def read(p):
    with open(os.path.join(ROOT, p), errors="replace") as f:
        return f.read()

HEREDOC = re.compile(r"<<(\w+)\n(.*?)^\1$", re.M | re.S)

def hcl(text):
    """The HCL alone, without comments and heredocs."""
    return "".join(l for l in HEREDOC.sub("HEREDOC", text).splitlines(True) if not l.lstrip().startswith(("#", "//"))) + "\n"

def block(text, header):
    hits = re.findall(rf"^( *){re.escape(header)} \{{\n(.*?)^\1\}}$", text, re.M | re.S)
    assert len(hits) == 1, f"want one {header} block, found {len(hits)}"
    return hits[0][1]

def blocks(text, header):
    return [b for _, b in re.findall(rf"^( *){re.escape(header)} \{{\n(.*?)^\1\}}$", text, re.M | re.S)]

def val(text, key):
    hits = re.findall(rf"^\s*{key}\s*=\s*(.+?)\s*$", text, re.M)
    assert len(hits) == 1, f"want one {key}, found {len(hits)}"
    v = hits[0]
    return v[1:-1] if v.startswith('"') and v.endswith('"') and v.count('"') == 2 else v

def has(text, key):
    return re.search(rf"^\s*{key}\s*(=|\{{)", text, re.M) is not None

tunnel, game, tail, prom = (read(p) for p in (TUNNEL, GAME, TAIL, PROM))
T, G, S, P = map(hcl, (tunnel, game, tail, prom))
tasks = {n: block(tunnel, f'task "{n}"') for n in ("render", "caddy", "cloudflared")}
H = {n: hcl(b) for n, b in tasks.items()}

def parts(job):
    job = read(job)
    line = val(block(hcl(job), 'task "render"'), "data")
    m = re.fullmatch(r'join\("\\n", \[(.*)\]\)', line)
    assert m, line
    return re.findall(r'file\("([^"]+)"\)', m.group(1))

def load(job, **env):
    src = "\n".join(read(p) for p in parts(job))
    mod = types.ModuleType("render")
    old = dict(os.environ)
    os.environ.update(env)
    try:
        exec(compile(src, job, "exec"), mod.__dict__)
    finally:
        os.environ.clear()
        os.environ.update(old)
    return mod

def entry(i, ip, port, job="scrapjack"):
    return {"JobID": job, "AllocID": f"a{i}", "Tags": [f"index={i}"], "Address": ip, "Port": port}

THREE = [entry(0, "10.0.0.2", 20001), entry(1, "10.0.0.3", 20002), entry(2, "10.0.0.4", 20003)]

def catalog(r, servers):
    cat = {"scrapjack": list(servers), "grafana": [{"Address": "10.0.0.1", "Port": 3000}], "prometheus": [{"Address": "10.0.0.1", "Port": 9090}]}
    def instances(name):
        got = cat[name]
        if isinstance(got, Exception):
            raise got
        return got
    r.instances = instances
    return cat

HOST = "play.scrapjack.dev"
pub = load(TUNNEL, SJ_HOSTNAME=HOST)
priv = load(TAIL, TS_TAILNET="example.ts.net")

# ---- the job

@check("tunnel job keeps its names")
def _():
    assert re.findall(r'^\s*(?:job|group|task) "([^"]+)"', T, re.M) == ["scrapjack-tunnel", "edge", "render", "caddy", "cloudflared"]
    assert val(T, "namespace") == "default"

@check("tunnel runs two copies on distinct hosts, or none")
def _():
    assert val(T, "count") in ("0", "1", "2")
    assert val(block(T, "meta"), "fit_count_to_nodes") == "true"
    c = block(T, "constraint")
    assert val(c, "operator") == "distinct_hosts" and val(c, "value") == "true"
    assert val(block(T, "update"), "max_parallel") == "1"

@check("tunnel is applied after the jobs it serves")
def _():
    assert max(GAME, TAIL, PROM) < TUNNEL

@check("tunnel maps only the metrics port on its own network")
def _():
    n = block(T, "network")
    assert val(n, "mode") == "cni/sj-tunnel"
    assert re.findall(r'port "(\w+)"', n) == ["metrics"]
    assert val(n, "to") == "2000" and not has(n, "static")
    assert val(H["cloudflared"], "ports") == '["metrics"]'
    assert not has(H["render"], "ports") and not has(H["caddy"], "ports")

@check("images are pinned")
def _():
    assert re.fullmatch(r"cloudflare/cloudflared:20\d\d\.\d{1,2}\.\d+", val(H["cloudflared"], "image"))
    assert re.fullmatch(r"caddy:2\.\d+\.\d+-alpine", val(H["caddy"], "image"))
    assert re.fullmatch(r"python:3\.\d+\.\d+-alpine", val(H["render"], "image"))

@check("every tunnel container is hardened")
def _():
    for n, b in H.items():
        c = block(b, "config")
        assert val(c, "readonly_rootfs") == "true", n
        assert val(c, "cap_drop") == '["all"]', n
        assert val(c, "security_opt") == '["no-new-privileges"]', n
        assert 0 < int(val(c, "pids_limit")) <= 256, n
        assert re.fullmatch(r"[1-9]\d*:[1-9]\d*", val(b, "user")), n
        for k in ("privileged", "cap_add", "volumes", "mount", "network_mode", "pid_mode", "volume_mount"):
            assert not has(b, k), f"{n} sets {k}"
    assert not re.search(r'^\s*volume "', T, re.M)

@check("reservations match the plan")
def _():
    got = {n: (val(block(b, "resources"), "cpu"), val(block(b, "resources"), "memory")) for n, b in H.items()}
    assert got == {"render": ("50", "64"), "caddy": ("300", "128"), "cloudflared": ("300", "128")}, got

@check("parallel downloads cannot exhaust the proxy's memory")
def _():
    conf = block(H["caddy"], "config")
    for key in ("tcp_wmem", "tcp_rmem"):
        low, mid, high = map(int, re.search(rf'"net\.ipv4\.{key}"\s*=\s*"(\d+) (\d+) (\d+)"', conf).groups())
        assert 4096 <= low <= mid <= high <= 262144, key
    for n in ("caddy", "cloudflared"):
        assert 256 <= int(val(block(H[n], "resources"), "memory_max")) <= 512, n

@check("cloudflared starts after caddy")
def _():
    for n in ("render", "caddy"):
        l = block(H[n], "lifecycle")
        assert val(l, "hook") == "prestart" and val(l, "sidecar") == "true", n
    assert not has(H["cloudflared"], "lifecycle")

@check("the tunnel token is a file only cloudflared's user reads")
def _():
    b = H["cloudflared"]
    t = block(b, "template")
    assert val(b, "user") == "65532:65532"
    assert val(t, "uid") == val(t, "gid") == "65532" and val(t, "perms") == "0400"
    assert val(t, "destination").startswith("secrets/") and not has(t, "env")
    assert val(t, "change_mode") == "restart" and val(t, "error_on_missing_key") == "true"
    assert HEREDOC.search(tasks["cloudflared"]).group(2).strip() == '{{ with nomadVar "nomad/jobs/scrapjack-tunnel/edge/cloudflared" }}{{ .TUNNEL_TOKEN }}{{ end }}'
    args = json.loads(re.sub(r",\s*\]", "]", re.search(r"args\s*=\s*(\[.*?\])", b, re.S).group(1)))
    assert args[0] == "tunnel" and "--no-autoupdate" in args
    assert args[args.index("--metrics") + 1] == ":2000"
    run = args.index("run")
    assert args[run + 1:] == ["--token-file", "/" + val(t, "destination")], args
    assert "--token" not in args and "--url" not in args and "debug" not in args
    grace = int(args[args.index("--grace-period") + 1].rstrip("s"))
    assert int(val(b, "kill_timeout").rstrip("s")) > grace

@check("each secret stays in its own task")
def _():
    want = {
        (TUNNEL, "cloudflared"): "TUNNEL_TOKEN", (TUNNEL, "caddy"): "PROXY_SECRET",
        (GAME, "server"): "PROXY_SECRET", (TAIL, "caddy"): "PROXY_SECRET",
    }
    helper = read("scripts/scrapjack-secrets.sh")
    for job in (TUNNEL, GAME, TAIL, PROM):
        text = read(job)
        jid = re.search(r'^job "([^"]+)"', text, re.M).group(1)
        for g in re.findall(r'^\s*group "([^"]+)"', text, re.M):
            gb = block(text, f'group "{g}"')
            for t in re.findall(r'^\s*task "([^"]+)"', gb, re.M):
                tb = block(gb, f'task "{t}"')
                path = f"nomad/jobs/{jid}/{g}/{t}"
                item = want.get((job, t))
                for other in {"TUNNEL_TOKEN", "PROXY_SECRET"} - {item}:
                    assert other not in tb, f"{other} in {path}"
                if not item:
                    assert "nomadVar" not in tb or job == PROM, path
                    continue
                assert f'"{path}"' in helper, f"the helper does not fill {path}"
                (tpl,) = [x for x in blocks(tb, "template") if item in x]
                assert f'nomadVar "{path}"' in tpl and "{{ ." + item + " }}" in tpl
                conf = hcl(tpl)
                assert val(conf, "error_on_missing_key") == "true" and val(conf, "change_mode") == "restart"
                assert val(conf, "destination").startswith(("secrets/", "${NOMAD_SECRETS_DIR}/"))
                if item == "PROXY_SECRET":
                    assert val(conf, "env") == "true"
    for p in set(parts(TUNNEL) + parts(TAIL)):
        assert "nomadVar" not in read(p) and "TUNNEL_TOKEN" not in read(p)
        assert 'environ.get("PROXY_SECRET"' not in read(p)

@check("only render holds a Nomad identity")
def _():
    assert val(block(H["render"], "identity"), "env") == "true"
    assert not has(H["caddy"], "identity") and not has(H["cloudflared"], "identity")

@check("the /ready check never restarts cloudflared")
def _():
    s = block(H["cloudflared"], "service")
    assert (val(s, "name"), val(s, "port"), val(s, "provider")) == ("scrapjack-tunnel", "metrics", "nomad")
    assert val(block(s, "check"), "path") == "/ready"
    assert not has(T, "check_restart")

@check("caddy serves the file render writes")
def _():
    cmd = json.loads(val(H["caddy"], "args"))[1]
    assert f"--config {pub.CADDY} " in cmd and "--watch" in cmd and pub.CADDY.startswith("/alloc/data/")
    t = block(H["render"], "template")
    assert val(t, "destination") == "local/render.py" and '"/local/render.py"' in val(H["render"], "args")

# ---- hostname

@check("the hostname file holds one hostname")
def _():
    host = read(HOSTFILE).strip()
    assert pub.HOST_FORM.fullmatch(host), host
    r = subprocess.run(["bash", "-c", 'source scripts/reconcile-nomad.sh && public_hostname'], cwd=ROOT, capture_output=True, text=True)
    assert r.stdout.strip() == host, r.stderr
    assert f'HOSTNAME_FILE="{HOSTFILE}"' in read("scripts/reconcile-nomad.sh")

@check("both jobs read the hostname file")
def _():
    for text in (T, G):
        assert val(block(text, "locals"), "public_host") == f'trimspace(file("{HOSTFILE}"))'
    assert val(block(H["render"], "env"), "SJ_HOSTNAME") == "local.public_host"
    assert val(block(G, "env"), "SJ_PUBLIC_ALSO") == "https://${local.public_host}/n/{n}"

@check("the hostname lives in that file alone")
def _():
    host = read(HOSTFILE).strip()
    for d, _, files in os.walk(os.path.join(ROOT, "nomad_jobs")):
        for f in files:
            p = os.path.relpath(os.path.join(d, f), ROOT)
            if p != HOSTFILE:
                assert host not in read(p), f"{p} repeats the hostname"
    for p in ("AGENTS.md", *(f"{DASHBOARDS}/{f}" for f in sorted(os.listdir(os.path.join(ROOT, DASHBOARDS)))), "scripts/reconcile-nomad.sh"):
        assert host not in read(p), f"{p} repeats the hostname"

@check("reconcile and render accept the same hostnames")
def _():
    good = [HOST, "a.io", "play.my-game.co.uk", "x1.y2.z3.dev", "a" * 63 + ".dev"]
    bad = ["", "localhost", "Play.dev", "https://play.dev", "play.dev:443", "play.dev/", "*.play.dev", "10.0.0.1",
           "-a.dev", "a-.dev", "a..dev", "a.dev.", "a_b.dev", "a b.dev", "a" * 64 + ".dev", ("a" * 60 + ".") * 4 + "dev", "a.dev{", "{env.X}.dev", "scrapjack.example.ts.net"]
    with tempfile.TemporaryDirectory() as d:
        os.makedirs(os.path.join(d, os.path.dirname(HOSTFILE)))
        for h in good + bad:
            with open(os.path.join(d, HOSTFILE), "w") as f:
                f.write(h + "\n")
            ok = subprocess.run(["bash", "-c", f'source "{ROOT}/scripts/reconcile-nomad.sh" && public_hostname'], cwd=d, capture_output=True).returncode == 0
            assert ok == (h in good) == bool(pub.HOST_FORM.fullmatch(h)), h

@check("render refuses a bad hostname")
def _():
    r = load(TUNNEL, SJ_HOSTNAME="a.dev {")
    catalog(r, THREE)
    try:
        r.render()
    except SystemExit:
        return
    raise AssertionError("rendered")

# ---- game job

@check("the game job joins its network and turns the open rules on")
def _():
    assert val(block(G, "network"), "mode") == "cni/sj-game"
    assert val(block(G, 'port "http"'), "to") == "8080"
    env = block(G, "env")
    assert val(env, "SJ_OPEN") == "1"
    assert not has(env, "SJ_OPEN_OPTS") and not has(env, "PROXY_SECRET")
    assert re.fullmatch(r"https://scrapjack\.[a-z0-9.-]+\.ts\.net/n/\{n\}", val(env, "SJ_PUBLIC"))
    assert val(G, "SJ_SERVERS") == str(pub.GAME_SERVERS) == str(priv.GAME_SERVERS)

@check("no literal address in the tunnel job or its scripts")
def _():
    for p in [TUNNEL, *parts(TUNNEL)]:
        text = read(p)
        assert not re.findall(r"(?<![\w.])\d{1,3}(?:\.\d{1,3}){3}(?![\w]|\.\d)", text), p
        for m in re.findall(r"(?<![\w:])[0-9a-fA-F]{0,4}(?::[0-9a-fA-F]{0,4}){2,7}(?![\w:])", text):
            if re.search(r"\d", m):
                try:
                    ipaddress.IPv6Address(m)
                except ValueError:
                    continue
                raise AssertionError(f"{p} holds {m}")

# ---- rendering

def proxies(site):
    return [(m.group(2), [l.strip() for l in m.group(3).splitlines()])
            for m in re.finditer(r"^( *)reverse_proxy ([^\n]*) \{\n(.*?)^\1\}$", site, re.M | re.S)]

def shape(site):
    """Routes and settings with the per-site headers taken out."""
    out = []
    for line in site[site.index("  request_header -X-SJ-*"):].splitlines():
        if line.strip().startswith("header_up ") and "X-SJ-Proxy" not in line:
            continue
        out.append(line)
    return out

@check("both renderers load the shared routes")
def _():
    assert parts(TUNNEL) == [SHARED, "nomad_jobs/tunnel/render.py"]
    assert parts(TAIL) == [SHARED, "nomad_jobs/tailscale/render.py"]
    for p in ("nomad_jobs/tunnel/render.py", "nomad_jobs/tailscale/render.py"):
        own = read(p)
        for word in ("handle_path", "GAME_SERVERS =", "def game_servers", "def game_node", "lb_policy", "X-SJ-Proxy"):
            assert word not in own, f"{p} repeats {word}"
    for p in set(parts(TUNNEL) + parts(TAIL)):
        assert not re.search(r"\[\[|\]\]", read(p)), p
    for text in (T, S):
        t = block(text, 'task "render"')
        assert (val(t, "left_delimiter"), val(t, "right_delimiter")) == ("[[", "]]")

@check("both proxies agree on routes")
def _():
    for servers in (THREE, THREE[1:], []):
        catalog(pub, servers)
        catalog(priv, servers)
        a, b = pub.game_site(pub.current_servers()), priv.game_site(priv.current_servers())
        assert shape(a) == shape(b), (a, b)

@check("both proxies strip X-SJ-* at site level and send the secret")
def _():
    for r in (pub, priv):
        site = r.game_site(r.game_servers(THREE))
        assert site.count("\n  request_header -X-SJ-*\n") == 1
        assert "header_up -X-SJ" not in site
        found = proxies(site)
        assert len(found) == 4
        for _, lines in found:
            assert "header_up X-SJ-Proxy {env.PROXY_SECRET}" in lines
        assert "  @hidden path /healthz /healthz/* /peer /peer/* /metrics /metrics/*\n  handle @hidden {\n    respond 404\n  }\n" in site

@check("bodies are limited before they reach a game server")
def _():
    for r in (pub, priv):
        site = r.game_site(r.game_servers(THREE))
        assert "request_body" not in site
        assert site.index("  handle @oversized {\n    respond 413\n  }\n") < site.index("  handle_path ")

@check("the public site serves only its hostname on localhost:8080")
def _():
    catalog(pub, THREE)
    text = pub.render()
    assert text.count("{") == text.count("}")
    assert re.findall(r"^(\S.*?) \{$", text, re.M) == [f"http://{HOST}:8080", "http://:8080"]
    assert text.count("\n  bind localhost\n") == 2
    assert text.endswith("http://:8080 {\n  bind localhost\n  header -Server\n  respond 421\n}\n")
    assert "grafana" not in text and "prometheus" not in text and "tailscale/" not in text

@check("every public route carries the player, https and the fixed host")
def _():
    for _, lines in proxies(pub.game_site(pub.game_servers(THREE))):
        for want in ("header_up X-Forwarded-For {http.vars.player}", "header_up X-Real-IP {http.vars.player}",
                     "header_up X-Forwarded-Proto https", f"header_up X-Forwarded-Host {HOST}", f"header_up Host {HOST}",
                     "header_up -Forwarded", "header_up -True-Client-IP", "stream_close_delay 1h"):
            assert want in lines, want
        assert not any("{remote_host}" in l for l in lines)

@check("the public site has its guards above the routes")
def _():
    top = pub.game_site(pub.game_servers(THREE)).split("  handle_path ")[0]
    for want in ("  vars player {http.request.header.CF-Connecting-IP}\n", "  request_header -Cookie\n", "  request_header -CF-*\n",
                 "  request_header -CDN-Loop\n", "  request_header -X-Forwarded-*\n", "    -Set-Cookie\n", 'X-Robots-Tag "noindex, nofollow"',
                 "match header Content-Type text/html*", "no-transform",
                 "  handle @stranger {\n    respond 400\n  }\n", "    not method GET HEAD\n", "      method POST\n",
                 "`^/matchmake/", "  handle @unused {\n    respond 405\n  }\n", "    header Upgrade *\n    not path /n/*\n",
                 "  handle @upgrade {\n    respond 404\n  }\n"):
        assert want in top, want

@check("the public site keeps no access log and no admin API")
def _():
    catalog(pub, THREE)
    text = pub.render()
    assert "  admin off\n" in text and "request delete" in text
    for line in text.splitlines():
        word = (line.split() or [""])[0]
        assert word not in ("log_append", "log_name", "output", "trusted_proxies", "stream_timeout", "write", "debug"), line
        assert word != "log" or line == "  log default {", line

@check("only one bare address passes as the player's")
def _():
    form = re.compile(pub.ADDRESS_FORM)
    def valid(s):
        try:
            ipaddress.ip_address(s)
            return "%" not in s
        except ValueError:
            return False
    rnd = random.Random(7)
    samples = ["1.2.3.4", "::", "::1", "1::", "2001:DB8::8a2e:370:7334", "::ffff:192.0.2.1", "1:2:3:4:5:6:7:8", "1:2:3:4:5:6:1.2.3.4",
               "64:ff9b::192.0.2.33", "1:2:3:4:5::1.2.3.4"]
    for _ in range(400):
        n = rnd.getrandbits(128)
        for _ in range(rnd.randrange(6)):
            k = rnd.randrange(8) * 16
            n &= ~(0xFFFF << k)
        a = ipaddress.IPv6Address(n)
        samples += [a.compressed, a.exploded, a.compressed.upper()]
        samples.append(str(ipaddress.IPv4Address(rnd.getrandbits(32))))
    for s in samples:
        assert form.fullmatch(s), s
        # Damage it and compare with Python's parser.
        i = rnd.randrange(len(s) + 1)
        for m in (s[:i] + rnd.choice(":.0g") + s[i:], s[:i] + s[i + 1:], s + ":1", s + ".1"):
            assert bool(form.fullmatch(m)) == valid(m), m
    for s in ("", "unknown", "1.2.3", "256.1.1.1", "01.2.3.4", "1.2.3.4:80", "1.2.3.4,5.6.7.8", "1.2.3.4, 5.6.7.8", "[::1]", "[::1]:80",
              "fe80::1%eth0", " 1.2.3.4", "1.2.3.4 ", "{env.PROXY_SECRET}", "1:2:3:4:5:6:7:8:9", "1::2::3", "12345::1", "example.com"):
        assert not form.fullmatch(s), s

@check("the public renderer keeps its servers through an outage and a restart")
def _():
    r = load(TUNNEL, SJ_HOSTNAME=HOST)
    cat = catalog(r, THREE)
    full = r.render()
    again = load(TUNNEL, SJ_HOSTNAME=HOST)
    catalog(again, [])["scrapjack"] = RuntimeError("down")
    with contextlib.redirect_stdout(io.StringIO()):
        again.recall(full)
        assert again.render() == full
        assert len(again.missed) == again.LOOKUPS
    cat["scrapjack"] = []
    assert "respond 503" in r.render()

# ---- metrics

@check("prometheus scrapes both services and reloads on change")
def _():
    task = block(prom, 'task "prometheus"')
    tpl = block(task, "template")
    conf, data = hcl(tpl), HEREDOC.search(tpl).group(2)
    assert val(conf, "change_mode") == "signal" and val(conf, "change_signal") == "SIGHUP"
    assert f'"--config.file=/{val(conf, "destination")}"' in task
    assert not has(hcl(task), "volumes")
    assert re.findall(r'nomadService "([^"]*)"', data) == ["scrapjack", "scrapjack-tunnel"]
    assert '(eq $s.JobID "scrapjack")' in data and '(eq .JobID "scrapjack-tunnel")' in data
    calls = set(re.findall(r"(?:\{\{-?\s*|\(|:=\s*)([A-Za-z]\w*)", data))
    assert calls <= {"if", "range", "end", "and", "eq", "ge", "le", "printf", "regexMatch", "nomadService", "add", "parseInt", "trimPrefix"}, calls

def exprs_of(panels):
    return [t["expr"] for p in panels for t in p.get("targets", [])]

@check("grafana loads every dashboard")
def _():
    task = block(P, 'task "grafana"')
    loaded = {val(b, "data"): b for b in blocks(task, "template") if val(b, "data").startswith("file(")}
    files = sorted(os.listdir(os.path.join(ROOT, DASHBOARDS)))
    assert set(loaded) == {f'file("{DASHBOARDS}/{f}")' for f in files}, set(loaded)
    uids = []
    for f in files:
        b = loaded[f'file("{DASHBOARDS}/{f}")']
        assert val(b, "destination") == f"local/provisioning/dashboards/{f}"
        raw = read(f"{DASHBOARDS}/{f}")
        assert val(b, "left_delimiter") not in raw and val(b, "right_delimiter") not in raw, f
        dash = json.loads(raw)
        uids.append(dash["uid"])
        ids = [p["id"] for p in dash["panels"]]
        assert len(ids) == len(set(ids)), f
        cells = set()
        for p in dash["panels"]:
            g = p["gridPos"]
            assert g["x"] + g["w"] <= 24
            mine = {(x, y) for x in range(g["x"], g["x"] + g["w"]) for y in range(g["y"], g["y"] + g["h"])}
            assert not cells & mine, p["title"]
            cells |= mine
    assert len(uids) == len(set(uids))
    for f in files:
        for link in json.loads(read(f"{DASHBOARDS}/{f}")).get("links", []):
            assert link["url"].removeprefix("/d/") in uids, link["url"]

@check("the dashboard shows game and tunnel metrics")
def _():
    exprs = " ".join(exprs_of(json.loads(read(DASH))["panels"]))
    for m in ("scrapjack_players", "scrapjack_rooms", "scrapjack_refused_total", "scrapjack_cooldowns_total", "scrapjack_cooldowns_active",
              "scrapjack_kicked_total", "cloudflared_tunnel_total_requests", "cloudflared_tunnel_request_errors",
              "cloudflared_tunnel_response_by_code", "cloudflared_tunnel_ha_connections",
              "nomad_client_allocs_cpu_total_ticks", "nomad_client_allocs_memory_usage"):
        assert m + "{" in exprs, m
    # Every server reports the same shared cooldowns.
    assert exprs.count("scrapjack_cooldowns_active") == exprs.count("max(scrapjack_cooldowns_active")
    # Only these reasons exist.
    known = {"refused": {"rooms", "players", "seats", "rate", "barred", "removed", "full", "overload", "name"},
             "kicked": {"flood", "invalid", "unfair", "removed", "unready"}}
    for kind, reasons in re.findall(r'scrapjack_(refused|kicked)_total\{[^}]*reason=~?"([^"]+)"', exprs):
        assert set(reasons.split("|")) <= known[kind], (kind, reasons)
    bridge = json.loads(read("bootstrap/nomad/roles/sj_firewall/files/config.json"))["game"]["bridge"]
    assert set(re.findall(r'device="([^"]+)"', exprs)) == {bridge}

@check("the dashboard agrees with the game job")
def _():
    panels = json.loads(read(DASH))["panels"]
    exprs = " ".join(exprs_of(panels))
    servers, rooms = int(val(G, "count")), int(val(G, "MAX_ROOMS"))
    assert set(re.findall(r"(\d+) \* count\(scrapjack_rooms", exprs)) == {str(rooms)}
    want = {str(i) for i in range(1, servers + 1)}
    assert set(re.findall(r'server="(\d+)"', exprs)) == want
    assert set(re.findall(r'"server", "(\d+)"', exprs)) == want
    by_title = {p["title"]: p["fieldConfig"]["defaults"] for p in panels if "fieldConfig" in p}
    assert by_title["Servers Up"]["unit"].endswith(f"/ {servers}")
    assert by_title["Servers Up"]["thresholds"]["steps"][-1]["value"] == servers
    assert by_title["Room Use by Server"]["max"] == rooms

# The game metrics and the values their labels take. None marks a free value.
MODE = {"mode": {"duel", "royale", "tdm"}}
SEEN = {**MODE, "visibility": {"public", "private"}}
def words(s):
    return set(s.split())
GAME_METRICS = {
    "players": {}, "rooms": {}, "cooldowns_total": {}, "cooldowns_active": {},
    "refused_total": {"reason": words("rooms players seats rate barred removed full overload name")},
    "kicked_total": {"reason": words("flood invalid unfair removed unready")},
    "players_by_mode": SEEN, "rooms_by_mode": SEEN,
    "matches_active": MODE, "matches_started_total": MODE, "joins_total": MODE,
    "matches_ended_total": {**MODE, "outcome": words("finished abandoned cancelled failed")},
    "rooms_limit": {}, "match_slots_used": {}, "match_slots_limit": {}, "match_queue": {},
    "full_total": {"reason": words("server slots lobbies room")},
    "tick_lateness_max_seconds": {}, "overloaded": {}, "overloads_total": {},
    "drops_total": {}, "reconnects_total": {}, "slow_clients_total": {},
    "leaves_total": {"reason": words("left lost idle afk drops error kicked other")},
    "errors_total": {"source": words("http matchmaking join room process")},
    "rejected_total": {"reason": words("outdated bad_request started not_found expired origin http_rate ws_rate ws_limit unavailable other")},
    "corrections_total": {"kind": words("speed air bounds pose terrain aim other")},
    "untrusted_proxy_total": {"reason": words("source secret")},
    "build_info": {"version": None, "build": None}, "start_time_seconds": {},
    "peer_up": {"peer": None},
    "peer_failures_total": {"kind": words("down join build discovery")},
}
HISTOGRAMS = {"match_duration_seconds": MODE, "match_wait_seconds": MODE, "tick_lateness_seconds": {}, "player_rtt_seconds": {}}
SERIES = dict(GAME_METRICS)
for h, labels in HISTOGRAMS.items():
    SERIES.update({f"{h}_sum": labels, f"{h}_count": labels, f"{h}_bucket": {**labels, "le": None}})
SELECTOR = re.compile(r"\bscrapjack_(\w+)(?:\{([^}]*)\})?")
MATCHER = re.compile(r'\s*(\w+)\s*(=~|!~|!=|=)\s*"([^"]*)"\s*(?:,|$)')

def selectors(expr):
    """(series, [(label, op, value)]) for each game series in a query."""
    out = []
    for name, body in SELECTOR.findall(expr):
        assert name in SERIES, f"unknown metric scrapjack_{name}"
        found, at = [], 0
        while at < len(body):
            m = MATCHER.match(body, at)
            assert m, f"cannot read {body!r}"
            found.append(m.groups())
            at = m.end()
        out.append((name, found))
    return out

def grouped(expr):
    return {l.strip() for g in re.findall(r"\bby\s*\(([^)]*)\)", expr) for l in g.split(",") if l.strip()}

@check("the dashboard shows every game metric")
def _():
    used = {name for e in exprs_of(json.loads(read(DASH))["panels"]) for name, _ in selectors(e)}
    assert not set(GAME_METRICS) - used, sorted(set(GAME_METRICS) - used)
    for h in HISTOGRAMS:
        assert f"{h}_sum" in used and f"{h}_count" in used, h

@check("the dashboard uses only labels and values the game exports")
def _():
    for e in exprs_of(json.loads(read(DASH))["panels"]):
        found = selectors(e)
        for name, matchers in found:
            assert ("job", "=", "scrapjack") in matchers, e
            for label, op, value in matchers:
                if label in ("job", "server"):
                    continue
                assert label in SERIES[name], f"scrapjack_{name} has no label {label}"
                allowed = SERIES[name][label]
                if allowed is not None:
                    values = set(value.split("|")) if "~" in op else {value}
                    assert values <= allowed, f"scrapjack_{name} {label}: {sorted(values - allowed)}"
        if found:
            # ip and node come from joining Nomad's metrics.
            known = {"server", "ip", "node"}.union(*(SERIES[name] for name, _ in found))
            assert grouped(e) <= known, f"{sorted(grouped(e) - known)} in {e}"

@check("every value a game panel groups by has a readable name")
def _():
    for p in json.loads(read(DASH))["panels"]:
        named = set()
        for o in p.get("fieldConfig", {}).get("overrides", []):
            props = {x["id"]: x["value"] for x in o["properties"]}
            if o["matcher"]["id"] == "byName" and "displayName" in props:
                named.add(o["matcher"]["options"])
            for mp in props.get("mappings", []):
                named |= set(mp["options"])
        for t in p.get("targets", []):
            found = selectors(t["expr"])
            shown = set(re.findall(r"\{\{(\w+)\}\}", t.get("legendFormat", "")))
            if p["type"] == "table":
                shown = grouped(t["expr"]) & {"mode", "visibility"}
            for label in shown - {"server", "peer"}:
                for name, matchers in found:
                    allowed = SERIES[name].get(label)
                    if allowed is None:
                        continue
                    for l, op, value in matchers:
                        if l == label and op in ("=", "=~"):
                            allowed = allowed & set(value.split("|"))
                    assert allowed <= named, f"{p['title']}: {sorted(allowed - named)}"
            for label in shown:
                assert not found or label in grouped(t["expr"]), f"{p['title']}: legend uses {label}"

@check("averages from histograms cannot divide by zero")
def _():
    for e in exprs_of(json.loads(read(DASH))["panels"]):
        for h in HISTOGRAMS:
            if f"scrapjack_{h}_sum" in e:
                assert re.search(rf"/ \(sum (?:by\([^)]*\) )?\(increase\(scrapjack_{h}_count\{{[^}}]*\}}\[[^\]]*\]\)\) > 0\)", e), e
        if "histogram_quantile(" in e:
            assert e.endswith(">= 0"), e

@check("the dashboards stay small enough to embed in a Nomad job")
def _():
    total = sum(len(read(f"{DASHBOARDS}/{f}").encode()) for f in os.listdir(os.path.join(ROOT, DASHBOARDS)))
    assert total <= 256 * 1024, f"{total} bytes"

# ---- real Caddy

SECRET = "5e" * 32

class Upstream(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def answer(self):
        self.rfile.read(int(self.headers.get("content-length") or 0))
        if self.headers.get("transfer-encoding") == "chunked":
            while (n := int(self.rfile.readline().split(b";")[0] or b"0", 16)):
                self.rfile.read(n + 2)
            self.rfile.readline()
        seen = {k.lower(): v for k, v in self.headers.items()}
        if seen.get("upgrade") == "websocket":
            self.send_response(101)
            self.send_header("Upgrade", "websocket")
            self.send_header("Connection", "Upgrade")
            self.send_header("X-Seen", json.dumps({"node": self.server.node, "path": self.path, "headers": seen}))
            self.end_headers()
            self.close_connection = True
            return
        body = json.dumps({"node": self.server.node, "path": self.path, "method": self.command, "headers": seen}).encode()
        page = {"/": "no-cache", "/bare.html": None, "/marked.html": "no-store, no-transform"}
        self.send_response(200)
        if self.path in page:
            self.send_header("Content-Type", "text/html; charset=utf-8")
            if page[self.path]:
                self.send_header("Cache-Control", page[self.path])
        else:
            self.send_header("Content-Type", "application/json")
            self.send_header("Cache-Control", "public, max-age=60")
            self.send_header("Cloudflare-CDN-Cache-Control", "public, max-age=600")
        self.send_header("Set-Cookie", "a=b")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)
    do_GET = do_HEAD = do_POST = do_PUT = do_DELETE = do_OPTIONS = do_PATCH = answer
    def log_message(self, *a):
        pass

def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]

WS = {"Connection": "Upgrade", "Upgrade": "websocket", "Sec-WebSocket-Version": "13", "Sec-WebSocket-Key": "dGhlIHNhbXBsZSBub25jZQ=="}

@contextlib.contextmanager
def serving(text, port):
    with tempfile.TemporaryDirectory() as d:
        conf, log = os.path.join(d, "Caddyfile"), os.path.join(d, "log")
        with open(conf, "w") as f:
            f.write(text)
        env = {**os.environ, "PROXY_SECRET": SECRET, "XDG_DATA_HOME": d, "XDG_CONFIG_HOME": d, "HOME": d}
        with open(log, "w") as out:
            proc = subprocess.Popen(["caddy", "run", "--config", conf, "--adapter", "caddyfile"], env=env, stdout=out, stderr=out)
        def ask(path="/", method="GET", headers=None, raw=(), body=None):
            c = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
            try:
                c.putrequest(method, path, skip_host=True, skip_accept_encoding=True)
                for k, v in [*(headers or {}).items(), *raw]:
                    c.putheader(k, v)
                if isinstance(body, list):
                    c.putheader("Transfer-Encoding", "chunked")
                elif body is not None:
                    c.putheader("Content-Length", str(len(body)))
                c.endheaders(body, encode_chunked=isinstance(body, list))
                r = c.getresponse()
                h = {k.lower(): v for k, v in r.getheaders()}
                body = b"" if r.status == 101 else r.read()
                seen = json.loads(h["x-seen"]) if "x-seen" in h else json.loads(body) if body.startswith(b"{") else None
                return r.status, h, seen
            finally:
                c.close()
        ask.log = lambda: open(log).read()
        try:
            for _ in range(100):
                if proc.poll() is not None:
                    raise AssertionError(ask.log())
                try:
                    socket.create_connection(("127.0.0.1", port), 1).close()
                    break
                except OSError:
                    time.sleep(0.05)
            yield ask
        finally:
            proc.terminate()
            try:
                proc.wait(5)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()

def live():
    ups = []
    for n in (1, 2):
        u = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Upstream)
        u.node, u.daemon_threads = n, True
        threading.Thread(target=u.serve_forever, daemon=True).start()
        ups.append(entry(n - 1, "127.0.0.1", u.server_address[1]))
    ups.append(entry(2, "127.0.0.1", free_port()))  # nothing listens here
    forged = {"X-SJ-Proxy": "forged", "x-sj-client": "9.9.9.9", "X-Sj-Build": "x"}
    hidden = ("/healthz", "/healthz/x", "/peer", "/peer/status", "/metrics", "/metrics/x", "/METRICS", "//metrics", "/a/../metrics", "/%6detrics")

    def proven(seen):
        h = seen["headers"]
        assert [k for k in h if k.startswith("x-sj-")] == ["x-sj-proxy"] and h["x-sj-proxy"] == SECRET, h

    def bodies(ask, headers=None):
        path = "/matchmake/create/duel"
        assert ask(path, "POST", headers, body=b" " * 65536)[0] == 200
        for _ in range(3):
            assert ask(path, "POST", headers, body=b" " * 65537)[0] == 413
            assert ask(path, "POST", headers, body=[b" " * 16384] * 8)[0] == 200
            assert ask("/", "GET", headers, body=[b" " * 16384] * 8)[0] == 200
        status, _, seen = ask("/rooms.json", "GET", headers)
        assert status == 200 and seen["node"] == 1, (status, seen)

    port = free_port()
    pub.LISTEN_PORT = port
    catalog(pub, ups)
    base = {"Host": HOST, "CF-Connecting-IP": "203.0.113.7"}
    with serving(pub.render(), port) as raw:
        ask = lambda path="/", method="GET", **kw: raw(path, method, {**base, **kw.pop("headers", {})}, **kw)

        @check("caddy: only the game's hostname is answered")
        def _():
            assert ask()[0] == 200
            for h in ("other.dev", "localhost", "127.0.0.1", f"x.{HOST}", f"{HOST}.evil.dev"):
                assert ask(headers={"Host": h})[0] == 421, h

        @check("caddy: the player's address, https and the host are passed on")
        def _():
            lie = {"X-Forwarded-For": "9.9.9.9", "X-Forwarded-Proto": "http", "X-Forwarded-Host": "evil.dev", "X-Real-IP": "9.9.9.9",
                   "X-Forwarded-Port": "1", "Forwarded": "for=9.9.9.9", "True-Client-IP": "9.9.9.9", "X-Client-IP": "9.9.9.9",
                   "Connection": "X-SJ-Proxy, X-Forwarded-For"}
            for ip in ("203.0.113.7", "2001:db8::7"):
                for path, extra in (("/", lie), ("/n/2/abc/ROOM?sessionId=s", WS)):
                    status, _, seen = ask(path, headers={"CF-Connecting-IP": ip, "Host": f"{HOST}:{port}", **extra})
                    assert status in (200, 101), status
                    h = seen["headers"]
                    assert h["x-forwarded-for"] == h["x-real-ip"] == ip, h
                    assert h["x-forwarded-proto"] == "https" and h["x-forwarded-host"] == h["host"] == HOST, h
                    assert "9.9.9.9" not in json.dumps(h) and "x-forwarded-port" not in h, h
                    proven(seen)

        @check("caddy: requests without one valid CF-Connecting-IP are refused")
        def _():
            assert raw("/", headers={"Host": HOST})[0] == 400
            assert raw("/n/1/a/b", headers={"Host": HOST, **WS})[0] == 400
            for ip in ("", "nope", "1.2.3", "300.1.1.1", "1.2.3.4:80", "1.2.3.4, 5.6.7.8", "[::1]", "fe80::1%eth0", "{env.PROXY_SECRET}", "1::2::3"):
                assert ask(headers={"CF-Connecting-IP": ip})[0] == 400, ip
            assert ask(raw=[("CF-Connecting-IP", "198.51.100.1")])[0] == 400

        @check("caddy: only GET, HEAD and POST under /matchmake/")
        def _():
            assert ask(method="HEAD")[0] == 200
            status, _, seen = ask("/matchmake/create/duel", "POST")
            assert status == 200 and seen["method"] == "POST"
            for m in ("POST", "PUT", "DELETE", "PATCH", "OPTIONS"):
                assert ask("/", m)[0] == 405, m
                assert ask("/n/1/a/b", m)[0] == 405, m
            for m in ("PUT", "DELETE", "OPTIONS"):
                assert ask("/matchmake/create/duel", m)[0] == 405, m
            for p in ("/matchmake", "/x/../matchmake/create/duel", "/matchmake/../x", "/MATCHMAKE/create/duel"):
                assert ask(p, "POST")[0] == 405, p

        @check("caddy: oversized bodies leave the game servers in service")
        def _():
            bodies(lambda path, method, headers=None, **kw: ask(path, method, **kw))

        @check("caddy: match connections only under /n/")
        def _():
            status, _, seen = ask("/n/2/abc/ROOM?sessionId=s", headers=WS)
            assert status == 101 and seen["node"] == 2 and seen["path"] == "/abc/ROOM?sessionId=s"
            assert ask("/rooms.json")[2]["node"] == 1
            for p in ("/", "/abc/ROOM", "/matchmake/create/duel", "/n/4/abc/ROOM", "/n/1/abc", "/n/1/metrics/x"):
                assert ask(p, headers=WS)[0] == 404, p
            assert ask("/n/1/abc/ROOM")[0] == 404

        @check("caddy: internal paths are hidden and forged X-SJ-* headers dropped")
        def _():
            for p in hidden:
                assert ask(p)[0] == 404, p
            proven(ask(headers=forged)[2])
            proven(ask("/n/1/a/b", headers={**WS, **forged})[2])

        @check("caddy: cookies and Cloudflare headers are dropped")
        def _():
            extra = {"Cookie": "a=b", "CF-Ray": "r", "CF-IPCountry": "US", "CF-Visitor": '{"scheme":"https"}', "CF-Connecting-IPv6": "::1",
                     "CF-Worker": "w.dev", "CDN-Loop": "cloudflare", "Origin": f"https://{HOST}"}
            for path, more in (("/", {}), ("/n/1/a/b", WS)):
                _, h, seen = ask(path, headers={**extra, **more})
                got = seen["headers"]
                assert not [k for k in got if k.startswith("cf-") or k in ("cookie", "cdn-loop")], got
                assert got["origin"] == f"https://{HOST}"
                assert "set-cookie" not in h

        @check("caddy: pages are no-transform and everything is noindex")
        def _():
            for p, want in (("/", "no-cache, no-transform"), ("/bare.html", "no-transform"), ("/marked.html", "no-store, no-transform"),
                            ("/app.js", "public, max-age=60")):
                h = ask(p)[1]
                assert h.get("cache-control") == want, (p, h)
                assert "noindex" in h["x-robots-tag"] and "server" not in h
            assert "noindex" in ask("/", "HEAD")[1]["x-robots-tag"]
            assert ask("/", "HEAD")[1]["cache-control"] == "no-cache, no-transform"
            assert "noindex" in ask("/metrics")[1]["x-robots-tag"]

        @check("caddy: the cache stamp and its header pass through")
        def _():
            _, h, seen = ask("/media/a.png?v=0123abcd")
            assert seen["path"] == "/media/a.png?v=0123abcd"
            assert h.get("cloudflare-cdn-cache-control") == "public, max-age=600", h

        @check("caddy: logs hold no query string, address or secret")
        def _():
            assert ask("/n/3/abc/ROOM?sessionId=hushhush", headers=WS)[0] == 502
            time.sleep(0.3)
            log = raw.log()
            assert '"status":502' in log, log
            for s in ("hushhush", "203.0.113.7", SECRET, "handled request"):
                assert s not in log, s

    port = free_port()
    site = priv.game_site(priv.game_servers(ups))
    site = site.replace("https://scrapjack.example.ts.net {", f"http://:{port} {{").replace("bind tailscale/scrapjack", "bind 127.0.0.1")
    with serving("{\n  admin off\n  auto_https off\n}\n" + site, port) as ask:
        @check("caddy: the tailnet site sends the secret and hides /metrics")
        def _():
            h = {"Host": "scrapjack.example.ts.net"}
            for p in hidden:
                assert ask(p, headers=h)[0] == 404, p
            seen = ask(headers={**h, **forged, "X-Forwarded-For": "9.9.9.9"})[2]
            proven(seen)
            assert seen["headers"]["x-forwarded-for"] == "127.0.0.1"
            proven(ask("/n/2/a/b", headers={**h, **WS, **forged})[2])

        @check("caddy: oversized bodies leave the tailnet's game servers in service")
        def _():
            bodies(ask, {"Host": "scrapjack.example.ts.net"})

if shutil.which("caddy"):
    live()
else:
    print("skip live checks: caddy is not installed")

print(f"{passed} passed, {failed} failed")
sys.exit(1 if failed else 0)
PY
