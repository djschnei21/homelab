#!/usr/bin/env bash
# Exercises scripts/scrapjack-secrets.sh with a fake nomad. No cluster.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/scripts/scrapjack-secrets.sh"

PASS=0
FAIL=0

check() {
  local name=$1
  shift
  if "$@"; then
    echo "ok ${name}"
    PASS=$((PASS + 1))
  else
    echo "FAIL ${name}" >&2
    FAIL=$((FAIL + 1))
  fi
}

assert_eq() {
  local got=$1 want=$2
  if [[ $got != "$want" ]]; then
    printf 'got:  %s\nwant: %s\n' "$got" "$want" >&2
    return 1
  fi
}

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/tmp"

# Variables live in $FAKE/vars.json. Every argument list is recorded.
cat >"$WORK/bin/nomad" <<'EOF'
#!/usr/bin/env python3
import json, os, sys
d = os.environ["FAKE"]
args = sys.argv[1:]
with open(d + "/argv", "a") as f:
    f.write(" ".join(args) + "\n")
with open(d + "/env", "w") as f:
    f.write(os.environ.get("NOMAD_TOKEN", "") + " " + os.environ.get("NOMAD_ADDR", ""))
if os.path.exists(d + "/down"):
    sys.exit('Error retrieving variable: Get "http://x/v1/var/y": dial tcp: connect: connection refused')
if os.environ.get("NOMAD_TOKEN") != os.environ["WANT_TOKEN"]:
    sys.exit("Error retrieving variable: Unexpected response code: 403 (Permission denied)")
db = json.load(open(d + "/vars.json"))
if args[0] != "var" or "-namespace=default" not in args:
    sys.exit("unexpected call")
if args[1] == "get":
    if "-out=json" not in args:
        sys.exit("unexpected call")
    v = db.get(args[-1])
    if v is None:
        sys.exit("Variable not found")
    print(json.dumps({"Namespace": "default", "Path": args[-1], **v}))
elif args[1] == "put":
    if not {"-in=json", "-out=none", "-"} <= set(args):
        sys.exit("unexpected call")
    index = int([a for a in args if a.startswith("-check-index=")][0].split("=")[1])
    spec = json.load(sys.stdin)
    path = spec["Path"]
    if os.path.exists(d + "/fail") and open(d + "/fail").read().strip() == path:
        sys.exit("Failed to parse variable data: " + json.dumps(spec))
    have = db.get(path, {}).get("ModifyIndex", 0)
    if index != have:
        sys.exit("Check-and-Set conflict")
    db[path] = {"ModifyIndex": have + 10, "Items": spec["Items"]}
    json.dump(db, open(d + "/vars.json", "w"))
    with open(d + "/puts", "a") as f:
        f.write(path + "\n")
else:
    sys.exit("unexpected call")
EOF
chmod 755 "$WORK/bin/nomad"

MGMT=11111111-2222-3333-4444-555555555555
OTHER=99999999-8888-7777-6666-555555555555
printf 'NOMAD_TOKEN=%s\n' "$MGMT" >"$WORK/mgmt"

TUNNEL=nomad/jobs/scrapjack-tunnel/edge/cloudflared
GAME=nomad/jobs/scrapjack/game/server
TAIL=nomad/jobs/tailscale-proxy/proxy/caddy
EDGE=nomad/jobs/scrapjack-tunnel/edge/caddy

make_token() {
  printf '{"a":"0123456789abcdef0123456789abcdef","t":"%s","s":"%s"}' "$1" "$(printf '%s' "$2" | base64 -w0)" | base64 -w0
}
T1=$(make_token aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee "first-fake-tunnel-secret-0123456")
T2=$(make_token aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee "other-fake-tunnel-secret-0123456")

reset() {
  rm -f "$WORK"/{argv,env,puts,down,fail,all}
  : >"$WORK/argv"
  : >"$WORK/puts"
  : >"$WORK/all"
  cat >"$WORK/vars.json" <<EOF
{"$GAME": {"ModifyIndex": 5, "Items": {"username": "someone", "token": "registry-\"quoted\"\\n\${x}"}},
 "$TAIL": {"ModifyIndex": 6, "Items": {"TS_AUTHKEY": "tail-key-one", "TS_AUTHKEY_SCRAPJACK": "tail-key-two"}}}
EOF
  cp "$WORK/vars.json" "$WORK/before.json"
}

# item PATH KEY [FILE]
item() {
  python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2],{}).get("Items",{}).get(sys.argv[3],""))' "${3:-$WORK/vars.json}" "$1" "$2"
}
set_item() {
  python3 -c '
import json,sys
f,p,k,v=sys.argv[1:]
db=json.load(open(f)); e=db.setdefault(p,{"ModifyIndex":3,"Items":{}})
if v: e["Items"][k]=v
else: e["Items"].pop(k,None)
json.dump(db,open(f,"w"))' "$WORK/vars.json" "$@"
}

# run INPUT [ARGS...]. Sets rc.
run() {
  local input=$1
  shift
  rc=0
  printf '%s' "$input" | env -u NOMAD_TOKEN -u NOMAD_ADDR PATH="$WORK/bin:$PATH" TMPDIR="$WORK/tmp" FAKE="$WORK" \
    WANT_TOKEN="${WANT:-$MGMT}" NOMAD_MANAGEMENT_TOKEN_FILE="${FILE:-$WORK/mgmt}" ${EXTRA[@]+"${EXTRA[@]}"} \
    bash ${SHELLFLAGS[@]+"${SHELLFLAGS[@]}"} "$SCRIPT" "$@" >"$WORK/out" 2>&1 || rc=$?
  cat "$WORK/out" >>"$WORK/all"
}
EXTRA=()
SHELLFLAGS=()
said() { grep -qF -- "$1" "$WORK/out"; }
unchanged() { cmp -s "$WORK/vars.json" "$WORK/before.json"; }
no_puts() { [[ ! -s "$WORK/puts" ]]; }
hex64() { [[ $1 =~ ^[0-9a-f]{64}$ ]]; }
differ() { [[ $1 != "$2" ]]; }
same_secret() { [[ -n $(item "$GAME" PROXY_SECRET) && $(item "$GAME" PROXY_SECRET) == "$(item "$TAIL" PROXY_SECRET)" && $(item "$GAME" PROXY_SECRET) == "$(item "$EDGE" PROXY_SECRET)" ]]; }
kept() {
  [[ $(item "$GAME" username) == someone && $(item "$GAME" token) == "$(item "$GAME" token "$WORK/before.json")" &&
    $(item "$TAIL" TS_AUTHKEY) == tail-key-one && $(item "$TAIL" TS_AUTHKEY_SCRAPJACK) == tail-key-two ]]
}
# No secret in the output or in any argument list.
clean() {
  local s
  for s in "$T1" "$T2" "$MGMT" "$OTHER" registry- tail-key- "$@"; do
    [[ -n $s ]] || continue
    if grep -qF -- "$s" "$WORK/all" "$WORK/argv"; then return 1; fi
  done
}

# ---- first run
reset
run "$T1"$'\n'
check "first run succeeds" assert_eq "$rc" 0
check "the management token comes from the file" assert_eq "$(cat "$WORK/env")" "$MGMT http://192.168.68.65:4646"
check "the tunnel token is stored" assert_eq "$(item "$TUNNEL" TUNNEL_TOKEN)" "$T1"
check "the token stays out of other variables" assert_eq "$(item "$GAME" TUNNEL_TOKEN)$(item "$TAIL" TUNNEL_TOKEN)$(item "$EDGE" TUNNEL_TOKEN)$(item "$TUNNEL" PROXY_SECRET)" ""
S1=$(item "$GAME" PROXY_SECRET)
check "the proxy secret is 64 hex characters" hex64 "$S1"
check "all three tasks share the proxy secret" same_secret
check "existing items are kept" kept
check "nothing is left in the temp directory" assert_eq "$(ls -A "$WORK/tmp")" ""

# ---- second run
: >"$WORK/puts"
run ""
check "a second run succeeds without input" assert_eq "$rc" 0
check "a second run writes nothing" no_puts
check "a second run says how to replace the token" said "--rotate tunnel"

set_item "$EDGE" PROXY_SECRET ""
set_item "$GAME" PROXY_SECRET ""
run ""
check "missing copies are filled from the stored secret" assert_eq "$rc $(item "$GAME" PROXY_SECRET) $(item "$EDGE" PROXY_SECRET)" "0 $S1 $S1"

# ---- rotation
: >"$WORK/puts"
run "$T2"$'\n' --rotate tunnel
check "--rotate tunnel replaces the token" assert_eq "$rc $(item "$TUNNEL" TUNNEL_TOKEN)" "0 $T2"
check "--rotate tunnel touches nothing else" assert_eq "$(cat "$WORK/puts")" "$TUNNEL"
run "$T2"$'\n' --rotate tunnel
check "rotating to the same token is refused" assert_eq "$rc" 1
: >"$WORK/puts"
run "" --rotate proxy
S2=$(item "$GAME" PROXY_SECRET)
check "--rotate proxy succeeds without input" assert_eq "$rc" 0
check "--rotate proxy makes a new secret" differ "$S1" "$S2"
check "the new secret reaches all three" same_secret
check "--rotate proxy leaves the token" assert_eq "$(item "$TUNNEL" TUNNEL_TOKEN)" "$T2"
check "rotation keeps existing items" kept
run "$T1"$'\n' --rotate=all
S3=$(item "$GAME" PROXY_SECRET)
check "--rotate all replaces both" assert_eq "$rc $(item "$TUNNEL" TUNNEL_TOKEN)" "0 $T1"
check "--rotate all makes a new secret" differ "$S2" "$S3"
check "no secret in output or arguments" clean "$S1" "$S2" "$S3"

# ---- conflicts
set_item "$EDGE" PROXY_SECRET "$S1"
: >"$WORK/puts"
run ""
check "differing secrets are refused" assert_eq "$rc" 1
check "differing secrets write nothing" no_puts
check "the refusal points at rotation" said "--rotate proxy"
run "" --rotate proxy
check "rotation repairs differing secrets" same_secret
for p in "$GAME" "$TAIL" "$EDGE"; do set_item "$p" PROXY_SECRET short-secret; done
run ""
check "a malformed stored secret is refused" assert_eq "$rc" 1
check "a malformed stored secret is not printed" clean short-secret

# ---- pasted install commands
accepts() {
  reset
  run "$2"
  check "accepts $1" assert_eq "$rc $(item "$TUNNEL" TUNNEL_TOKEN)" "0 $T1"
}
accepts "a token without newline" "$T1"
accepts "surrounding blanks" "  $T1 "$'\r\n'
accepts "the service install command" "sudo cloudflared service install $T1"$'\n'
accepts "the docker command" "docker run cloudflare/cloudflared:latest tunnel --no-autoupdate run --token $T1"$'\n'
accepts "a quoted --token=" "cloudflared tunnel run --token=\"$T1\""$'\n'
accepts "an environment assignment" "TUNNEL_TOKEN=$T1 cloudflared tunnel run"$'\n'
accepts "several lines of steps" $'# Add cloudflare gpg key\nsudo mkdir -p --mode=0755 /usr/share/keyrings\n\ncurl -fsSL https://pkg.cloudflare.com/cloudflare-public-v2.gpg | sudo tee /usr/share/keyrings/cloudflare-public-v2.gpg >/dev/null\n\n# Install cloudflared\nsudo apt-get update && sudo apt-get install cloudflared\n\nsudo cloudflared service install '"$T1"$'\n'

refuses() {
  reset
  run "$2"
  check "refuses $1" assert_eq "$rc" 1
  check "$1 changes nothing" unchanged
}
refuses "empty input" ""
refuses "a stray word" $'hunter2hunter2\n'
check "refused input is not printed" clean hunter2hunter2
refuses "other base64" "$(printf '{"hello":"world","padding":"0123456789012345678901234567890"}' | base64 -w0)"$'\n'
refuses "a cut-off token" "${T1:0:80}"$'\n'
refuses "two different tokens" "$T1 $T2"$'\n'

# ---- arguments
reset
run "" "$T1"
check "a secret as argument is refused" assert_eq "$rc" 2
run "" --rotate "$T1"
check "an unknown rotation is refused" assert_eq "$rc" 2
run "" --rotate
check "--rotate without a value is refused" assert_eq "$rc" 2
check "refused arguments are not printed" clean
run "" --help
check "--help works" assert_eq "$rc" 0
check "bad arguments never reach Nomad" assert_eq "$(cat "$WORK/argv")" ""

# ---- management token
reset
EXTRA=("NOMAD_TOKEN=$OTHER" "NOMAD_ADDR=http://nomad.test:4646")
WANT=$OTHER FILE=/nonexistent run "$T1"$'\n'
EXTRA=()
check "NOMAD_TOKEN and NOMAD_ADDR win" assert_eq "$rc $(cat "$WORK/env")" "0 $OTHER http://nomad.test:4646"
reset
FILE=$WORK/absent run "$T1"$'\n'
check "a missing token file is refused" assert_eq "$rc" 1
echo "NOMAD_TOKEN=not-a-uuid-value" >"$WORK/bad"
FILE=$WORK/bad run "$T1"$'\n'
check "a malformed token file is refused" assert_eq "$rc" 1
check "a malformed token file is not printed" clean not-a-uuid-value
check "the default token file is the one reconcile reads" grep -qF '/home/agent/.nomad-management-token' "$SCRIPT"
WANT=$OTHER run "$T1"$'\n'
check "a refused management token stops the run" assert_eq "$rc" 1
check "a refused management token is explained" said "permission denied"
: >"$WORK/down"
run "$T1"$'\n'
check "an unreachable Nomad stops the run" assert_eq "$rc" 1
check "an unreachable Nomad is explained" said "cannot reach Nomad"
check "failures to read write nothing" unchanged

# ---- a failed write
reset
echo "$TAIL" >"$WORK/fail"
run "$T1"$'\n'
check "a failed write stops the run" assert_eq "$rc" 1
check "a failed write prints no secret" clean "$(item "$GAME" PROXY_SECRET)"
rm "$WORK/fail"
S4=$(item "$GAME" PROXY_SECRET)
run ""
check "running again finishes the job" assert_eq "$rc $(item "$EDGE" PROXY_SECRET)" "0 $S4"

reset
SHELLFLAGS=(-x)
run "$T1"$'\n'
SHELLFLAGS=()
check "bash -x shows no secret" clean "$(item "$GAME" PROXY_SECRET)"

reset
echo '{}' >"$WORK/vars.json"
run "$T1"$'\n'
check "missing registry and tailscale items are pointed out" said "has no username or token"

# ---- on a terminal
reset
rc=0
FAKE="$WORK" WANT_TOKEN="$MGMT" PATH="$WORK/bin:$PATH" python3 - "$SCRIPT" "$MGMT" "$T1" >"$WORK/all" 2>&1 <<'PY' || rc=$?
import os, pty, sys, time
script, mgmt, token = sys.argv[1:]
pid, fd = pty.fork()
if pid == 0:
    os.environ.update(NOMAD_TOKEN=mgmt, NOMAD_ADDR="http://nomad.test:4646")
    os.execvp("bash", ["bash", script])
seen = b""
def read(until=None):
    global seen
    while until is None or until not in seen:
        try:
            chunk = os.read(fd, 4096)
        except OSError:
            return
        if not chunk:
            return
        seen += chunk
read(b"hidden): ")
os.write(fd, b"# Install cloudflared\nsudo apt-get install cloudflared\n")
time.sleep(1)
os.write(fd, f"sudo cloudflared service install {token}\n".encode())
read()
sys.stdout.write(seen.decode())
sys.exit(os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]))
PY
check "a paste over several lines works on a terminal" assert_eq "$rc $(item "$TUNNEL" TUNNEL_TOKEN)" "0 $T1"
check "the terminal does not echo the token" clean

if command -v shellcheck >/dev/null 2>&1; then
  check "secrets script is shellcheck clean" shellcheck "$SCRIPT"
else
  echo "skip shellcheck: not installed"
fi

echo "${PASS} passed, ${FAIL} failed"
[[ $FAIL -eq 0 ]]
