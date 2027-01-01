#!/usr/bin/env bash
# Exercises reconcile decisions with a fake nomad. Does not contact a cluster.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/reconcile-nomad.sh
source "$ROOT/scripts/reconcile-nomad.sh"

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

assert_eq() {
  local got="$1" want="$2"
  if [[ "$got" != "$want" ]]; then
    echo "got:  ${got}" >&2
    echo "want: ${want}" >&2
    return 1
  fi
}

assert_file_lacks() {
  local file="$1" needle="$2"
  ! grep -F -q -- "$needle" "$file"
}

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

CALLS="$TMP/calls"
: >"$CALLS"

nomad() {
  printf '%s\n' "$*" >>"$CALLS"
  local joined="$*"
  if [[ "$joined" == *"-detach"* ]]; then
    echo "refusing -detach" >&2
    return 99
  fi
  if [[ "$joined" == *"var get"* || "$joined" == *"node drain"* || "$joined" == *"job stop"* || "$joined" == *"job delete"* ]]; then
    echo "refusing forbidden nomad command" >&2
    return 98
  fi

  case "$1 $2" in
    "job plan")
      local spec=""
      for arg in "$@"; do
        spec="$arg"
      done
      case "$spec" in
        *noop.nomad.hcl)
          printf '%s\n' 'Job: "noop"' '' 'Scheduler dry-run:' '- All tasks successfully allocated.' '' 'Job Modify Index: 4'
          return 0
          ;;
        *inplace.nomad.hcl)
          printf '%s\n' '+/- Job: "inplace"' '+/- Task Group: "web" (1 in-place update)' '  +/- Task: "web" (forces in-place update)' '' 'Scheduler dry-run:' '- All tasks successfully allocated.' '' 'Job Modify Index: 9'
          return 0
          ;;
        *replace.nomad.hcl)
          printf '%s\n' '+/- Job: "replace"' '+/- Meta[version]: "1" => "2"' '+/- Task Group: "web" (1 create/destroy update)' '  +/- Task: "web" (forces create/destroy update)' '    +/- Config {' '      +/- image: "app:1" => "app:2"' '        }' '' 'Scheduler dry-run:' '- All tasks successfully allocated.' '' 'Job Modify Index: 11'
          return 1
          ;;
        *planerr.nomad.hcl)
          echo "Error during plan: connection refused"
          return 255
          ;;
        *noindex.nomad.hcl)
          printf '%s\n' '+/- Job: "noindex"' '+/- Priority: "50" => "40"'
          return 0
          ;;
        *deployfail.nomad.hcl)
          printf '%s\n' '+/- Job: "deployfail"' '+/- Count: "1" => "2" (forces create)' '' 'Scheduler dry-run:' '- All tasks successfully allocated.' '' 'Job Modify Index: 15'
          return 1
          ;;
        *downgrade.nomad.hcl)
          printf '%s\n' '+/- Job: "downgrade"' '      +/- MemoryMB: "4096" => "2048"' '      +/- CPU: "1500" => "500"' '      +/- image: "bitcoin/bitcoin:31.1" => "bitcoin/bitcoin:30.2"' 'rpcauth=downgrade-secret' '' 'Scheduler dry-run:' '- All tasks successfully allocated.' '' 'Job Modify Index: 21'
          return 1
          ;;
        *okup.nomad.hcl)
          printf '%s\n' '+/- Job: "okup"' '      +/- image: "ghcr.io/getalby/hub:v1.21.4" => "ghcr.io/getalby/hub:v1.24.0"' '      +/- MemoryMB: "512" => "1024"' '' 'Scheduler dry-run:' '- All tasks successfully allocated.' '' 'Job Modify Index: 30'
          return 0
          ;;
        *shrink.nomad.hcl)
          printf '%s\n' '+/- Job: "shrink"' '+/- Task Group: "g" (1 in-place update)' '  +/- Task: "t" (forces in-place update)' '    +/- Resources {' '      +/- CPU: "1500" => "500"' '      +/- MemoryMB: "4096" => "2048"' '      +/- MemoryMaxMB: "8192" => "0"' '        }' '' 'Scheduler dry-run:' '- All tasks successfully allocated.' '' 'Job Modify Index: 41'
          return 0
          ;;
        *trim.nomad.hcl)
          printf '%s\n' '+/- Job: "trim"' '      +/- MemoryMB: "1024" => "512"' '' 'Scheduler dry-run:' '- All tasks successfully allocated.' '' 'Job Modify Index: 42'
          return 0
          ;;
        *)
          echo "unexpected plan spec $spec" >&2
          return 97
          ;;
      esac
      ;;
    "job run")
      local spec=""
      for arg in "$@"; do
        spec="$arg"
      done
      if [[ "$spec" == *deployfail.nomad.hcl ]]; then
        echo "Deployment failed"
        echo "rpcauth=super-secret-value"
        return 1
      fi
      echo "Deployment successful"
      return 0
      ;;
    "job status")
      cat <<'EOF'
Allocations
ID        Node ID   Task Group  Version  Desired  Status   Created  Modified
abc12345  node1     web         2        run      failed   1s ago   1s ago

Summary
EOF
      echo "password=hunter2"
      return 0
      ;;
    "alloc status")
      printf '%s\n' 'Task "web" is "failed"' 'authkey=should-not-leak'
      return 0
      ;;
    "alloc logs")
      if [[ "$*" == *"-stderr"* ]]; then
        echo "stderr token=abcd"
      else
        echo "stdout line"
        echo "secret=abcd"
      fi
      return 0
      ;;
    "node status")
      printf '%s\n' 'ID  DC  Name  Status' 'abc  homelab  pinode2  ready'
      return 0
      ;;
    "job inspect")
      printf '%s\n' 'bitcoin-stack/bitcoind image=bitcoin/bitcoin:31.1 cpu=1500 memory=4096'
      return 0
      ;;
    *)
      echo "unexpected nomad invocation: $*" >&2
      return 96
      ;;
  esac
}

write_job() {
  local rel="$1" body="$2"
  mkdir -p "$TMP/tree/$(dirname "$rel")"
  printf '%s\n' "$body" >"$TMP/tree/$rel"
}

cd "$ROOT"
check "observability namespace from file" assert_eq "$(namespace_for nomad_jobs/observability/prometheus.nomad.hcl)" "default"
check "node-exporter namespace from file" assert_eq "$(namespace_for nomad_jobs/observability/node-exporter.nomad.hcl)" "default"
check "plugins directory default" assert_eq "$(namespace_for nomad_jobs/plugins/democratic-csi-iscsi-nodes.nomad.hcl)" "default"
check "plugins controller directory default" assert_eq "$(namespace_for nomad_jobs/plugins/democratic-csi-iscsi-controller.nomad.hcl)" "default"
check "scrapjack directory default" assert_eq "$(namespace_for nomad_jobs/scrapjack/scrapjack.nomad.hcl)" "default"
check "tailscale directory default" assert_eq "$(namespace_for nomad_jobs/tailscale/tailscale-proxy.nomad.hcl)" "default"
check "tunnel directory default" assert_eq "$(namespace_for nomad_jobs/tunnel/scrapjack-tunnel.nomad.hcl)" "default"

write_job "nomad_jobs/tailscale/override.nomad.hcl" 'job "override" {
  namespace = "other"
  group "g" {
    task "t" {
      driver = "docker"
    }
  }
}'
write_job "nomad_jobs/plugins/commented.nomad.hcl" 'job "commented" {
  # namespace = "other"
  group "g" {}
}'
cd "$TMP/tree"
check "file namespace wins" assert_eq "$(namespace_for nomad_jobs/tailscale/override.nomad.hcl)" "other"
check "commented namespace ignored" assert_eq "$(namespace_for nomad_jobs/plugins/commented.nomad.hcl)" "default"

plan_of() {
  local rc="$1" text="$2" f
  f="$(mktemp)"
  printf '%s\n' "$text" >"$f"
  plan_decision "$rc" "$f" "${3:-0}"
  rm -f "$f"
}

check "exit 0 empty diff is noop" assert_eq "$(plan_of 0 $'Job: "x"\n\nScheduler dry-run:\n- All tasks successfully allocated.\n\nJob Modify Index: 3')" "noop"
check "exit 0 in-place diff applies" assert_eq "$(plan_of 0 $'+/- Job: "x"\n+/- Task Group: "g" (1 in-place update)\n\nScheduler dry-run:\n- All tasks successfully allocated.\n\nJob Modify Index: 8')" "apply 8"
check "exit 1 is changes and applies" assert_eq "$(plan_of 1 $'+/- Job: "x"\n+/- Task Group: "g" (1 create/destroy update)\n\nScheduler dry-run:\n- All tasks successfully allocated.\n\nJob Modify Index: 2')" "apply 2"
check "exit 1 without diff text still applies" assert_eq "$(plan_of 1 $'Scheduler dry-run:\n- All tasks successfully allocated.\n\nJob Modify Index: 6')" "apply 6"
check "exit 255 is error" assert_eq "$(plan_of 255 $'Error during plan')" "error plan-exit-255"
check "missing index does not apply" assert_eq "$(plan_of 0 $'+/- Job: "x"\n+/- Priority: "1" => "2"')" "error missing-check-index"
assert_refuse() {
  local got="$1" needle="$2"
  [[ "$got" == "refuse "* && "$got" == *"$needle"* ]]
}

check "memory downgrade is refused" assert_refuse "$(plan_of 1 $'+/- MemoryMB: "4096" => "2048"\n\nJob Modify Index: 5')" 'MemoryMB: "4096" => "2048"'
check "cpu downgrade is refused" assert_refuse "$(plan_of 0 $'+/- CPU: "1500" => "500"\n\nJob Modify Index: 5')" 'CPU: "1500" => "500"'
check "memory max downgrade is refused" assert_refuse "$(plan_of 0 $'+/- MemoryMaxMB: "8192" => "4096"\n\nJob Modify Index: 5')" 'MemoryMaxMB: "8192" => "4096"'
check "memory upgrade still applies" assert_eq "$(plan_of 0 $'+/- MemoryMB: "2048" => "4096"\n\nJob Modify Index: 5')" "apply 5"
check "equal specs still apply" assert_eq "$(plan_of 0 $'+/- CPU: "1500" => "1500"\n+/- MemoryMB: "4096" => "4096"\n+/- image: "app:1.2.0" => "app:1.2.0"\n+/- Meta[version]: "1" => "2"\n\nJob Modify Index: 4')" "apply 4"
check "image downgrade is refused" assert_refuse "$(plan_of 1 $'+/- image: "bitcoin/bitcoin:31.1" => "bitcoin/bitcoin:30.2"\n\nJob Modify Index: 5')" 'image: "bitcoin/bitcoin:31.1" => "bitcoin/bitcoin:30.2"'
check "v-prefixed image downgrade is refused" assert_refuse "$(plan_of 0 $'+/- image: "getumbrel/electrs:v0.11.1" => "getumbrel/electrs:v0.10.10"\n\nJob Modify Index: 5')" 'getumbrel/electrs:v0.11.1'
check "shorter dotted downgrade is refused" assert_refuse "$(plan_of 0 $'+/- image: "app:1.2.1" => "app:1.2"\n\nJob Modify Index: 5')" 'image: "app:1.2.1" => "app:1.2"'
check "numeric minor downgrade is refused" assert_refuse "$(plan_of 0 $'+/- image: "app:1.10" => "app:1.9"\n\nJob Modify Index: 5')" 'image: "app:1.10" => "app:1.9"'
check "registry port tag downgrade is refused" assert_refuse "$(plan_of 0 $'+/- image: "localhost:5000/app:2.1" => "localhost:5000/app:1.0"\n\nJob Modify Index: 5')" 'localhost:5000/app:2.1'
check "image upgrade still applies" assert_eq "$(plan_of 0 $'+/- image: "ghcr.io/getalby/hub:v1.21.4" => "ghcr.io/getalby/hub:v1.24.0"\n\nJob Modify Index: 5')" "apply 5"
check "leading v equal to pin still applies" assert_eq "$(plan_of 0 $'+/- image: "app:v1.2.0" => "app:1.2.0"\n\nJob Modify Index: 5')" "apply 5"
check "suffix rollback is refused" assert_refuse "$(plan_of 0 $'+/- image: "app:1.24.0-alpine" => "app:1.21.4-alpine"\n\nJob Modify Index: 5')" 'image: "app:1.24.0-alpine" => "app:1.21.4-alpine"'
check "suffix upgrade still applies" assert_eq "$(plan_of 0 $'+/- image: "app:1.21.4-alpine" => "app:1.24.0-alpine"\n\nJob Modify Index: 5')" "apply 5"
check "higher core may change suffix" assert_eq "$(plan_of 0 $'+/- image: "app:1.21.4-alpine" => "app:1.24.0-debian"\n\nJob Modify Index: 5')" "apply 5"
check "equal tag still applies" assert_eq "$(plan_of 0 $'+/- image: "app:1.24.0-alpine" => "app:1.24.0-alpine"\n\nJob Modify Index: 5')" "apply 5"
check "equal core suffix change is refused" assert_refuse "$(plan_of 0 $'+/- image: "app:1.24.0-alpine3.20" => "app:1.24.0-alpine3.19"\n\nJob Modify Index: 5')" 'image: "app:1.24.0-alpine3.20" => "app:1.24.0-alpine3.19"'
check "equal core build metadata change is refused" assert_refuse "$(plan_of 0 $'+/- image: "app:1.24.0+build.5" => "app:1.24.0+build.9"\n\nJob Modify Index: 5')" 'image: "app:1.24.0+build.5" => "app:1.24.0+build.9"'
check "latest to pin is refused" assert_refuse "$(plan_of 0 $'+/- image: "app:latest" => "app:1.2.3"\n\nJob Modify Index: 5')" 'image: "app:latest" => "app:1.2.3"'
check "pin to latest is refused" assert_refuse "$(plan_of 0 $'+/- image: "app:1.2.3" => "app:latest"\n\nJob Modify Index: 5')" 'image: "app:1.2.3" => "app:latest"'
check "unparseable tag change is refused" assert_refuse "$(plan_of 0 $'+/- image: "app:stable" => "app:edge"\n\nJob Modify Index: 5')" 'image: "app:stable" => "app:edge"'
check "build metadata rollback is refused" assert_refuse "$(plan_of 0 $'+/- image: "app:1.24.0+build.5" => "app:1.21.4+build.9"\n\nJob Modify Index: 5')" 'image: "app:1.24.0+build.5" => "app:1.21.4+build.9"'
check "image downgrade with memory upgrade is refused" assert_refuse "$(plan_of 0 $'+/- image: "app:2.0" => "app:1.0"\n+/- MemoryMB: "256" => "512"\n\nJob Modify Index: 5')" 'image: "app:2.0" => "app:1.0"'
check "annotated image upgrade still applies" assert_eq "$(plan_of 0 $'+/- image:           "bitcoin/bitcoin:30.2" => "bitcoin/bitcoin:31.1" (forces create/destroy update)\n\nJob Modify Index: 5')" "apply 5"
check "adding memory max is an increase" assert_eq "$(plan_of 0 $'+/- MemoryMaxMB: "0" => "8192"\n\nJob Modify Index: 5')" "apply 5"
check "removing memory max is a decrease" assert_refuse "$(plan_of 0 $'+/- MemoryMaxMB: "8192" => "0"\n\nJob Modify Index: 5')" 'MemoryMaxMB: "8192" => "0"'
check "declared decrease applies" assert_eq "$(plan_of 0 $'+/- CPU: "1500" => "500"\n+/- MemoryMB: "4096" => "2048"\n+/- MemoryMaxMB: "8192" => "0"\n\nJob Modify Index: 5' 1)" "apply 5"
check "declared decrease still needs a check index" assert_eq "$(plan_of 0 $'+/- MemoryMB: "4096" => "2048"' 1)" "error missing-check-index"
check "declared image downgrade is refused" assert_refuse "$(plan_of 0 $'+/- MemoryMB: "4096" => "2048"\n+/- image: "app:2.0" => "app:1.0"\n\nJob Modify Index: 5' 1)" 'image: "app:2.0" => "app:1.0"'
check "declared pin to latest is refused" assert_refuse "$(plan_of 0 $'+/- image: "app:1.2.3" => "app:latest"\n\nJob Modify Index: 5' 1)" 'image: "app:1.2.3" => "app:latest"'

# Job names from Allow-Resource-Decrease lines in a commit message, space-joined.
trailer_jobs() {
  local value
  DECREASE_JOBS=()
  while IFS= read -r value; do
    add_decrease_jobs "$value" >&2
  done < <(decrease_trailer_values <<<"$1")
  printf '%s\n' "${DECREASE_JOBS[*]}"
}
SQUASH_MSG='Shrink jobs (#30)

* Shrink jobs

Allow-Resource-Decrease: shrink, downgrade

* Fix a typo

Co-authored-by: Test <test@example.invalid>'
check "trailer survives a squash commit body" assert_eq "$(trailer_jobs "$SQUASH_MSG")" "shrink downgrade"
check "trailer key is case-insensitive" assert_eq "$(trailer_jobs 'allow-resource-decrease: a b')" "a b"
check "trailer lines accumulate" assert_eq "$(trailer_jobs $'Allow-Resource-Decrease: a\nAllow-Resource-Decrease: b,c')" "a b c"
check "indented, mid-line, or misspelled keys are not trailers" assert_eq \
  "$(trailer_jobs $'  Allow-Resource-Decrease: a\nSee Allow-Resource-Decrease: b\nAllow-Resource-Decreases: c\n* Allow-Resource-Decrease: d')" ""
check "trailer entries that are not job names are dropped" \
  assert_eq "$(trailer_jobs 'Allow-Resource-Decrease: ok, $(id), a;b' 2>/dev/null)" "ok"
check "empty trailer declares nothing" assert_eq "$(trailer_jobs 'Allow-Resource-Decrease:')" ""

rm -rf "$TMP/tree/nomad_jobs"
: >"$CALLS"
write_job "nomad_jobs/observability/noop.nomad.hcl" 'job "noop" { group "g" {} }'
write_job "nomad_jobs/observability/inplace.nomad.hcl" 'job "inplace" { group "g" {} }'
write_job "nomad_jobs/tailscale/replace.nomad.hcl" 'job "replace" {
  namespace = "other"
  group "g" {}
}'
RECONCILE_ROOT="$TMP/tree"
NOMAD_ADDR="http://127.0.0.1:9"
set +e
( main )
main_rc=$?
set -e
check "mixed plans exit 0" assert_eq "$main_rc" "0"
check "noop was planned" grep -q "job plan -no-color -namespace=default nomad_jobs/observability/noop.nomad.hcl" "$CALLS"
check "replace plan uses the file namespace" grep -q "job plan -no-color -namespace=other nomad_jobs/tailscale/replace.nomad.hcl" "$CALLS"
check "noop was not submitted" bash -c "! grep -q 'job run .*noop.nomad.hcl' '$CALLS'"
check "in-place submitted with check index" grep -q "job run -check-index 9 -namespace=default -no-color nomad_jobs/observability/inplace.nomad.hcl" "$CALLS"
check "create/destroy submitted with check index" grep -q "job run -check-index 11 -namespace=other -no-color nomad_jobs/tailscale/replace.nomad.hcl" "$CALLS"
check "run did not pass detach" bash -c "! grep -q -- '-detach' '$CALLS'"

: >"$CALLS"
rm -rf "$TMP/tree/nomad_jobs"
write_job "nomad_jobs/plugins/a-planerr.nomad.hcl" 'job "planerr" { group "g" {} }'
write_job "nomad_jobs/plugins/z-inplace.nomad.hcl" 'job "inplace" { group "g" {} }'
set +e
( main )
main_rc=$?
set -e
check "plan error fails the run" assert_eq "$main_rc" "1"
check "later file still planned after plan error" grep -q "z-inplace.nomad.hcl" "$CALLS"
check "plan error was not submitted" bash -c "! grep -q 'job run .*planerr.nomad.hcl' '$CALLS'"

: >"$CALLS"
rm -rf "$TMP/tree/nomad_jobs"
write_job "nomad_jobs/plugins/a-downgrade.nomad.hcl" 'job "downgrade" { group "g" {} }'
write_job "nomad_jobs/plugins/z-okup.nomad.hcl" 'job "okup" { group "g" {} }'
LOG="$TMP/downgrade.log"
set +e
( GITHUB_ACTIONS=1 main >"$LOG" 2>&1 )
main_rc=$?
set -e
check "downgrade refuses the run" assert_eq "$main_rc" "1"
check "downgrade plan was printed" grep -q 'MemoryMB: "4096" => "2048"' "$LOG"
check "downgrade job recorded as refused" grep -q "refused downgrade: nomad_jobs/plugins/a-downgrade.nomad.hcl" "$LOG"
check "downgrade is a checks annotation" grep -q "::error::refused downgrade: nomad_jobs/plugins/a-downgrade.nomad.hcl" "$LOG"
check "downgrade plan secret redacted" assert_file_lacks "$LOG" "downgrade-secret"
check "downgrade was not submitted" bash -c "! grep -q 'job run .*downgrade.nomad.hcl' '$CALLS'"
check "non-downgrade still submitted after refusal" grep -q "job run -check-index 30 -namespace=default -no-color nomad_jobs/plugins/z-okup.nomad.hcl" "$CALLS"
check "downgrade run did not pass detach" bash -c "! grep -q -- '-detach' '$CALLS'"

# Pushed ranges are read from a scratch repo at the tree root.
tgit() { git -C "$TMP/tree" -c user.name=test -c user.email=test@example.invalid -c commit.gpgsign=false "$@"; }
tgit init -q
tgit commit -q --allow-empty -m "Base"
RANGE_BASE="$(tgit rev-parse HEAD)"
tgit commit -q --allow-empty -m "$SQUASH_MSG"
RANGE_SHRINK="$(tgit rev-parse HEAD)"
tgit commit -q --allow-empty -m "Unrelated change"
RANGE_LATER="$(tgit rev-parse HEAD)"

: >"$CALLS"
rm -rf "$TMP/tree/nomad_jobs"
write_job "nomad_jobs/plugins/a-shrink.nomad.hcl" 'job "shrink" { group "g" {} }'
write_job "nomad_jobs/plugins/b-trim.nomad.hcl" 'job "trim" { group "g" {} }'
write_job "nomad_jobs/plugins/c-downgrade.nomad.hcl" 'job "downgrade" { group "g" {} }'
LOG="$TMP/declared.log"
set +e
( RECONCILE_BEFORE="$RANGE_BASE" RECONCILE_AFTER="$RANGE_SHRINK" GITHUB_ACTIONS=1 main >"$LOG" 2>&1 )
main_rc=$?
set -e
check "refusals still fail a run with declared decreases" assert_eq "$main_rc" "1"
check "declared jobs are a checks notice" \
  grep -qF "::notice::resource decrease declared for: shrink downgrade (from commits ${RANGE_BASE:0:12}..${RANGE_SHRINK:0:12})" "$LOG"
check "declared decrease is submitted" grep -q "job run -check-index 41 -namespace=default -no-color nomad_jobs/plugins/a-shrink.nomad.hcl" "$CALLS"
for want in 'CPU: "1500" => "500"' 'MemoryMB: "4096" => "2048"' 'MemoryMaxMB: "8192" => "0"'; do
  check "allowed decrease notice names the job and ${want%%:*}" \
    grep -qF "::notice::allowed resource decrease for job shrink (nomad_jobs/plugins/a-shrink.nomad.hcl): +/- ${want}" "$LOG"
done
check "declaring one job does not allow another" bash -c "! grep -q 'job run .*b-trim.nomad.hcl' '$CALLS'"
check "undeclared refusal names the trailer to add" \
  grep -qF '::error::refused downgrade: nomad_jobs/plugins/b-trim.nomad.hcl: +/- MemoryMB: "1024" => "512"; declare it with Allow-Resource-Decrease: trim' "$LOG"
check "declared image downgrade is not submitted" bash -c "! grep -q 'job run .*c-downgrade.nomad.hcl' '$CALLS'"
check "declared image downgrade is refused on the image" \
  grep -qF '::error::refused downgrade: nomad_jobs/plugins/c-downgrade.nomad.hcl: +/- image: "bitcoin/bitcoin:31.1" => "bitcoin/bitcoin:30.2"' "$LOG"
check "image refusal does not offer a declaration" assert_file_lacks "$LOG" "Allow-Resource-Decrease: downgrade"
check "refused job gets no allowed-decrease notice" assert_file_lacks "$LOG" "allowed resource decrease for job downgrade"

: >"$CALLS"
rm -rf "$TMP/tree/nomad_jobs"
write_job "nomad_jobs/plugins/a-shrink.nomad.hcl" 'job "shrink" { group "g" {} }'
write_job "nomad_jobs/plugins/z-okup.nomad.hcl" 'job "okup" { group "g" {} }'
LOG="$TMP/undeclared.log"
set +e
( RECONCILE_BEFORE="$RANGE_SHRINK" RECONCILE_AFTER="$RANGE_LATER" GITHUB_ACTIONS=1 main >"$LOG" 2>&1 )
main_rc=$?
set -e
check "undeclared decrease fails the run" assert_eq "$main_rc" "1"
check "undeclared decrease is refused" \
  grep -qF '::error::refused downgrade: nomad_jobs/plugins/a-shrink.nomad.hcl: +/- CPU: "1500" => "500"; declare it with Allow-Resource-Decrease: shrink' "$LOG"
check "undeclared decrease is not submitted" bash -c "! grep -q 'job run .*a-shrink.nomad.hcl' '$CALLS'"
check "a declaration before the pushed range does not count" \
  grep -qF "::notice::resource decrease declared for: none (from commits ${RANGE_SHRINK:0:12}..${RANGE_LATER:0:12})" "$LOG"
check "other jobs still apply beside an undeclared decrease" grep -q "job run -check-index 30 -namespace=default -no-color nomad_jobs/plugins/z-okup.nomad.hcl" "$CALLS"

: >"$CALLS"
LOG="$TMP/badrange.log"
set +e
( RECONCILE_BEFORE="$(printf 'f%.0s' {1..40})" RECONCILE_AFTER="$RANGE_SHRINK" GITHUB_ACTIONS=1 main >"$LOG" 2>&1 )
main_rc=$?
set -e
check "unreadable range fails on the decrease" assert_eq "$main_rc" "1"
check "unreadable range is a checks notice" grep -qF '::notice::cannot read commits ffffffffffff..' "$LOG"
check "unreadable range declares nothing" bash -c "! grep -q 'job run .*a-shrink.nomad.hcl' '$CALLS'"
check "unreadable range notices no declaration" grep -qxF '::notice::resource decrease declared for: none' "$LOG"

: >"$CALLS"
rm -rf "$TMP/tree/nomad_jobs"
write_job "nomad_jobs/plugins/a-shrink.nomad.hcl" 'job "shrink" { group "g" {} }'
LOG="$TMP/dispatch.log"
set +e
( RECONCILE_BEFORE="" RECONCILE_AFTER="" RECONCILE_ALLOW_DECREASE=" other-job, shrink " GITHUB_ACTIONS=1 main >"$LOG" 2>&1 )
main_rc=$?
set -e
check "dispatch input decrease exits 0" assert_eq "$main_rc" "0"
check "dispatch input jobs are a checks notice" grep -qxF '::notice::resource decrease declared for: other-job shrink (from dispatch input)' "$LOG"
check "dispatch input allows the decrease" grep -q "job run -check-index 41 -namespace=default -no-color nomad_jobs/plugins/a-shrink.nomad.hcl" "$CALLS"
check "dispatch input decrease is noticed" \
  grep -qF '::notice::allowed resource decrease for job shrink (nomad_jobs/plugins/a-shrink.nomad.hcl): +/- MemoryMB: "4096" => "2048"' "$LOG"

: >"$CALLS"
rm -rf "$TMP/tree/nomad_jobs"
write_job "nomad_jobs/plugins/noop.nomad.hcl" 'job "noop" { group "g" {} }'
LOG="$TMP/status.log"
set +e
( RECONCILE_STATUS=1 GITHUB_ACTIONS=1 main >"$LOG" 2>&1 )
main_rc=$?
set -e
check "status probe exits 0" assert_eq "$main_rc" "0"
check "node status noticed" grep -q '::notice::node ' "$LOG"
check "registered task noticed" grep -q '::notice::registered bitcoin-stack/bitcoind image=bitcoin/bitcoin:31.1' "$LOG"
check "status probe plans nothing" bash -c "! grep -q 'job plan' '$CALLS'"
check "status probe reads no declarations" assert_file_lacks "$LOG" "resource decrease declared"
check "reconcile run records no status" bash -c "! grep -qE '::notice::(node|registered) ' '$TMP/declared.log'"

: >"$CALLS"
rm -rf "$TMP/tree/nomad_jobs"
write_job "nomad_jobs/plugins/deployfail.nomad.hcl" 'job "deployfail" { group "g" {} }'
write_job "nomad_jobs/plugins/z-inplace.nomad.hcl" 'job "later" { group "g" {} }'
LOG="$TMP/deploy.log"
set +e
( main >"$LOG" 2>&1 )
main_rc=$?
set -e
check "deployment failure exits non-zero" assert_eq "$main_rc" "1"
check "later file not planned after deployment failure" bash -c "! grep -q 'job plan .*inplace.nomad.hcl' '$CALLS'"
check "alloc status requested" grep -q "alloc status -namespace=default -no-color abc12345" "$CALLS"
check "stdout logs requested" grep -q "alloc logs -namespace=default -no-color -n 100 abc12345 web" "$CALLS"
check "stderr logs requested" grep -q "alloc logs -namespace=default -no-color -stderr -n 100 abc12345 web" "$CALLS"
check "rpcauth redacted" assert_file_lacks "$LOG" "super-secret-value"
check "password redacted" assert_file_lacks "$LOG" "hunter2"
check "authkey redacted" assert_file_lacks "$LOG" "should-not-leak"
check "secret redacted" assert_file_lacks "$LOG" "secret=abcd"
check "stderr token redacted" assert_file_lacks "$LOG" "token=abcd"
check "redaction marker present" grep -q '\[redacted\]' "$LOG"
check "safe log line kept" grep -q "stdout line" "$LOG"

# Jobs that fit their count to the available clients. This fake keeps its
# cluster in files, because the watched run happens in a child process.
FIT="$TMP/fit"
mkdir -p "$FIT"

# One line per client: status, or "ineligible" or "draining".
fit_nodes() {
  local n
  : >"$FIT/nodes"
  for n in "$@"; do
    case "$n" in
      ineligible) echo "homelab ready ineligible false" ;;
      draining) echo "homelab ready ineligible true" ;;
      *) echo "homelab $n eligible false" ;;
    esac >>"$FIT/nodes"
  done
}

fit_job() {
  write_job "nomad_jobs/scrapjack/fit.nomad.hcl" "job \"fit\" {
  datacenters = [\"homelab\"]
  meta {
    ${1:-fit_count_to_nodes = \"true\"}
  }
  group \"game\" {
    count = 3
    ${2:-}
  }
}"
}

fit_nomad() {
  local spec="${*: -1}" count
  case "$1 $2" in
    "node status")
      [[ ! -e "$FIT/nodes-fail" ]] || return 1
      cat "$FIT/nodes"
      [[ -e "$FIT/nodes-cut" ]] || echo end
      ;;
    "job plan")
      count="$(fit_count_of "$spec" || echo "?")"
      echo "plan ${count}" >>"$FIT/calls"
      printf '%s\n' '+/- Job: "fit"' "+/- Task Group: \"game\" (1 create/destroy update)" "  +/- Count: \"3\" => \"${count}\" (forces destroy)"
      cat "$FIT/diff"
      printf '%s\n' '' 'Scheduler dry-run:' '- All tasks successfully allocated.' '' 'Job Modify Index: 7'
      return 1
      ;;
    "job run")
      count="$(fit_count_of "$spec" || echo "?")"
      echo "run ${count} $*" | sed 's| [^ ]*/fit.nomad.hcl$||' >>"$FIT/calls"
      if [[ -e "$FIT/lose" ]]; then
        cp "$FIT/lose" "$FIT/nodes"
        [[ -e "$FIT/lose-always" ]] || rm "$FIT/lose"
        exec sleep 30
      fi
      [[ ! -e "$FIT/hang" ]] || exec sleep 30
      if [[ -e "$FIT/fail" ]]; then
        echo "Deployment failed"
        return 1
      fi
      echo "Deployment successful"
      ;;
    "job status") ;;
    *)
      echo "unexpected nomad invocation: $*" >&2
      return 96
      ;;
  esac
}

# Runs main against the fake. Sets fit_rc and fit_calls.
fit_run() {
  : >"$FIT/calls"
  fit_rc=0
  (
    nomad() { fit_nomad "$@"; }
    # shellcheck disable=SC2030,SC2034
    FIT_POLL=0.1 FIT_RUN_TIMEOUT="${FIT_TEST_TIMEOUT:-20}"
    main
  ) >"$FIT/log" 2>&1 || fit_rc=$?
  fit_calls="$(sed 's/ job run.*//' "$FIT/calls" | tr '\n' ',')"
}
fit_logged() { grep -qF -- "$1" "$FIT/log"; }
fit_reset() {
  rm -f "$FIT"/*
  printf '%s\n' '      +/- image: "app:1.0" => "app:1.1"' >"$FIT/diff"
  fit_nodes ready ready ready
}

rm -rf "$TMP/tree/nomad_jobs"
fit_job
fit_reset
fit_run
check "fit: all clients up keeps the full count" assert_eq "${fit_rc} ${fit_calls}" "0 plan 3,run 3,"
check "fit: the run keeps the check index" grep -qxF 'run 3 job run -check-index 7 -namespace=default -no-color' "$FIT/calls"

for gone in down ineligible draining initializing disconnected; do
  fit_reset
  fit_nodes ready "$gone" ready
  fit_run
  check "fit: a ${gone} client lowers the count" assert_eq "${fit_rc} ${fit_calls}" "0 plan 2,run 2,"
done
check "fit: the lowered count is submitted with the check index" grep -qxF 'run 2 job run -check-index 7 -namespace=default -no-color' "$FIT/calls"
check "fit: the lowered count is announced" fit_logged "nomad_jobs/scrapjack/fit.nomad.hcl: 2 of 3 clients available, using count 2."
check "fit: messages name the job file" fit_logged "deployment succeeded: nomad_jobs/scrapjack/fit.nomad.hcl"
check "fit: the job file keeps its count" assert_eq "$(fit_count_of "$TMP/tree/nomad_jobs/scrapjack/fit.nomad.hcl")" "3"

fit_reset
fit_nodes down down down
fit_run
check "fit: the count never drops below 1" assert_eq "${fit_rc} ${fit_calls}" "0 plan 1,run 1,"
fit_reset
fit_nodes ready ready ready ready
fit_run
check "fit: extra clients do not raise the count" assert_eq "${fit_rc} ${fit_calls}" "0 plan 3,run 3,"
fit_reset
fit_nodes ready ready
echo "elsewhere ready eligible false" >>"$FIT/nodes"
fit_run
check "fit: clients in other datacenters do not count" assert_eq "${fit_rc} ${fit_calls}" "0 plan 2,run 2,"

for broken in nodes-fail nodes-cut; do
  fit_reset
  : >"$FIT/$broken"
  fit_run
  check "fit: ${broken} submits nothing" assert_eq "${fit_rc} ${fit_calls}" "1 "
done
check "fit: unreadable clients are reported" fit_logged "cannot count available clients"

fit_reset
fit_nodes ready ready down
printf '%s\n' '      +/- image: "app:1.1" => "app:1.0"' >"$FIT/diff"
fit_run
check "fit: an image downgrade is refused at a lower count" assert_eq "${fit_rc} ${fit_calls}" "1 plan 2,"
printf '%s\n' '      +/- CPU: "2400" => "1500"' >"$FIT/diff"
fit_run
check "fit: a decrease is refused at a lower count" assert_eq "${fit_rc} ${fit_calls}" "1 plan 2,"
check "fit: the refusal names the job" fit_logged "declare it with Allow-Resource-Decrease: fit"
RECONCILE_ALLOW_DECREASE=fit fit_run
check "fit: a declared decrease applies at a lower count" assert_eq "${fit_rc} ${fit_calls}" "0 plan 2,run 2,"

fit_reset
: >"$FIT/fail"
fit_run
check "fit: a failed deployment still fails" assert_eq "${fit_rc} ${fit_calls}" "1 plan 3,run 3,"
check "fit: a failed deployment is reported as before" fit_logged "(nomad job run exit 1) Deployment failed"

fit_reset
fit_nodes ready down ready
mv "$FIT/nodes" "$FIT/lose"
fit_nodes ready ready ready
fit_run
check "fit: a client lost mid-deploy leads to a new plan" assert_eq "${fit_rc} ${fit_calls}" "0 plan 3,run 3,plan 2,run 2,"
check "fit: the lost client is announced" fit_logged "a client went away during the deployment"

fit_reset
fit_nodes ready down ready
mv "$FIT/nodes" "$FIT/lose"
fit_nodes ready ready ready
: >"$FIT/lose-always"
FIT_TEST_TIMEOUT=2 fit_run
check "fit: a deploy that outlasts the limit fails" assert_eq "${fit_rc} ${fit_calls}" "1 plan 3,run 3,plan 2,run 2,"
check "fit: the limit is reported" fit_logged "deployment failed: nomad_jobs/scrapjack/fit.nomad.hcl (stopped waiting after 2s"

fit_reset
: >"$FIT/hang"
write_job "nomad_jobs/tailscale/fit.nomad.hcl" 'job "later" { group "g" {} }'
FIT_TEST_TIMEOUT=1 fit_run
check "fit: the limit stops reconcile like any failed deployment" assert_eq "${fit_rc} ${fit_calls}" "1 plan 3,run 3,"
rm -rf "$TMP/tree/nomad_jobs/tailscale"

fit_reset
fit_job 'fit_count_to_nodes = "true"' 'count = 2'
fit_run
check "fit: two count lines are refused" assert_eq "${fit_rc} ${fit_calls}" "1 "
fit_job '# fit_count_to_nodes = "true"'
: >"$FIT/nodes-fail"
fit_run
check "fit: a job without the key reads no clients" assert_eq "${fit_rc} ${fit_calls}" "0 plan 3,run 3,"
fit_job 'version = "1"' $'meta {\n      fit_count_to_nodes = "true"\n    }'
fit_off() { ! fits_count "$TMP/tree/nomad_jobs/scrapjack/fit.nomad.hcl"; }
check "fit: only job-level meta opts in" fit_off

# count = 0 switches a job off.
fit_job
sed -i 's/count = 3/count = 0/' "$TMP/tree/nomad_jobs/scrapjack/fit.nomad.hcl"
fit_reset
fit_run
check "fit: count 0 stays 0" assert_eq "${fit_rc} ${fit_calls}" "0 plan 0,run 0,"
fit_nodes down down down
fit_run
check "fit: count 0 stays 0 with no clients" assert_eq "${fit_rc} ${fit_calls}" "0 plan 0,run 0,"

# Jobs that read the public hostname.
HOSTED='X = trimspace(file("nomad_jobs/tunnel/hostname"))'
fit_job 'fit_count_to_nodes = "true"' "$HOSTED"
mkdir -p "$TMP/tree/nomad_jobs/tunnel"
mv "$TMP/tree/nomad_jobs/scrapjack/fit.nomad.hcl" "$TMP/tree/nomad_jobs/tunnel/fit.nomad.hcl"
echo scrapjack.dev >"$TMP/tree/nomad_jobs/tunnel/hostname"
fit_reset
fit_run
check "hostname: a real one starts the tunnel" assert_eq "${fit_rc} ${fit_calls}" "0 plan 3,run 3,"
fit_nodes ready
fit_run
check "hostname: the tunnel fits the available clients" assert_eq "${fit_rc} ${fit_calls}" "0 plan 1,run 1,"
fit_nodes ready ready ready
for bad in "" "https://play.scrapjack.dev" "Play.Scrapjack.dev" "localhost" "10.0.0.1" "*.scrapjack.dev" "a.dev b.dev" $'a.dev\nb.dev' "a.dev:443" "-a.dev" "a.dev/x" 'a.dev"}'; do
  printf '%s\n' "$bad" >"$TMP/tree/nomad_jobs/tunnel/hostname"
  fit_run
  check "hostname: '${bad//$'\n'/ }' is refused" assert_eq "${fit_rc} ${fit_calls}" "1 "
done
check "hostname: the refusal names the file" fit_logged "nomad_jobs/tunnel/hostname must hold one lowercase hostname"
rm "$TMP/tree/nomad_jobs/tunnel/hostname"
fit_run
check "hostname: a missing file is refused" assert_eq "${fit_rc} ${fit_calls}" "1 "
mv "$TMP/tree/nomad_jobs/tunnel/fit.nomad.hcl" "$TMP/tree/nomad_jobs/scrapjack/fit.nomad.hcl"
echo scrapjack.dev >"$TMP/tree/nomad_jobs/tunnel/hostname"
fit_run
check "hostname: other readers start too" assert_eq "${fit_rc} ${fit_calls}" "0 plan 3,run 3,"
echo 'not a host' >"$TMP/tree/nomad_jobs/tunnel/hostname"
fit_run
check "hostname: a bad one holds other readers too" assert_eq "${fit_rc} ${fit_calls}" "1 "
fit_job 'fit_count_to_nodes = "true"' "# $HOSTED"
fit_run
check "hostname: a mention in a comment reads nothing" assert_eq "${fit_rc} ${fit_calls}" "0 plan 3,run 3,"
rm -rf "$TMP/tree/nomad_jobs"

WF="$ROOT/.github/workflows/reconcile.yml"
check "workflow has no pull_request" bash -c "! grep -q pull_request '$WF'"
check "workflow is self-hosted" grep -q 'self-hosted, homelab' "$WF"
check "workflow does not cancel in progress" grep -q 'cancel-in-progress: false' "$WF"
check "workflow sets nomad addr" grep -q 'NOMAD_ADDR: http://192.168.68.65:4646' "$WF"
check "workflow comment tracks deployment" grep -q 'until the deployment succeeds' "$WF"
check "workflow shares the cluster lock" grep -q 'group: homelab-cluster' "$WF"
check "workflow records registered tasks" grep -q 'RECONCILE_STATUS: "1"' "$WF"
# Actions keeps the first ten notices of a step. The registered tasks alone
# fill that, so they must not share the reconcile step.
check "only the status step records registered tasks" awk '
  /^      - name: / { step = $0 }
  /RECONCILE_STATUS:/ { n++; if (step !~ /- name: Record registered jobs$/) bad = 1 }
  END { exit (bad || n != 1) }
' "$WF"
check "workflow turns off nomad CLI hints" grep -q 'NOMAD_CLI_SHOW_HINTS: "0"' "$WF"
check "workflow reads the management token file" grep -q '/home/agent/.nomad-management-token' "$WF"
check "workflow does not delete ACL policies" bash -c "! grep -q 'policy delete' '$WF'"
check "workflow does not mint ACL tokens" bash -c "! grep -q 'token create' '$WF'"
check "acl policy apply is gated to main" awk '
  /- name: Apply ACL policies$/ { in_step = 1; next }
  in_step && /^        if: github\.ref == '\''refs\/heads\/main'\''$/ { found = 1; next }
  in_step && /^        run:/ { exit !found }
  END { exit !found }
' "$WF"
check "workflow fetches history for the pushed range" grep -q 'fetch-depth: 0' "$WF"
check "workflow passes the pushed range" bash -c "grep -qF 'RECONCILE_BEFORE: \${{ github.event.before }}' '$WF' && grep -qF 'RECONCILE_AFTER: \${{ github.event.after }}' '$WF'"
check "workflow dispatch takes the decrease input" awk '
  /^  workflow_dispatch:/ { in_dispatch = 1; next }
  in_dispatch && /^  [^ ]/ { in_dispatch = 0 }
  in_dispatch && /^      allow_resource_decrease:$/ { found = 1 }
  END { exit !found }
' "$WF"
check "workflow passes the decrease input" grep -qF 'RECONCILE_ALLOW_DECREASE: ${{ inputs.allow_resource_decrease }}' "$WF"
check "workflow expressions reach the script only through env" bash -c "! grep -F '\${{' '$WF' | grep -vqE '^ +RECONCILE_[A-Z_]+: \\$\\{\\{ [a-z_.]+ \\}\\}$'"

PATCH="$ROOT/.github/workflows/patch-infra.yml"
check "patch workflow has no pull_request" bash -c "! grep -q pull_request '$PATCH'"
check "patch workflow is self-hosted" grep -q 'self-hosted, homelab' "$PATCH"
check "patch workflow does not cancel in progress" grep -q 'cancel-in-progress: false' "$PATCH"
check "patch workflow shares the cluster lock" grep -q 'group: homelab-cluster' "$PATCH"
check "patch workflow can be dispatched" grep -q 'workflow_dispatch' "$PATCH"
check "patch workflow has no schedule" bash -c "! grep -Eq '^[[:space:]]*schedule:' '$PATCH'"
check "patch workflow runs the patch playbook" grep -q 'playbooks/patch_cluster.yml' "$PATCH"
check "patch ssh keeps host key checking" bash -c "! grep -q 'StrictHostKeyChecking=no' '$PATCH' && ! grep -q 'UserKnownHostsFile=/dev/null' '$PATCH' && ! grep -q 'ANSIBLE_HOST_KEY_CHECKING' '$PATCH'"
check "patch workflow passes the actions token" grep -q 'GITHUB_TOKEN: ${{ secrets.GITHUB_TOKEN }}' "$PATCH"
check "patch playbook creates the result directory" grep -q 'state: directory' "$ROOT/bootstrap/nomad/playbooks/patch_cluster.yml"
check "patch workflow does not run on push" bash -c "! grep -Eq '^[[:space:]]*push:' '$PATCH'"
check "patch workflow reports node status" grep -q 'scripts/nomad-nodes-ready.py' "$PATCH"
check "patch workflow sets nomad addr" grep -q 'NOMAD_ADDR: http://192.168.68.65:4646' "$PATCH"
check "patch workflow fails if a node is not ready" grep -q 'a nomad node is not ready after patch' "$PATCH"
check "patch workflow publishes per-host results" grep -q 'homelab-patch-results' "$PATCH"
check "patch playbook records apt result" grep -q 'apt_changed=' "$ROOT/bootstrap/nomad/playbooks/patch_cluster.yml"
check "patch workflow passes runner addresses" grep -q 'patch_runner_ips' "$PATCH"
check "patch playbook detects the runner by address" grep -q 'host_is_runner' "$ROOT/bootstrap/nomad/playbooks/patch_cluster.yml"
check "patch playbook stops the roll when a client fails" grep -q 'any_errors_fatal: true' "$ROOT/bootstrap/nomad/playbooks/patch_cluster.yml"
check "patch playbook undrains a failed client" grep -q 'drain disabled so the node can take work again' "$ROOT/bootstrap/nomad/playbooks/patch_cluster.yml"
check "drain wait outlasts the deadline" awk '
  /Wait for drain to complete/ { waiting = 1 }
  waiting && /retries:/ { if (($2 + 0) < 120) exit 1; found = 1; waiting = 0 }
  END { exit !found }
' "$ROOT/bootstrap/nomad/playbooks/patch_cluster.yml"
check "drain wait ignores LastDrain" bash -c "! grep -vE '^[[:space:]]*#' '$ROOT/bootstrap/nomad/playbooks/patch_cluster.yml' | grep -q LastDrain"
check "client reboot waits for a slow card" grep -q 'reboot_timeout: 1200' "$ROOT/bootstrap/nomad/playbooks/patch_cluster.yml"
check "client result failure does not stop the server" awk '
  /Record host patch result for the CI notice/ { n++ }
  n == 1 && /failed_when: false/ { found = 1 }
  n == 1 && /^- name: Patch Nomad Server/ { exit !found }
  END { exit !(n >= 1 && found) }
' "$ROOT/bootstrap/nomad/playbooks/patch_cluster.yml"
check "patch result is recorded after the client is back" awk '
  /Record host patch result for the CI notice/ { if (!seen) exit 1; found = 1 }
  /Stop the roll after the client is eligible again/ { seen = 1 }
  END { exit !(seen && found) }
' "$ROOT/bootstrap/nomad/playbooks/patch_cluster.yml"

READY="$ROOT/.github/workflows/patch-ready.yml"
check "post-reboot check passes the actions token" grep -q 'GITHUB_TOKEN: ${{ secrets.GITHUB_TOKEN }}' "$READY"
check "recheck attempt is not interpolated into the script" bash -c "! grep -q 'attempt=\"\${{ github.event.inputs.attempt' '$READY'"
check "patch workflow queues the post-reboot check" grep -q 'workflows/patch-ready.yml/dispatches' "$PATCH"
check "post-reboot check is not on push" bash -c "! grep -Eq '^[[:space:]]*push:' '$READY'"
check "post-reboot check is dispatched" grep -q 'workflow_dispatch:' "$READY"
check "post-reboot check stays on the homelab runner" bash -c "! grep -q 'ubuntu-latest' '$READY'"
check "post-reboot check requeues while reboot is scheduled" grep -q 'requeued Nomad recheck attempt' "$READY"
check "post-reboot check uses nomad addr" grep -q 'NOMAD_ADDR: http://192.168.68.65:4646' "$READY"
check "post-reboot check shares the cluster lock" grep -q 'group: homelab-cluster' "$READY"
check "post-reboot check waits for three clients" grep -q 'nomad-nodes-ready.py" --min 3 ' "$READY"
check "patch workflow requires three ready clients" grep -q 'nomad-nodes-ready.py" --min 3 ' "$PATCH"
check "patch workflow defers the runner reboot" grep -q 'patch_defer_runner_reboot=true' "$PATCH"
check "patch workflow reboots the runner after the readiness check" awk '
  /a nomad node is not ready after patch/ { failed = 1 }
  /workflows\/patch-ready.yml\/dispatches/ { if (!failed) exit 1; dispatched = 1 }
  /shutdown -r \+1/ { if (!dispatched) exit 1; found = 1 }
  END { exit !(failed && dispatched && found) }
' "$PATCH"
check "patch workflow bounds the nomad status call" grep -q 'nomad-nodes-ready.py" .*--timeout 15' "$PATCH"
check "post-reboot check bounds the nomad status call" grep -q 'nomad-nodes-ready.py" .*--timeout 15' "$READY"
check "patch workflow waits for clients after an in-band server reboot" grep -q 'nomad-nodes-ready.py" .*--attempts 18' "$PATCH"
check "post-reboot check waits for clients to rejoin" grep -q 'nomad-nodes-ready.py" .*--attempts 18' "$READY"
for wf_path in "$PATCH" "$READY"; do
  wf_name="$(basename "$wf_path")"
  check "${wf_name} turns off nomad CLI hints" grep -q 'NOMAD_CLI_SHOW_HINTS: "0"' "$wf_path"
  check "${wf_name} reads node status only through the JSON check" bash -c "! grep -q 'nomad node status' '$wf_path'"
  check "${wf_name} runs the checked-out readiness script" grep -q '"${GITHUB_WORKSPACE}/scripts/nomad-nodes-ready.py"' "$wf_path"
done
check "manual runner reboot waits until nomad answers" awk '
  /Wait for Nomad server to be ready/ { waited = 1 }
  /shutdown -r \+2/ { if (!waited) exit 1; found = 1 }
  END { exit !(waited && found) }
' "$ROOT/bootstrap/nomad/playbooks/patch_cluster.yml"
check "playbook can leave the runner reboot to CI" grep -q 'patch_defer_runner_reboot' "$ROOT/bootstrap/nomad/playbooks/patch_cluster.yml"

TESTWF="$ROOT/.github/workflows/test.yml"
check "test workflow runs on pull requests" grep -Eq '^[[:space:]]*pull_request:' "$TESTWF"
check "test workflow runs on pushes to main" awk '
  /^[[:space:]]*push:/ { in_push = 1; next }
  in_push && /^[[:space:]]*- main$/ { found = 1 }
  in_push && /^[^[:space:]]/ { in_push = 0 }
  END { exit !found }
' "$TESTWF"
check "test workflow is GitHub-hosted" assert_eq "$(grep 'runs-on:' "$TESTWF" | tr -d ' ')" "runs-on:ubuntu-latest"
check "test workflow can only read contents" assert_eq "$(grep -A1 'permissions:' "$TESTWF")" $'permissions:\n  contents: read'
check "test workflow uses no secrets" bash -c "! grep -v '^[[:space:]]*#' '$TESTWF' | grep -q secrets"
check "test workflow runs every repo test" grep -qF 'scripts/*_test.sh' "$TESTWF"

# Pull request code must never reach the homelab runner. It holds Nomad tokens.
pr_workflows_are_hosted() {
  local wf body bad=0
  for wf in "$ROOT"/.github/workflows/*.yml; do
    body="$(grep -v '^[[:space:]]*#' "$wf")"
    if [[ "$body" == *pull_request* && "$body" == *self-hosted* ]]; then
      echo "${wf}: pull request workflow uses the self-hosted runner" >&2
      bad=1
    fi
  done
  return "$bad"
}
check "pull request workflows never use the self-hosted runner" pr_workflows_are_hosted
check "no workflow uses pull_request_target" bash -c "! grep -q pull_request_target '$ROOT'/.github/workflows/*.yml"

# A workload identity reads only nomad/jobs/<job>, .../<group>, and
# .../<group>/<task> without a policy. A job or group path is shared with
# sibling tasks, so each template must read its own task path.
nomad_vars_use_task_paths() {
  awk '
    function quoted(s) { sub(/^[^"]*"/, "", s); sub(/".*$/, "", s); return s }
    FNR == 1 { job = ""; group = ""; task = ""; in_secret = 0 }
    /^[[:space:]]*job[[:space:]]+"/ { job = quoted($0) }
    /^[[:space:]]*group[[:space:]]+"/ { group = quoted($0); task = "" }
    /^[[:space:]]*task[[:space:]]+"/ { task = quoted($0) }
    {
      line = $0
      while (match(line, /nomadVar[[:space:]]+"[^"]*"/)) {
        path = quoted(substr(line, RSTART, RLENGTH))
        want = "nomad/jobs/" job "/" group "/" task
        if (path != want) { print FILENAME ": " path " is not " want > "/dev/stderr"; bad = 1 }
        n++
        line = substr(line, RSTART + RLENGTH)
      }
      # A secret block reads a variable through the same workload identity.
      if ($0 ~ /^[[:space:]]*secret[[:space:]]+"/) in_secret = 1
      else if (in_secret && $0 ~ /^[[:space:]]*path[[:space:]]*=/) {
        path = quoted($0)
        want = "nomad/jobs/" job "/" group "/" task
        if (path != want) { print FILENAME ": " path " is not " want > "/dev/stderr"; bad = 1 }
        n++
      } else if ($0 ~ /^[[:space:]]*}/) in_secret = 0
    }
    END { exit (bad || n == 0) }
  ' "$@"
}

mapfile -t JOB_FILES < <(find "$ROOT/nomad_jobs" -name '*.nomad.hcl' | sort)
check "every nomadVar reads its own task path" nomad_vars_use_task_paths "${JOB_FILES[@]}"
write_job "nomad_jobs/tailscale/shared.nomad.hcl" 'job "shared" {
  group "g" {
    task "t" {
      template {
        data = <<EOT
{{ with nomadVar "nomad/jobs/shared/g/t" }}{{ end }}
{{ with nomadVar "nomad/jobs/shared" }}{{ end }}
EOT
      }
    }
  }
}'
rejects_shared_path() { ! nomad_vars_use_task_paths "$1" 2>/dev/null; }
check "a job-level nomadVar is rejected" rejects_shared_path "$TMP/tree/nomad_jobs/tailscale/shared.nomad.hcl"
write_job "nomad_jobs/scrapjack/shared.nomad.hcl" 'job "shared" {
  group "g" {
    task "t" {
      secret "s" {
        provider = "nomad"
        path     = "nomad/jobs/shared"
      }
    }
  }
}'
check "a job-level secret path is rejected" rejects_shared_path "$TMP/tree/nomad_jobs/scrapjack/shared.nomad.hcl"
check "scrapjack reads its own secret path" nomad_vars_use_task_paths "$ROOT/nomad_jobs/scrapjack/scrapjack.nomad.hcl"

TS="$ROOT/nomad_jobs/tailscale/tailscale-proxy.nomad.hcl"
check "render task has an env workload identity" awk '
  /^[[:space:]]*task[[:space:]]+"/ { in_render = ($0 ~ /"render"/) }
  in_render && /^[[:space:]]*identity[[:space:]]*\{/ { in_id = 1 }
  in_id && /^[[:space:]]*env[[:space:]]*=[[:space:]]*true/ { found = 1 }
  in_id && /^[[:space:]]*\}/ { in_id = 0 }
  END { exit !found }
' "$TS"

RENDER_DIR="$TMP/render"
mkdir -p "$RENDER_DIR"
# The files the render task joins, in that order.
mapfile -t RENDER_PARTS < <(awk '
  /^[[:space:]]*task[[:space:]]+"/ { in_render = ($0 ~ /"render"/) }
  in_render && /^[[:space:]]*data[[:space:]]*=/ {
    line = $0
    while (match(line, /file\("[^"]*"\)/)) {
      print substr(line, RSTART + 6, RLENGTH - 8)
      line = substr(line, RSTART + RLENGTH)
    }
  }
' "$TS")
check "render joins the shared routes and its own script" assert_eq "${RENDER_PARTS[*]}" "nomad_jobs/shared/game_routes.py nomad_jobs/tailscale/render.py"
for part in "${RENDER_PARTS[@]}"; do cat "$ROOT/$part"; echo; done >"$RENDER_DIR/render.py"
check "render reads NOMAD_TOKEN" grep -q 'TOKEN = os.environ.get("NOMAD_TOKEN", "")' "$RENDER_DIR/render.py"
check "render sends the token on service lookups" grep -q 'headers={"X-Nomad-Token": TOKEN}' "$RENDER_DIR/render.py"
check "render reads services through the task API socket" grep -q 'API = os.environ.get("NOMAD_UNIX_ADDR", "")' "$RENDER_DIR/render.py"

# Loads the render script with a fake service catalog. A value that is an
# exception makes that lookup fail.
cat >"$RENDER_DIR/fake.py" <<'PY'
import importlib.util, os

DIR = os.path.dirname(os.path.abspath(__file__))

def load(path=DIR + "/render.py"):
    spec = importlib.util.spec_from_file_location("render", path)
    r = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(r)
    return r

def game(index, ip="10.0.0.2", port=20000, ident="a1", job="scrapjack", tags=None):
    return {"ID": "_nomad-task-" + str(ident), "ServiceName": "scrapjack", "Namespace": "default",
            "JobID": job, "AllocID": ident, "Tags": [f"index={index}"] if tags is None else tags,
            "Address": ip, "Port": port}

THREE = [game(0, "10.0.0.4", 20001, "c"), game(1, "10.0.0.2", 20002, "a"), game(2, "10.0.0.3", 20003, "b")]

def catalog(r, servers=THREE):
    cat = {"grafana": [{"Address": "10.0.0.1", "Port": 3000}],
           "prometheus": [{"Address": "10.0.0.1", "Port": 9090}],
           "scrapjack": list(servers)}
    def instances(name):
        got = cat[name]
        if isinstance(got, Exception):
            raise got
        return got
    r.instances = instances
    return cat

r = load()
PY
render_case() { TS_TAILNET=example.ts.net PYTHONPATH="$RENDER_DIR" timeout 30 python3 -B -; }

# Renders with only the services that remain, so a lookup of any other
# service fails the render.
remaining_sites() {
  render_case <<'PY'
import re
from fake import r, catalog
cat = catalog(r)
caddy = r.render()
assert sorted(re.findall(r"bind tailscale/(\S+)", caddy)) == sorted(cat), caddy
assert sorted(re.findall(r"hostname (\S+)", caddy)) == sorted(cat), caddy
PY
}
check "render serves only grafana, prometheus, and scrapjack" remaining_sites
check "tailscale-proxy runs only render and caddy" assert_eq \
  "$(sed -n 's/^[[:space:]]*task[[:space:]]*"\([^"]*\)".*/\1/p' "$TS" | tr '\n' ' ')" "render caddy "

# The lookup itself, against a fake Nomad on a unix socket.
socket_case() {
  render_case <<'PY'
import http.server, json, socketserver, tempfile, threading
from fake import r, THREE

asked, answer = [], [200, THREE]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        asked.append((self.path, self.headers.get("X-Nomad-Token")))
        body = answer[1] if isinstance(answer[1], bytes) else json.dumps(answer[1]).encode()
        self.send_response(answer[0])
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *a):
        pass

def fails(fn, *a):
    try:
        fn(*a)
    except Exception:
        return True
    return False

with tempfile.TemporaryDirectory(dir="/tmp") as d:
    path = d + "/api.sock"
    srv = socketserver.UnixStreamServer(path, H)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    r.API, r.TOKEN = "unix://" + path, "fake"
    assert r.instances("scrapjack") == THREE
    assert asked == [("/v1/service/scrapjack?namespace=default", "fake")], asked
    assert r.svc("scrapjack") == ("10.0.0.4", 20001)
    answer[1] = []
    assert r.instances("scrapjack") == [] and fails(r.svc, "grafana")
    for status, body in ((403, []), (500, b"no leader"), (200, b"not json"), (200, None), (200, {"a": 1})):
        answer[:] = [status, body]
        assert fails(r.instances, "scrapjack"), (status, body)
    srv.shutdown()
    srv.server_close()
    assert fails(r.instances, "scrapjack")
for api in ("", "http://10.0.0.1:4646", "unix://relative"):
    r.API = api
    assert fails(r.main), api
PY
}
check "render looks services up over the unix socket with its token" socket_case

# The game site follows the catalog and stays up without servers.
game_site_case() {
  render_case <<'PY'
import contextlib, io, re
from fake import r, catalog, game, THREE

cat = catalog(r, [])
empty = r.render()
assert "https://scrapjack.example.ts.net {\n  bind tailscale/scrapjack\n" in empty
assert "auth_key {env.TS_AUTHKEY_SCRAPJACK}\n      tags tag:scrapjack" in empty
site = empty.split("https://scrapjack.example.ts.net {\n")[1]
assert "reverse_proxy" not in site and "handle_path" not in site, site
assert site.endswith("  @nodes path /n /n/*\n  handle @nodes {\n    respond 404\n  }\n\n  handle {\n    respond 503\n  }\n}\n"), site
assert "  @hidden path /healthz /healthz/* /peer /peer/* /metrics /metrics/*\n" in site and "> 65536`\n  handle @oversized {" in site

# A gap in the numbers keeps each server under its own number.
cat["scrapjack"] = [THREE[2], THREE[1]]
site = r.render()
assert re.findall(r"handle_path /n/(\d)/", site) == ["2", "3"]
assert "    reverse_proxy 10.0.0.2:20002 10.0.0.3:20003 {\n" in site

# The same members in another order, or under another id, change nothing.
cat["scrapjack"] = THREE
full = r.render()
cat["scrapjack"] = THREE[::-1]
assert r.render() == full
cat["scrapjack"] = [dict(s, AllocID="new" + s["AllocID"], ID="x") for s in THREE]
assert r.render() == full

# A failed lookup keeps the last servers and is logged once.
out = io.StringIO()
with contextlib.redirect_stdout(out):
    cat["scrapjack"] = RuntimeError("down")
    for _ in range(20):
        assert r.render() == full
    cat["scrapjack"] = []
    assert r.render() == empty
assert len(out.getvalue().splitlines()) == 2, out.getvalue()

# Untagged copies, as the release before discovery registers them.
cat["scrapjack"] = [dict(game(0, "10.0.0.8", 18480), Tags=None), game(0, "10.0.0.9", 18480, tags=[]), THREE[1]]
assert re.findall(r"handle_path /n/(\d)/", r.render()) == ["2"]
PY
}
check "the game site follows the catalog and survives without servers" game_site_case

# A missing grafana or prometheus must not hold back the game routes.
other_sites_case() {
  render_case <<'PY'
import contextlib, io, re
from fake import load, catalog, THREE

def routes(text):
    return re.findall(r"handle_path /n/(\d)/", text)

for name, gone in (("grafana", []), ("prometheus", []), ("grafana", RuntimeError("down")), ("prometheus", RuntimeError("down"))):
    r = load()
    cat = catalog(r)
    there, cat[name] = cat[name], gone
    # With no address known yet, the render fails.
    try:
        r.render()
        raise SystemExit(f"a missing {name} service must fail the first render")
    except RuntimeError:
        pass
    cat[name] = there
    full = r.render()
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
        cat[name] = gone
        assert r.render() == full
        cat["scrapjack"] = THREE[1:]
        assert routes(r.render()) == ["2", "3"]
        # The same holds after a restart of the render task.
        again = load()
        cat2 = catalog(again, THREE[:1])
        cat2[name] = gone
        cat2["scrapjack"] = RuntimeError("down")
        again.recall(full)
        assert again.render() == full
        cat2["scrapjack"] = THREE[:1]
        assert routes(again.render()) == ["1"]
        cat[name] = [{"Address": "10.0.0.7", "Port": 1234}]
        assert f"bind tailscale/{name}\n  reverse_proxy 10.0.0.7:1234\n" in r.render()
    assert out.getvalue().count(f"{name} lookup works again") == 1, out.getvalue()
PY
}
check "a missing grafana or prometheus keeps its address and game routes move on" other_sites_case

first_lookup_case() {
  render_case <<'PY'
from fake import r, catalog
cat = catalog(r)
cat["scrapjack"] = RuntimeError("down")
try:
    r.render()
except RuntimeError:
    raise SystemExit(0)
raise SystemExit("a failed first lookup must not render an empty site")
PY
}
check "a failed first game lookup writes nothing" first_lookup_case

game_filter_case() {
  render_case <<'PY'
from fake import r, game
one = [(2, "10.0.0.2:20000")]
assert r.game_servers([game(1)]) == one
assert r.game_servers([game(1, tags=["other", "index=1"])]) == one
assert r.game_servers([game(0, port=1), game(2, port=65535)]) == [(1, "10.0.0.2:1"), (3, "10.0.0.2:65535")]
bad = [game(1, job="other"), game(1, job=None), game(3), game(7), game(8), game(-1), game("01"), game("1 "),
       game("1\n"), game("x"), game(""), game(1, tags=[]), game(1, tags=[None, 1]), game(1, tags="index=1"),
       dict(game(1), Tags=None), None, "scrapjack", [], {}]
bad += [game(1, ip=ip) for ip in ("", None, 5, "example.com", "10.0.0", "10.0.0.256", "010.0.0.2", "10.0.0.2\n",
                                  " 10.0.0.2", "10.0.0.2 {", "10.0.0.2 10.0.0.3", "10.0.0.2:80", "unix//x", "::1", "{env.X}")]
bad += [game(1, port=p) for p in (0, -1, 65536, "80", 80.0, True, None)]
for b in bad:
    assert r.game_servers([b]) == [], b
    assert r.game_servers([b, game(1)]) == one, b
PY
}
check "render keeps only well-formed game servers in range" game_filter_case

game_duplicates_case() {
  render_case <<'PY'
import itertools
from fake import r, game
def both(entries, want):
    for order in itertools.permutations(entries):
        assert r.game_servers(list(order)) == want, (order, r.game_servers(list(order)))
# Greatest id wins, compared as text.
both([game(0, "10.0.0.9", ident="a"), game(0, "10.0.0.2", ident="b")], [(1, "10.0.0.2:20000")])
both([game(0, "10.0.0.2", ident="9"), game(0, "10.0.0.3", ident="10")], [(1, "10.0.0.2:20000")])
# Then the greatest address text.
both([game(0, "10.0.0.9"), game(0, "10.0.0.10")], [(1, "10.0.0.9:20000")])
# An unusable id counts as none.
both([game(0, "10.0.0.9", ident="z z"), game(0, "10.0.0.2", ident="a")], [(1, "10.0.0.2:20000")])
# A shared address stays with the lower number, after each number chose.
both([game(2), game(1)], [(2, "10.0.0.2:20000")])
both([game(0, ident="b"), game(1, ident="a"), game(1, "10.0.0.3", ident="0")], [(1, "10.0.0.2:20000")])
both([game(0, ident="a"), game(0, "10.0.0.3", ident="b"), game(1)], [(1, "10.0.0.3:20000"), (2, "10.0.0.2:20000")])
PY
}
check "render settles duplicate game servers as the servers do" game_duplicates_case

# Runs main() for a few rounds.
render_loop_case() {
  render_case <<'PY'
import contextlib, io, os, stat, tempfile
from fake import r, catalog, THREE

class Stop(BaseException):
    pass

def run(rounds, each=lambda i: None):
    naps, out = [], io.StringIO()
    def nap(s):
        naps.append(s)
        each(len(naps))
        if len(naps) == rounds:
            raise Stop
    r.time.sleep = nap
    with contextlib.redirect_stdout(out):
        try:
            r.main()
        except Stop:
            pass
    return naps, out.getvalue().splitlines()

with tempfile.TemporaryDirectory() as d:
    r.API, r.CADDY = "unix:///unused", d + "/Caddyfile"
    cat = catalog(r)
    inodes = []
    def each(i):
        inodes.append(os.stat(r.CADDY).st_ino)
        if i == 2:
            cat["scrapjack"] = THREE[:1]
    naps, log = run(4, each)
    assert all(2 <= s <= 3 for s in naps), naps
    assert inodes[0] == inodes[1] != inodes[2] == inodes[3], inodes
    assert len(log) == 2 and os.listdir(d) == ["Caddyfile"], (log, os.listdir(d))
    assert stat.S_IMODE(os.stat(r.CADDY).st_mode) == 0o644
    # A restarted render leaves an unchanged file alone.
    naps, log = run(2)
    assert log == [] and os.stat(r.CADDY).st_ino == inodes[3]
    # One missing service does not slow the polling.
    cat["grafana"] = []
    naps, log = run(5)
    assert set(naps) == {r.POLL} and len(log) == 1, (naps, log)
    # Repeated errors are quiet, slow down a little and keep the file.
    r.errors.clear()
    before, good = open(r.CADDY).read(), dict(cat, grafana=[{"Address": "10.0.0.1", "Port": 3000}])
    down = {k: RuntimeError("down") for k in cat}
    cat.update(down)
    def heal(i):
        if i == 30:
            cat.update(good)
    naps, log = run(32, heal)
    assert len(log) == 6 and "error: down" in log[0] and "30 errors" in log[-1], log
    assert r.POLL < max(naps) <= 10 and naps[-1] == r.POLL, naps
    assert open(r.CADDY).read() == before
    # A long outage is mentioned again now and then.
    r.QUIET = 0
    cat["grafana"] = []
    naps, log = run(3)
    assert len(log) == 3, log
    # Before the first file, errors are quiet too.
    os.unlink(r.CADDY)
    r.QUIET, r.known_servers = 300, None
    r.known_sites.clear()
    r.errors.clear()
    naps, log = run(5)
    assert len(log) == 1 and log[0].startswith("render error") and not os.path.exists(r.CADDY), log
PY
}
check "render polls often, replaces the file whole and logs errors sparingly" render_loop_case
check "caddy gets the game site's auth key" grep -qxF 'TS_AUTHKEY_SCRAPJACK={{ .TS_AUTHKEY_SCRAPJACK }}' "$TS"
check "caddy gets the proxy secret" grep -qxF 'PROXY_SECRET={{ .PROXY_SECRET }}' "$TS"
check "render script has no template delimiters" bash -c "! grep -qF -e '[[' -e ']]' -e '\${' -e '%{' '$RENDER_DIR/render.py'"

# The game site's own limits and routes. The other sites keep the plain
# proxy block.
game_site_limits() {
  render_case <<'PY'
import re
from fake import r, catalog

catalog(r)
r.svc = lambda name: ("10.0.0.2", 20000)
caddy = r.render()
assert caddy.count("{") == caddy.count("}")
# Caddy uses the first matching servers block and ignores the rest.
own = caddy.index("  servers tailscale/scrapjack:443 {\n    protocols h1 h2\n")
assert own < caddy.index("  servers {\n    protocols h1 h2\n  }\n")
head, game = caddy.split("https://scrapjack.example.ts.net {\n")
assert "https://grafana.example.ts.net {\n  bind tailscale/grafana\n  reverse_proxy 10.0.0.2:20000\n}\n" in head
assert "request_body" not in head and "@oversized" not in head

# Limits and response headers sit at the top of the site, above every route.
top = game.split("  handle_path ")[0]
for want in ("  request_header -X-SJ-*\n",
             "  @hidden path /healthz /healthz/* /peer /peer/* /metrics /metrics/*\n  handle @hidden {\n    respond 404\n  }\n",
             "  handle @oversized {\n    respond 413\n  }\n",
             "  header {\n    -Server\n    -X-Powered-By\n  }\n",
             "  header ?X-Content-Type-Options nosniff\n",
             "  header ?Referrer-Policy same-origin\n",
             "  header ?X-Frame-Options SAMEORIGIN\n"):
    assert want in top, want

shared = ["header_up X-Real-IP {remote_host}", "header_up -Forwarded", "header_up -X-Client-IP",
          "header_up -X-Cluster-Client-IP", "header_up -True-Client-IP", "header_up -CF-Connecting-IP",
          "header_up -Fastly-Client-IP", "header_up -Tailscale-*", "header_up X-SJ-Proxy {env.PROXY_SECRET}",
          "stream_close_delay 1h", "transport http {", "dial_timeout 3s", "response_header_timeout 30s", "}"]
front = ["lb_policy first", "lb_try_duration 5s", "fail_duration 10s", "max_fails 1",
         "health_uri /healthz", "health_interval 3s", "health_timeout 2s", "health_fails 2"]
proxies = [(m.group(2).split(), [l.strip() for l in m.group(3).splitlines()])
           for m in re.finditer(r"^( *)reverse_proxy ([^\n]*) \{\n(.*?)^\1\}$", game, re.M | re.S)]
ups = ["10.0.0.4:20001", "10.0.0.2:20002", "10.0.0.3:20003"]
assert len(ups) == 3 and game.count("reverse_proxy") == len(proxies) == 4
assert proxies == [([u], shared) for u in ups] + [(ups, front + shared)], proxies

# Each numbered path takes only WebSocket upgrades to a room on that server.
routes = re.findall(r"^  handle_path /n/(\d)/\* \{\n(.*?)^  \}$", game, re.M | re.S)
assert [n for n, _ in routes] == ["1", "2", "3"]
for n, body in routes:
    lines = [l.strip() for l in body.splitlines()]
    assert lines[:8] == [f"@room{n} {{", "method GET", 'header_regexp Connection "(?i)(^|[ ,])upgrade($|[ ,])"',
                         "header_regexp Upgrade (?i)^websocket$",
                         "path_regexp ^/[A-Za-z0-9_-]{1,64}/[A-Za-z0-9_-]{1,64}$",
                         "not path /healthz/* /peer/* /metrics/*", "}", f"handle @room{n} {{"], lines[:8]
    assert lines[8] == f"reverse_proxy {ups[int(n) - 1]} {{"
    assert lines[-3:] == ["handle {", "respond 404", "}"]
assert "  @nodes path /n /n/*\n  handle @nodes {\n    respond 404\n  }\n\n  handle {\n    reverse_proxy " in game

# These would close or stall live WebSockets.
for line in caddy.splitlines():
    word = (line.split() or [""])[0]
    assert word not in ("stream_timeout", "read_timeout", "write_timeout", "write", "max_conns_per_host", "trusted_proxies"), line
PY
}
check "game site has its own limits on every route" game_site_limits

GAME="$ROOT/nomad_jobs/scrapjack/scrapjack.nomad.hcl"
# Value of one key in the game task's env block, without quotes.
game_env() {
  awk -v key="$2" '
    /^[[:space:]]*env[[:space:]]*\{/ { in_env = 1; next }
    in_env && /^[[:space:]]*\}/ { in_env = 0 }
    in_env && $1 == key && $2 == "=" { v = $0; sub(/^[^"]*"/, "", v); sub(/".*$/, "", v); print v }
  ' "$1"
}
game_env_is() { [[ "$(game_env "$1" "$2")" == "$3" ]]; }
# Looks at the whole file outside comments, so a template cannot set them.
game_lacks() {
  local body
  body="$(grep -Ev '^[[:space:]]*(#|//)' "$1")" || return 1
  ! grep -Eq "(^|[^A-Za-z0-9_])$2([^A-Za-z0-9_]|$)" <<<"$body"
}
game_rejects() { ! "$@"; }

# The image leaves multiplayer off. A template or a command line flag would
# override the env block, so the flag may appear once and only there.
game_multiplayer_on() {
  local body
  body="$(grep -Ev '^[[:space:]]*(#|//)' "$1")" || return 1
  game_env_is "$1" SJ_MULTIPLAYER 1 &&
    [[ "$(grep -o SJ_MULTIPLAYER <<<"$body" | wc -l)" -eq 1 ]] &&
    ! grep -Eq -- '--(multiplayer|dev)' <<<"$body"
}
check "scrapjack turns multiplayer on" game_multiplayer_on "$GAME"
check "scrapjack runs in production mode" game_env_is "$GAME" NODE_ENV production
check "scrapjack does not set SJ_DEV" game_lacks "$GAME" SJ_DEV
check "scrapjack does not set SJ_LIMITS" game_lacks "$GAME" SJ_LIMITS
check "scrapjack allows its own origin" game_env_is "$GAME" ALLOWED_ORIGINS \
  "https://scrapjack.$(sed -n 's/^[[:space:]]*TS_TAILNET[[:space:]]*=[[:space:]]*"\(.*\)"$/\1/p' "$TS")"

sed 's/SJ_MULTIPLAYER *=.*/SJ_MULTIPLAYER = "0"/' "$GAME" >"$TMP/game-off.hcl"
sed '/SJ_MULTIPLAYER/d' "$GAME" >"$TMP/game-unset.hcl"
sed 's/SJ_MULTIPLAYER/# SJ_MULTIPLAYER/' "$GAME" >"$TMP/game-commented.hcl"
sed 's/MAX_ROOMS/SJ_DEV = "1"\n        SJ_LIMITS = "off"\n        MAX_ROOMS/' "$GAME" >"$TMP/game-dev.hcl"
check "scrapjack with multiplayer off is rejected" game_rejects game_multiplayer_on "$TMP/game-off.hcl"
check "scrapjack without the multiplayer flag is rejected" game_rejects game_multiplayer_on "$TMP/game-unset.hcl"
check "scrapjack with a commented-out flag is rejected" game_rejects game_multiplayer_on "$TMP/game-commented.hcl"
sed 's/init *=.*/args = ["--multiplayer=0"]/' "$GAME" >"$TMP/game-args.hcl"
check "scrapjack with a command line override is rejected" game_rejects game_multiplayer_on "$TMP/game-args.hcl"
check "scrapjack with SJ_DEV is rejected" game_rejects game_lacks "$TMP/game-dev.hcl" SJ_DEV
check "scrapjack with SJ_LIMITS is rejected" game_rejects game_lacks "$TMP/game-dev.hcl" SJ_LIMITS

# Neither job may name an address, in comments either.
no_literal_ip() {
  python3 - "$1" <<'PY'
import ipaddress, re, sys
text = open(sys.argv[1]).read()
found = re.findall(r"(?<![\w.])\d{1,3}(?:\.\d{1,3}){3}(?![\w]|\.\d)", text)
for m in re.findall(r"(?<![\w:])[0-9a-fA-F]{0,4}(?::[0-9a-fA-F]{0,4}){2,7}(?![\w:])", text):
    if re.search(r"[0-9]", m):
        try:
            found.append(str(ipaddress.IPv6Address(m)))
        except ValueError:
            pass
if found:
    sys.exit(f"{sys.argv[1]} holds literal addresses: {found}")
PY
}
check "scrapjack holds no literal IP address" no_literal_ip "$GAME"
check "tailscale-proxy holds no literal IP address" no_literal_ip "$TS"
check "the render script holds no literal IP address" no_literal_ip "$RENDER_DIR/render.py"
ip_rejected() { ! no_literal_ip "$1" 2>/dev/null; }
{ cat "$GAME"; echo '# was 192.168.68.51'; } >"$TMP/game-ip.hcl"
sed 's|NOMAD_UNIX_ADDR", ""|NOMAD_API", "http://192.168.68.65:4646"|' "$RENDER_DIR/render.py" >"$TMP/ts-ip.hcl"
{ cat "$GAME"; echo 'X = "[fd00::1]:8080"'; } >"$TMP/game-ip6.hcl"
check "a literal IP in scrapjack is rejected" ip_rejected "$TMP/game-ip.hcl"
check "a literal IP in tailscale-proxy is rejected" ip_rejected "$TMP/ts-ip.hcl"
check "a literal IPv6 address is rejected" ip_rejected "$TMP/game-ip6.hcl"

check "scrapjack does not set SJ_PEERS" game_lacks "$GAME" SJ_PEERS
check "scrapjack does not set TRUSTED_PROXIES" game_lacks "$GAME" TRUSTED_PROXIES

check "each scrapjack copy runs two group matches at a time" game_env_is "$GAME" MAX_RAIDS 2
check "each scrapjack copy holds six rooms" game_env_is "$GAME" MAX_ROOMS 6

# The game job and the proxy must agree on how servers are found and
# numbered. $1 is the job file, $2 optionally another render script.
game_discovery_agrees() {
  TS_TAILNET="$(sed -n 's/^[[:space:]]*TS_TAILNET[[:space:]]*=[[:space:]]*"\(.*\)"$/\1/p' "$TS")" \
    PYTHONPATH="$RENDER_DIR" timeout 30 python3 -B - "$1" "${2:-$RENDER_DIR/render.py}" <<'PY'
import re, sys
from fake import load, game

job, render = sys.argv[1:]
r = load(render)
text = open(job).read()
HEREDOC = re.compile(r"<<(\w+)\n(.*?)^\1$", re.M | re.S)
# The HCL alone, with each heredoc emptied.
body = "".join(l for l in HEREDOC.sub("HEREDOC", text).splitlines(True) if not l.lstrip().startswith(("#", "//")))

def need(ok, why):
    if not ok:
        sys.exit(why)

def one(pattern, where=None):
    hits = re.findall(pattern, body if where is None else where, re.M)
    need(len(hits) == 1, f"want one match of {pattern}, found {len(hits)}")
    return hits[0]

def env(key):
    one(rf"\b{key}\b", body + "".join(d for _, d in HEREDOC.findall(text)))
    return one(rf'^\s*{key}\s*=\s*"([^"]*)"')

def inner(name):
    return one(rf'^( *){name} \{{\n((?:.*\n)*?)\1\}}$')[1]

for key in ("SJ_PEERS", "TRUSTED_PROXIES", "NOMAD_TOKEN", "shutdown_delay", "static", "identity", "canary"):
    need(not re.search(rf"\b{key}\b", body), f"{key} does not belong in this job")

# A dynamic port, one copy per client, as many copies as slots.
need(one(r'port "http" \{\n\s*to\s*=\s*(\d+)\s*\n\s*\}') == "8080", "the container listens on 8080")
one(r'^\s*operator\s*=\s*"distinct_hosts"\s*\n\s*value\s*=\s*"true"')
slots = env("SJ_SERVERS")
need(re.fullmatch(r"[2-8]", slots), "SJ_SERVERS must be a literal from 2 to 8")
need(one(r"^\s*count\s*=\s*(\d+)") == slots, "count differs from SJ_SERVERS")
need(str(r.GAME_SERVERS) == slots, "GAME_SERVERS in the proxy differs from SJ_SERVERS")
need(env("SJ_ADDRESS") == "${NOMAD_HOST_ADDR_http}", "SJ_ADDRESS must be the host address of the http port")
need(env("SJ_PUBLIC") == f"https://scrapjack.{r.TAILNET}/n/{{n}}", "SJ_PUBLIC must be the /n/{n} path of the game site")

# The service the others look up.
name = one(r'^job "([^"]+)"')
service = inner("service")
need(one(r'^\s*name\s*=\s*"([^"]*)"', service) == "scrapjack", "the service must be named scrapjack")
need(one(r'^\s*port\s*=\s*"([^"]*)"', service) == "http", "the service must use the http port")
need(one(r'^\s*provider\s*=\s*"([^"]*)"', service) == "nomad", "the service must use Nomad's catalog")
need(one(r'^\s*tags\s*=\s*(.*)$', service) == '["index=${NOMAD_ALLOC_INDEX}"]', "the service needs the index tag")
need(not re.search(r"^\s*(address|address_mode)\s*=", service, re.M), "the service must list the host address")

# The three templates, by destination.
templates = {}
for m in re.finditer(r"^( *)template \{\n(.*?)^\1\}$", text, re.M | re.S):
    data = HEREDOC.search(m.group(2))
    need(data, "a template without data")
    rest = HEREDOC.sub("HEREDOC", m.group(2))
    templates[one(r'^\s*destination\s*=\s*"([^"]*)"', rest)] = (data.group(2), rest)
need(len(templates) == 3, "want one template each for SJ_SELF, PROXY_SECRET and discovery")
need("${NOMAD_SECRETS_DIR}/proxy.env" in templates, "PROXY_SECRET belongs in the secrets directory")
proof, proof_conf = templates.pop("${NOMAD_SECRETS_DIR}/proxy.env")
need(proof.split() == '{{ with nomadVar "nomad/jobs/scrapjack/game/server" }} PROXY_SECRET={{ .PROXY_SECRET }} {{ end }}'.split(), "unexpected PROXY_SECRET template")
one(r"^\s*env\s*=\s*true", proof_conf)
one(r'^\s*change_mode\s*=\s*"restart"', proof_conf)
one(r"^\s*error_on_missing_key\s*=\s*true", proof_conf)
need(env("SJ_DISCOVERY") == "${NOMAD_TASK_DIR}/discovery", "SJ_DISCOVERY must name the rendered file")
need("local/discovery" in templates, "no template writes local/discovery")
found, conf = templates.pop("local/discovery")
(me, me_conf), = templates.values()

need(me.strip() == 'SJ_SELF={{ add 1 (parseInt (env "NOMAD_ALLOC_INDEX")) }}', "SJ_SELF must be the index plus one")
need(len(re.findall(r"\bSJ_SELF\b", "".join(l for l in text.splitlines(True) if not l.lstrip().startswith("#")))) == 1, "SJ_SELF is set more than once")
one(r"^\s*env\s*=\s*true", me_conf)

one(r'^\s*change_mode\s*=\s*"noop"', conf)
one(r'^\s*perms\s*=\s*"0644"', conf)
need(not re.search(r"^\s*(env|once|error_on_missing_key)\s*=\s*true", conf, re.M), "the discovery template must keep following the catalog")
need(not re.search(r"delimiter", conf), "the discovery template uses the default delimiters")
def millis(key):
    v, unit = one(rf'^\s*{key}\s*=\s*"(\d+)(ms|s)"', conf)
    return int(v) * (1 if unit == "ms" else 1000)
need(0 < millis("min") <= millis("max") <= 3000, "the discovery template must follow changes within seconds")

# What the discovery template renders. Nomad is not at hand here, so this
# reads its shape.
lines = found.strip().splitlines()
plain = [l for l in lines if not l.startswith("{{")]
need(plain[0] == "discovery 1" and plain[-1] == "end" and len(plain) == 5, "the discovery file needs its header, three lines and end")
need(plain[1] == "server {{ add 1 (parseInt (trimPrefix `index=` .)) }} {{ $s.Address }}:{{ $s.Port }}"
     "{{ if regexMatch `^[A-Za-z0-9._-]{1,64}$` $s.AllocID }} {{ $s.AllocID }}{{ end }}", "unexpected server line")
need(plain[2] == plain[3] == "proxy {{ .Address }}", "unexpected proxy line")
need(re.findall(r'nomadService "([^"]*)"', found) == ["scrapjack", "tailscale-proxy", "scrapjack-tunnel"], "unexpected lookups")
for guard in (f'(eq $s.JobID "{name}")', '(regexMatch $ip $s.Address)', '(ge $s.Port 1)', '(le $s.Port 65535)',
              '{{- if regexMatch `^index=[0-7]$` . -}}',
              '{{- if and (eq .JobID "tailscale-proxy") (regexMatch $ip .Address) -}}',
              '{{- if and (eq .JobID "scrapjack-tunnel") (regexMatch $ip .Address) -}}'):
    need(guard in found, f"the discovery template lacks {guard}")
# Only functions that cannot fail on any catalog entry.
calls = set(re.findall(r"(?:\{\{-?\s*|\(|:=\s*)([A-Za-z]\w*)", found))
safe = {"if", "range", "end", "and", "eq", "ge", "le", "printf", "regexMatch", "nomadService", "add", "parseInt", "trimPrefix"}
need(calls <= safe, f"unexpected template functions {sorted(calls - safe)}")
need(found.count("parseInt") == 1 and "${" not in found and "%{" not in found, "unexpected template content")

# Both sides accept the same addresses, tags and ids.
octet = one(r"\$o := `([^`]*)`", found)
one(re.escape(r"$ip := printf `^%s(\.%s){3}$` $o $o"), found)
ip_re = re.compile(rf"^{octet}(\.{octet}){{3}}$")
for ip in ("0.0.0.0", "10.0.0.2", "192.168.68.51", "255.255.255.255", "199.249.250.99", "256.0.0.1", "1.2.3", "01.2.3.4", "1.2.3.4.5", "host", "::1", ""):
    need(bool(ip_re.fullmatch(ip)) == (r.game_upstream(ip, 80) is not None), f"template and proxy disagree on {ip!r}")
need(r.GAME_TAG.pattern == "index=([0-7])" and r.GAME_ID.pattern == "[A-Za-z0-9._-]{1,64}", "template and proxy disagree on tags or ids")

# Every slot has its route.
ups = [f"10.0.0.{i + 2}:20000" for i in range(int(slots))]
site = r.game_site(r.game_servers([game(i, f"10.0.0.{i + 2}") for i in reversed(range(8))]))
for n, u in enumerate(ups, 1):
    need(re.search(rf"handle_path /n/{n}/\* \{{\n(?:(?!handle_path).)*?reverse_proxy {re.escape(u)} \{{", site, re.S), f"/n/{n}/ does not lead to {u}")
need(site.count("handle_path") == len(ups), "the proxy routes to slots that do not exist")
need(f"reverse_proxy {' '.join(ups)} {{" in site, "the front does not list the servers in order")
PY
}
check "scrapjack discovery settings and proxy routing agree" game_discovery_agrees "$GAME"

game_discovery_rejected() { ! cmp -s "$GAME" "$TMP/game-bad.hcl" && ! game_discovery_agrees "$TMP/game-bad.hcl" 2>/dev/null; }
# name, sed expression
game_bad() {
  sed -E "$2" "$GAME" >"$TMP/game-bad.hcl"
  check "$1 is rejected" game_discovery_rejected
}
game_bad "a scrapjack count unlike SJ_SERVERS" 's/count *=.*/count = 2/'
game_bad "an SJ_SERVERS unlike count" 's/SJ_SERVERS *=.*/SJ_SERVERS = "4"/'
game_bad "a slot count the proxy does not share" 's/count *=.*/count = 4/; s/SJ_SERVERS *=.*/SJ_SERVERS = "4"/'
game_bad "an SJ_SERVERS that is no number" 's/SJ_SERVERS *=.*/SJ_SERVERS = "three"/'
game_bad "scrapjack copies sharing a client" 's/distinct_hosts/distinct_property/'
game_bad "a static scrapjack port" 's/to *= *8080/static = 18480\n        to = 8080/'
game_bad "another container port" 's/to *= *8080/to = 8081/'
game_bad "the container's own address as SJ_ADDRESS" 's/NOMAD_HOST_ADDR_http/NOMAD_ADDR_http/'
game_bad "another SJ_PUBLIC path" '/SJ_PUBLIC =/s|/n/\{n\}|/s/{n}|'
game_bad "SJ_PEERS beside SJ_DISCOVERY" 's/MAX_ROOMS/SJ_PEERS = "a:1,b:2"\n        MAX_ROOMS/'
game_bad "a fixed TRUSTED_PROXIES" 's/MAX_ROOMS/TRUSTED_PROXIES = "a"\n        MAX_ROOMS/'
game_bad "a Nomad token in the game container" 's/^( *)kill_timeout/\1identity {\n\1  env = true\n\1}\n&/'
game_bad "a shutdown_delay on scrapjack" 's/^( *)kill_timeout/\1shutdown_delay = "5s"\n&/'
game_bad "a service without the index tag" '/tags *=/d'
game_bad "another service name" 's/name *= *"scrapjack"/name = "game"/'
game_bad "a service on another provider" '/port *= *"http"/,/provider/s/provider *= *"nomad"/provider = "consul"/'
game_bad "SJ_SELF without the offset" 's/SJ_SELF=.*/SJ_SELF={{ env "NOMAD_ALLOC_INDEX" }}/'
game_bad "SJ_SELF in the env block" 's/MAX_ROOMS/SJ_SELF = "1"\n        MAX_ROOMS/'
game_bad "a discovery file elsewhere" 's|local/discovery|local/peers|'
game_bad "a discovery template that restarts the server" 's/change_mode *= *"noop"/change_mode = "restart"/'
game_bad "a discovery file the server cannot read" 's/perms *= *"0644"/perms = "0600"/'
game_bad "a slow discovery template" 's/max *= *"2s"/max = "60s"/'
game_bad "a discovery template with the default wait" '/^ +wait \{/,/^ +\}/d'
game_bad "a discovery file without its end line" '/^end$/d'
game_bad "discovery that trusts other jobs" 's/\(eq .s\.JobID "scrapjack"\) //'
game_bad "discovery that trusts any tunnel" 's/\(eq \.JobID "scrapjack-tunnel"\) //'
game_bad "discovery without the tunnel" 's/nomadService "scrapjack-tunnel"/nomadService "tunnel"/'
game_bad "a proxy secret outside the secrets directory" 's|\$\{NOMAD_SECRETS_DIR\}/proxy.env|local/proxy.env|'
game_bad "a proxy secret that may be missing" '/error_on_missing_key/d'
game_bad "discovery that trusts any proxy" 's/\(eq \.JobID "tailscale-proxy"\) //'
game_bad "discovery that accepts any tag" 's/\^index=\[0-7\]\$/index=/'
game_bad "discovery that accepts any address" 's/\(regexMatch .ip .s\.Address\) //'
game_bad "discovery that accepts port 0" 's/\(ge .s\.Port 1\) //'
game_bad "discovery that numbers from zero" 's/server \{\{ add 1/server {{ add 0/'
game_bad "a template function that can fail" 's/\(le .s\.Port 65535\)/& (mustEnv "X")/'
game_bad "an address check unlike that of the proxy" 's/25\[0-5\]/2[0-9][0-9]/'

render_discovery_rejected() { ! cmp -s "$RENDER_DIR/render.py" "$TMP/render-bad.py" && ! game_discovery_agrees "$GAME" "$TMP/render-bad.py" 2>/dev/null; }
render_bad() {
  sed -E "$2" "$RENDER_DIR/render.py" >"$TMP/render-bad.py"
  check "$1 is rejected" render_discovery_rejected
}
render_bad "a proxy with another slot count" 's/^GAME_SERVERS = .*/GAME_SERVERS = 4/'
render_bad "a proxy that numbers from zero" 's/int\(m\.group\(1\)\) \+ 1/int(m.group(1))/'
render_bad "a proxy that ignores the slot count" 's/n <= GAME_SERVERS and //'
render_bad "a proxy that looks for another job" 's/"JobID"\) != "scrapjack"/"JobID") != "game"/'
render_bad "a proxy with the front in reverse" 's/for _, u in servers\]/for _, u in reversed(servers)]/'

# Reconcile lowers count and must leave the slots alone.
sed -E "s/^([[:space:]]*count[[:space:]]*=[[:space:]]*)[0-9]+/\\12/" "$GAME" >"$TMP/game-fit.hcl"
check "a lowered count keeps every scrapjack slot" assert_eq "$(fit_count_of "$TMP/game-fit.hcl") $(game_env "$TMP/game-fit.hcl" SJ_SERVERS)" "2 3"

# The release script raises one image line in this job, group and task.
check "scrapjack keeps its names and one image line" assert_eq \
  "$(grep -oE '^[[:space:]]*(job|group|task) "[^"]*"|^[[:space:]]*image[[:space:]]*=' "$GAME" | awk '{$1=$1} 1' | tr '\n' ' ')" \
  'job "scrapjack" group "game" task "server" image = '
check "scrapjack fits its count to the available clients" fits_count "$GAME"
check "scrapjack's count and datacenter can be read" assert_eq "$(fit_count_of "$GAME") $(fit_datacenters "$GAME")" "3 homelab"
check "ci-reconcile can read nodes" assert_eq "$(awk '/^node \{/ { getline; print $3 }' "$ROOT/nomad_acl/policies/ci-reconcile.hcl")" '"read"'

# The server builds its maps before it listens: about 21 s under a 1500 MHz
# share and about 47 s under half of it. Succeeds when the boot fits
# inside every deadline of the job.
game_boot_fits() {
  # shellcheck disable=SC2031
  timeout 30 python3 - "$1" "$FIT_RUN_TIMEOUT" <<'PY'
import re, sys

# Each `key = value` by the path of the blocks around it, such as
# "job/group/task/service/check/check_restart/grace".
vals, stack = {}, []
for line in open(sys.argv[1]):
    line = line.strip()
    if line.startswith(("#", "//")):
        continue
    m = re.match(r'(\w+)(\s+"[^"]*")*\s*\{$', line)
    if m:
        stack.append(m.group(1))
    elif line == "}":
        stack.pop()
    else:
        m = re.match(r'(\w+)\s*=\s*"?([^"\s]+)"?', line)
        if m:
            vals["/".join(stack + [m.group(1)])] = m.group(2)

def secs(key):
    m = re.fullmatch(r"(\d+)([sm])", vals.get(key, ""))
    if not m:
        sys.exit(f"{key} is missing or not in whole seconds or minutes")
    return int(m.group(1)) * (60 if m.group(2) == "m" else 1)

# Only a task service restarts its grace period after a crash.
if any(k.startswith("job/group/service/") for k in vals):
    sys.exit("the service belongs inside the task")
chk = "job/group/task/service/check/"
upd = "job/group/update/"
grace, interval = secs(chk + "check_restart/grace"), secs(chk + "interval")
settle, healthy, progress = secs(upd + "min_healthy_time"), secs(upd + "healthy_deadline"), secs(upd + "progress_deadline")
if grace < 120:
    sys.exit(f"grace of {grace} s is too short for the boot")
if healthy < grace + interval + settle:
    sys.exit(f"healthy_deadline of {healthy} s does not cover grace, one check and min_healthy_time")
if progress <= healthy:
    sys.exit("progress_deadline must exceed healthy_deadline")
# Reconcile must outwait every copy in turn and a failed last copy.
copies = int(vals.get("job/group/count", "1"))
if int(sys.argv[2]) <= (copies - 1) * healthy + progress:
    sys.exit("reconcile stops waiting before the deployment can finish")
PY
}
check "scrapjack deadlines leave time for the boot" game_boot_fits "$GAME"
sed 's/grace *=.*/grace = "60s"/' "$GAME" >"$TMP/game-grace.hcl"
sed 's/healthy_deadline *=.*/healthy_deadline = "2m"/' "$GAME" >"$TMP/game-healthy.hcl"
sed 's/progress_deadline *=.*/progress_deadline = "1m"/' "$GAME" >"$TMP/game-progress.hcl"
sed 's/^    task "server" {/    service {\n      name = "scrapjack"\n    }\n&/' "$GAME" >"$TMP/game-group.hcl"
game_boot_rejected() { ! cmp -s "$GAME" "$1" && ! game_boot_fits "$1" 2>/dev/null; }
check "scrapjack with a short grace is rejected" game_boot_rejected "$TMP/game-grace.hcl"
check "scrapjack with a short healthy_deadline is rejected" game_boot_rejected "$TMP/game-healthy.hcl"
check "scrapjack with a short progress_deadline is rejected" game_boot_rejected "$TMP/game-progress.hcl"
check "scrapjack with a group service is rejected" game_boot_rejected "$TMP/game-group.hcl"
sed 's/progress_deadline *=.*/progress_deadline = "25m"/' "$GAME" >"$TMP/game-long.hcl"
check "scrapjack deadlines beyond reconcile's limit are rejected" game_boot_rejected "$TMP/game-long.hcl"

# Body of a workflow step's `run: |` block, dedented.
workflow_step_script() {
  awk -v step="$2" '
    $0 ~ "- name: " step "$" { found = 1; next }
    found && !inrun && /^[[:space:]]*run: \|/ { match($0, /^[[:space:]]*/); base = RLENGTH; inrun = 1; next }
    inrun {
      if ($0 ~ /^[[:space:]]*$/) { print ""; next }
      match($0, /^[[:space:]]*/)
      if (RLENGTH <= base) exit
      print substr($0, base + 3)
    }
  ' "$1"
}

# Runs a workflow's token step against a fake HOME. Prints the exit code, what
# it wrote to GITHUB_ENV, and every output line that carries the token.
FAKE_TOKEN="00000000-0000-4000-8000-000000000000"
token_step_case() {
  local wf="$1" file="$2" content="$3" home rc
  home="$(mktemp -d)"
  : >"$home/github_env"
  if [[ -n "$file" ]]; then
    mkdir -p "$home/.nomad"
    printf '%s' "$content" >"$home/.nomad/$file"
  fi
  set +e
  HOME="$home" GITHUB_ENV="$home/github_env" \
    bash -c "$(workflow_step_script "$wf" 'Load Nomad token')" >"$home/out" 2>&1
  rc=$?
  set -e
  printf '%s\n' "$rc"
  cat "$home/github_env"
  grep -F -- "$FAKE_TOKEN" "$home/out" || true
  rm -rf "$home"
}

for spec in reconcile.yml:reconcile.token:patch.token \
  patch-infra.yml:patch.token:reconcile.token \
  patch-ready.yml:patch.token:reconcile.token; do
  IFS=: read -r wf_name own_file other_file <<<"$spec"
  wf_path="$ROOT/.github/workflows/$wf_name"
  check "${wf_name} has a token step" test -n "$(workflow_step_script "$wf_path" 'Load Nomad token')"
  check "${wf_name} runs without a token file" \
    assert_eq "$(token_step_case "$wf_path" "" "")" "0"
  check "${wf_name} ignores the other workflow's token file" \
    assert_eq "$(token_step_case "$wf_path" "$other_file" "$FAKE_TOKEN")" "0"
  check "${wf_name} masks and exports its own token" \
    assert_eq "$(token_step_case "$wf_path" "$own_file" "$FAKE_TOKEN"$'\n')" \
    "0"$'\n'"NOMAD_TOKEN=${FAKE_TOKEN}"$'\n'"::add-mask::${FAKE_TOKEN}"
  check "${wf_name} rejects a malformed token file" \
    assert_eq "$(token_step_case "$wf_path" "$own_file" $'not-a-token\nBASH_ENV=/tmp/x')" "1"
done

step_precedes() {
  awk -v first="- name: $2" -v second="- name: $3" '
    index($0, first) { seen = 1 }
    index($0, second) { exit !seen }
  ' "$1"
}
check "reconcile loads the token before nomad runs" step_precedes "$WF" "Load Nomad token" "Reconcile Nomad jobs"
check "reconcile loads the token before recording status" step_precedes "$WF" "Load Nomad token" "Record registered jobs"
check "reconcile loads the token before applying policies" step_precedes "$WF" "Load Nomad token" "Apply ACL policies"
check "reconcile applies policies before jobs" step_precedes "$WF" "Apply ACL policies" "Reconcile Nomad jobs"
check "reconcile records status before it reconciles" step_precedes "$WF" "Record registered jobs" "Reconcile Nomad jobs"

# Apply ACL policies step. A child bash so the test's nomad() function is not
# used. The management token replaces the reconcile token for that process
# only. GITHUB_ENV is the reconcile token and must stay unchanged.
INHERITED_TOKEN="11111111-1111-4111-8111-111111111111"
acl_apply_run() {
  local tree="$1" token_file="$2"
  local work="$TMP/acl-run" calls bin envfile script
  rm -rf "$work"
  mkdir -p "$work/bin"
  calls="$work/calls"
  bin="$work/bin"
  envfile="$work/github_env"
  : >"$calls"
  printf 'NOMAD_TOKEN=%s\n' "$INHERITED_TOKEN" >"$envfile"
  cp "$envfile" "$envfile.orig"
  cat >"$bin/nomad" <<EOF
#!/usr/bin/env bash
printf 'seen-token=%s\n' "\${NOMAD_TOKEN-}" >>"$calls"
printf '%s\n' "\$*" >>"$calls"
EOF
  chmod +x "$bin/nomad"
  script="$(workflow_step_script "$WF" 'Apply ACL policies')"
  [[ -n "$script" ]]
  set +e
  (
    cd "$tree"
    PATH="$bin:$PATH" \
      NOMAD_TOKEN="$INHERITED_TOKEN" \
      NOMAD_MANAGEMENT_TOKEN_FILE="$token_file" \
      GITHUB_ENV="$envfile" \
      bash -c "$script"
  ) >"$work/out" 2>"$work/err"
  local rc=$?
  set -e
  ACL_RC="$rc"
  ACL_CALLS="$calls"
  ACL_OUT="$work/out"
  ACL_ERR="$work/err"
  ACL_ENV="$envfile"
  ACL_ENV_ORIG="$envfile.orig"
}
acl_output_hides_secrets() {
  ! grep -F -e "$FAKE_TOKEN" -e "$INHERITED_TOKEN" -e 'PLAINTEXT-SECRET' "$ACL_OUT" "$ACL_ERR" |
    grep -vF '::add-mask::' | grep -q .
}
acl_env_unchanged() {
  cmp -s "$ACL_ENV" "$ACL_ENV_ORIG"
}
policy_step_lacks() {
  ! grep -q "$1" <<<"$(workflow_step_script "$WF" 'Apply ACL policies')"
}
check "workflow applies ACL policies from git" test -n "$(workflow_step_script "$WF" 'Apply ACL policies')"
check "policy apply step drops the reconcile token" grep -q 'unset NOMAD_TOKEN' <<<"$(workflow_step_script "$WF" 'Apply ACL policies')"
check "policy apply step does not write GITHUB_ENV" policy_step_lacks 'GITHUB_ENV'
check "policy apply step does not delete policies" policy_step_lacks 'policy delete'
check "policy apply step does not mint tokens" policy_step_lacks 'token create'

ACL_TREE="$TMP/acl-tree"
mkdir -p "$ACL_TREE/nomad_acl/policies"
printf 'namespace "default" {}\n' >"$ACL_TREE/nomad_acl/policies/present.hcl"
printf 'namespace "default" {}\n' >"$ACL_TREE/nomad_acl/policies/removed.hcl"
rm -f "$ACL_TREE/nomad_acl/policies/removed.hcl"
printf 'NOMAD_TOKEN=%s\n' "$FAKE_TOKEN" >"$TMP/mgmt-token"
acl_apply_run "$ACL_TREE" "$TMP/mgmt-token"
check "a policy file is applied" grep -qx 'acl policy apply -description from git present nomad_acl/policies/present.hcl' "$ACL_CALLS"
check "applied policy uses the management token" grep -qx "seen-token=${FAKE_TOKEN}" "$ACL_CALLS"
check "a removed policy file is not deleted" bash -c "! grep -q 'policy delete' '$ACL_CALLS' && ! grep -q removed '$ACL_CALLS'"
check "policy apply announces the policy name" grep -qx 'applied ACL policy present' "$ACL_OUT"
check "policy apply hides the management token" acl_output_hides_secrets
check "policy apply keeps the reconcile token for later steps" acl_env_unchanged
check "policy apply ignores the inherited reconcile token" bash -c "! grep -q '$INHERITED_TOKEN' '$ACL_CALLS'"

acl_apply_run "$ROOT" "$TMP/mgmt-token"
check "every git policy file is applied" bash -c '
  root="$1" calls="$2"
  n=0
  for file in "$root"/nomad_acl/policies/*.hcl; do
    name="$(basename "$file" .hcl)"
    grep -qx "acl policy apply -description from git ${name} nomad_acl/policies/${name}.hcl" "$calls" || exit 1
    n=$((n + 1))
  done
  [[ "$n" -ge 1 ]]
  [[ "$(grep -c "^acl policy apply " "$calls")" -eq "$n" ]]
  ! grep -q "policy delete" "$calls"
' bash "$ROOT" "$ACL_CALLS"

acl_apply_run "$ACL_TREE" "$TMP/mgmt-token-missing"
check "missing management token fails policy apply" assert_eq "$ACL_RC" "1"
check "missing management token names the file" grep -q 'is missing; ACL policies were not applied' "$ACL_OUT"
check "missing management token does not call nomad" assert_eq "$(wc -c <"$ACL_CALLS" | tr -d ' ')" "0"

printf 'NOMAD_TOKEN=PLAINTEXT-SECRET\n' >"$TMP/mgmt-bad"
acl_apply_run "$ACL_TREE" "$TMP/mgmt-bad"
check "malformed management token fails policy apply" assert_eq "$ACL_RC" "1"
check "malformed management token is not printed" acl_output_hides_secrets
check "malformed management token does not call nomad" assert_eq "$(wc -c <"$ACL_CALLS" | tr -d ' ')" "0"
check "malformed management token says what the file must hold" grep -q 'must contain NOMAD_TOKEN=<secret>' "$ACL_OUT"

mkdir -p "$TMP/acl-empty/nomad_acl/policies"
printf 'NOMAD_TOKEN=%s\n' "$FAKE_TOKEN" >"$TMP/mgmt-token"
acl_apply_run "$TMP/acl-empty" "$TMP/mgmt-token"
check "empty policy directory fails policy apply" assert_eq "$ACL_RC" "1"
check "empty policy directory does not call nomad" assert_eq "$(wc -c <"$ACL_CALLS" | tr -d ' ')" "0"
check "empty policy directory names the directory" grep -q 'no ACL policies under nomad_acl/policies/' "$ACL_OUT"
check "patch loads the token before the playbook" step_precedes "$PATCH" "Load Nomad token" "Patch Nomad hosts"
check "post-reboot check loads the token before nomad runs" step_precedes "$READY" "Load Nomad token" "Confirm Nomad nodes are ready"
check "post-reboot check checks out the readiness script" step_precedes "$READY" "Checkout" "Confirm Nomad nodes are ready"

# Executable fake for nomad-nodes-ready.py, which runs nomad as a subprocess.
# It always prints the Web UI hint on stderr, as table output does with hints on.
FAKE_BIN="$TMP/bin"
mkdir -p "$FAKE_BIN"
cat >"$FAKE_BIN/nomad" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FAKE_NOMAD_CALLS"
echo "==> View and manage Nomad clients in the Web UI: http://192.168.68.65:4646/ui/clients" >&2
if (( $(wc -l <"$FAKE_NOMAD_CALLS") <= ${FAKE_NOMAD_FAIL_FIRST:-0} )); then
  echo "Error querying node status: Unexpected response code: 500 (No cluster leader)" >&2
  exit 1
fi
if [[ -n "${FAKE_NOMAD_SLEEP:-}" ]]; then
  exec sleep "$FAKE_NOMAD_SLEEP"
fi
cat "$FAKE_NOMAD_STDOUT"
EOF
chmod +x "$FAKE_BIN/nomad"

nodes_json() {
  local sep="" spec
  printf '['
  for spec in "$@"; do
    printf '%s{"ID": "id-%s", "Name": "%s", "Status": "%s", "SchedulingEligibility": "eligible", "Drain": false}' \
      "$sep" "${spec%%:*}" "${spec%%:*}" "${spec#*:}"
    sep=", "
  done
  printf ']\n'
}

# Prints the exit code, then the script's output. nomad calls land in $TMP/ready-calls.
ready_case() {
  local stdout="$1" rc
  shift
  printf '%s\n' "$stdout" >"$TMP/ready-stdout"
  : >"$TMP/ready-calls"
  set +e
  PATH="$FAKE_BIN:$PATH" FAKE_NOMAD_STDOUT="$TMP/ready-stdout" FAKE_NOMAD_CALLS="$TMP/ready-calls" \
    FAKE_NOMAD_FAIL_FIRST="${FAKE_NOMAD_FAIL_FIRST:-0}" FAKE_NOMAD_SLEEP="${FAKE_NOMAD_SLEEP:-}" \
    GITHUB_ACTIONS="${READY_ACTIONS:-}" "$ROOT/scripts/nomad-nodes-ready.py" --delay 0 "$@" >"$TMP/ready-out" 2>&1
  rc=$?
  set -e
  printf '%s\n' "$rc"
  cat "$TMP/ready-out"
}

UI_HINT="==> View and manage Nomad clients in the Web UI: http://192.168.68.65:4646/ui/clients"
READY3="$(nodes_json pinode2:ready pinode4:ready pinode3:ready)"
check "three ready nodes pass" assert_eq "$(ready_case "$READY3" --min 3)" "0
node pinode2 status=ready eligibility=eligible drain=false
node pinode3 status=ready eligibility=eligible drain=false
node pinode4 status=ready eligibility=eligible drain=false"
check "readiness reads node status as JSON" assert_eq "$(cat "$TMP/ready-calls")" "node status -json"
check "a hint on stdout around the JSON does not fail a ready cluster" \
  assert_eq "$(ready_case "${UI_HINT}"$'\n'"${READY3}"$'\n'"${UI_HINT}" --min 3 | head -n 1)" "0"
# Table output from the first real patch run: every node ready, hint last.
check "table output is not mistaken for a node list" assert_eq "$(ready_case "ID        Node Pool  DC       Name     Class   Drain  Eligibility  Status
68d76dab  default    homelab  pinode2  <none>  false  eligible     ready
ea425cc0  default    homelab  pinode4  <none>  false  eligible     ready
593daf4e  default    homelab  pinode3  <none>  false  eligible     ready

${UI_HINT}" --min 3)" "1
no JSON node list in nomad node status output"
check "a down node fails" assert_eq "$(ready_case "$(nodes_json pinode2:ready pinode3:down pinode4:ready)" --min 3 | sed -n '1p;3p')" "1
node pinode3 status=down eligibility=eligible drain=false"
check "an initializing node fails" assert_eq "$(ready_case "$(nodes_json pinode2:ready pinode3:initializing pinode4:ready)" --min 3 | head -n 1)" "1"
check "two of three clients fail" assert_eq "$(ready_case "$(nodes_json pinode2:ready pinode3:ready)" --min 3 | sed -n '1p;$p')" "1
2 nodes listed, want at least 3"
check "an empty node list fails" assert_eq "$(ready_case "[]" --min 3)" "1
0 nodes listed, want at least 3"
check "a non-object entry fails" assert_eq "$(ready_case '["pinode2"]' --min 0 | head -n 1)" "1"
check "a nomad error fails with its message" assert_eq "$(FAKE_NOMAD_FAIL_FIRST=9 ready_case "$READY3" --min 3)" "1
nomad node status exited 1
${UI_HINT}
Error querying node status: Unexpected response code: 500 (No cluster leader)"
check "a leaderless server is retried" assert_eq "$(FAKE_NOMAD_FAIL_FIRST=2 ready_case "$READY3" --min 3 --attempts 3 | head -n 1)" "0"
check "retries call nomad once per attempt" assert_eq "$(wc -l <"$TMP/ready-calls" | tr -d ' ')" "3"
check "retries stop at the attempt limit" assert_eq "$(FAKE_NOMAD_FAIL_FIRST=9 ready_case "$READY3" --min 3 --attempts 2 | head -n 1)" "1"
check "retries stop at the attempt limit after two calls" assert_eq "$(wc -l <"$TMP/ready-calls" | tr -d ' ')" "2"
check "a hung nomad call is bounded" assert_eq "$(FAKE_NOMAD_SLEEP=5 ready_case "$READY3" --min 3 --timeout 0.2)" "1
nomad node status timed out after 0.2s"
check "node lines are checks notices under Actions" assert_eq "$(READY_ACTIONS=true ready_case "$READY3" --min 3 | sed -n 2p)" \
  "::notice::node pinode2 status=ready eligibility=eligible drain=false"

# The post-reboot step itself, run from this checkout against the fake.
if [[ ! -e /run/systemd/shutdown/scheduled ]]; then
  printf '%s\n' "$READY3" >"$TMP/ready-stdout"
  : >"$TMP/ready-calls"
  set +e
  PATH="$FAKE_BIN:$PATH" FAKE_NOMAD_STDOUT="$TMP/ready-stdout" FAKE_NOMAD_CALLS="$TMP/ready-calls" \
    GITHUB_WORKSPACE="$ROOT" GITHUB_ACTIONS=true RECHECK_ATTEMPT=0 \
    bash -c "$(workflow_step_script "$READY" 'Confirm Nomad nodes are ready')" >"$TMP/ready-step" 2>&1
  step_rc=$?
  set -e
  check "post-reboot step passes a ready cluster" assert_eq "$step_rc" "0"
  check "post-reboot step notices each node" grep -q '^::notice::node pinode3 status=ready' "$TMP/ready-step"
  check "post-reboot step reports the cluster ready" grep -q '^::notice::all nomad nodes ready after patch$' "$TMP/ready-step"
  check "post-reboot step prints no error" bash -c "! grep -q '::error::' '$TMP/ready-step'"
fi

TOKEN_ENV_LINE="NOMAD_TOKEN: \"{{ lookup('ansible.builtin.env', 'NOMAD_TOKEN') }}\""
every_play_passes_token() {
  local plays passed
  plays="$(grep -c '^  hosts:' "$1")"
  passed="$(grep -cF -- "$TOKEN_ENV_LINE" "$1")"
  [[ "$plays" -gt 0 && "$plays" == "$passed" ]]
}
check "patch playbook passes NOMAD_TOKEN to every play" every_play_passes_token "$ROOT/bootstrap/nomad/playbooks/patch_cluster.yml"
check "migration playbook passes NOMAD_TOKEN to every play" every_play_passes_token "$ROOT/bootstrap/nomad/playbooks/migrate_pinode2_to_pinode1.yml"

acl_block_enabled() {
  awk '
    /^acl[[:space:]]*\{/ { in_acl = 1; next }
    in_acl && /^[[:space:]]*enabled[[:space:]]*=[[:space:]]*true/ { found = 1 }
    in_acl && /^\}/ { in_acl = 0 }
    END { exit !found }
  ' "$1"
}
check "server config enables ACLs" acl_block_enabled "$ROOT/bootstrap/nomad/roles/nomad_server/templates/server.hcl.j2"
check "client config enables ACLs" acl_block_enabled "$ROOT/bootstrap/nomad/roles/nomad_client/templates/client.hcl.j2"
check "client introduction is left at its default" bash -c "! grep -rq client_introduction '$ROOT/bootstrap/nomad/roles'"

ROLES="$ROOT/bootstrap/nomad/roles"
COMMON="$ROLES/common/tasks/main.yml"
CLIENT_ROLE="$ROLES/nomad_client/tasks/main.yml"
KEYRING_TASKS="$ROLES/common/tasks/apt_keyring.yml"
PATCH_PLAY="$ROOT/bootstrap/nomad/playbooks/patch_cluster.yml"
check "no apt key is guarded by creates" bash -c \
  "! grep -rh --include='*.yml' -v '^[[:space:]]*#' '$ROLES' '$ROOT/bootstrap/nomad/playbooks' | grep -q 'creates:'"
check "apt keys are downloaded on every run" awk '
  /ansible.builtin.get_url:/ { in_get = 1; next }
  in_get && index($0, "url: \"{{ apt_keyring_url }}\"") { found = 1 }
  in_get && /^[[:space:]]*- name:/ { in_get = 0 }
  in_get && /^[[:space:]]*(when|creates):/ { bad = 1 }
  END { exit !(found && !bad) }
' "$KEYRING_TASKS"
check "an apt key download must hold a public key before it is installed" awk '
  /- name: Check .* holds a public key/ { checking = 1 }
  checking && /select\(.match., .pub:.\)/ { checked = 1 }
  /- name: Install / { exit !checked }
  END { exit !checked }
' "$KEYRING_TASKS"
check "the apt keyring is installed by copy" assert_eq \
  "$(awk '/ansible.builtin.copy:/ { f = 1 } f && /dest:/ { sub(/^[[:space:]]*dest:[[:space:]]*/, ""); print; exit }' "$KEYRING_TASKS")" \
  '"{{ apt_keyring_path }}"'
check "an apt key download must hold only allowed keys before it is installed" awk '
  /- name: Check .* holds only allowed keys/ { checking = 1 }
  checking && /difference\(apt_keyring_allowed\)/ { checked = 1 }
  /- name: Install / { exit !checked }
  END { exit !checked }
' "$KEYRING_TASKS"
# Every apt_keyring.yml import passes an allowlist.
imports_pin_fingerprints() {
  local file imports pins ok=0
  for file in "$@"; do
    imports="$(grep -c 'import_tasks: .*apt_keyring\.yml$' "$file")"
    pins="$(grep -c 'apt_keyring_fingerprints: "{{ [a-z_]*_apt_key_fingerprints }}"' "$file")"
    if [[ "$imports" -eq 0 || "$imports" != "$pins" ]]; then
      echo "${file}: ${imports} keyring imports, ${pins} fingerprint allowlists" >&2
      ok=1
    fi
  done
  return "$ok"
}
check "every apt keyring import passes a fingerprint allowlist" \
  imports_pin_fingerprints "$ROOT/bootstrap/nomad/roles/common/tasks/main.yml" "$ROOT/bootstrap/nomad/roles/nomad_client/tasks/main.yml" "$ROOT/bootstrap/nomad/playbooks/patch_cluster.yml"
# Items of list $2 in role $1's defaults.
role_default_list() {
  awk -v key="$2:" '
    $1 == key { in_list = 1; next }
    in_list && /^[^[:space:]#]/ { exit }
    in_list && /^[[:space:]]+- / { print $2 }
  ' "$ROLES/$1/defaults/main.yml"
}
fingerprints_well_formed() {
  local list
  list="$(role_default_list "$1" "$2")"
  [[ -n "$list" ]] && ! grep -vqxE '[0-9A-F]{40}' <<<"$list" && grep -qx "$3" <<<"$list"
}
check "HashiCorp key is pinned to its signing key" \
  fingerprints_well_formed common hashicorp_apt_key_fingerprints D55C0D1AC78A8D8126CB631CFC9CA96ACA026560
check "Docker key is pinned to its signing key" \
  fingerprints_well_formed nomad_client docker_apt_key_fingerprints 9DC858229FC7DD38854AE2D88D81803C0EBFCD88

role_default() { awk -v key="$2:" '$1 == key { print $2; exit }' "$ROLES/$1/defaults/main.yml"; }
check "HashiCorp key comes from its apt repo" \
  assert_eq "$(role_default common hashicorp_apt_key_url)" "https://apt.releases.hashicorp.com/gpg"
check "Docker key comes from its apt repo" \
  assert_eq "$(role_default nomad_client docker_apt_key_url)" "https://download.docker.com/linux/debian/gpg"

# Each import_tasks path, resolved from the importing file's directory, exists.
imports_resolve() {
  local file path ok=0
  for file in "$@"; do
    while read -r path; do
      if [[ ! -f "$(dirname "$file")/$path" ]]; then
        echo "${file} imports missing ${path}" >&2
        ok=1
      fi
    done < <(awk '/import_tasks:/ { print $2 }' "$file")
  done
  return "$ok"
}
check "every task import resolves" imports_resolve "$COMMON" "$CLIENT_ROLE" "$PATCH_PLAY"

# 0 when, in play $2 (empty for a role file), the apt_keyring.yml import for
# keyring variable $3 comes before the task named $4.
keyring_refreshed_before() {
  awk -v play="$2" -v keyring="apt_keyring_path: \"{{ $3 }}\"" -v task="- name: $4" '
    BEGIN { in_play = (play == "") }
    play != "" && /^- name:/ { in_play = (index($0, "- name: " play) == 1); next }
    !in_play { next }
    /^[[:space:]]*- name:/ { importing = 0 }
    /import_tasks: .*apt_keyring\.yml$/ { importing = 1 }
    importing && index($0, keyring) { refreshed = 1 }
    index($0, task) { found = 1; exit }
    END { exit !(found && refreshed) }
  ' "$1"
}
check "common refreshes the HashiCorp key before adding its repo" \
  keyring_refreshed_before "$COMMON" "" hashicorp_apt_keyring "Add HashiCorp repository"
check "HashiCorp repo is signed by the refreshed keyring" grep -q 'signed_by: "{{ hashicorp_apt_keyring }}"' "$COMMON"
check "nomad_client refreshes the Docker key before adding its repo" \
  keyring_refreshed_before "$CLIENT_ROLE" "" docker_apt_keyring "Add Docker repository"
check "Docker repo is signed by the refreshed keyring" grep -q 'signed_by: "{{ docker_apt_keyring }}"' "$CLIENT_ROLE"
check "patch refreshes the HashiCorp key on clients before the drain" \
  keyring_refreshed_before "$PATCH_PLAY" "Patch Nomad Clients" hashicorp_apt_keyring "Enable drain with deadline"
check "patch refreshes the Docker key on clients before the drain" \
  keyring_refreshed_before "$PATCH_PLAY" "Patch Nomad Clients" docker_apt_keyring "Enable drain with deadline"
check "patch refreshes the HashiCorp key on the server before apt update" \
  keyring_refreshed_before "$PATCH_PLAY" "Patch Nomad Server" hashicorp_apt_keyring "Update package cache and upgrade packages"

play_loads_vars_file() {
  awk -v play="- name: $2" -v vars_file="- $3" '
    /^- name:/ { in_play = (index($0, play) == 1); in_vars = 0; next }
    in_play && /^  vars_files:/ { in_vars = 1; next }
    in_vars && /^  [^ ]/ { in_vars = 0 }
    in_vars && index($0, vars_file) { found = 1 }
    END { exit !found }
  ' "$1"
}
check "client patch play loads the HashiCorp key defaults" \
  play_loads_vars_file "$PATCH_PLAY" "Patch Nomad Clients" ../roles/common/defaults/main.yml
check "client patch play loads the Docker key defaults" \
  play_loads_vars_file "$PATCH_PLAY" "Patch Nomad Clients" ../roles/nomad_client/defaults/main.yml
check "server patch play loads the HashiCorp key defaults" \
  play_loads_vars_file "$PATCH_PLAY" "Patch Nomad Server" ../roles/common/defaults/main.yml

# Packages an apt task in a role file leaves in the given state.
role_packages() {
  awk -v want="$2" '
    function flush(  i) { if (in_apt && state == want) for (i = 1; i <= n; i++) print pkgs[i] }
    /^- name:/ { flush(); in_apt = 0; n = 0; state = ""; next }
    /^  (ansible\.builtin\.)?apt:/ { in_apt = 1; next }
    in_apt && /^    name: [^[:space:]]/ { pkgs[++n] = $2 }
    in_apt && /^      - / { pkgs[++n] = $2 }
    in_apt && /^    state:/ { state = $2 }
    END { flush() }
  ' "$1"
}
mapfile -t COMMON_PKGS < <(role_packages "$COMMON" present)
check "common installs ca-certificates for https apt sources" \
  bash -c "printf '%s\n' ${COMMON_PKGS[*]} | grep -qx ca-certificates"
check "common installs nomad" bash -c "printf '%s\n' ${COMMON_PKGS[*]} | grep -qx nomad"
no_role_removes_common_packages() {
  local removed pkg
  removed="$(role_packages "$ROLES/nomad_server/tasks/main.yml" absent; role_packages "$ROLES/nomad_client/tasks/main.yml" absent)"
  [[ -n "$removed" ]] || return 1
  for pkg in "${COMMON_PKGS[@]}"; do
    if grep -qx -- "$pkg" <<<"$removed"; then
      echo "a role removes ${pkg}, which common installs" >&2
      return 1
    fi
  done
}
check "server role still removes docker" \
  bash -c "grep -qx docker-ce <<<'$(role_packages "$ROLES/nomad_server/tasks/main.yml" absent)'"
check "no role removes a package common installs" no_role_removes_common_packages

FAN="$ROLES/common/tasks/pi_fan.yml"
check "common role imports the fan tasks" grep -q 'import_tasks: pi_fan.yml' "$COMMON"
check "common role tags the Pi fan curve" grep -q -- '- pi_fan' "$FAN"
check "Pi fan curve is a marked config block" grep -q 'ansible.builtin.blockinfile:' "$FAN"
check "Pi fan curve edits firmware config.txt" grep -q 'path: /boot/firmware/config.txt' "$FAN"
check "Pi fan curve marker is the pi_fan block" grep -q 'ANSIBLE MANAGED BLOCK pi_fan' "$FAN"
check "Pi fan curve writes fan_temp dtparams" grep -q 'dtparam=fan_temp{{ loop.index0 }}={{ step.temp }}' "$FAN"
check "Pi fan curve writes fan_temp hysteresis" grep -q 'dtparam=fan_temp{{ loop.index0 }}_hyst={{ step.hyst }}' "$FAN"
check "Pi fan curve writes fan_temp speed" grep -q 'dtparam=fan_temp{{ loop.index0 }}_speed={{ step.speed }}' "$FAN"
# cooling_fan=on has to be the defaults value inside the marked block. A bare
# YAML on is boolean true, and the block would write cooling_fan=True.
pi_fan_block_contains_cooling_fan_on() {
  grep -F -q 'dtparam=cooling_fan={{ pi_fan_cooling_fan }}' "$FAN" || return 1
  grep -E -q '^pi_fan_cooling_fan: "on"$' "$ROLES/common/defaults/main.yml"
}
check "Pi fan block contains cooling_fan=on" pi_fan_block_contains_cooling_fan_on
check "Pi fan curve is the defaults list" grep -q 'for step in pi_fan_curve' "$FAN"
check "Pi fan curve starts at 70 C and is full at 80 C" awk '
  /^pi_fan_curve:/ { in_list = 1; next }
  in_list && /^[^[:space:]#]/ { in_list = 0 }
  in_list && /^[[:space:]]+- temp:/ { temp[++n] = $3 }
  in_list && /^[[:space:]]+hyst:/ { hyst[n] = $2 }
  in_list && /^[[:space:]]+speed:/ { speed[n] = $2 }
  END {
    got = temp[1] " " hyst[1] " " speed[1] " / " temp[2] " " hyst[2] " " speed[2] " / " temp[3] " " hyst[3] " " speed[3] " / " temp[4] " " hyst[4] " " speed[4]
    want = "70000 5000 75 / 73000 5000 125 / 76000 5000 175 / 80000 5000 250"
    if (n != 4 || got != want) {
      print "got:  " got > "/dev/stderr"
      print "want: " want > "/dev/stderr"
      exit 1
    }
  }
' "$ROLES/common/defaults/main.yml"
check "Pi fan curve applies only to Raspberry Pi 5" grep -q "startswith('Raspberry Pi 5')" "$FAN"
check "Pi fan curve reads the device-tree model" grep -q '/proc/device-tree/model' "$FAN"
check "Pi fan curve flags reboot-required for the weekly patch" grep -q 'path: /var/run/reboot-required' "$FAN"
check "Pi fan curve records raspi-firmware-config" grep -q 'raspi-firmware-config' "$FAN"
check "Pi fan role does not call the reboot module" bash -c "! grep -RInE '^[[:space:]]*(ansible\\.builtin\\.)?reboot:' '$ROLES/common' --include='*.yml'"

# The shared keyring tasks, run for real on this machine against a file:// URL
# and a keyring in a temp directory.
if command -v ansible-playbook >/dev/null 2>&1 && command -v gpg >/dev/null 2>&1; then
  # Short path: gpg-agent sockets live under the home directory on some hosts.
  KT="$(mktemp -d /tmp/keyring.XXXXXX)"
  trap 'for h in "$KT"/gpg-*; do gpgconf --homedir "$h" --kill all >/dev/null 2>&1 || true; done; rm -rf "$TMP" "$KT"' EXIT
  mkdir -p "$KT/tmp"
  mkdir -m 700 "$KT/gpg-old" "$KT/gpg-new" "$KT/gpg-rogue" "$KT/gpg-both" "$KT/gpg-run"
  for k in old new rogue; do
    GNUPGHOME="$KT/gpg-$k" gpg -q --batch --passphrase '' --quick-gen-key "keyring test $k" ed25519 sign never 2>/dev/null
    GNUPGHOME="$KT/gpg-$k" gpg -q --armor --export >"$KT/$k.asc"
  done
  # One armored block holding an allowed key and one that is not.
  GNUPGHOME="$KT/gpg-both" gpg -q --batch --import "$KT/new.asc" "$KT/rogue.asc" 2>/dev/null
  GNUPGHOME="$KT/gpg-both" gpg -q --armor --export >"$KT/both.asc"
  OLD_FPR="$(GNUPGHOME="$KT/gpg-old" gpg --with-colons --fingerprint | awk -F: '/^fpr/ { print $10; exit }')"
  NEW_FPR="$(GNUPGHOME="$KT/gpg-new" gpg --with-colons --fingerprint | awk -F: '/^fpr/ { print $10; exit }')"
  echo signed >"$KT/msg"
  GNUPGHOME="$KT/gpg-old" gpg -q --batch --armor --detach-sign -o "$KT/sig.asc" "$KT/msg"
  echo '<html><body>503 Service Unavailable</body></html>' >"$KT/html.asc"
  : >"$KT/ansible.cfg"
  cat >"$KT/play.yml" <<EOF
- hosts: localhost
  connection: local
  gather_facts: false
  tasks:
    - ansible.builtin.import_tasks: "$KEYRING_TASKS"
      vars:
        apt_keyring_url: "file://$KT/served.asc"
        apt_keyring_path: "$KT/keyring.gpg"
        apt_keyring_fingerprints: ["${OLD_FPR,,}", "$NEW_FPR"]
EOF

  # Serves $1 and runs the tasks. Prints the recap counts and the keyring's
  # first fingerprint.
  keyring_run() {
    local served="$1" recap fpr
    shift
    cp "$KT/$served" "$KT/served.asc"
    recap="$(GNUPGHOME="$KT/gpg-run" TMPDIR="$KT/tmp" ANSIBLE_CONFIG="$KT/ansible.cfg" \
      ANSIBLE_NOCOLOR=1 ANSIBLE_STDOUT_CALLBACK=default ANSIBLE_LOCALHOST_WARNING=false \
      ansible-playbook -i localhost, -e 'ansible_python_interpreter={{ ansible_playbook_python }}' \
      "$KT/play.yml" "$@" 2>&1 | sed -nE 's/^localhost +: .*changed=([0-9]+).*failed=([0-9]+).*/changed=\1 failed=\2/p')"
    fpr="$(GNUPGHOME="$KT/gpg-run" gpg --batch --show-keys --with-colons "$KT/keyring.gpg" 2>/dev/null \
      | awk -F: '/^fpr/ { print $10; exit }')"
    printf '%s fpr=%s\n' "${recap:-no-recap}" "${fpr:-none}"
  }
  check "keyring: the first run installs the key" assert_eq "$(keyring_run old.asc)" "changed=1 failed=0 fpr=${OLD_FPR}"
  check "keyring: a rerun changes nothing" assert_eq "$(keyring_run old.asc)" "changed=0 failed=0 fpr=${OLD_FPR}"
  check "keyring: check mode reports a rotation without writing it" \
    assert_eq "$(keyring_run new.asc --check)" "changed=1 failed=0 fpr=${OLD_FPR}"
  check "keyring: a rotation replaces the key" assert_eq "$(keyring_run new.asc)" "changed=1 failed=0 fpr=${NEW_FPR}"
  check "keyring: a rerun after rotation changes nothing" assert_eq "$(keyring_run new.asc)" "changed=0 failed=0 fpr=${NEW_FPR}"
  check "keyring: an error page is refused" assert_eq "$(keyring_run html.asc)" "changed=0 failed=1 fpr=${NEW_FPR}"
  check "keyring: a detached signature is refused" assert_eq "$(keyring_run sig.asc)" "changed=0 failed=1 fpr=${NEW_FPR}"
  check "keyring: a key outside the allowlist is refused" assert_eq "$(keyring_run rogue.asc)" "changed=0 failed=1 fpr=${NEW_FPR}"
  check "keyring: check mode refuses a key outside the allowlist" \
    assert_eq "$(keyring_run rogue.asc --check)" "changed=0 failed=1 fpr=${NEW_FPR}"
  check "keyring: an allowed key bundled with another is refused" assert_eq "$(keyring_run both.asc)" "changed=0 failed=1 fpr=${NEW_FPR}"
  check "keyring: a rerun after refusals changes nothing" assert_eq "$(keyring_run new.asc)" "changed=0 failed=0 fpr=${NEW_FPR}"
  check "keyring: staging directories are removed" \
    assert_eq "$(find "$KT/tmp" -mindepth 1 -maxdepth 1 -name '*apt-key' | wc -l | tr -d ' ')" "0"
else
  echo "skip keyring run: needs ansible-playbook and gpg"
fi

POL="$ROOT/nomad_acl/policies"
# storage-admin scales and creates volumes. dan-ui stops and restarts
# allocations from the UI. Neither is in ci_policies_lack: both grant
# alloc-lifecycle, and storage-admin also writes volumes. Neither can submit
# jobs: a submitted job's workload identity would read every variable under
# nomad/jobs/.
ci_policies_lack() {
  ! grep -hv '^[[:space:]]*#' "$POL/ci-reconcile.hcl" "$POL/ci-patch.hcl" | grep -Eq "$1"
}
check "no anonymous policy" test ! -e "$POL/anonymous.hcl"
check "policies grant no variable access" bash -c "! grep -hv '^[[:space:]]*#' '$POL'/*.hcl | grep -q variables"
check "policies grant no broad job rights" ci_policies_lack 'submit-job|alloc-exec|alloc-lifecycle|read-fs|csi-write-volume|management'
SA="$POL/storage-admin.hcl"
check "storage-admin tokens are 24h" grep -q -- '-ttl=24h' "$SA"
check "storage-admin cannot submit jobs" bash -c "! grep -Eq '\"(plan-job|register-job|submit-job)\"' '$SA'"
for cap in list-jobs read-job scale-job read-job-scaling alloc-lifecycle read-logs csi-write-volume csi-read-volume csi-list-volume csi-mount-volume; do
  check "storage-admin ${cap} in both namespaces" assert_eq "$(grep -c "\"${cap}\"" "$SA")" "2"
done
check "storage-admin does not register plugins" bash -c "! grep -q csi-register-plugin '$SA'"
check "storage-admin plugin and node are read" assert_eq \
  "$(grep -E '^[[:space:]]*policy[[:space:]]*=' "$SA")" \
  $'  policy = "read"\n  policy = "read"'
UI="$POL/dan-ui.hcl"
check "policy headers do not apply a checkout copy" bash -c "! grep -q 'nomad acl policy apply' '$POL'/*.hcl"
check "policy headers say reconcile applies from main" bash -c '
  for file in "$1"/*.hcl; do
    grep -q "from main" "$file" || exit 1
  done
' bash "$POL"
check "dan-ui secret goes to dan-ui.token" grep -q '> ~/.nomad/dan-ui.token)' "$UI"
check "dan-ui token has no TTL" bash -c "! grep -q -- '-ttl' '$UI'"
check "dan-ui cannot submit, exec, or scale" bash -c "! grep -Eq '\"(plan-job|register-job|submit-job|alloc-exec|alloc-node-exec|scale-job|dispatch-job)\"' '$UI'"
for cap in list-jobs read-job read-logs alloc-lifecycle; do
  check "dan-ui ${cap} in both namespaces" assert_eq "$(grep -c "\"${cap}\"" "$UI")" "2"
done
check "dan-ui node agent and plugin are read" assert_eq \
  "$(grep -cE '^[[:space:]]*policy[[:space:]]*=[[:space:]]*"read"' "$UI")" "3"
check "dan-ui has no write policy" bash -c "! grep -Eq '^[[:space:]]*policy[[:space:]]*=[[:space:]]*\"write\"' '$UI'"
check "reconcile comment names only the democratic-csi jobs" bash -c '
  grep -q "democratic-csi-iscsi-controller" "$1" &&
  grep -q "democratic-csi-iscsi-nodes" "$1" &&
  ! grep -q "plugin-nfs" "$1"
' bash "$POL/ci-reconcile.hcl"
check "only ci-patch has a write policy" \
  assert_eq "$(grep -lE '^[[:space:]]*policy[[:space:]]*=[[:space:]]*"write"' "$POL"/*.hcl)" "$POL/ci-patch.hcl"
check "ci-patch writes only nodes" \
  assert_eq "$(grep -B1 -E '^[[:space:]]*policy[[:space:]]*=[[:space:]]*"write"' "$POL/ci-patch.hcl")" $'node {\n  policy = "write"'

if grep -E -n 'ansible|midclt|nomad var get|node drain|job stop|job delete|reboot|namespace apply|volume register|nomad acl' "$ROOT/scripts/reconcile-nomad.sh" >/dev/null; then
  echo "FAIL script references a forbidden command" >&2
  FAIL=$((FAIL + 1))
else
  echo "ok script has no forbidden commands"
  PASS=$((PASS + 1))
fi

echo "${PASS} passed, ${FAIL} failed"
[[ "$FAIL" -eq 0 ]]
