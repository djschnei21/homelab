#!/usr/bin/env bash
# Store the secrets of Scrapjack's public access in Nomad variables.
# Run as agent on homelab-agent.
#
#   scrapjack-secrets.sh                    store what is missing, keep the rest
#   scrapjack-secrets.sh --rotate tunnel    replace the tunnel token
#   scrapjack-secrets.sh --rotate proxy     replace the shared proxy secret
#   scrapjack-secrets.sh --rotate all       replace both
#
# TUNNEL_TOKEN is asked for without echo. The whole install command that
# Cloudflare shows may be pasted. PROXY_SECRET is generated here and copied
# to every task that needs it. Other items in those variables are kept.
# Secrets stay in memory and travel over pipes, never in arguments or files.
set +x
set -euo pipefail
umask 077

usage() {
  cat <<'EOF'
usage: scrapjack-secrets.sh [--rotate tunnel|proxy|all]

  (no option)       Store the tunnel token and the proxy secret where they
                    are missing. Values already stored are kept.
  --rotate tunnel   Ask for a new tunnel token and replace the stored one.
  --rotate proxy    Generate a new proxy secret and replace it everywhere.
                    Game servers and both proxies restart.
  --rotate all      Replace both.
EOF
}

rotate=""
while (($#)); do
  case "$1" in
    -h | --help)
      usage
      exit 0
      ;;
    --rotate)
      rotate="${2:-}"
      shift $(($# > 1 ? 2 : 1))
      ;;
    --rotate=*)
      rotate="${1#--rotate=}"
      shift
      ;;
    *)
      # The argument may be a secret pasted by mistake, so it is not repeated.
      echo "unknown argument. Secrets are never taken from the command line." >&2
      usage >&2
      exit 2
      ;;
  esac
  case "$rotate" in
    tunnel | proxy | all) ;;
    *)
      echo "--rotate takes tunnel, proxy or all" >&2
      exit 2
      ;;
  esac
done

for tool in nomad python3; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "${tool} is not installed or not on PATH" >&2
    exit 1
  fi
done

if [[ -z "${NOMAD_TOKEN:-}" ]]; then
  token_file="${NOMAD_MANAGEMENT_TOKEN_FILE:-/home/agent/.nomad-management-token}"
  if [[ ! -f "$token_file" || ! -r "$token_file" ]]; then
    echo "NOMAD_TOKEN is not set and ${token_file} cannot be read. Run this as agent on homelab-agent." >&2
    exit 1
  fi
  line=""
  IFS= read -r line <"$token_file" || true
  line="${line%$'\r'}"
  line="${line#NOMAD_TOKEN=}"
  if [[ ! "$line" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]; then
    echo "${token_file} must contain NOMAD_TOKEN=<secret>" >&2
    exit 1
  fi
  NOMAD_TOKEN="$line"
  unset line
fi
export NOMAD_TOKEN
# The address the workflows use. homelab-agent runs no Nomad of its own.
export NOMAD_ADDR="${NOMAD_ADDR:-http://192.168.68.65:4646}"
export NOMAD_CLI_SHOW_HINTS=0 NOMAD_CLI_NO_COLOR=1

# The program arrives on fd 3, which leaves stdin for the prompt.
exec python3 -I /dev/fd/3 "$rotate" 3<<'PY'
import base64, binascii, json, os, re, secrets, select, subprocess, sys, termios, time, uuid

TOKEN_PATH = "nomad/jobs/scrapjack-tunnel/edge/cloudflared"
TOKEN_ITEM = "TUNNEL_TOKEN"
PROXY_ITEM = "PROXY_SECRET"
# Path -> items that are expected there already.
PROXY_PATHS = {
    "nomad/jobs/scrapjack/game/server": ("username", "token"),
    "nomad/jobs/tailscale-proxy/proxy/caddy": ("TS_AUTHKEY", "TS_AUTHKEY_SCRAPJACK"),
    "nomad/jobs/scrapjack-tunnel/edge/caddy": (),
}
PROXY_FORM = re.compile(r"[0-9a-f]{64}")
CANDIDATE = re.compile(r"[A-Za-z0-9+/]{40,}={0,2}")
MAX_INPUT = 65536
# After the first pasted line, wait this long for more lines of the paste.
PASTE_GAP = 0.5


class Stop(Exception):
    pass


def nomad(*args, data=None):
    try:
        r = subprocess.run(["nomad", "var", args[0], "-namespace=default", *args[1:]],
                           input=data if data is not None else b"", capture_output=True, timeout=60)
    except subprocess.TimeoutExpired:
        raise Stop("Nomad did not answer within a minute")
    return r.returncode, r.stdout.decode("utf-8", "replace"), r.stderr.decode("utf-8", "replace")


def why(err):
    """A reason safe to print. Nomad's own text is not passed on."""
    if "Permission denied" in err or "403" in err:
        return "permission denied; this needs the management token"
    if "Check-and-Set conflict" in err:
        return "it changed while this ran; run the script again"
    if any(s in err for s in ("connection refused", "no such host", "timeout", "deadline exceeded", "no route", "No cluster leader")):
        return f"cannot reach Nomad at {os.environ.get('NOMAD_ADDR')}"
    return "nomad reported an error"


def read_var(path):
    """-> (items, modify index). Index 0 means the variable does not exist."""
    rc, out, err = nomad("get", "-out=json", path)
    if rc:
        if "Variable not found" in err + out:
            return {}, 0
        raise Stop(f"cannot read {path}: {why(err)}")
    try:
        v = json.loads(out)
        items, index = v["Items"], v["ModifyIndex"]
        if not isinstance(items, dict) or not isinstance(index, int) or index <= 0:
            raise ValueError
        if not all(isinstance(x, str) for x in items.values()):
            raise ValueError
    except (ValueError, KeyError, TypeError):
        raise Stop(f"cannot understand Nomad's answer for {path}")
    return items, index


def write_var(path, var, item, value):
    items, index = var
    spec = json.dumps({"Namespace": "default", "Path": path, "Items": {**items, item: value}}).encode()
    rc, out, err = nomad("put", "-in=json", "-out=none", f"-check-index={index}", "-", data=spec)
    if rc:
        raise Stop(f"cannot write {path}: {why(err + out)}")


def is_token(word):
    """A tunnel token is base64 of JSON naming an account, a tunnel and its secret."""
    try:
        t = json.loads(base64.b64decode(word, validate=True))
        if not isinstance(t, dict) or not isinstance(t.get("a"), str) or not t["a"]:
            return False
        uuid.UUID(t["t"])
        return bool(base64.b64decode(t["s"], validate=True))
    except (binascii.Error, ValueError, KeyError, TypeError, AttributeError, RecursionError):
        return False


def find_token(text):
    found = {w for w in CANDIDATE.findall(text) if is_token(w)}
    if len(found) > 1:
        raise Stop("the input holds more than one tunnel token; nothing was changed")
    return found.pop() if found else None


def ask_hidden(prompt):
    fd = 0
    tty = os.isatty(fd)
    old = termios.tcgetattr(fd) if tty else None
    buf = b""

    def text():
        return buf.decode("utf-8", "replace")

    try:
        if tty:
            quiet = termios.tcgetattr(fd)
            quiet[3] &= ~(termios.ECHO | termios.ECHONL)
            termios.tcsetattr(fd, termios.TCSAFLUSH, quiet)
        sys.stderr.write(prompt)
        sys.stderr.flush()
        while len(buf) < MAX_INPUT:
            wait = None
            if tty and buf.endswith(b"\n") and buf.strip():
                # Cloudflare's install steps span several lines. Take the
                # rest of a paste. Steps that have not reached the token yet
                # may go on until an empty line.
                pending = "cloudflared" in text() and not find_token(text())
                if not pending or re.search(rb"\n[ \t\r]*\n$", buf):
                    wait = PASTE_GAP
            if wait is not None and not select.select([fd], [], [], wait)[0]:
                break
            chunk = os.read(fd, 4096)
            if not chunk:
                break
            buf += chunk
    finally:
        if tty:
            # Drop whatever is left of a paste, so the shell never runs it.
            time.sleep(0.05)
            termios.tcsetattr(fd, termios.TCSAFLUSH, old)
            sys.stderr.write("\n")
    return text()


def main(rotate):
    want_token = rotate in ("", "tunnel", "all")
    want_proxy = rotate in ("", "proxy", "all")

    # Read and decide everything before the first write.
    token_var = read_var(TOKEN_PATH) if want_token else None
    proxy_vars = {p: read_var(p) for p in PROXY_PATHS} if want_proxy else {}

    secret = None
    if want_proxy:
        stored = {items[PROXY_ITEM] for items, _ in proxy_vars.values() if items.get(PROXY_ITEM)}
        if rotate or not stored:
            secret, origin = secrets.token_hex(32), "new"
        elif len(stored) > 1:
            raise Stop(f"{PROXY_ITEM} differs between variables; run with --rotate proxy to replace it everywhere")
        else:
            (secret,), origin = stored, "reused"
            if not PROXY_FORM.fullmatch(secret):
                raise Stop(f"the stored {PROXY_ITEM} is not 64 hex characters; run with --rotate proxy to replace it")
        for path, expected in PROXY_PATHS.items():
            missing = [k for k in expected if k not in proxy_vars[path][0]]
            if missing:
                print(f"warning: {path} has no {' or '.join(missing)}; that job needs it to run", file=sys.stderr)

    token = None
    if want_token and (rotate or not token_var[0].get(TOKEN_ITEM)):
        text = ask_hidden("Paste the tunnel token or Cloudflare's install command, then press Enter (input is hidden): ")
        token = find_token(text)
        if not token:
            raise Stop("no Cloudflare tunnel token found in the input; nothing was changed")
        if token == token_var[0].get(TOKEN_ITEM):
            raise Stop("that is the tunnel token already stored; refresh it in the Cloudflare dashboard first")

    if want_token:
        if token:
            write_var(TOKEN_PATH, token_var, TOKEN_ITEM, token)
            print(f"stored {TOKEN_ITEM} in {TOKEN_PATH}")
        else:
            print(f"kept {TOKEN_ITEM} in {TOKEN_PATH} (--rotate tunnel replaces it)")
    if want_proxy:
        for path, var in proxy_vars.items():
            if var[0].get(PROXY_ITEM) == secret:
                print(f"kept {PROXY_ITEM} in {path}")
            else:
                write_var(path, var, PROXY_ITEM, secret)
                print(f"stored {origin} {PROXY_ITEM} in {path}")


try:
    main(sys.argv[1])
except Stop as e:
    sys.exit(f"error: {e}")
except KeyboardInterrupt:
    sys.exit("interrupted")
except Exception as e:
    # A traceback could carry values.
    sys.exit(f"error: unexpected {type(e).__name__}")
PY
