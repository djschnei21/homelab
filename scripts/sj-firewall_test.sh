#!/usr/bin/env bash
# Checks the Scrapjack firewall: feed validation, generated rules and CNI
# networks, the guard plugin and the Ansible wiring. Needs no Nomad or Docker.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROLE="$ROOT/bootstrap/nomad/roles/sj_firewall"
FILES="$ROLE/files"
JOB="$ROOT/nomad_jobs/scrapjack/sj-firewall.nomad.hcl"
CLIENT="$ROOT/bootstrap/nomad/roles/nomad_client/templates/client.hcl.j2"
PATCH="$ROOT/bootstrap/nomad/playbooks/patch_cluster.yml"

PASS=0
FAIL=0
check() {
  local name="$1"
  shift
  if "$@"; then
    echo "ok ${name}"
    PASS=$((PASS + 1))
  else
    echo "FAIL ${name}" >&2
    FAIL=$((FAIL + 1))
  fi
}
has() { grep -Eq -- "$1" "$2"; }
lacks() { ! grep -Ev '^[[:space:]]*#' "$2" | grep -Eq -- "$1"; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# --- loader, rules and guard
if python3 -B - "$FILES" "$TMP" "$JOB" <<'PY'; then
import importlib.machinery, importlib.util, io, ipaddress, json, os, re, socket, struct, sys, types

files, tmp, job = sys.argv[1:]
os.environ.update(SJ_FIREWALL_CONF=files, SJ_FIREWALL_RUN=f"{tmp}/run", SJ_FIREWALL_CNI=f"{tmp}/cni",
                  SJ_FIREWALL_FEED_OWNER=str(os.getuid()))
loader = importlib.machinery.SourceFileLoader("sjfw", f"{files}/sj-firewall")
fw = importlib.util.module_from_spec(importlib.util.spec_from_loader("sjfw", loader))
loader.exec_module(fw)
fw.log = lambda msg: None

failed = 0
def check(name, ok):
    global failed
    print(("ok " if ok else "FAIL ") + name, file=sys.stdout if ok else sys.stderr)
    failed += not ok

def rejects(fn, *a):
    try:
        fn(*a)
    except fw.Rejected:
        return True
    return False

c = fw.load_config()
lan = [ipaddress.IPv4Network("192.168.68.0/22")]
def feed(*lines):
    return "\n".join(["sj-firewall 1", *lines, "end", ""])

good = feed("game 192.168.68.51:23456", "game 192.168.68.64:20000", "game 192.168.68.51:23456",
            "client 192.168.68.51", "client 192.168.71.9", "prometheus 192.168.68.64")
e = fw.parse_feed(c, good, lan)
check("a good feed parses", e == {"game": ["192.168.68.51:23456", "192.168.68.64:20000"],
                                  "client": ["192.168.68.51", "192.168.71.9"], "prometheus": ["192.168.68.64"]})
check("an empty feed parses", fw.parse_feed(c, feed(), lan) == {"game": [], "client": [], "prometheus": []})
check("the last dynamic port is accepted", fw.parse_feed(c, feed("game 192.168.68.51:32000"), lan)["game"])

bad = {
    "no header": "game 192.168.68.51:23456\nend\n",
    "no end": "sj-firewall 1\nclient 192.168.68.51\n",
    "empty file": "",
    "other version": "sj-firewall 2\nend\n",
    "text after end": feed() + "client 192.168.68.51\n",
    "address off the subnet": feed("client 192.168.72.1"),
    "public address": feed("prometheus 8.8.8.8"),
    "game off the subnet": feed("game 10.0.0.5:23456"),
    "network address": feed("client 192.168.68.0"),
    "broadcast address": feed("client 192.168.71.255"),
    "port below the range": feed("game 192.168.68.51:19999"),
    "port above the range": feed("game 192.168.68.51:32001"),
    "Nomad's port": feed("game 192.168.68.51:4646"),
    "game without port": feed("game 192.168.68.51"),
    "client with port": feed("client 192.168.68.51:9100"),
    "unknown kind": feed("proxy 192.168.68.51"),
    "IPv6": feed("client fd00::1"),
    "leading zero": feed("client 192.168.068.51"),
    "subnet instead of address": feed("client 192.168.68.0/24"),
    "injected rule": feed("client 192.168.68.51 }; flush ruleset"),
    "blank line": feed(""),
    "too many games": feed(*[f"game 192.168.68.51:{20000 + i}" for i in range(c["limits"]["game"] + 1)]),
    "too large": feed(*["client 192.168.68.51"] * 1000),
}
for name, text in bad.items():
    check(f"rejected: {name}", rejects(fw.parse_feed, c, text, lan))

m = fw.merge({"game": [], "client": [], "prometheus": []}, e)
check("clients and prometheus survive an empty list", m["client"] == e["client"] and m["prometheus"] == e["prometheus"])
check("games follow an empty list", m["game"] == [])

s = fw.to_sets(c, e, {"192.168.68.51"})
check("game entries become set elements", s["games"][0] == "192.168.68.51 . 23456")
check("local bridge admitted when this host is a client", s["game_local"] == ['"nomad"'] and s["tunnel_local"] == [])
s = fw.to_sets(c, e, {"192.168.68.64"})
check("local bridge reaches the tunnel only beside prometheus", s["game_local"] == [] and s["tunnel_local"] == ['"nomad"'])
cmds = fw.set_commands(s)
check("every set is replaced in one batch", cmds.count("flush set inet sj_firewall") == 5)

# --- rules
r = fw.ruleset(c)
def chain(name):
    body = re.search(rf"\n\tchain {name} \{{\n(.*?)\n\t\}}", r, re.S)[1]
    return [l.strip() for l in body.splitlines() if l.strip() and not l.strip().startswith("#")]
check("rules live in their own table", re.findall(r"^(?:delete )?table (\S+ \S+)", r, re.M) == ["inet sj_firewall"] * 3
      and "flush ruleset" not in r)
check("no placeholder is left", "$" not in r)
check("dynamic sets start empty", all(re.search(rf"set {n} \{{ type [^;]+; \}}", r) for n in s))
for n in ("from_game", "from_tunnel", "to_game", "game_callers", "to_tunnel", "tunnel_callers", "to_host", "from_host", "guarded"):
    check(f"{n} ends in drop", chain(n)[-1].endswith("drop"))
for n in ("guarded", "to_host", "from_host"):
    check(f"{n} drops IPv6 first", chain(n)[0].startswith("meta nfproto ipv6") and chain(n)[0].endswith("drop"))
check("game egress is only to game servers", chain("from_game")[:-1] ==
      ["ip saddr 172.26.80.0/24 meta l4proto tcp ct original ip daddr . ct original proto-dst @games jump to_peer"])
check("tunnel egress list", [l for l in chain("from_tunnel") if l.endswith(("accept", "to_peer"))] == [
    "ip daddr @resolvers udp dport 53 accept", "ip daddr @resolvers tcp dport 53 accept",
    "meta l4proto tcp ct original ip daddr . ct original proto-dst @games jump to_peer",
    "ip daddr @edge tcp dport 7844 accept", "ip daddr @edge udp dport 7844 accept",
    "ip daddr @bootstrap tcp dport 443 accept"])
check("the bootstrap set starts empty", "set bootstrap { type ipv4_addr; }" in r)
check("bootstrap is api.cftunnel.com", c["bootstrap"]["host"] == "api.cftunnel.com" and len(c["bootstrap"]["ranges"]) == 15)
check("game ingress only through the mapped port", chain("to_game")[0] == "ct status dnat tcp dport 8080 jump game_callers")
check("tunnel ingress only through the mapped metrics port", chain("to_tunnel")[0] == "ct status dnat tcp dport 2000 jump tunnel_callers")
check("clients reach the game", "ip saddr @clients accept" in chain("game_callers"))
check("only prometheus reaches the tunnel", [l for l in chain("tunnel_callers") if l.endswith("accept")] ==
      ["iifname @tunnel_local ip saddr 172.26.64.0/20 accept", "ip saddr @prometheus accept"])
check("the host accepts only replies", all("reply" in l or "related" in l for l in chain("to_host") if l.endswith("accept")))
check("the host calls only mapped ports", all("reply" in l or "related" in l or "ct status dnat tcp dport" in l
                                              for l in chain("from_host") if l.endswith("accept")))
check("tunnel DNS is redirected", len(chain("dns")) == 3 and all(l.endswith("dnat ip to 1.1.1.1") for l in chain("dns")[1:]))
check("same-host callers arrive from the gateway", any("172.26.81.0/24" in l and l.endswith("snat ip to 172.26.80.1") for l in chain("nat")))
check("twenty Cloudflare endpoints", len(set(c["edge"])) == 20)

# --- CNI
for key in ("game", "tunnel"):
    n = fw.cni_config(c, key)
    kinds = [p["type"] for p in n["plugins"]]
    check(f"{key} network chain", n["name"] == f"sj-{key}" and kinds == ["bridge", "portmap", "sj-guard"])
    check(f"{key} network has a default route", n["plugins"][0]["isDefaultGateway"] is True)
    check(f"{key} leases end at reboot", n["plugins"][0]["ipam"]["dataDir"].startswith(fw.RUN_DIR))
    check(f"{key} network maps ports", n["plugins"][1]["capabilities"] == {"portMappings": True})
check("tunnel resolves through public resolvers", fw.cni_config(c, "tunnel")["plugins"][0]["dns"]["nameservers"] == ["1.1.1.1", "1.0.0.1"])

# --- job agrees with the host
text = open(job).read()
f = c["feed"]
check("job names match the host config", all(re.search(p, text, re.M) for p in (
    rf'^job "{f["job"]}"', rf'^\s*namespace\s*=\s*"{f["namespace"]}"', rf'^\s*group "{f["group"]}"',
    rf'^\s*task "{f["task"]}"', rf'destination\s*=\s*"local/{re.escape(f["file"])}"')))
check("job renders the feed framing", f"\n{fw.HEADER}\n" in text and "\nend\nEOF" in text)
for kind, svc in (("game", "scrapjack"), ("client", "node-exporter"), ("prometheus", "prometheus")):
    check(f"job takes {kind} only from the {svc} job",
        f'{{{{ range nomadService "{svc}" -}}}}\n{{{{- if and (eq .JobID "{svc}") (regexMatch $ip .Address) -}}}}\n{kind} ' in text)
check("job holds no literal address", not re.search(r"\d+\.\d+\.\d+\.\d+", text))

# --- fake host
class Host:
    def __init__(self):
        self.table, self.batches, self.ipt, self.fail = False, [], set(), False
        self.containers = {}
        self.bridges = set()
    def __call__(self, *argv, stdin=None, check=True):
        rc, out = 0, ""
        a = list(argv)
        if a[:3] == ["nft", "-c", "-f"]:
            self.tried = stdin
            rc = 1 if self.fail else 0
        elif a[0] == "nft" and a[1] == "-f":
            if self.fail:
                rc = 1
            else:
                self.batches.append(stdin)
                self.table = self.table or "table inet sj_firewall {" in stdin
                rc = 0 if self.table else 1
        elif a[:3] == ["nft", "list", "chains"]:
            out = "table inet other {\n\tchain forward {\n\t}\n}\n"
            if self.table:
                out += "table inet sj_firewall {\n" + "".join(f"\tchain {n} {{\n\t\ttype filter\n\t}}\n" for n in fw.CHAINS) + "}\n"
        elif a[0] == "iptables":
            op, rest = a[3], tuple(a[4:])
            if op == "-S": rc = 0 if ("chain",) in self.ipt else 1
            elif op == "-N": self.ipt.add(("chain",))
            elif op == "-C": rc = 0 if rest in self.ipt else 1
            elif op == "-A": self.ipt.add(rest)
            elif op == "-I": self.ipt.add((rest[0],) + rest[2:])
        elif a[:3] == ["ip", "link", "show"]:
            rc = 0 if a[-1] in self.bridges else 1
        elif a[:3] == ["ip", "link", "add"]:
            self.bridges.add(a[4])
        elif a[:3] == ["ip", "-j", "-4"]:
            out = json.dumps([{"dev": "eth0"}] if a[3] == "route" else [
                {"ifname": "eth0", "addr_info": [{"local": "192.168.68.51", "prefixlen": 22}]},
                {"ifname": "nomad", "addr_info": [{"local": "172.26.64.1", "prefixlen": 20}]}])
        elif a[:2] == ["docker", "ps"]:
            out = "".join(f"{k} {v[0]}\n" for k, v in self.containers.items())
        elif a[:2] == ["docker", "inspect"]:
            _, alloc, env = self.containers[a[-1]]
            out = alloc + "\n" + json.dumps([f"{k}={v}" for k, v in env.items()])
        if check and rc:
            raise RuntimeError("failed")
        return types.SimpleNamespace(returncode=rc, stdout=out, stderr="")

h = Host()
fw.run = h
fw.sysctl = lambda *a: None
cni = [fw.cni_path(c, k) for k in ("game", "tunnel")]

def no_lookup(*a):
    raise AssertionError("lookup at startup")
fw.resolve = no_lookup
fw.check(c)
check("check tests filled sets and loads nothing", "add element inet sj_firewall bootstrap" in h.tried
      and not h.table and not h.batches and not os.path.exists(fw.RUN_DIR))
h.fail = True
try:
    fw.check(c); ok = False
except RuntimeError:
    ok = True
check("check fails on rules nftables refuses", ok)
try:
    fw.up(c); ok = False
except RuntimeError:
    ok = True
check("a failed load offers no network", ok and not any(map(os.path.exists, cni)) and not h.ipt)
h.fail = False
fw.up(c)
check("a good load offers both networks", all(map(os.path.exists, cni)))
check("the first load has empty sets", "add element" not in h.batches[-1])
check("iptables passes both bridges", len(h.ipt) == 6)
check("bridges exist before CNI runs", {"sj-game", "sj-tunnel"} <= h.bridges)

nets, mine = fw.local_network(c)
check("local subnet comes from the default route", nets == lan and mine == {"192.168.68.51"})

c["feed"]["alloc_dir"] = f"{tmp}/alloc"
A1, A2 = "11111111-2222-3333-4444-555555555555", "aaaaaaaa-2222-3333-4444-555555555555"
def alloc(a, jobid="sj-firewall"):
    d = f"{tmp}/alloc/{a}/feed/local"
    os.makedirs(d, exist_ok=True)
    h.containers[a[:4]] = (f"feed-{a}", a, {"NOMAD_NAMESPACE": "default", "NOMAD_JOB_ID": jobid,
                                            "NOMAD_GROUP_NAME": "feed", "NOMAD_TASK_NAME": "feed", "NOMAD_ALLOC_ID": a})
    return f"{d}/{f['file']}"
def put(path, text, mode=0o644):
    with open(path + ".new", "w") as fh:
        fh.write(text)
    os.chmod(path + ".new", mode)
    os.replace(path + ".new", path)

w = fw.Watcher(c)
check("no feed job keeps the sets", not w.once())
put(alloc(A2, "other"), good)
check("another job's file is ignored", not w.once() and fw.saved()["game"] == [])
path = alloc(A1)
put(path, good)
check("a good feed is loaded", w.once() and fw.saved() == e and "192.168.68.51 . 23456" in h.batches[-1])
n = len(h.batches)
check("an unchanged feed loads nothing", w.once() and len(h.batches) == n)
put(path, feed("game 8.8.8.8:23456"))
check("a bad feed keeps the last good set", not w.once() and len(h.batches) == n and fw.saved() == e)
put(path, feed("client 192.168.68.99"), 0o666)
check("a world-writable feed is refused", not w.once() and len(h.batches) == n)
os.unlink(path)
put(f"{tmp}/elsewhere", feed())
os.symlink(f"{tmp}/elsewhere", path)
check("a symlinked feed is refused", not w.once() and len(h.batches) == n)
os.unlink(path)
os.mkfifo(path)
check("a fifo feed is refused", not w.once() and len(h.batches) == n)
os.unlink(path)
put(path, feed("game 192.168.68.52:30000", "client 192.168.68.51"))
check("a moved game server is followed", w.once() and fw.saved()["game"] == ["192.168.68.52:30000"])
check("prometheus is kept while absent", fw.saved()["prometheus"] == ["192.168.68.64"])

h.table = False
w.checked = None
w.once()
check("a missing table is loaded again with the entries", h.table and "192.168.68.52 . 30000" in h.batches[-1])
del h.containers[A1[:4]]
check("a stopped feed job keeps the sets", not w.once() and fw.saved()["game"] == ["192.168.68.52:30000"])
fw.up(c)
check("a reload keeps the entries", "192.168.68.52 . 30000" in h.batches[-1])

def guard(cmd, conf):
    os.environ.update(CNI_COMMAND=cmd, CNI_NETNS="")
    old_in, old_out = sys.stdin, sys.stdout
    sys.stdin, sys.stdout = io.StringIO(json.dumps(conf)), io.StringIO()
    try:
        rc = fw.main(["/opt/cni/bin/sj-guard"])
        return rc, sys.stdout.getvalue()
    finally:
        sys.stdin, sys.stdout = old_in, old_out

res = {"cniVersion": "1.0.0", "ips": [{"address": "172.26.80.2/24", "gateway": "172.26.80.1"}]}
conf = {"name": "sj-game", "prevResult": res}
rc, out = guard("ADD", conf)
check("guard passes the result on", rc == 0 and json.loads(out) == res)
check("guard answers VERSION", guard("VERSION", {})[0] == 0)
check("guard refuses a foreign address", guard("ADD", {"name": "sj-tunnel", "prevResult": res})[0] == 1)
check("guard refuses an unknown network", guard("ADD", {"name": "x", "prevResult": res})[0] == 1)
h.table = False
check("guard refuses to attach without rules", guard("ADD", conf)[0] == 1 and guard("CHECK", conf)[0] == 1)
check("guard always lets go", guard("DEL", conf)[0] == 0)
h.fail = True
try:
    fw.up(c)
except RuntimeError:
    pass
check("a failed reload withdraws the networks", not any(map(os.path.exists, cni)))

# --- bootstrap API
def reply(qid, *addrs, flags=0x8180, cname=False):
    q = b"\x03api\x08cftunnel\x03com\x00" + struct.pack("!HH", 1, 1)
    body = b""
    if cname:
        body += b"\xc0\x0c" + struct.pack("!HHIH", 5, 1, 60, 2) + b"\xc0\x0c"
    for a in addrs:
        body += b"\xc0\x0c" + struct.pack("!HHIH", 1, 1, 300, 4) + socket.inet_aton(a)
    return struct.pack("!HHHHHH", qid, flags, 1, len(addrs) + cname, 0, 0) + q + body

check("DNS answers parse", fw.dns_answers(reply(7, "104.18.0.109", "104.18.1.109", cname=True), 7) == ["104.18.0.109", "104.18.1.109"])
check("a truncated DNS answer is noticed", fw.dns_answers(reply(7, flags=0x8380), 7) is None)
for name, msg in {"another id": reply(8, "104.18.0.109"), "a query": reply(7, flags=0x0100), "NXDOMAIN": reply(7, flags=0x8183),
                  "cut short": reply(7, "104.18.0.109")[:-2], "garbage": b"\x00", "cut header": reply(7, "104.18.0.109")[:30]}.items():
    check(f"DNS reply refused: {name}", rejects(fw.dns_answers, msg, 7))

asked, answers = [], {}
def fake_resolve(name, server, timeout):
    asked.append((name, server))
    if server not in answers:
        raise socket.timeout("timed out")
    return answers[server]
fw.resolve = fake_resolve
h.fail = False
fw.up(c)
check("startup makes no lookup", asked == [])
bs = fw.Bootstrap(c)
n = len(h.batches)
check("a failed first lookup loads nothing", not bs.once() and len(h.batches) == n)
check("both public resolvers are asked", asked == [("api.cftunnel.com", "1.1.1.1"), ("api.cftunnel.com", "1.0.0.1")])
answers["1.0.0.1"] = ["104.18.0.109", "8.8.8.8", "192.168.68.50", "104.18.1.109"]
check("the second resolver stands in", bs.once())
check("only Cloudflare addresses are loaded", h.batches[-1].endswith("bootstrap { 104.18.0.109, 104.18.1.109 }\n"))
n = len(h.batches)
answers.clear()
check("a failed lookup keeps the addresses", not bs.once() and len(h.batches) == n and len(fw.saved_bootstrap(c)) == 2)
answers["1.1.1.1"] = ["10.0.0.1", "8.8.4.4"]
check("an answer outside the ranges keeps the addresses", not bs.once() and len(h.batches) == n)
answers["1.1.1.1"] = ["172.64.1.1"]
check("a new address joins the recent ones", bs.once() and len(fw.saved_bootstrap(c)) == 3)
keep = c["bootstrap"]["keep_seconds"]
check("old addresses expire", fw.remember(c, {"104.18.0.109": 0}, ["172.64.1.1"], keep) == {"172.64.1.1": keep})
many = {f"104.18.0.{i}": 100 for i in range(50)}
check("the number of addresses is bounded", len(fw.remember(c, many, ["172.64.1.1"], 101)) == c["bootstrap"]["max"])
fw.up(c)
check("a reload keeps the bootstrap addresses", "172.64.1.1" in h.batches[-1])
with open(f"{fw.RUN_DIR}/bootstrap.json", "w") as fh:
    json.dump({"8.8.8.8": 1, "104.18.0.109": 1}, fh)
check("saved addresses are checked again", list(fw.saved_bootstrap(c)) == ["104.18.0.109"])
h.table = False
check("a missing table does not stop the lookups", not bs.once())

with open(f"{tmp}/rules.nft", "w") as fh:
    fh.write(r + fw.set_commands(fw.to_sets(c, e, {"192.168.68.51", "192.168.68.64"})) + fw.bootstrap_commands(["104.18.0.109"]))
sys.exit(1 if failed else 0)
PY
  PASS=$((PASS + 1))
else
  FAIL=$((FAIL + 1))
fi

# Load the rules for real where an unprivileged or sudo network namespace works.
if command -v nft >/dev/null 2>&1 || [[ -x /usr/sbin/nft ]]; then
  NFT="$(command -v nft || echo /usr/sbin/nft)"
  if unshare -rn "$NFT" list ruleset >/dev/null 2>&1; then
    check "nftables accepts the rules" unshare -rn "$NFT" -c -f "$TMP/rules.nft"
  elif sudo -n unshare -n "$NFT" list ruleset >/dev/null 2>&1; then
    check "nftables accepts the rules" sudo -n unshare -n "$NFT" -c -f "$TMP/rules.nft"
  else
    echo "skip nftables check: no network namespace"
  fi
else
  echo "skip nftables check: nft is not installed"
fi

# --- job
check "feed job is a system job" has '^  type += "system"' "$JOB"
check "feed job runs unprivileged" has 'user += "65534:65534"' "$JOB"
check "feed job has no network" has 'network_mode += "none"' "$JOB"
check "feed job drops capabilities" has 'cap_drop += \["all"\]' "$JOB"
check "feed job needs nothing from the host" lacks 'volume|privileged|identity|cni/|nomadVar|secret' "$JOB"
check "feed updates do not restart the task" has 'change_mode += "noop"' "$JOB"
if command -v nomad >/dev/null 2>&1; then
  # shellcheck disable=SC2016
  check "nomad accepts the feed job" bash -c 'NOMAD_ADDR=http://127.0.0.1:1 nomad job validate "$1" >/dev/null' _ "$JOB"
fi

# --- units and Ansible
check "firewall loads before Nomad" has '^Before=.*nomad\.service' "$FILES/sj-firewall.service"
check "Nomad requires the firewall" has '^Requires=sj-firewall\.service' "$FILES/nomad-sj-firewall.conf"
check "Nomad starts after the firewall" has '^After=sj-firewall\.service' "$FILES/nomad-sj-firewall.conf"
check "stopping the unit keeps the rules" lacks '^ExecStop' "$FILES/sj-firewall.service"
check "the feed service restarts" has '^Restart=always' "$FILES/sj-firewall-feed.service"
check "the role never restarts the firewall unit" lacks 'state: restarted' <(sed -n '/name: sj-firewall.service/,/^$/p' "$ROLE/tasks/main.yml")
check "templates retry without limit" bash -c "tr -d ' \n' <'$CLIENT' | grep -q 'template{nomad_retry{attempts=0}}'"
check "Nomad reads the directory the firewall writes" has "cni_config_dir = \"$(sed -n 's/.*"SJ_FIREWALL_CNI", "\(.*\)")/\1/p' "$FILES/sj-firewall")\"" "$CLIENT"
check "the feed is read from Nomad's data directory" has "\"alloc_dir\": \"$(sed -n 's/^data_dir *= *"\(.*\)"/\1/p' "$CLIENT")/alloc\"" "$FILES/config.json"
check "the role tests new rules before installing them" awk '
  /sj-firewall", check\]/ { tested = 1 }
  /dest: "\{\{ sj_firewall_(conf_dir|bin) \}\}/ { n++; if (!tested) bad = 1 }
  END { exit !(tested && n == 2 && !bad) }
' "$ROLE/tasks/main.yml"
check "bootstrap applies the role" has 'name: sj_firewall' "$ROOT/bootstrap/nomad/roles/nomad_client/tasks/main.yml"
check "the patch playbook applies the role while drained" awk '
  /- name: Wait for drain to complete/ { drained = 1 }
  /- name: Disable drain \(make node eligible\)/ { drained = 0 }
  /name: ..\/roles\/sj_firewall/ { n++; if (!drained) bad = 1 }
  END { exit !(n == 1 && !bad) }
' "$PATCH"

echo "${PASS} passed, ${FAIL} failed"
[[ "$FAIL" -eq 0 ]]
